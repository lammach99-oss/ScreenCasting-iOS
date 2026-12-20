import Network
import XCTest
@testable import iPadCasting

final class PowerCardTests: XCTestCase {
    func testWakeMenuAndHintAvailability() {
        for pin in [nil, ""] as [String?] {
            let unpaired = WakeCardOptions(pin: pin, presence: .offline, port: 53009)
            XCTAssertFalse(unpaired.showsSettings)
            XCTAssertFalse(unpaired.showsWake)
            XCTAssertEqual(unpaired.hint, "Pair this PC to set up Wake.")
        }
        for presence: HostPresence in [.checking, .online, .offline] {
            let paired = WakeCardOptions(pin: "paired", presence: presence, port: 53009)
            XCTAssertTrue(paired.showsSettings)
            XCTAssertEqual(paired.showsWake, presence == .offline)
            XCTAssertEqual(paired.hint, presence == .offline ? "Wake over internet · On (port 53009)" : nil)
        }
    }

    func testOfflineUnconfiguredHintOpensSettingsEvenWithoutLearnedMAC() {
        let options = WakeCardOptions(pin: "paired", presence: .offline, port: nil)
        XCTAssertTrue(options.showsWake)
        XCTAssertTrue(options.showsSettings)
        XCTAssertEqual(options.hint, "Set up Wake over internet")
    }

    func testWakeAnnouncementDecisions() {
        typealias State = PowerCardModel.State
        let waking = State.waking(step: .relay, attempt: 1)
        let waiting = State.waitingForPC(deadline: 120)
        XCTAssertTrue(waking.shouldAnnounce(after: .idle(.offline)))
        XCTAssertTrue(State.waking(step: .internet, attempt: 1).shouldAnnounce(after: waking))
        XCTAssertTrue(waiting.shouldAnnounce(after: waking))
        XCTAssertTrue(State.online(justWoke: true).shouldAnnounce(after: waiting))
        XCTAssertTrue(State.online(justWoke: false).shouldAnnounce(after: waking))
        XCTAssertTrue(State.failed(reason: .timedOut).shouldAnnounce(after: waiting))
        XCTAssertFalse(State.online(justWoke: false).shouldAnnounce(after: .idle(.checking)))
        XCTAssertFalse(State.idle(.offline).shouldAnnounce(after: waiting))
        XCTAssertFalse(waiting.shouldAnnounce(after: waiting))
    }

    @MainActor func testPresenceAndSetupActions() {
        let model = PowerCardModel()
        XCTAssertEqual(model.state, .idle(.checking))
        for presence: PhonePresence in [.unknown, .offline] {
            model.update(presence)
            XCTAssertEqual(model.state, .idle(presence))
        }
        model.update(.online)
        XCTAssertEqual(model.state, .online(justWoke: false))
        model.update(.offline)
        XCTAssertEqual(model.state, .idle(.offline))
    }

    @MainActor func testShutdownRequiresLiveNegotiation() {
        let feature = RemoteFeatureNegotiation.shutdownFeature
        XCTAssertFalse(PowerCardModel.showShutdown(live: false, features: feature))
        XCTAssertFalse(PowerCardModel.showShutdown(live: true, features: 0))
        XCTAssertTrue(PowerCardModel.showShutdown(live: true, features: feature))
    }

    func testWakeUsesTheCardPairingAndRejectsReplacementPins() throws {
        let address = try XCTUnwrap(RemoteHostAddress.parse("pc.example.net"))
        for port: UInt16 in [27015, 27020] {
            XCTAssertTrue(RemoteWakeTarget.matches("paired", address: address, port: port) { _, value in
                value == port ? "paired" : "other"
            })
            XCTAssertFalse(RemoteWakeTarget.matches("paired", address: address, port: port) { _, value in
                value == port ? "replacement" : "paired"
            })
            XCTAssertTrue(RemoteWakeTarget.matches("paired", address: address, port: port) { _, value in
                value == port ? nil : "paired"
            })
        }
    }

    @MainActor func testRelayCandidatesIncludeRemoteHistoryPairResumeAndDiscoveryOnRemotePort() throws {
        let history = [RecentRemoteHost(host: "cast.example.net", remoteControl: false, lastUsed: Date()),
                       RecentRemoteHost(host: "relay.example.net", remoteControl: true, lastUsed: Date())]
        let candidates = RemoteWakeTarget.relayCandidates(history: history, paired: ["pair.example.net"],
            resume: "resume.example.net", discovered: ["seen.example.net", "new.example.net", "relay.example.net"]) {
                address, port in
                XCTAssertEqual(port, NetworkManager.remoteControlPort)
                return ["new.example.net", "cast.example.net"].contains(address.host) ? nil : "paired"
            }
        XCTAssertEqual(candidates.map(\.host), ["relay.example.net", "pair.example.net", "resume.example.net", "seen.example.net"])
        let relay = try XCTUnwrap(candidates.first)
        let probe: HostPresenceMonitor.Prober = { _, _, reply in reply(true); return {} }
        let casting = HostPresenceMonitor(port: 27015, prober: probe)
        let remote = HostPresenceMonitor(prober: probe)
        for monitor in [casting, remote] {
            monitor.track(candidates)
            monitor.start()
        }
        defer { casting.stop(); remote.stop() }
        XCTAssertFalse(casting.isRemoteOnline(relay))
        XCTAssertTrue(remote.isRemoteOnline(relay))
    }

    @MainActor func testFifthWakeProbeSurvivesMembershipChurnEveryTwoSeconds() async throws {
        let hosts = try (1...5).map { try XCTUnwrap(RemoteHostAddress.parse("pc\($0).example.net")) }
        let relay = try XCTUnwrap(RemoteHostAddress.parse("relay.example.net"))
        var time: TimeInterval = 0
        var calls: [RemoteHostAddress] = []
        var replies: [@MainActor (Bool) -> Void] = []
        var cancelled: [RemoteHostAddress] = []
        let monitor = HostPresenceMonitor(prober: { host, _, reply in
            calls.append(host)
            replies.append(reply)
            return { cancelled.append(host) }
        }, pinnedProber: { _, pin, reply in
            calls.append(hosts[4])
            replies.append { reply($0 ? pin : nil) }
            return { cancelled.append(hosts[4]) }
        })
        monitor.track(hosts)
        monitor.start()
        defer { monitor.stop() }
        let model = PowerCardModel(now: { time }, interval: 2, sleep: { seconds in
            let nextChange = time + seconds
            if nextChange == 4 {
                // The first held probe releases its slot between membership changes.
                time = 3
                replies[0](true)
                XCTAssertEqual(calls, hosts)
            }
            time = nextChange
            let members = time.truncatingRemainder(dividingBy: 4) == 2 ? hosts + [relay] : hosts
            monitor.updateTracking(members, excluding: [], sightings: [])
            if time == 2 {
                XCTAssertEqual(calls, Array(hosts.prefix(4)))
                XCTAssertTrue(cancelled.isEmpty)
            } else if time == 4 {
                XCTAssertTrue(cancelled.isEmpty)
                XCTAssertEqual(calls, hosts)
                if calls.count == 5 { replies[4](true) }
            }
        })
        await model.start(pin: UUID().uuidString, hasMAC: true, relay: { _ in .sent },
                          internet: nil, followUp: (monitor, [hosts[4]], { $0 == hosts[4] })).value
        XCTAssertEqual(model.state, .online(justWoke: true))
        XCTAssertEqual(time, 4)
        XCTAssertEqual(calls, hosts)
    }

    @MainActor func testSlowWakeProbeDoesNotStarvePeriodicRefreshOrExceedCap() throws {
        let hosts = try (1...5).map { try XCTUnwrap(RemoteHostAddress.parse("pc\($0).example.net")) }
        var calls: [RemoteHostAddress] = []
        var replies: [@MainActor (Bool) -> Void] = []
        let monitor = HostPresenceMonitor(prober: { host, _, reply in
            calls.append(host)
            replies.append(reply)
            return {}
        })
        monitor.track(hosts)
        monitor.start()
        defer { monitor.stop() }
        XCTAssertEqual(calls, Array(hosts.prefix(4)))
        for index in hosts.indices { replies[index](true) }
        monitor.probeNow(hosts[0])
        monitor.tick()
        monitor.tick()
        XCTAssertEqual(Array(calls.dropFirst(5)), Array(hosts.prefix(4)))
        guard replies.count == 9 else { return XCTFail("Other hosts did not refresh") }
        replies[6](true)
        XCTAssertEqual(Array(calls.dropFirst(5)), hosts)
        for index in 7...9 { replies[index](true) }
        XCTAssertEqual(calls.count, 10)
    }

    @MainActor func testOnlineDuringRelayIsPlainOnline() async throws {
        let host = try XCTUnwrap(RemoteHostAddress.parse("pc.example.net"))
        var reply: (@MainActor (Bool) -> Void)?
        let monitor = HostPresenceMonitor(prober: { _, _, callback in reply = callback; return {} },
                                          pinnedProber: { _, pin, callback in
            reply = { callback($0 ? pin : nil) }
            return {}
        })
        monitor.track([host])
        monitor.start()
        defer { monitor.stop() }
        let model = PowerCardModel(sleep: { _ in XCTFail("Unexpected follow-up"); throw CancellationError() })
        let task = model.start(pin: UUID().uuidString, hasMAC: true, relay: { _ in
            reply?(false)
            monitor.probeNow(host)
            reply?(true)
            return .sent
        }, internet: nil, followUp: (monitor, [host], { $0 == host }))
        await task.value
        XCTAssertTrue(task.isCancelled)
        XCTAssertEqual(model.state, .online(justWoke: false))
        XCTAssertEqual(model.status, "Online")
    }

    @MainActor func testTwoModelsSharingFingerprintIgnoreSupersededAndPreDeliveryProbes() async throws {
        let host = try XCTUnwrap(RemoteHostAddress.parse("pc.example.net"))
        var replies: [@MainActor (Bool) -> Void] = []
        let monitor = HostPresenceMonitor(prober: { _, _, reply in replies.append(reply); return {} },
                                          pinnedProber: { _, pin, reply in
            replies.append { reply($0 ? pin : nil) }
            return {}
        })
        monitor.track([host])
        monitor.start()
        defer { monitor.stop() }
        let pin = UUID().uuidString
        let first = PowerCardModel()
        let second = PowerCardModel()
        let old = first.start(pin: pin, hasMAC: true, relay: { _ in .sent }, internet: nil, followUp: (monitor, [host], { $0 == host }))
        defer { first.cancel(); second.cancel() }
        try await awaitFixtureCondition("first post-delivery probe") { replies.count == 2 }
        let replacement = second.start(pin: pin, hasMAC: true, relay: { _ in .sent }, internet: nil, followUp: (monitor, [host], { $0 == host }))
        try await awaitFixtureCondition("replacement probe") { replies.count == 3 }
        await old.value
        XCTAssertTrue(old.isCancelled)
        XCTAssertEqual(first.state, .idle(.checking))
        replies[0](true)
        replies[1](true)
        XCTAssertEqual(monitor.states[host], .checking)
        guard case .waitingForPC = second.state else { return XCTFail("Stale probe completed new attempt") }
        second.update(.online, fresh: false)
        monitor.markSeen(host)
        XCTAssertTrue(second.busy)
        replies[2](true)
        XCTAssertEqual(second.state, .online(justWoke: true))
        await replacement.value
    }

    @MainActor func testWakeRejectsReusedAddressAndOtherRouteWithUnchangedPins() async throws {
        let primary = try XCTUnwrap(RemoteHostAddress.parse("remote.example.net"))
        let alias = try XCTUnwrap(RemoteHostAddress.parse("alias.example.net"))
        let lan = try XCTUnwrap(RemoteHostAddress.parse("lan.example.net"))
        let pin = UUID().uuidString
        let owners = [primary: pin, alias: pin, lan: pin]
        var card = PhonePCCard(host: primary.host, defaultTitle: "PC",
                               intent: .manual(.init(host: primary.host, port: 27020)), seen: false,
                               pin: pin, route: .remote, mergedHosts: [primary.host, alias.host])
        var replies: [NWEndpoint: @MainActor (String?) -> Void] = [:]
        let monitor = HostPresenceMonitor(prober: { _, _, reply in reply(false); return {} },
                                          pinnedProber: { endpoint, expected, reply in
            XCTAssertEqual(expected, pin)
            replies[endpoint] = reply
            return {}
        })
        let hosts = [primary, alias, lan]
        monitor.track(hosts)
        monitor.start()
        for host in hosts { monitor.probeNow(host) }
        let model = PowerCardModel()
        defer { model.cancel(); monitor.stop() }
        let task = model.start(pin: pin, hasMAC: true, relay: { _ in .sent }, internet: nil,
                               followUp: (monitor, card.presenceAddresses, { owners[$0] == pin }))
        try await awaitFixtureCondition("only current route probed") { replies.count == 2 }
        func endpoint(_ host: RemoteHostAddress) -> NWEndpoint {
            .hostPort(host: RemoteHostAddress.networkHost(host.host), port: 27020)
        }
        XCTAssertNil(replies[endpoint(lan)])
        monitor.markSeen(lan, resolvedAt: .now())
        monitor.markSeen(primary, resolvedAt: .now())
        replies[endpoint(primary)]?("different-pc")
        replies[endpoint(alias)]?(nil)
        XCTAssertEqual(card.presence(in: monitor.states), .offline)
        XCTAssertEqual(model.status, "Waiting for PC")
        monitor.probeNow(primary)
        monitor.probeNow(alias)
        card.mergedHosts = [alias.host]
        model.updateWakeAliases(card.presenceAddresses, monitor: monitor)
        replies[endpoint(primary)]?(pin)
        XCTAssertTrue(model.busy)
        replies[endpoint(alias)]?(pin)
        XCTAssertEqual(card.presence(in: monitor.states), .online)
        XCTAssertEqual(model.status, "PC woke up")
        model.cancel()
        await task.value
    }

    @MainActor func testWakeRequiresVerifiedCurrentCastingService() async throws {
        let pin = UUID().uuidString
        let endpoint = NWEndpoint.service(name: "PC", type: "_screencasting._tcp", domain: "local.", interface: nil)
        var replies: [@MainActor (String?) -> Void] = []
        let monitor = HostPresenceMonitor(port: 27015, prober: { _, _, _ in
            XCTFail("No address on this card")
            return {}
        }, pinnedProber: { service, expected, reply in
            XCTAssertEqual(service, endpoint)
            XCTAssertEqual(expected, pin)
            replies.append(reply)
            return {}
        })
        monitor.start()
        let model = PowerCardModel()
        defer { model.cancel(); monitor.stop() }
        let task = model.start(pin: pin, hasMAC: true, relay: { _ in .sent }, internet: nil,
                               followUp: (monitor, [], { _ in false }))
        try await awaitFixtureCondition("waiting for casting discovery") { model.status == "Waiting for PC" }
        model.updateWakeService(endpoint, monitor: monitor)
        let stale = try XCTUnwrap(replies.last)
        model.updateWakeService(nil, monitor: monitor)
        stale(pin)
        XCTAssertTrue(model.busy)
        model.updateWakeService(endpoint, monitor: monitor)
        replies.last?("different-pc")
        XCTAssertTrue(model.busy)
        model.updateWakeService(endpoint, monitor: monitor)
        replies.last?(pin)
        XCTAssertEqual(model.state, .online(justWoke: true))
        model.cancel()
        await task.value
    }

    @MainActor func testCastingServiceVerificationRunsWhenProbeSlotsAreBusy() async throws {
        let pin = UUID().uuidString
        let service = NWEndpoint.service(name: "PC", type: "_screencasting._tcp", domain: "local.", interface: nil)
        let aliases = try ["a", "b", "c", "d"].map { try XCTUnwrap(RemoteHostAddress.parse("\($0).example.net")) }
        var addressReplies: [@MainActor (String?) -> Void] = []
        var serviceReplies: [@MainActor (String?) -> Void] = []
        let monitor = HostPresenceMonitor(port: 27015, prober: { _, _, _ in {} }, pinnedProber: { endpoint, _, reply in
            if endpoint == service { serviceReplies.append(reply) } else { addressReplies.append(reply) }
            return {}
        })
        monitor.track(aliases)
        monitor.start()
        let model = PowerCardModel()
        defer { model.cancel(); monitor.stop() }
        let task = model.start(pin: pin, hasMAC: true, relay: { _ in .sent }, internet: nil,
                               followUp: (monitor, aliases, { _ in true }))
        try await awaitFixtureCondition("four held alias probes") { addressReplies.count >= 4 }
        model.updateWakeService(service, monitor: monitor)
        XCTAssertTrue(serviceReplies.isEmpty, "every probe slot is busy")
        addressReplies[0](nil)
        XCTAssertEqual(serviceReplies.count, 1, "verification takes the first free slot")
        try XCTUnwrap(serviceReplies.first)(pin)
        XCTAssertEqual(model.state, .online(justWoke: true))
        model.cancel()
        await task.value
    }

    @MainActor func testWakeFollowsFreshVerifiedAliasAfterPrimaryChanges() async throws {
        let primary = try XCTUnwrap(RemoteHostAddress.parse("first.example.net"))
        let alias = try XCTUnwrap(RemoteHostAddress.parse("second.example.net"))
        let other = try XCTUnwrap(RemoteHostAddress.parse("other.example.net"))
        let pin = UUID().uuidString
        var owners = [primary: pin, alias: pin, other: "another"]
        var replies: [RemoteHostAddress: [@MainActor (Bool) -> Void]] = [:]
        let monitor = HostPresenceMonitor(prober: { address, _, reply in
            replies[address, default: []].append(reply)
            return {}
        }, pinnedProber: { endpoint, expected, reply in
            let address = endpoint == .hostPort(host: RemoteHostAddress.networkHost(primary.host), port: 27020)
                ? primary : alias
            replies[address, default: []].append { reply($0 ? expected : nil) }
            return {}
        })
        monitor.track([primary, alias, other])
        monitor.start()
        let model = PowerCardModel()
        defer { model.cancel(); monitor.stop() }
        let stale = DispatchTime.now()
        let task = model.start(pin: pin, hasMAC: true, relay: { _ in .sent }, internet: nil,
                               followUp: (monitor, [primary, alias], { address in
            RemoteWakeTarget.matches(pin, address: address, port: 27020) { host, _ in owners[host] }
        }))
        try await awaitFixtureCondition("both post-delivery probes") {
            replies[primary]?.count == 2 && replies[alias]?.count == 2
        }
        monitor.track([alias, other])
        replies[primary]?.last?(true)
        replies[other]?.last?(true)
        replies[alias]?.first?(true)
        monitor.markSeen(alias, resolvedAt: stale)
        XCTAssertTrue(model.busy)
        owners[alias] = "replacement"
        replies[alias]?.last?(true)
        XCTAssertTrue(model.busy)
        owners[alias] = pin
        monitor.probeNow(alias)
        replies[alias]?.last?(true)
        XCTAssertEqual(model.state, .online(justWoke: true))
        model.cancel()
        await task.value
    }

    @MainActor func testWakeAcceptsOnlyFreshSightingsForNewAlias() async throws {
        let primary = try XCTUnwrap(RemoteHostAddress.parse("first.example.net"))
        let alias = try XCTUnwrap(RemoteHostAddress.parse("new.example.net"))
        let pin = UUID().uuidString
        var verified: (@MainActor (String?) -> Void)?
        let monitor = HostPresenceMonitor(prober: { _, _, _ in {} }, pinnedProber: { _, _, reply in
            verified = reply
            return {}
        })
        monitor.track([primary])
        monitor.start()
        let model = PowerCardModel()
        defer { model.cancel(); monitor.stop() }
        let old = DiscoveryManager.RemoteSighting(address: alias, resolvedAt: .now())
        let task = model.start(pin: pin, hasMAC: true, relay: { _ in .sent }, internet: nil,
                               followUp: (monitor, [primary], { $0 == primary || $0 == alias }))
        try await awaitFixtureCondition("waiting for discovery") {
            if case .waitingForPC = model.state { return true }
            return false
        }
        model.updateWakeAliases([alias], monitor: monitor)
        monitor.updateTracking([alias], excluding: [], sightings: [old])
        XCTAssertTrue(model.busy)
        monitor.applySightings([.init(address: alias, resolvedAt: .now())], replacing: [old])
        XCTAssertTrue(model.busy)
        verified?(pin)
        XCTAssertEqual(model.state, .online(justWoke: true))
        model.cancel()
        await task.value
    }

    @MainActor func testStoppingMonitorCancelsFollowUpWithoutTimeout() async throws {
        let host = try XCTUnwrap(RemoteHostAddress.parse("pc.example.net"))
        var reply: (@MainActor (Bool) -> Void)?
        let monitor = HostPresenceMonitor(prober: { _, _, callback in reply = callback; return {} },
                                          pinnedProber: { _, pin, callback in
            reply = { callback($0 ? pin : nil) }
            return {}
        })
        monitor.track([host])
        monitor.start()
        var time: TimeInterval = 0
        let model = PowerCardModel(now: { time }, sleep: { _ in
            time = 120
            monitor.stop()
            reply?(true)
        })
        model.update(.offline)
        let task = model.start(pin: UUID().uuidString, hasMAC: true, relay: { _ in .sent },
                               internet: nil, followUp: (monitor, [host], { $0 == host }))
        await task.value
        XCTAssertTrue(task.isCancelled)
        XCTAssertEqual(time, 120)
        XCTAssertEqual(model.state, .idle(.offline))
    }

    @MainActor func testRevokedHeldRelaySendNeverTransmits() async {
        let pin = UUID().uuidString
        let model = PowerCardModel()
        let task = model.start(pin: pin, hasMAC: true, relay: { current in
            XCTAssertTrue(current())
            let sent = await RemoteWakeClient.queuedSend(isCurrent: current, enqueue: { held in
                RemoteWakeAttempts.shared.cancel(pin)
                XCTAssertFalse(current())
                held()
            }, transmit: { finish in
                XCTFail("Revoked relay frame reached transport")
                finish(true)
            })
            XCTAssertFalse(sent)
            return .unsupported
        }, internet: { _ in XCTFail("Unexpected fallback"); return .sent },
           probe: { XCTFail("Unexpected probe"); return false })
        await task.value
        XCTAssertTrue(task.isCancelled)
        XCTAssertEqual(model.state, .idle(.checking))
    }

    @MainActor func testRelayFallbackThenOnlineWithFakePresence() async throws {
        let address = try XCTUnwrap(RemoteHostAddress.parse("pc.example.net"))
        var probes = 0
        let monitor = HostPresenceMonitor(prober: { _, _, reply in
            probes += 1
            reply(probes >= 4)
            return {}
        })
        monitor.track([address])
        monitor.start()
        defer { monitor.stop() }
        monitor.probeNow(address)
        XCTAssertEqual(monitor.states[address], .offline)

        var time: TimeInterval = 10
        var observed: [PowerCardModel.State] = []
        let model = PowerCardModel(now: { time }, interval: 3, sleep: { time += $0 })
        model.update(.offline)
        await model.start(pin: UUID().uuidString, hasMAC: true, relay: { _ in
            observed.append(model.state)
            return .unsupported
        }, internet: { _ in
            observed.append(model.state)
            return .sent
        }, probe: {
            observed.append(model.state)
            monitor.probeNow(address)
            return monitor.states[address] == .online
        }).value
        XCTAssertEqual(observed, [.waking(step: .relay, attempt: 1), .waking(step: .internet, attempt: 1),
                                  .waitingForPC(deadline: 130), .waitingForPC(deadline: 130)])
        XCTAssertEqual(time, 13)
        XCTAssertEqual(model.state, .online(justWoke: true))
    }

    @MainActor func testTypedMACOnlySkipsRelayAndSendsFiveMagicPackets() async throws {
        let settings = try XCTUnwrap(InternetWake(host: "192.0.2.10", port: 53009, mac: Data([0, 17, 34, 51, 68, 85])))
        let pin = UUID().uuidString
        let plan = try XCTUnwrap(RemoteWakePlan(learned: nil, internet: settings))
        XCTAssertNil(plan.relayRequest)
        XCTAssertNil(plan.relayIndex(excluding: pin, candidates: [("relay", true, Data(repeating: 1, count: 16))]))
        let model = PowerCardModel()
        model.update(.offline)
        var packets: [Data] = []
        let delivery = PowerCardModel.delivery(for: plan, pin: pin, relays: [],
                                               currentSettings: { $0 == pin ? settings : nil },
                                               sendPacket: { packet, address, port in
            XCTAssertEqual(address.rawValue, Data([192, 0, 2, 10]))
            XCTAssertEqual(port, 53009)
            packets.append(packet)
            return true
        })
        XCTAssertNil(delivery.relay)
        let internet = try XCTUnwrap(delivery.internet)
        await model.start(pin: pin, hasMAC: true, relay: delivery.relay, internet: { id in
            XCTAssertEqual(model.state, .waking(step: .internet, attempt: 1))
            return await internet(id)
        }, probe: { true }).value
        XCTAssertEqual(model.state, .online(justWoke: true))
        XCTAssertEqual(packets.count, 5)
        for packet in packets {
            XCTAssertEqual(packet.count, 102)
            XCTAssertEqual(packet.prefix(6), Data(repeating: 0xFF, count: 6))
            for offset in stride(from: 6, to: packet.count, by: 6) {
                XCTAssertEqual(packet.dropFirst(offset).prefix(6), Data([0, 17, 34, 51, 68, 85]))
            }
        }
    }

    @MainActor func testTimeoutCapsFinalIntervalAt120Seconds() async {
        var time: TimeInterval = 0
        var probes = 0
        let model = PowerCardModel(now: { time }, interval: 7, sleep: { time += $0 })
        await model.start(pin: UUID().uuidString, hasMAC: true, relay: { _ in .sent },
                          internet: { _ in XCTFail("Relay succeeded"); return .sent },
                          probe: { probes += 1; return false }).value
        XCTAssertEqual(time, 120)
        XCTAssertEqual(probes, 18)
        XCTAssertEqual(model.state, .failed(reason: .timedOut))
        XCTAssertEqual(model.failureHint,
                       "Your PC didn't come online. Check that it's plugged in and your router forwards the wake port.")
        model.update(.online)
        XCTAssertEqual(model.state, .online(justWoke: false))
    }

    @MainActor func testDeliveryFailuresNeverPoll() async {
        let pin = UUID().uuidString
        let model = PowerCardModel()
        let unexpected = { XCTFail("Unexpected probe"); return false }
        await model.start(pin: pin, hasMAC: false, relay: { _ in XCTFail("Missing MAC"); return .sent },
                          internet: nil, probe: unexpected).value
        XCTAssertEqual(model.state, .failed(reason: .noMac))
        await model.start(pin: pin, hasMAC: true, relay: nil, internet: nil, probe: unexpected).value
        XCTAssertEqual(model.state, .failed(reason: .noRoute))
        await model.start(pin: pin, hasMAC: true, relay: { _ in .rateLimited }, internet: nil, probe: unexpected).value
        XCTAssertEqual(model.state, .failed(reason: .refused))
        await model.start(pin: pin, hasMAC: true, relay: nil, internet: { _ in .cannotResolve }, probe: unexpected).value
        XCTAssertEqual(model.state, .failed(reason: .lookupFailed))
    }

    @MainActor func testForgetTrustResetSettingChangeAndDisappearanceCancelPolling() async throws {
        let pin = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: pin))
        defer { defaults.removePersistentDomain(forName: pin) }
        let store = RemoteWakeStore(defaults: defaults)
        let settings = try XCTUnwrap(InternetWake(host: "pc.example.net", port: 53009))
        let changes: [(PowerCardModel) -> Void] = [
            { _ in store.forget(pin) },
            { _ in RemoteWakeAttempts.shared.resetTrust(previous: pin, current: UUID().uuidString) },
            { _ in RemoteWakeAttempts.shared.resetTrust(previous: nil, current: pin) },
            { _ in store.setInternet(settings, for: pin) },
            { $0.cancel() }
        ]
        for change in changes {
            let model = PowerCardModel()
            model.update(.offline)
            var probes = 0
            let task = model.start(pin: pin, hasMAC: true, relay: { _ in .sent }, internet: nil) {
                probes += 1
                change(model)
                return true // A stale success must not win.
            }
            await task.value
            XCTAssertTrue(task.isCancelled)
            XCTAssertEqual(probes, 1)
            XCTAssertEqual(model.state, .idle(.offline))
        }
    }

    @MainActor func testPresenceUpdateWhileWaitingRestoresConnectImmediately() async {
        let model = PowerCardModel()
        model.update(.offline)
        let task = model.start(pin: UUID().uuidString, hasMAC: true, relay: { _ in .sent }, internet: nil) {
            model.update(.online)
            return false
        }
        await task.value
        XCTAssertTrue(task.isCancelled)
        XCTAssertEqual(model.state, .online(justWoke: true))
    }

    @MainActor func testNewAttemptSupersedesWaitingAndIgnoresOldResult() async {
        let model = PowerCardModel()
        let pin = UUID().uuidString
        var next: Task<Void, Never>?
        let old = model.start(pin: pin, hasMAC: true, relay: { _ in .sent }, internet: nil) {
            next = model.start(pin: pin, hasMAC: true, relay: { _ in
                XCTAssertEqual(model.state, .waking(step: .relay, attempt: 2))
                return .sent
            }, internet: nil, probe: { true })
            return false
        }
        await old.value
        await next?.value
        XCTAssertTrue(old.isCancelled)
        XCTAssertEqual(model.state, .online(justWoke: true))
    }
}
