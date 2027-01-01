import Foundation
import Network
import CryptoKit
import Security
import SwiftUI
import Darwin
import dnssd

struct InternetWake: Codable, Equatable, CustomStringConvertible, CustomDebugStringConvertible {
    let host: String
    let port: UInt16
    let mac: Data?
    var description: String { "[redacted]" }
    var debugDescription: String { description }

    init?(host: String, port: Int, mac: Data? = nil) {
        guard Self.validHost(host), let value = UInt16(exactly: port), value > 0 else { return nil }
        if let mac, !Self.validMAC(mac) { return nil }
        self.host = host
        self.port = value
        self.mac = mac
    }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        let host = try fields.decode(String.self, forKey: .host)
        let port = try fields.decode(UInt16.self, forKey: .port)
        let mac = try fields.decodeIfPresent(Data.self, forKey: .mac)
        guard let settings = InternetWake(host: host, port: Int(port), mac: mac) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath,
                                                    debugDescription: "Invalid Wake over internet setting."))
        }
        self = settings
    }

    static func validMAC(_ bytes: Data) -> Bool {
        guard bytes.count == 6, let first = bytes.first, first & 1 == 0 else { return false }
        return bytes.contains { $0 != 0 }
    }

    static func parseMAC(_ input: String) -> Data? {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let digits: String
        switch text.utf8.count {
        case 12:
            digits = text
        case 17:
            let separator: Character = text.contains(":") ? ":" : "-"
            let groups = text.split(separator: separator, omittingEmptySubsequences: false)
            guard groups.count == 6, groups.allSatisfy({ $0.count == 2 }) else { return nil }
            digits = groups.joined(separator: "")
        default:
            return nil
        }
        guard digits.allSatisfy({ $0.isASCII && $0.isHexDigit }) else { return nil }
        var bytes = Data()
        var remaining = digits[...]
        while !remaining.isEmpty {
            guard let byte = UInt8(remaining.prefix(2), radix: 16) else { return nil }
            bytes.append(byte)
            remaining = remaining.dropFirst(2)
        }
        return validMAC(bytes) ? bytes : nil
    }

    static func formatMAC(_ mac: Data) -> String {
        mac.map { String(format: "%02X", $0) }.joined(separator: ":")
    }

    static func validHost(_ host: String) -> Bool {
        guard (1...253).contains(host.utf8.count), host.allSatisfy({ $0.isASCII }) else { return false }
        if let ip = IPv4Address(host) {
            return isUnicast(ip) && ip.rawValue.map { String($0) }.joined(separator: ".") == host
        }
        return host.contains(where: { $0.isLetter }) &&
            host.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { label in
                (1...63).contains(label.count) && label.first != "-" && label.last != "-" &&
                    label.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" }
            }
    }

    static func isUnicast(_ ip: IPv4Address) -> Bool {
        guard let first = ip.rawValue.first else { return false }
        return first > 0 && first < 224
    }
}

// All callbacks, timeout and disposal run on one queue. The timeout retains the callback owner.
private final class WakeAddressLookup {
    private var ref: DNSServiceRef?
    private var completion: ((IPv4Address?) -> Void)?

    static func resolve(_ host: String) async -> IPv4Address? {
        await withCheckedContinuation { continuation in
            RemoteWakeClient.queue.async {
                let lookup = WakeAddressLookup()
                lookup.completion = { continuation.resume(returning: $0) }
                lookup.start(host)
            }
        }
    }

    private func start(_ host: String) {
        var service: DNSServiceRef?
        let error = DNSServiceGetAddrInfo(&service, 0, 0, DNSServiceProtocol(kDNSServiceProtocol_IPv4), host, {
            _, flags, _, error, _, address, _, context in
            guard let context else { return }
            let lookup = Unmanaged<WakeAddressLookup>.fromOpaque(context).takeUnretainedValue()
            guard error == kDNSServiceErr_NoError, let address,
                  flags & DNSServiceFlags(kDNSServiceFlagsAdd) != 0,
                  let ip = WakeAddressLookup.numeric(address), InternetWake.isUnicast(ip) else { lookup.finish(nil); return }
            lookup.finish(ip)
        }, Unmanaged.passUnretained(self).toOpaque())
        guard error == kDNSServiceErr_NoError, let service else { finish(nil); return }
        ref = service
        guard DNSServiceSetDispatchQueue(service, RemoteWakeClient.queue) == kDNSServiceErr_NoError else {
            finish(nil)
            return
        }
        RemoteWakeClient.queue.asyncAfter(deadline: .now() + 8) { self.finish(nil) }
    }

    private static func numeric(_ address: UnsafePointer<sockaddr>) -> IPv4Address? {
        guard address.pointee.sa_family == UInt8(AF_INET) else { return nil }
        var name = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        guard getnameinfo(address, socklen_t(address.pointee.sa_len), &name, socklen_t(NI_MAXHOST),
                          nil, 0, NI_NUMERICHOST) == 0 else { return nil }
        return IPv4Address(String(cString: name))
    }

    private func finish(_ ip: IPv4Address?) {
        if let ref { DNSServiceRefDeallocate(ref) }
        ref = nil
        completion?(ip)
        completion = nil
    }
}

struct RemoteWakeInfo: Equatable {
    static let feature: UInt64 = 0x4000
    static let size = 31
    let mac: Data
    let broadcast: Data
    let lanID: Data?
    let adapter: UInt8
    let readiness: UInt8
    let prefix: UInt8

    static func decode(_ payload: Data) -> Self? {
        let data = Data(payload)
        guard data.count == size, data[0] == 1, (1...2).contains(data[1]), data[2] <= 3,
              (1...30).contains(data[3]), InternetWake.validMAC(data[4..<10]),
              data[14] <= 1, data[14] == 1 || data[15..<31].allSatisfy({ $0 == 0 }) else { return nil }
        let broadcast = data[10..<14].reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        let hostMask = UInt32.max >> data[3]
        guard broadcast & hostMask == hostMask else { return nil }
        return Self(mac: data.subdata(in: 4..<10), broadcast: data.subdata(in: 10..<14),
                    lanID: data[14] == 1 ? data.subdata(in: 15..<31) : nil,
                    adapter: data[1], readiness: data[2], prefix: data[3])
    }
}

// A manual MAC can replace the adapter address, but only WakeInfo can identify a LAN.
struct RemoteWakePlan {
    let mac: Data
    let lanID: Data?
    let internet: InternetWake?

    init?(learned: RemoteWakeInfo?, internet: InternetWake?) {
        guard let mac = internet?.mac ?? learned?.mac else { return nil }
        self.mac = mac
        lanID = learned?.lanID
        self.internet = internet
    }

    var relayRequest: Data? {
        lanID.map { Data([1]) + mac + $0 }
    }

    func relayIndex(excluding fingerprint: String,
                    candidates: [(fingerprint: String, online: Bool, lanID: Data?)]) -> Int? {
        guard let lanID else { return nil }
        return candidates.firstIndex { $0.online && $0.fingerprint != fingerprint && $0.lanID == lanID }
    }
}

// Trust removal may run on the network queue while a row is waiting for DNS.
final class RemoteWakeAttempts: @unchecked Sendable {
    static let shared = RemoteWakeAttempts()
    private let lock = NSLock()
    private var active: [String: (id: UUID, task: Task<Void, Never>)] = [:]
    private var pendingCleanup = Set<String>()

    // Revoke ownership and close admission together, even if the next Keychain read fails.
    func beginCleanup(_ fingerprint: String) {
        lock.lock()
        pendingCleanup.insert(fingerprint)
        let old = active.removeValue(forKey: fingerprint)
        lock.unlock()
        old?.task.cancel()
    }

    func finishCleanup(_ fingerprint: String) {
        lock.lock()
        pendingCleanup.remove(fingerprint)
        lock.unlock()
    }

    @discardableResult
    func begin(_ fingerprint: String, id: UUID, task: Task<Void, Never>) -> Bool {
        lock.lock()
        guard !pendingCleanup.contains(fingerprint) else {
            lock.unlock()
            task.cancel()
            return false
        }
        let old = active[fingerprint]
        active[fingerprint] = (id, task)
        lock.unlock()
        old?.task.cancel()
        return true
    }

    func owns(_ fingerprint: String, id: UUID) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return active[fingerprint]?.id == id
    }

    func end(_ fingerprint: String, id: UUID) {
        lock.lock()
        defer { lock.unlock() }
        if active[fingerprint]?.id == id { active[fingerprint] = nil }
    }

    func resetTrust(previous: String?, current: String) {
        if let previous, previous != current { cancel(previous) }
        cancel(current)
    }

    func cancel(_ fingerprint: String, id: UUID? = nil) {
        lock.lock()
        let old = id == nil || active[fingerprint]?.id == id ? active.removeValue(forKey: fingerprint) : nil
        lock.unlock()
        old?.task.cancel()
    }
}

// Sibling of RemotePairStore. The local identity and credential must still exist on read.
struct RemoteWakeStore {
    static let changed = Notification.Name("RemoteWakeStore.changed")

    private func notify(_ fingerprint: String) {
        NotificationCenter.default.post(name: Self.changed, object: fingerprint)
    }

    private struct Record: Codable {
        let sessionID: Data
        let payload: Data
    }

    let defaults: UserDefaults
    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    private func key(_ fingerprint: String) -> String { "ScreenCasting.remote.wake.v1." + fingerprint }

    func save(_ payload: Data, for credential: TrustedHostCredential) {
        if RemoteWakeInfo.decode(payload) != nil,
           let data = try? JSONEncoder().encode(Record(sessionID: credential.sessionID, payload: payload)) {
            defaults.set(data, forKey: key(credential.fingerprint))
        } else if payload.count == RemoteWakeInfo.size, payload.first == 1, payload.dropFirst().allSatisfy({ $0 == 0 }) {
            defaults.removeObject(forKey: key(credential.fingerprint))
        } else { return }
        notify(credential.fingerprint)
    }

    func load(for credential: TrustedHostCredential) -> RemoteWakeInfo? {
        guard let data = defaults.data(forKey: key(credential.fingerprint)),
              let record = try? JSONDecoder().decode(Record.self, from: data),
              record.sessionID == credential.sessionID else { return nil }
        return RemoteWakeInfo.decode(record.payload)
    }

    func plan(for credential: TrustedHostCredential) -> RemoteWakePlan? {
        RemoteWakePlan(learned: load(for: credential), internet: internet(for: credential.fingerprint))
    }

    // Separate fingerprint-bound setting survives WakeInfo refreshes and a new session ID.
    func internet(for fingerprint: String) -> InternetWake? {
        guard let bytes = defaults.data(forKey: key(fingerprint) + ".internet") else { return nil }
        return try? JSONDecoder().decode(InternetWake.self, from: bytes)
    }

    func setInternet(_ value: InternetWake?, for fingerprint: String) {
        RemoteWakeAttempts.shared.cancel(fingerprint)
        let settingKey = key(fingerprint) + ".internet"
        if let value, let bytes = try? JSONEncoder().encode(value) {
            defaults.set(bytes, forKey: settingKey)
        } else { defaults.removeObject(forKey: settingKey) }
        notify(fingerprint)
    }

    func forget(_ fingerprint: String) {
        defaults.removeObject(forKey: key(fingerprint))
        setInternet(nil, for: fingerprint)
    }
}

enum RemoteWakeResult: UInt8 {
    case sent = 1, notSameLan, rateLimited, unsupported, cannotResolve
}

struct RemoteWakeTarget {
    let endpoint: NWEndpoint
    let credential: TrustedHostCredential
    let plan: RemoteWakePlan

    static func pin(for address: RemoteHostAddress, port: UInt16) -> String? {
        guard let port = NWEndpoint.Port(rawValue: port) else { return nil }
        let endpoint = NWEndpoint.hostPort(host: RemoteHostAddress.networkHost(address.host), port: port)
        return TrustedHostFingerprintStore().load(endpoint: endpoint)
    }

    // Match the preferred service first, just like the shared dashboard.
    static func matches(_ fingerprint: String, address: RemoteHostAddress, port: UInt16,
                        lookup: (RemoteHostAddress, UInt16) -> String? = pin(for:port:)) -> Bool {
        let alternate = port == DashboardTab.secondDisplay.port
            ? NetworkManager.remoteControlPort : DashboardTab.secondDisplay.port
        return (lookup(address, port) ?? lookup(address, alternate)) == fingerprint
    }

    static func relayCandidates(history: [RecentRemoteHost], paired: [String], resume: String?,
                                discovered: [String],
                                lookup: (RemoteHostAddress, UInt16) -> String? = pin(for:port:)) -> [RemoteHostAddress] {
        var seen = Set<RemoteHostAddress>()
        let hosts = history.map(\.host) + paired + [resume].compactMap { $0 } + discovered
        return hosts.compactMap(RemoteHostAddress.parse).filter {
            seen.insert($0).inserted && lookup($0, NetworkManager.remoteControlPort) != nil
        }
    }

    init?(_ address: RemoteHostAddress) {
        guard let port = NWEndpoint.Port(rawValue: NetworkManager.remoteControlPort) else { return nil }
        let endpoint = NWEndpoint.hostPort(host: RemoteHostAddress.networkHost(address.host), port: port)
        guard let pin = TrustedHostFingerprintStore().load(endpoint: endpoint),
              let credential = TrustedHostCredentialStore().load(fingerprint: pin) else { return nil }
        guard let plan = RemoteWakeStore().plan(for: credential) else { return nil }
        self.endpoint = endpoint
        self.credential = credential
        self.plan = plan
    }
}

enum RemoteWakeClient {
    fileprivate static let queue = DispatchQueue(label: "ScreenCasting.remote.wake")

    static func route(hasInternet: Bool, relay: () async -> RemoteWakeResult?,
                      internet: () async -> RemoteWakeResult) async -> (RemoteWakeResult, Bool) {
        guard !Task.isCancelled else { return (.unsupported, false) }
        let reply = await relay() ?? .notSameLan
        guard reply != .sent, hasInternet, !Task.isCancelled else { return (reply, false) }
        return (await internet(), true)
    }

    typealias SendPacket = (Data, IPv4Address, UInt16) async -> Bool

    static func internet(mac: Data, settings: InternetWake,
                         isCurrent: @escaping @Sendable () -> Bool = { true },
                         resolve: (String) async -> IPv4Address? = WakeAddressLookup.resolve,
                         sendPacket: SendPacket? = nil) async -> RemoteWakeResult {
        guard InternetWake.validMAC(mac) else { return .unsupported }
        let address: IPv4Address?
        if let literal = IPv4Address(settings.host) { address = literal }
        else { address = await resolve(settings.host) }
        guard let address, InternetWake.isUnicast(address) else { return .cannotResolve }
        guard !Task.isCancelled, isCurrent(), let destination = NWEndpoint.Port(rawValue: settings.port) else { return .unsupported }
        var packet = Data(repeating: 255, count: 6)
        for _ in 0..<16 { packet.append(mac) }
        let connection: NWConnection?
        if sendPacket == nil {
            connection = await withCheckedContinuation { continuation in
                queue.async {
                    continuation.resume(returning: NWConnection(host: .ipv4(address), port: destination, using: .udp))
                }
            }
        } else { connection = nil }
        let timeout = DispatchWorkItem { connection?.cancel() }
        defer { timeout.cancel(); queue.async { connection?.cancel() } }
        if let connection {
            queue.asyncAfter(deadline: .now() + 8, execute: timeout)
            guard await ready(connection) else { return .unsupported }
        }
        var sent = false
        for index in 0..<5 {
            if index != 0 {
                do { try await Task.sleep(nanoseconds: 150_000_000) } catch { return .unsupported }
            }
            guard !Task.isCancelled, isCurrent() else { return .unsupported }
            if let sendPacket {
                if await sendPacket(packet, address, settings.port) { sent = true }
            } else if let connection, await send(packet, on: connection, isCurrent: isCurrent) { sent = true }
        }
        return sent ? .sent : .unsupported
    }

    static func pinnedParameters(_ pin: String, queue: DispatchQueue) -> NWParameters {
        let tls = NWProtocolTLS.Options()
        sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv12)
        sec_protocol_options_set_verify_block(tls.securityProtocolOptions, { _, securityTrust, complete in
            let trust = sec_trust_copy_ref(securityTrust).takeRetainedValue()
            guard let certificate = SecTrustGetCertificateAtIndex(trust, 0) else { complete(false); return }
            let der = SecCertificateCopyData(certificate) as Data
            let digest = SHA256.hash(data: der)
            let fingerprint = digest.map { String(format: "%02X", $0) }.joined(separator: ":")
            complete(fingerprint == pin)
        }, queue)
        return NWParameters(tls: tls, tcp: NWProtocolTCP.Options())
    }

    static func request(_ plan: RemoteWakePlan, via relay: RemoteWakeTarget,
                        isCurrent: @escaping @Sendable () -> Bool = { true }) async -> RemoteWakeResult {
        guard let payload = plan.relayRequest, !Task.isCancelled, isCurrent() else { return .unsupported }
        let credential = relay.credential
        let connection: NWConnection = await withCheckedContinuation { continuation in
            queue.async {
                let connection = NWConnection(to: relay.endpoint, using: pinnedParameters(credential.fingerprint, queue: queue))
                continuation.resume(returning: connection)
            }
        }
        let timeout = DispatchWorkItem { connection.cancel() }
        queue.asyncAfter(deadline: .now() + 8, execute: timeout)
        defer { timeout.cancel(); queue.async { connection.cancel() } }

        return await withTaskCancellationHandler {
            guard !Task.isCancelled, isCurrent(), await ready(connection, isCurrent: isCurrent),
                  let hello = WireProtocol.clientHello(deviceID: credential.deviceID, sessionID: credential.sessionID, name: "iOS"),
                  await send(Data("WAKE".utf8) + frame(.clientHello, hello, 0), on: connection, isCurrent: isCurrent),
                  let challenge = await receive(.trustedDeviceChallenge, size: 112, sequence: 0, on: connection),
                  let proof = proof(challenge, for: credential),
                  await send(frame(.trustedDeviceProof, proof, 1), on: connection, isCurrent: isCurrent),
                  await accepted(.authResult, sequence: 1, on: connection),
                  await accepted(.trustedAuthResult, sequence: 2, on: connection),
                  !Task.isCancelled,
                  await send(frame(.wakeRequest, payload, 2), on: connection, isCurrent: isCurrent),
                  let reply = await receive(.wakeReply, size: 2, sequence: 3, on: connection), reply[0] == 1
            else { return .unsupported }
            guard (1...4).contains(reply[1]) else { return .unsupported }
            return RemoteWakeResult(rawValue: reply[1]) ?? .unsupported
        } onCancel: {
            queue.async { connection.cancel() }
        }
    }

    private static func proof(_ challenge: Data, for credential: TrustedHostCredential) -> Data? {
        guard challenge.subdata(in: 16..<32) == credential.deviceID,
              challenge.subdata(in: 32..<48) == credential.hostID else { return nil }
        let context = challenge.subdata(in: 48..<112) + challenge.subdata(in: 0..<48) + Data([WireProtocol.version])
        let signature = HMAC<SHA256>.authenticationCode(for: context, using: SymmetricKey(data: credential.secret))
        return challenge.subdata(in: 0..<16) + Data(signature)
    }

    private static func frame(_ type: WireMessageType, _ payload: Data, _ sequence: UInt32) -> Data {
        var data = Data(count: WireProtocol.headerSize)
        data.storeLittleEndian(WireProtocol.magic, at: 0)
        data[4] = WireProtocol.version
        data[5] = type.rawValue
        data.storeLittleEndian(UInt32(payload.count), at: 8)
        data.storeLittleEndian(sequence, at: 12)
        return data + payload
    }

    private static func ready(_ connection: NWConnection,
                              isCurrent: @escaping @Sendable () -> Bool = { true }) async -> Bool {
        await withCheckedContinuation { continuation in
            queue.async {
                guard isCurrent() else { continuation.resume(returning: false); return }
                var completed = false
                connection.stateUpdateHandler = { state in
                    guard !completed else { return }
                    let result: Bool
                    switch state {
                    case .ready: result = true
                    case .failed, .cancelled: result = false
                    default: return
                    }
                    completed = true
                    connection.stateUpdateHandler = nil
                    continuation.resume(returning: result)
                }
                connection.start(queue: queue)
            }
        }
    }

    private static func send(_ bytes: Data, on connection: NWConnection,
                             isCurrent: @escaping @Sendable () -> Bool) async -> Bool {
        await queuedSend(isCurrent: isCurrent) { finish in
            connection.send(content: bytes, completion: .contentProcessed { finish($0 == nil) })
        }
    }

    // Check the lease inside the queued work, including the final WakeRequest.
    static func queuedSend(isCurrent: @escaping @Sendable () -> Bool,
                           enqueue: (@escaping @Sendable () -> Void) -> Void = { queue.async(execute: $0) },
                           transmit: @escaping @Sendable (@escaping @Sendable (Bool) -> Void) -> Void) async -> Bool {
        await withCheckedContinuation { continuation in
            enqueue {
                guard isCurrent() else { continuation.resume(returning: false); return }
                transmit { continuation.resume(returning: $0) }
            }
        }
    }

    private static func read(_ size: Int, on connection: NWConnection) async -> Data? {
        await withCheckedContinuation { continuation in
            queue.async {
                connection.receive(minimumIncompleteLength: size, maximumLength: size) { data, _, _, error in
                    guard error == nil, let data, data.count == size else { continuation.resume(returning: nil); return }
                    continuation.resume(returning: Data(data))
                }
            }
        }
    }

    private static func receive(_ type: WireMessageType, size: Int?, sequence: UInt32, on connection: NWConnection) async -> Data? {
        guard let header = await read(WireProtocol.headerSize, on: connection),
              header.loadLittleEndian(UInt32.self, at: 0) == WireProtocol.magic,
              header[4] == WireProtocol.version, header[5] == type.rawValue,
              header[6] == 0, header[7] == 0,
              header.loadLittleEndian(UInt32.self, at: 12) == sequence else { return nil }
        let length = Int(header.loadLittleEndian(UInt32.self, at: 8))
        guard size.map({ $0 == length }) ?? (1...512).contains(length) else { return nil }
        return await read(length, on: connection)
    }

    private static func accepted(_ type: WireMessageType, sequence: UInt32, on connection: NWConnection) async -> Bool {
        await receive(type, size: nil, sequence: sequence, on: connection)?.first == 1
    }
}

struct InternetWakeDraft {
    var host: String
    var mac: String {
        didSet { isPrefilled = false }
    }
    var port: String
    private(set) var isPrefilled: Bool
    private let hasLearnedMAC: Bool

    init(current: InternetWake?, learnedMAC: Data?) {
        host = current?.host ?? ""
        mac = (current?.mac ?? learnedMAC).map(InternetWake.formatMAC) ?? ""
        port = current.map { String($0.port) } ?? ""
        hasLearnedMAC = learnedMAC != nil
        isPrefilled = current?.mac == nil && learnedMAC != nil
    }

    var validMAC: Bool {
        (hasLearnedMAC && mac.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            || InternetWake.parseMAC(mac) != nil
    }

    var portNumber: Int? {
        guard port.utf8.allSatisfy({ (48...57).contains($0) }),
              let number = Int(port), (1...65535).contains(number) else { return nil }
        return number
    }

    var settings: InternetWake? {
        guard validMAC, let portNumber else { return nil }
        // Keep following WakeInfo unless the user supplied an override.
        return InternetWake(host: host, port: portNumber, mac: isPrefilled ? nil : InternetWake.parseMAC(mac))
    }

    @MainActor func save(for fingerprint: String, store: RemoteWakeStore = RemoteWakeStore(),
                         wake: (() -> Void)? = nil) -> Bool {
        guard let settings else { return false }
        store.setInternet(settings, for: fingerprint)
        wake?()
        return true
    }
}

@MainActor struct InternetWakeSheet: View {
    private enum Field: Hashable {
        case host, mac, port
    }

    let name: String
    let fingerprint: String
    let isCurrent: () -> Bool
    let onWake: () -> Void
    private let canRemove: Bool
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var showingAddressHelp = false
    @State private var draft: InternetWakeDraft
    @State private var validating = false
    @FocusState private var focusedField: Field?

    init(name: String, fingerprint: String, isCurrent: @escaping () -> Bool, onWake: @escaping () -> Void) {
        self.name = name
        self.isCurrent = isCurrent
        self.onWake = onWake
        self.fingerprint = fingerprint
        let store = RemoteWakeStore()
        let current = store.internet(for: fingerprint)
        let learned = TrustedHostCredentialStore().load(fingerprint: fingerprint).flatMap { store.load(for: $0) }
        canRemove = current != nil
        _draft = State(initialValue: InternetWakeDraft(current: current, learnedMAC: learned?.mac))
    }

    private func save(wake: Bool) {
        guard isCurrent() else { dismiss(); return }
        guard draft.save(for: fingerprint, wake: wake ? onWake : nil) else {
            validating = true
            if !InternetWake.validHost(draft.host) { focusedField = .host }
            else if !draft.validMAC { focusedField = .mac }
            else { focusedField = .port }
            return
        }
        dismiss()
    }

    private var wakeForm: some View {
        Form {
                Section {
                    fieldRow(
                        "Address",
                        target: .host,
                        error: validating && !InternetWake.validHost(draft.host)
                            ? "Enter a DNS name or IPv4 address without a scheme, port or path."
                            : nil
                    ) {
                        TextField("pc.example.net or IPv4", text: $draft.host)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.asciiCapable)
                            .submitLabel(.next)
                            .focused($focusedField, equals: .host)
                            .onSubmit { focusedField = .mac }
                            .accessibilityLabel("Address")
                    }

                    fieldRow(
                        "MAC address",
                        target: .mac,
                        caption: draft.isPrefilled ? "Filled in from this PC." : nil,
                        error: validating && !draft.validMAC
                            ? "Enter a MAC like 00:11:22:33:44:55."
                            : nil
                    ) {
                        TextField("00:11:22:33:44:55", text: $draft.mac)
                            .monospaced()
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.asciiCapable)
                            .submitLabel(.next)
                            .focused($focusedField, equals: .mac)
                            .onSubmit { focusedField = .port }
                            .accessibilityLabel("MAC address")
                    }

                    fieldRow(
                        "UDP port",
                        target: .port,
                        error: validating && draft.portNumber == nil
                            ? "Enter a UDP port from 1 to 65535."
                            : nil
                    ) {
                        TextField("Forwarded UDP port", text: $draft.port)
                            .monospaced()
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.numberPad)
                            .focused($focusedField, equals: .port)
                            .accessibilityLabel("UDP port")
                    }
                } footer: {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Your router must forward this UDP port to port 9 on this PC.")
                            .fixedSize(horizontal: false, vertical: true)
                        Text("On Windows, open Settings › Network & internet › Ethernet or Wi-Fi and look for Physical address (MAC).")
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }

                Section {
                    Button(role: .destructive) {
                        guard isCurrent() else { dismiss(); return }
                        RemoteWakeStore().setInternet(nil, for: fingerprint)
                        dismiss()
                    } label: {
                        Text("Remove setting")
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .disabled(!canRemove)
                }
        }
    }

    var body: some View {
        NavigationStack {
            wakeForm
            .formStyle(.grouped)
            .scrollDismissesKeyboard(.interactively)
            .safeAreaInset(edge: .bottom) {
                VStack(spacing: 0) {
                    Divider()
                    Button { save(wake: true) } label: {
                        Label("Wake PC", systemImage: "power")
                            .font(.headline)
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                }
                .background(.bar)
            }
            .navigationTitle("Wake settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    VStack(spacing: 1) {
                        Text("Wake settings")
                            .font(.headline)
                            .lineLimit(1)
                        Text(name)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: {
                        Text("Cancel").frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button { save(wake: false) } label: {
                        Text("Save").fontWeight(.semibold).frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                    }
                }
            }
            .alert("Which address should I use?", isPresented: $showingAddressHelp) {
                Button("OK", role: .cancel) {}
            } message: {
                Text("Enter your router’s public IPv4 address or a dynamic DNS (DDNS) name. A service like No-IP keeps the name pointed at your router when its public address changes. Leave out https:// and the port.")
            }
        }
    }

    @ViewBuilder
    private func fieldLabel(_ title: String, target: Field) -> some View {
        HStack(spacing: 0) {
            Text(title)
                .font(typeSize >= .xLarge ? Font.subheadline.weight(.semibold) : Font.body)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: typeSize < .xLarge, vertical: typeSize >= .xLarge)
                .frame(minWidth: 44, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
                .onTapGesture { focusedField = target }
            if target == .host {
                Button { showingAddressHelp = true } label: {
                    Image(systemName: "info.circle")
                        .font(.subheadline)
                        .foregroundStyle(DesignTokens.Colors.accent)
                        .padding(.leading, 6)
                        .frame(minWidth: 44, minHeight: 44, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Help with DDNS and public IPv4 addresses")
            }
        }
    }

    private func fieldRow<Content: View>(
        _ title: String,
        target: Field,
        caption: String? = nil,
        error: String? = nil,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if typeSize >= .xLarge {
                VStack(alignment: .leading, spacing: 4) {
                    fieldLabel(title, target: target)
                    content()
                        .foregroundStyle(.primary)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                }
            } else {
                HStack(alignment: .center, spacing: target == .host ? 0 : 12) {
                    fieldLabel(title, target: target)
                    content()
                        .foregroundStyle(.primary)
                        .multilineTextAlignment(.trailing)
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .trailing)
                }
                .frame(minHeight: 44)
            }

            if let caption {
                Text(caption)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let error {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: "exclamationmark.circle")
                        .accessibilityHidden(true)
                    Text(error)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .font(.caption)
                .foregroundStyle(DesignTokens.Colors.danger)
            }
        }
        .padding(.vertical, 2)
    }
}
