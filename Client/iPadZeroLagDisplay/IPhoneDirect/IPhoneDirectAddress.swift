import Combine
import Foundation

extension ClientDeviceCapabilities {
    var allowsIPhoneDirect: Bool { family == .pad }
}

struct IPhoneAddress: Equatable {
    let host: String
    let ports: [UInt16]
    private let discovered: Bool

    var reconnectTitle: String { discovered ? "Reconnect" : "Reconnect to \(host)" }

    static func typed(_ input: String) -> Self? {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.utf8.contains(0) else { return nil }
        if let address = RemoteHostAddress.parse(text) {
            return Self(host: address.host, ports: Array(UInt16(49152)...49160), discovered: false)
        }
        guard let split = text.lastIndex(of: ":") else { return nil }
        let name = String(text[..<split])
        let digits = text[text.index(after: split)...]
        guard digits.utf8.allSatisfy({ (48...57).contains($0) }),
              let port = UInt16(digits), port > 0,
              name.last?.isWhitespace == false,
              let address = RemoteHostAddress.parse(name),
              address.kind != .ipv6 || name.hasPrefix("[") else { return nil }
        return Self(host: address.host, ports: [port], discovered: false)
    }

    static func bonjour(host: String, port: Int) -> Self? {
        guard let port = UInt16(exactly: port), port > 0, !host.isEmpty, !host.utf8.contains(0) else { return nil }
        return Self(host: host, ports: [port], discovered: true)
    }
}

// NetService resolves the advertised SRV port without opening a probe connection.
// Both delegates run on the main run loop where the browser and services start.
@MainActor final class IPhoneDiscovery: NSObject, ObservableObject, NetServiceBrowserDelegate, NetServiceDelegate {
    struct Result: Identifiable {
        let id: ObjectIdentifier
        let title: String
        let address: IPhoneAddress
    }

    @Published private(set) var results: [Result] = []
    @Published private(set) var unavailable = false
    private var browser: NetServiceBrowser?
    private var services: [NetService] = []
    private var nextNumber = 1
    private var timeout: Task<Void, Never>?

    func retry() {
        stop()
        start()
    }

    nonisolated static func readableName(_ raw: String) -> String? {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let compact = name.filter { !"-:._{} ".contains($0) }
        guard name.count <= 63, name.contains(where: \.isLetter),
              name.rangeOfCharacter(from: .controlCharacters) == nil,
              !compact.allSatisfy(\.isHexDigit) || compact.count < 8,
              compact.count < 24 || name.contains(" ") else { return nil }
        return name
    }

    func start() {
        guard browser == nil else { return }
        unavailable = false
        let browser = NetServiceBrowser()
        self.browser = browser
        timeout = Task { [weak self, weak browser] in
            do { try await Task.sleep(for: .seconds(8)) } catch { return }
            guard let self, let browser, self.browser === browser, self.results.isEmpty else { return }
            self.unavailable = true
        }
        browser.delegate = self
        browser.searchForServices(ofType: "_remotepairing._tcp.", inDomain: "local.")
    }

    func stop() {
        timeout?.cancel()
        timeout = nil
        browser?.delegate = nil
        browser?.stop()
        browser = nil
        for service in services {
            service.delegate = nil
            service.stop()
        }
        services.removeAll()
        results.removeAll()
        nextNumber = 1
    }

    nonisolated func netServiceBrowser(_ browser: NetServiceBrowser, didNotSearch errorDict: [String: NSNumber]) {
        MainActor.assumeIsolated {
            guard self.browser === browser else { return }
            unavailable = true
        }
    }

    nonisolated func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        MainActor.assumeIsolated {
            guard self.browser === browser, services.count - results.count < 16,
                  !services.contains(service) else { return }
            services.append(service)
            service.delegate = self
            service.resolve(withTimeout: 8)
        }
    }

    nonisolated func netServiceBrowser(_ browser: NetServiceBrowser, didRemove service: NetService, moreComing: Bool) {
        MainActor.assumeIsolated {
            guard self.browser === browser, let index = services.firstIndex(where: {
                $0.name == service.name && $0.domain == service.domain && $0.type == service.type
            }) else { return }
            let removed = services.remove(at: index)
            removed.delegate = nil
            removed.stop()
            results.removeAll { $0.id == ObjectIdentifier(removed) }
            if services.isEmpty { unavailable = true }
        }
    }

    private func resolutionFailed(_ sender: NetService) {
        guard let index = services.firstIndex(where: { $0 === sender }),
              !results.contains(where: { $0.id == ObjectIdentifier(sender) }) else { return }
        services.remove(at: index)
        sender.delegate = nil
        sender.stop()
        if services.isEmpty { unavailable = true }
    }

    nonisolated func netService(_ sender: NetService, didNotResolve errorDict: [String: NSNumber]) {
        MainActor.assumeIsolated { resolutionFailed(sender) }
    }

    nonisolated func netServiceDidResolveAddress(_ sender: NetService) {
        MainActor.assumeIsolated {
            let id = ObjectIdentifier(sender)
            guard services.contains(where: { $0 === sender }), !results.contains(where: { $0.id == id }) else { return }
            guard let host = sender.hostName, let address = IPhoneAddress.bonjour(host: host, port: sender.port) else {
                resolutionFailed(sender)
                return
            }
            unavailable = false
            let title = Self.readableName(sender.name) ?? "Apple device \(nextNumber)"
            nextNumber += 1
            results.append(Result(id: id, title: title, address: address))
        }
    }
}
