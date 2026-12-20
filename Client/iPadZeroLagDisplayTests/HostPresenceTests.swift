import Network
import XCTest
@testable import iPadCasting

final class HostPresenceTests: XCTestCase {
    @MainActor private final class Fake {
        var calls: [RemoteHostAddress] = []
        var ports: [NWEndpoint.Port] = []
        var replies: [@MainActor (Bool) -> Void] = []
        var cancellations = 0

        func probe(_ host: RemoteHostAddress, _ port: NWEndpoint.Port, _ reply: @escaping @MainActor (Bool) -> Void) -> () -> Void {
            ports.append(port)
            calls.append(host)
            replies.append(reply)
            return { self.cancellations += 1 }
        }
    }

    @MainActor func testCastingAndRemoteProbeTheirOwnService() throws {
        let host = try XCTUnwrap(RemoteHostAddress.parse("192.0.2.1"))
        let fake = Fake()
        let casting = HostPresenceMonitor(port: 27015, prober: fake.probe)
        let remote = HostPresenceMonitor(prober: fake.probe)
        casting.track([host, host]) // Recent and the casting directory share one probe.
        remote.track([host])
        for monitor in [casting, remote] {
            monitor.start()
            monitor.stop()
        }
        XCTAssertEqual(fake.ports, [27015, 27020])
    }

    @MainActor func testDebounceAndDiscovery() async throws {
        let fake = Fake()
        let monitor = HostPresenceMonitor(prober: fake.probe, checkingRetryNanoseconds: 0)
        let host = try XCTUnwrap(RemoteHostAddress.parse("192.0.2.1"))
        monitor.track([host])
        monitor.start()
        defer { monitor.stop() }
        XCTAssertEqual(monitor.states[host], .checking)
        fake.replies[0](false)
        XCTAssertEqual(monitor.states[host], .checking)
        monitor.tick()
        XCTAssertEqual(fake.calls, [host])
        try await awaitFixtureCondition("quick re-probe of checking host") { fake.calls.count == 2 }
        XCTAssertEqual(fake.calls.last, host)
        fake.replies[1](false)
        XCTAssertEqual(monitor.states[host], .offline)
        monitor.tick()
        fake.replies[2](true)
        XCTAssertEqual(monitor.states[host], .online)
        monitor.tick()
        fake.replies[3](false)
        XCTAssertEqual(monitor.states[host], .online)
        monitor.tick()
        monitor.markSeen(host)
        fake.replies[4](false)
        XCTAssertEqual(monitor.states[host], .online)
        monitor.tick()
        fake.replies[5](false)
        XCTAssertEqual(monitor.states[host], .online)
        monitor.tick()
        fake.replies[6](false)
        XCTAssertEqual(monitor.states[host], .offline)
    }

    @MainActor func testSightingRemovalAndStopCancelPendingCheckingRetries() async throws {
        let hosts = try (1...3).map { try XCTUnwrap(RemoteHostAddress.parse("192.0.2.\($0)")) }
        let fake = Fake()
        let monitor = HostPresenceMonitor(prober: fake.probe, checkingRetryNanoseconds: 0)
        monitor.track(hosts)
        monitor.start()
        defer { monitor.stop() }
        for reply in fake.replies { reply(false) }
        monitor.markSeen(hosts[0])
        // Only the second and third hosts still need a quick probe.
        try await awaitFixtureCondition("remaining checking retries") { fake.calls.count >= 5 }
        XCTAssertEqual(fake.calls.count, 5)
        XCTAssertEqual(Set(fake.calls.dropFirst(3)), Set(hosts.dropFirst()))
        XCTAssertEqual(monitor.states[hosts[0]], .online)

        monitor.stop()
        monitor.track([hosts[1]])
        monitor.start()
        let count = fake.calls.count
        fake.replies[count - 1](false)
        XCTAssertEqual(monitor.states[hosts[1]], .checking)
        monitor.track([hosts[2]])
        fake.replies[count](false)
        monitor.stop()
        monitor.start()
        fake.replies[count + 1](false)
        try await awaitFixtureCondition("fresh retry after restart") { fake.calls.count >= count + 3 }
        XCTAssertEqual(Array(fake.calls.suffix(3)), [hosts[2], hosts[2], hosts[2]])
        XCTAssertNil(monitor.states[hosts[1]])
        XCTAssertEqual(monitor.states[hosts[2]], .checking)
        fake.replies[count + 2](true)
        XCTAssertEqual(monitor.states[hosts[2]], .online)
    }

    @MainActor func testOfflineHostAfterStopAndRestartDoesNotScheduleQuickRetry() async throws {
        let host = try XCTUnwrap(RemoteHostAddress.parse("192.0.2.9"))
        let fake = Fake()
        let monitor = HostPresenceMonitor(prober: fake.probe, checkingRetryNanoseconds: 0)
        monitor.track([host])
        monitor.start()
        defer { monitor.stop() }
        fake.replies[0](false)
        try await awaitFixtureCondition("initial checking retry") { fake.calls.count == 2 }
        fake.replies[1](false)
        XCTAssertEqual(monitor.states[host], .offline)

        monitor.stop()
        monitor.start()
        XCTAssertEqual(fake.calls.count, 3)
        fake.replies[2](false)
        XCTAssertEqual(monitor.states[host], .offline)
        // Yield briefly to confirm no quick retry fires for an already-offline host.
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(fake.calls.count, 3)
    }

    @MainActor func testTrackChangeKeepsCheckingHostOutOfOfflineUntilItsRetry() throws {
        let hosts = try (1...2).map { try XCTUnwrap(RemoteHostAddress.parse("192.0.2.\(20 + $0)")) }
        let fake = Fake()
        let monitor = HostPresenceMonitor(prober: fake.probe, checkingRetryNanoseconds: 60_000_000_000)
        monitor.track([hosts[0]])
        monitor.start()
        defer { monitor.stop() }
        fake.replies[0](false)
        XCTAssertEqual(monitor.states[hosts[0]], .checking)
        // Adding a different host preserves the scheduled quick retry.
        monitor.track(hosts)
        monitor.tick()
        XCTAssertEqual(fake.calls, hosts)
        fake.replies[1](false)
        XCTAssertEqual(monitor.states[hosts[0]], .checking)
    }

    @MainActor func testCapacityExclusionCancellationAndStaleReplies() throws {
        let hosts = try (1...7).map { try XCTUnwrap(RemoteHostAddress.parse("192.0.2.\($0)")) }
        let fake = Fake()
        let monitor = HostPresenceMonitor(prober: fake.probe)
        monitor.track(hosts, excluding: [hosts[0]])
        monitor.start()
        XCTAssertEqual(fake.calls, Array(hosts[1...4]))
        monitor.tick()
        XCTAssertEqual(fake.calls.count, 4)
        fake.replies[0](true)
        XCTAssertEqual(fake.calls.last, hosts[5])
        monitor.track([hosts[2]])
        XCTAssertEqual(fake.cancellations, 3)
        XCTAssertEqual(fake.calls.count, 5)
        fake.replies[2](true)
        XCTAssertNil(monitor.states[hosts[3]])
        monitor.stop()
        XCTAssertEqual(fake.cancellations, 4)
        monitor.start()
        fake.replies[1](true)
        XCTAssertEqual(monitor.states[hosts[2]], .checking)
        fake.replies[5](true)
        XCTAssertEqual(monitor.states[hosts[2]], .online)
        monitor.stop()
    }
}
