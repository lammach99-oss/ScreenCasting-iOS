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
    var description: String { "[redacted]" }
    var debugDescription: String { description }

    init?(host: String, port: Int) {
        guard Self.validHost(host), let value = UInt16(exactly: port), value > 0 else { return nil }
        self.host = host
        self.port = value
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
              (1...30).contains(data[3]), data[4] & 1 == 0, data[4..<10].contains(where: { $0 != 0 }),
              data[14] <= 1, data[14] == 1 || data[15..<31].allSatisfy({ $0 == 0 }) else { return nil }
        let broadcast = data[10..<14].reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        let hostMask = UInt32.max >> data[3]
        guard broadcast & hostMask == hostMask else { return nil }
        return Self(mac: data.subdata(in: 4..<10), broadcast: data.subdata(in: 10..<14),
                    lanID: data[14] == 1 ? data.subdata(in: 15..<31) : nil,
                    adapter: data[1], readiness: data[2], prefix: data[3])
    }

    var packet: Data {
        var bytes = Data(repeating: 255, count: 6)
        for _ in 0..<16 { bytes.append(mac) }
        return bytes
    }

    static func relayIndex(for target: Self, excluding fingerprint: String,
                           candidates: [(fingerprint: String, online: Bool, info: Self?)]) -> Int? {
        guard let lanID = target.lanID else { return nil }
        return candidates.firstIndex { $0.online && $0.fingerprint != fingerprint && $0.info?.lanID == lanID }
    }
}

// Trust removal may run on the network queue while a row is waiting for DNS.
final class RemoteWakeAttempts: @unchecked Sendable {
    static let shared = RemoteWakeAttempts()
    private let lock = NSLock()
    private var active: [String: (id: UUID, task: Task<Void, Never>)] = [:]

    func begin(_ fingerprint: String, id: UUID, task: Task<Void, Never>) {
        lock.lock()
        let old = active[fingerprint]
        active[fingerprint] = (id, task)
        lock.unlock()
        old?.task.cancel()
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

    // Separate fingerprint-bound setting survives WakeInfo refreshes and a new session ID.
    func internet(for fingerprint: String) -> InternetWake? {
        guard let bytes = defaults.data(forKey: key(fingerprint) + ".internet"),
              let settings = try? JSONDecoder().decode(InternetWake.self, from: bytes) else { return nil }
        return InternetWake(host: settings.host, port: Int(settings.port))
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

    func message(_ name: String) -> String {
        switch self {
        case .sent: return "Waking \(name)..."
        case .notSameLan: return "To wake \(name) away from home, turn on another ScreenCasting PC on its network or set up Wake over internet for this PC."
        case .rateLimited: return "Too many wake requests. Try again later."
        case .unsupported: return "The wake request could not be sent."
        case .cannotResolve: return "Couldn't look up the Wake over internet address."
        }
    }
}

struct RemoteWakeTarget {
    let endpoint: NWEndpoint
    let credential: TrustedHostCredential
    let info: RemoteWakeInfo?

    static func pin(for address: RemoteHostAddress, port: UInt16) -> String? {
        guard let port = NWEndpoint.Port(rawValue: port) else { return nil }
        let endpoint = NWEndpoint.hostPort(host: RemoteHostAddress.networkHost(address.host), port: port)
        return TrustedHostFingerprintStore().load(endpoint: endpoint)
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
        let store = RemoteWakeStore()
        let info = store.load(for: credential)
        guard info != nil || store.internet(for: pin) != nil else { return nil }
        self.endpoint = endpoint
        self.credential = credential
        self.info = info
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

    static func internet(_ info: RemoteWakeInfo, settings: InternetWake,
                         isCurrent: @escaping @Sendable () -> Bool = { true },
                         resolve: (String) async -> IPv4Address? = WakeAddressLookup.resolve,
                         sendPacket: ((Data, IPv4Address, UInt16) async -> Bool)? = nil) async -> RemoteWakeResult {
        let address: IPv4Address?
        if let literal = IPv4Address(settings.host) { address = literal }
        else { address = await resolve(settings.host) }
        guard let address, InternetWake.isUnicast(address) else { return .cannotResolve }
        guard !Task.isCancelled, isCurrent(), let destination = NWEndpoint.Port(rawValue: settings.port) else { return .unsupported }
        let packet = info.packet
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

    static func request(_ info: RemoteWakeInfo, via relay: RemoteWakeTarget,
                        isCurrent: @escaping @Sendable () -> Bool = { true }) async -> RemoteWakeResult {
        guard let lanID = info.lanID, !Task.isCancelled, isCurrent() else { return .unsupported }
        let credential = relay.credential
        let connection: NWConnection = await withCheckedContinuation { continuation in
            queue.async {
                let tls = NWProtocolTLS.Options()
                sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv12)
                sec_protocol_options_set_verify_block(tls.securityProtocolOptions, { _, securityTrust, complete in
                    let trust = sec_trust_copy_ref(securityTrust).takeRetainedValue()
                    guard let certificate = SecTrustGetCertificateAtIndex(trust, 0) else { complete(false); return }
                    let der = SecCertificateCopyData(certificate) as Data
                    let digest = SHA256.hash(data: der)
                    let fingerprint = digest.map { String(format: "%02X", $0) }.joined(separator: ":")
                    complete(fingerprint == credential.fingerprint)
                }, queue)
                let connection = NWConnection(to: relay.endpoint, using: NWParameters(tls: tls, tcp: NWProtocolTCP.Options()))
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
                  await send(frame(.wakeRequest, Data([1]) + info.mac + lanID, 2), on: connection, isCurrent: isCurrent),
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

struct InternetWakeSheet: View {
    let fingerprint: String
    private let canRemove: Bool
    @Environment(\.dismiss) private var dismiss
    @State private var host: String
    @State private var port: String
    @State private var validating = false

    init(fingerprint: String) {
        self.fingerprint = fingerprint
        let current = RemoteWakeStore().internet(for: fingerprint)
        canRemove = current != nil
        _host = State(initialValue: current?.host ?? "")
        _port = State(initialValue: current.map { String($0.port) } ?? "")
    }

    private var settings: InternetWake? {
        guard port.utf8.allSatisfy({ (48...57).contains($0) }), let number = Int(port) else { return nil }
        return InternetWake(host: host, port: number)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text("Address")
                    TextField("name.example.net or public IPv4", text: $host)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .keyboardType(.URL).accessibilityLabel("Address")
                    if validating && !InternetWake.validHost(host) {
                        Text("Enter a DNS name or IPv4 address without a scheme, port or path.").foregroundStyle(.red)
                    }
                    LabeledContent("UDP port") {
                        TextField("UDP port", text: $port).keyboardType(.numberPad)
                            .multilineTextAlignment(.trailing).accessibilityLabel("UDP port")
                    }
                    if validating && InternetWake.validHost(host) && settings == nil {
                        Text("Enter a UDP port from 1 to 65535.").foregroundStyle(.red)
                    }
                } footer: {
                    Text("Your router must forward this UDP port to port 9 on this PC.")
                }
                Button("Remove", role: .destructive) {
                    RemoteWakeStore().setInternet(nil, for: fingerprint)
                    dismiss()
                }.disabled(!canRemove)
            }
            .navigationTitle("Wake over internet")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        guard let settings else { validating = true; return }
                        RemoteWakeStore().setInternet(settings, for: fingerprint)
                        dismiss()
                    }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}
