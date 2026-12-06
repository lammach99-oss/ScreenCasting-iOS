import Foundation
import Network
import CryptoKit
import Security
import SwiftUI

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

    static func relayIndex(for target: Self, excluding fingerprint: String,
                           candidates: [(fingerprint: String, online: Bool, info: Self?)]) -> Int? {
        guard let lanID = target.lanID else { return nil }
        return candidates.firstIndex { $0.online && $0.fingerprint != fingerprint && $0.info?.lanID == lanID }
    }
}

// Sibling of RemotePairStore. The local identity and credential must still exist on read.
struct RemoteWakeStore {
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
        }
    }

    func load(for credential: TrustedHostCredential) -> RemoteWakeInfo? {
        guard let data = defaults.data(forKey: key(credential.fingerprint)),
              let record = try? JSONDecoder().decode(Record.self, from: data),
              record.sessionID == credential.sessionID else { return nil }
        return RemoteWakeInfo.decode(record.payload)
    }

    func forget(_ fingerprint: String) { defaults.removeObject(forKey: key(fingerprint)) }
}

enum RemoteWakeResult: UInt8 {
    case sent = 1, notSameLan, rateLimited, unsupported

    func message(_ name: String) -> String {
        switch self {
        case .sent: return "Waking \(name)..."
        case .notSameLan: return "To wake \(name) away from home, another ScreenCasting PC on its network must be on."
        case .rateLimited: return "Too many wake requests. Try again later."
        case .unsupported: return "The wake request could not be sent."
        }
    }
}

struct RemoteWakeTarget {
    let endpoint: NWEndpoint
    let credential: TrustedHostCredential
    let info: RemoteWakeInfo

    init?(_ address: RemoteHostAddress) {
        guard let port = NWEndpoint.Port(rawValue: NetworkManager.remoteControlPort) else { return nil }
        let endpoint = NWEndpoint.hostPort(host: RemoteHostAddress.networkHost(address.host), port: port)
        guard let pin = TrustedHostFingerprintStore().load(endpoint: endpoint),
              let credential = TrustedHostCredentialStore().load(fingerprint: pin),
              let info = RemoteWakeStore().load(for: credential) else { return nil }
        self.endpoint = endpoint
        self.credential = credential
        self.info = info
    }
}

enum RemoteWakeClient {
    private static let queue = DispatchQueue(label: "ScreenCasting.remote.wake")

    static func request(_ info: RemoteWakeInfo, via relay: RemoteWakeTarget) async -> RemoteWakeResult {
        guard let lanID = info.lanID, !Task.isCancelled else { return .unsupported }
        let tls = NWProtocolTLS.Options()
        sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv12)
        let credential = relay.credential
        sec_protocol_options_set_verify_block(tls.securityProtocolOptions, { _, securityTrust, complete in
            let trust = sec_trust_copy_ref(securityTrust).takeRetainedValue()
            guard let certificate = SecTrustGetCertificateAtIndex(trust, 0) else { complete(false); return }
            let der = SecCertificateCopyData(certificate) as Data
            let digest = SHA256.hash(data: der)
            let fingerprint = digest.map { String(format: "%02X", $0) }.joined(separator: ":")
            complete(fingerprint == credential.fingerprint)
        }, queue)
        let connection = NWConnection(to: relay.endpoint, using: NWParameters(tls: tls, tcp: NWProtocolTCP.Options()))
        let timeout = DispatchWorkItem { connection.cancel() }
        queue.asyncAfter(deadline: .now() + 8, execute: timeout)
        defer { timeout.cancel(); connection.cancel() }

        guard await ready(connection), !Task.isCancelled,
              let hello = WireProtocol.clientHello(deviceID: credential.deviceID, sessionID: credential.sessionID, name: "iOS"),
              await send(Data("WAKE".utf8) + frame(.clientHello, hello, 0), on: connection),
              let challenge = await receive(.trustedDeviceChallenge, size: 112, sequence: 0, on: connection),
              let proof = proof(challenge, for: credential),
              await send(frame(.trustedDeviceProof, proof, 1), on: connection),
              await accepted(.authResult, sequence: 1, on: connection),
              await accepted(.trustedAuthResult, sequence: 2, on: connection),
              !Task.isCancelled,
              await send(frame(.wakeRequest, Data([1]) + info.mac + lanID, 2), on: connection),
              let reply = await receive(.wakeReply, size: 2, sequence: 3, on: connection), reply[0] == 1
        else { return .unsupported }
        return RemoteWakeResult(rawValue: reply[1]) ?? .unsupported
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

    private static func ready(_ connection: NWConnection) async -> Bool {
        await withCheckedContinuation { continuation in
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

    private static func send(_ bytes: Data, on connection: NWConnection) async -> Bool {
        await withCheckedContinuation { continuation in
            connection.send(content: bytes, completion: .contentProcessed { error in
                continuation.resume(returning: error == nil)
            })
        }
    }

    private static func read(_ size: Int, on connection: NWConnection) async -> Data? {
        await withCheckedContinuation { continuation in
            connection.receive(minimumIncompleteLength: size, maximumLength: size) { data, _, _, error in
                guard error == nil, let data, data.count == size else { continuation.resume(returning: nil); return }
                continuation.resume(returning: Data(data))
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

@MainActor struct RemoteWakeRow: View {
    let name: String
    let address: RemoteHostAddress
    let target: RemoteWakeInfo
    let targetFingerprint: String
    let candidates: [RemoteHostAddress]
    let connected: Set<RemoteHostAddress>
    let presence: HostPresenceMonitor
    let subtitle: String?
    let showIcon: Bool
    let accentColor: Color
    let secondaryColor: Color
    let accessibilitySummary: String?
    let onRename: (() -> Void)?
    let onForget: (() -> Void)?
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.isEnabled) private var isEnabled
    @State private var status = ""
    @State private var task: Task<Void, Never>?

    init(name: String, address: RemoteHostAddress, target: RemoteWakeInfo,
         targetFingerprint: String, candidates: [RemoteHostAddress],
         connected: Set<RemoteHostAddress>, presence: HostPresenceMonitor,
         subtitle: String? = nil, showIcon: Bool = false,
         accentColor: Color = .accentColor, secondaryColor: Color = .secondary,
         accessibilitySummary: String? = nil,
         onRename: (() -> Void)? = nil, onForget: (() -> Void)? = nil) {
        self.name = name
        self.address = address
        self.target = target
        self.targetFingerprint = targetFingerprint
        self.candidates = candidates
        self.connected = connected
        self.presence = presence
        self.subtitle = subtitle
        self.showIcon = showIcon
        self.accentColor = accentColor
        self.secondaryColor = secondaryColor
        self.accessibilitySummary = accessibilitySummary
        self.onRename = onRename
        self.onForget = onForget
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if typeSize.isAccessibilitySize || (showIcon && horizontalSizeClass == .compact) {
                VStack(alignment: .leading, spacing: 8) {
                    leadingInfo
                    trailingControls
                }
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .center, spacing: 12) {
                        leadingInfo
                        Spacer(minLength: 8)
                        trailingControls
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        leadingInfo
                        trailingControls
                    }
                }
            }
            if !status.isEmpty {
                Text(status)
                    .font(.caption)
                    .foregroundStyle(secondaryColor)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.vertical, showIcon ? 8 : 4)
        .frame(maxWidth: .infinity, minHeight: showIcon ? 56 : 44, alignment: .leading)
        .onDisappear { task?.cancel(); task = nil; status = "" }
    }

    private var leadingInfo: some View {
        HStack(alignment: .center, spacing: 12) {
            if showIcon {
                Image(systemName: "desktopcomputer")
                    .font(.title3)
                    .foregroundStyle(accentColor)
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(name)
                    .font(showIcon ? .subheadline.weight(.semibold) : .body)
                    .lineLimit(typeSize.isAccessibilitySize ? nil : 2)
                    .fixedSize(horizontal: false, vertical: true)
                    .multilineTextAlignment(.leading)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(secondaryColor)
                        .lineLimit(typeSize.isAccessibilitySize ? nil : 2)
                        .fixedSize(horizontal: false, vertical: true)
                        .multilineTextAlignment(.leading)
                }
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilitySummary ?? name)
        .modifier(RemoteWakeRenameAction(action: onRename))
    }

    private var wakeButton: some View {
        Button(action: start) {
            Text("Wake")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(accentColor)
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(accentColor.opacity(0.14),
                            in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .opacity(isEnabled && task == nil ? 1 : 0.45)
        .disabled(task != nil)
        .accessibilityLabel("Wake \(name)")
    }

    private var trailingControls: some View {
        HStack(spacing: 4) {
            wakeButton
            if onRename != nil || onForget != nil {
                Menu {
                    if let onRename {
                        Button(action: onRename) {
                            Label("Rename…", systemImage: "pencil")
                        }
                    }
                    if let onForget {
                        Button("Forget", role: .destructive, action: onForget)
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.title3)
                        .foregroundStyle(secondaryColor)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("More actions for \(name)")
            }
        }
        .fixedSize()
    }

    private func start() {
        let relays = candidates.filter { $0 != address }.compactMap { candidate -> RemoteWakeTarget? in
            guard connected.contains(candidate) || presence.states[candidate] == .online else { return nil }
            return RemoteWakeTarget(candidate)
        }
        guard let index = RemoteWakeInfo.relayIndex(for: target, excluding: targetFingerprint,
                                                   candidates: relays.map { ($0.credential.fingerprint, true, $0.info) })
        else { status = RemoteWakeResult.notSameLan.message(name); return }

        status = RemoteWakeResult.sent.message(name)
        task = Task {
            defer { if !Task.isCancelled { task = nil } }
            let result = await RemoteWakeClient.request(target, via: relays[index])
            guard !Task.isCancelled else { return }
            guard result == .sent else { status = result.message(name); return }
            let deadline = ProcessInfo.processInfo.systemUptime + 60
            while !Task.isCancelled {
                if presence.states[address] == .online { status = ""; return }
                let remaining = deadline - ProcessInfo.processInfo.systemUptime
                if remaining <= 0 {
                    status = "\(name) didn't wake up. Wi-Fi PCs usually wake only from Sleep, not from Shut down or Hibernate."
                    return
                }
                presence.probeNow(address)
                do { try await Task.sleep(nanoseconds: UInt64(min(remaining, 2) * 1_000_000_000)) } catch { return }
            }
        }
    }
}

private struct RemoteWakeRenameAction: ViewModifier {
    let action: (() -> Void)?

    @ViewBuilder func body(content: Content) -> some View {
        if let action {
            content.accessibilityAction(named: "Rename", action)
        } else {
            content
        }
    }
}
