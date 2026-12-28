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

    func using(port: UInt16) -> Self {
        Self(host: host, ports: [port], discovered: discovered)
    }

    static func bonjour(host: String, port: Int) -> Self? {
        guard let port = UInt16(exactly: port), port > 0, !host.isEmpty, !host.utf8.contains(0) else { return nil }
        return Self(host: host, ports: [port], discovered: true)
    }
}

// NetService resolves the advertised SRV port without opening a probe connection.
// Both delegates run on the main run loop where the browser and services start.
@MainActor final class IPhoneDiscovery: NSObject, ObservableObject, NetServiceBrowserDelegate, NetServiceDelegate {
    struct Result: Identifiable, Equatable {
        enum ID: Hashable {
            case paired
            case endpoint(String, Int)
        }

        let id: ID
        let title: String
        let address: IPhoneAddress
    }

    private struct Service {
        let source: NetService
        let order: UInt64
        var retries = 0
        var address: IPhoneAddress?
        var match: Int32?
    }

    typealias Match = (Data, Data, Data) -> Int32
    private let search: (NetServiceBrowser) -> Void
    private let resolve: (NetService) -> Void
    private let match: Match
    private let schedule: IPhoneDirectSession.Schedule
    private let record: IPhoneJournal.Record
    @Published private(set) var results: [Result] = [] {
        didSet {
            if !results.isEmpty { nothingFoundYet = false }
            let matched = results.first?.id == .paired
            guard matched != (oldValue.first?.id == .paired) else { return }
            record(matched ? "iphone_nearby matched=1" : "iphone_nearby matched=0")
        }
    }
    private(set) static weak var active: IPhoneDiscovery?
    var matchedAddress: IPhoneAddress? {
        guard grace == nil, results.first?.id == .paired else { return nil }
        return results.first?.address
    }

    @Published private(set) var unavailable = false
    @Published private(set) var nothingFoundYet = false
    private var order: UInt64 = 0
    private var retrying: [Service] = []
    private var browser: NetServiceBrowser?
    private var key: Data?
    // Keep announcement order so a late resolution cannot promote an older name.
    private var services: [Service] = []
    private let limit = 16
    private var waiting: [Service] = []
    private var nextNumber = 1
    private var grace: UUID?

    init(search: @escaping (NetServiceBrowser) -> Void = {
        $0.searchForServices(ofType: "_remotepairing._tcp.", inDomain: "local.")
    }, resolve: @escaping (NetService) -> Void = {
        $0.resolve(withTimeout: 8)
        $0.startMonitoring()
    }, match: @escaping Match = IPhoneDiscovery.nativeMatch,
         schedule: @escaping IPhoneDirectSession.Schedule = { delay, fire in
             DispatchQueue.main.asyncAfter(deadline: .now() + delay) { fire() }
         }, record: @escaping IPhoneJournal.Record = IPhoneJournal.record) {
        self.record = record
        self.search = search
        self.resolve = resolve
        self.match = match
        self.schedule = schedule
        super.init()
    }

    nonisolated static func nativeMatch(_ key: Data, _ identifier: Data, _ tag: Data) -> Int32 {
        key.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            identifier.withUnsafeBytes { (id: UnsafeRawBufferPointer) in
                tag.withUnsafeBytes { (auth: UnsafeRawBufferPointer) in
                    ipd_key_matches(bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count,
                                    id.bindMemory(to: UInt8.self).baseAddress, id.count,
                                    auth.bindMemory(to: UInt8.self).baseAddress, auth.count)
                }
            }
        }
    }

    private func matchTXT(_ txt: Data?) -> Int32 {
        guard let key else { return 0 }
        let fields = txt.map { NetService.dictionary(fromTXTRecord: $0) } ?? [:]
        let identifier = fields.first { $0.key.lowercased() == "identifier" }?.value ?? Data()
        let tag = fields.first { $0.key.lowercased() == "authtag" }?.value ?? Data()
        return match(key, identifier, tag)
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

    func start(key: Data?) {
        stop()
        guard let key else { return }
        Self.active = self
        self.key = key
        let browser = NetServiceBrowser()
        self.browser = browser
        browser.delegate = self
        search(browser)
        schedule(10) { [weak self, weak browser] in
            guard let self, let browser, self.browser === browser, self.results.isEmpty else { return }
            self.nothingFoundYet = true
        }
    }

    func stop() {
        if Self.active === self { Self.active = nil }
        key = nil
        grace = nil
        browser?.delegate = nil
        browser?.stop()
        browser = nil
        for service in services { stopService(service.source) }
        services.removeAll()
        waiting.removeAll()
        retrying.removeAll()
        order = 0
        nothingFoundYet = false
        results.removeAll()
        unavailable = false
        nextNumber = 1
    }

    private func stopService(_ source: NetService) {
        source.delegate = nil
        source.stopMonitoring()
        source.stop()
    }

    nonisolated func netServiceBrowser(_ browser: NetServiceBrowser, didNotSearch errorDict: [String: NSNumber]) {
        MainActor.assumeIsolated {
            guard self.browser === browser else { return }
            stop()
            unavailable = true
        }
    }

    private func sameName(_ a: NetService, _ b: NetService) -> Bool {
        a.name == b.name && a.domain == b.domain && a.type == b.type
    }

    private func replacementIndex() -> Int? {
        if let other = services.firstIndex(where: { $0.address != nil && $0.match == 0 }) {
            return other
        }
        if let legacy = services.firstIndex(where: { $0.address != nil && $0.match == -1 }) {
            return legacy
        }
        let matches = services.indices.filter { services[$0].address != nil && services[$0].match == 1 }
        return matches.count > 1 ? matches.first : nil
    }

    private func startWaiting() {
        while !waiting.isEmpty {
            if services.count == limit {
                guard let index = replacementIndex() else { return }
                let removed = services.remove(at: index)
                stopService(removed.source)
                if removed.match == -1 { refresh() }
            }
            let service = waiting.removeFirst()
            let index = services.firstIndex { $0.order > service.order } ?? services.endIndex
            services.insert(service, at: index)
            service.source.delegate = self
            resolve(service.source)
        }
    }

    nonisolated func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        MainActor.assumeIsolated {
            guard self.browser === browser,
                  !services.contains(where: { sameName($0.source, service) }),
                  !retrying.contains(where: { sameName($0.source, service) }),
                  !waiting.contains(where: { sameName($0.source, service) }) else { return }
            if waiting.count == limit { waiting.removeFirst() }
            order &+= 1
            waiting.append(Service(source: service, order: order))
            startWaiting()
        }
    }

    nonisolated func netServiceBrowser(_ browser: NetServiceBrowser, didRemove service: NetService, moreComing: Bool) {
        MainActor.assumeIsolated {
            guard self.browser === browser else { return }
            retrying.removeAll { sameName($0.source, service) }
            waiting.removeAll { sameName($0.source, service) }
            guard let index = services.firstIndex(where: { sameName($0.source, service) }) else { return }
            let removed = services.remove(at: index)
            stopService(removed.source)
            startWaiting()
            refresh(removedMatch: removed.match == 1 && removed.address != nil)
        }
    }

    private func resolutionFailed(_ sender: NetService) {
        guard let index = services.firstIndex(where: { $0.source === sender }),
              services[index].address == nil else { return }
        var failed = services.remove(at: index)
        stopService(sender)
        startWaiting()
        guard failed.retries < 2, retrying.count < limit else { return }
        failed.retries += 1
        retrying.append(failed)
        schedule(1) { [weak self, weak sender] in
            guard let self, let sender,
                  let index = self.retrying.firstIndex(where: { $0.source === sender }) else { return }
            let retry = self.retrying.remove(at: index)
            guard self.waiting.count < self.limit else { return }
            self.waiting.append(retry)
            self.startWaiting()
        }
    }

    nonisolated func netService(_ sender: NetService, didNotResolve errorDict: [String: NSNumber]) {
        MainActor.assumeIsolated { resolutionFailed(sender) }
    }

    nonisolated func netServiceDidResolveAddress(_ sender: NetService) {
        MainActor.assumeIsolated {
            resolved(sender, host: sender.hostName, port: sender.port, txt: sender.txtRecordData())
        }
    }

    func resolved(_ sender: NetService, host: String?, port: Int, txt: Data?) {
        // A removed instance can still complete after its replacement was found.
        guard let index = services.firstIndex(where: { $0.source === sender }) else { return }
        guard let host, let address = IPhoneAddress.bonjour(host: host, port: port) else {
            resolutionFailed(sender)
            return
        }
        var service = services[index]
        // A monitoring callback can precede the first address. Preserve it
        // if the resolver has no TXT, but re-check new data on re-resolution.
        if let txt { service.match = matchTXT(txt) }
        else if service.match == nil || (service.address != nil && service.address != address) {
            service.match = matchTXT(nil)
        }
        service.address = address
        services[index] = service
        startWaiting()
        refresh()
    }

    @objc(netService:didUpdateTXTRecordData:)
    nonisolated func netService(_ sender: NetService, didUpdateTXTRecord data: Data) {
        MainActor.assumeIsolated {
            guard let index = services.firstIndex(where: { $0.source === sender }) else { return }
            let value = matchTXT(data)
            services[index].match = value
            startWaiting()
            refresh()
        }
    }

    private func refresh(removedMatch: Bool = false) {
        if let latest = services.last(where: { $0.match == 1 && $0.address != nil }),
           let address = latest.address {
            grace = nil
            let row = Result(id: .paired, title: "Your iPhone", address: address)
            if results != [row] { results = [row] }
            return
        }

        // Only a disappearing name gets grace. A revoked TXT match hides immediately.
        if removedMatch {
            let ticket = UUID()
            grace = ticket
            schedule(10) { [weak self] in
                guard let self, self.grace == ticket else { return }
                self.grace = nil
                self.refresh()
            }
        }
        guard grace == nil else { return }

        // A validated older key may lack alt_irk. Reuse the endpoint's title
        // even when several instances resolve to it.
        var rows: [Result] = []
        for service in services where service.match == -1 {
            guard let address = service.address, let port = address.ports.first else { continue }
            let id = Result.ID.endpoint(address.host.lowercased(), Int(port))
            if rows.contains(where: { $0.id == id }) { continue }
            if let existing = results.first(where: { $0.id == id }) {
                rows.append(existing)
            } else {
                let title = Self.readableName(service.source.name) ?? "Apple device \(nextNumber)"
                nextNumber += 1
                rows.append(Result(id: id, title: title, address: address))
            }
        }
        if results != rows { results = rows }
    }
}
