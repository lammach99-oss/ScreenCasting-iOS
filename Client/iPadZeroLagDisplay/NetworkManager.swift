import Foundation
import Network
import CryptoKit
import QuartzCore
import AVFoundation
import Security
import UIKit

// MARK: - Connection State Machine

/// Full lifecycle state for the secure NWConnection to the Windows host.
public enum ConnectionState: Equatable {
    case idle
    case listening
    case connecting
    case awaitingHostIdentity
    case awaitingPIN
    case submittingPIN
    case authFailed(reason: String)
    case streaming
    case disconnected(reason: String)
}

// MARK: - Auth Packet (mirrors C# AuthPacketHeader)
// Layout: [uint32 magic (0x41555448)] [uint32 pinCode] — 8 bytes, little-endian

private enum AuthProtocol {
    static let magic: UInt32 = 0x41555448   // "AUTH" in ASCII
    static let successResponse = "AUTH_SUCCESS"
    static let failedResponse = "AUTH_FAILED"
    static let packetSize = 8               // 2 × UInt32
}

private enum USBListenerError: LocalizedError {
    case invalidPort
    case identityUnavailable

    var errorDescription: String? {
        switch self {
        case .invalidPort:
            return "USB listener port 42042 is invalid."
        case .identityUnavailable:
            return "The device-local USB TLS identity could not be loaded or created."
        }
    }
}
// [split: WireCommands.swift]
// [split: TrustedHostSettings.swift]

private enum TrustedDeviceIdentity {
    private static let defaultsKey = "trustedDeviceId.v1"

    private static let lock = NSLock()

    static func loadOrCreate() -> Data {
        lock.lock()
        defer { lock.unlock() }
        if let stored = UserDefaults.standard.data(forKey: defaultsKey),
           stored.count == 16 { return stored }
        var uuid = UUID().uuid
        let data = withUnsafeBytes(of: &uuid) { Data($0) }
        UserDefaults.standard.set(data, forKey: defaultsKey)
        return data
    }
}
// [split: DisplayConfiguration.swift]

private enum DisplayPreferenceStore {
    private static let widthKey = "ScreenCasting.display.preferredWidth"
    private static let heightKey = "ScreenCasting.display.preferredHeight"
    private static let refreshKey = "ScreenCasting.display.preferredRefreshHz"
    private static let orientationKey = "ScreenCasting.display.orientationMode"

    static func load() -> DisplayPreference {
        let defaults = UserDefaults.standard
        let width = (defaults.object(forKey: widthKey) as? NSNumber)?.uint32Value
        let height = (defaults.object(forKey: heightKey) as? NSNumber)?.uint32Value
        let refreshHz = (defaults.object(forKey: refreshKey) as? NSNumber)?.uint32Value
        let orientationMode = defaults.string(forKey: orientationKey)
            .flatMap(DisplayOrientationMode.init(rawValue:)) ?? .automatic
        guard let width, let height, let refreshHz,
              width > 0, height > 0, refreshHz > 0 else {
            return DisplayPreference.defaultValue
        }
        return DisplayPreference(
            width: DisplayPreference.nativeLandscapeWidth,
            height: DisplayPreference.nativeLandscapeHeight,
            refreshHz: DisplayPreference.nativeRefreshHz,
            orientationMode: orientationMode)
    }

    static func save(_ preference: DisplayPreference) {
        let defaults = UserDefaults.standard
        defaults.set(preference.width, forKey: widthKey)
        defaults.set(preference.height, forKey: heightKey)
        defaults.set(preference.refreshHz, forKey: refreshKey)
        defaults.set(preference.orientationMode.rawValue, forKey: orientationKey)
    }
}
// [split: WireStreamParser.swift]

private final class ConnectionGenerationClock {
    private let lock = NSLock()
    private var value: UInt64 = 0

    var current: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func advance() -> UInt64 {
        lock.lock()
        value &+= 1
        let result = value
        lock.unlock()
        return result
    }
}

/// Thread-safe projection of the shared main-actor input owner's permission, not a readiness gate.
private final class RemoteMonitorControlAuthority {
    struct Snapshot: Equatable {
        var generation: UInt64 = 0
        var context: RemoteInputContextCommand?
        var enabled = false
        var available = false
        var revision: UInt64 = 0
    }
    private let lock = NSLock()
    private var value = Snapshot()
    var snapshot: Snapshot { lock.lock(); defer { lock.unlock() }; return value }
    func update(generation: UInt64, context: RemoteInputContextCommand?, enabled: Bool, available: Bool = false) {
        lock.lock(); defer { lock.unlock() }
        guard value.generation != generation || value.context != context || value.enabled != enabled || value.available != available else { return }
        value.generation = generation; value.context = context; value.enabled = enabled; value.available = available; value.revision &+= 1
    }
}

// MARK: - Touch Input Wire Protocol
// Mirrors C# TouchInputPacket / TouchEventType exactly.
// Layout: 8 bytes, little-endian:
//   [0-1]  UInt16  Magic      0x5449  ('T','I')
//   [2]    UInt8   EventType  TouchEventType raw value
//   [3]    UInt8   Pressure   0–255  (mapped from 0.0–1.0)
//   [4-5]  UInt16  X          logical pixel column  (or 0–65535 normalised)
//   [6-7]  UInt16  Y          logical pixel row     (or 0–65535 normalised)

/// Touch event kinds — mirrors C# `TouchEventType` enum byte-for-byte.
public enum TouchEventType: UInt8 {
    case move  = 0
    case down  = 1
    case up    = 2
    case force = 3
}

enum InputDelivery: Equatable {
    case reliable
    case unreliableLatest
}

enum InputDeliveryPolicy {
    static func forEvent(_ eventType: TouchEventType) -> InputDelivery {
        eventType == .move ? .unreliableLatest : .reliable
    }
}

// MARK: - Telemetry Wire Protocol
// Telemetry (iPad → PC, 2×/sec)
// Layout: 8 bytes, little-endian:
//   [0-1]  UInt16  Magic      0x5445  ('T','E')
//   [2-3]  UInt16  Reserved   0
//   [4-5]  UInt16  NetworkLatencyMs
//   [6-7]  UInt16  DecodeLatencyMs

private enum TelemetryWireProtocol {
    static let magic: UInt16 = 0x5445   // 'T','E'
    static let packetSize    = 8
}

// MARK: - NetworkManager

/// High-performance, TLS-secured outbound NWConnection to the ScreenCasting Windows host.
/// Implements:
///   1. TLS with custom self-signed certificate trust bypass (LAN-safe).
///   2. PIN authentication handshake phase before video payload begins.
///   3. Observable ConnectionState for SwiftUI bindings.
public class NetworkManager: ObservableObject {
    private static let savedRemoteRequiresSelection = "ScreenCasting.wifi.savedRemoteRequiresSelection.v1"
    private static let lastKnownHostKey = "lastKnownScreenCastingHost.v1"
    private enum ActiveTransportKind: Equatable {
        case wifi
        case usb
    }

    // MARK: Published State
    @Published public var connectionState: ConnectionState = .idle
    /// Automatic reconnect try number while one is running; 0 otherwise.
    @Published public private(set) var autoReconnectAttempt = 0
    public private(set) var bytesReceived: UInt64 = 0
    @Published public private(set) var hostFingerprint: String?
    @Published public private(set) var hostIdentityCode: String?
    @Published public private(set) var usbServerFingerprint: String?
    /// Connected to the remote control service (whole PC) rather than the casting display.
    @Published public private(set) var isRemoteControlSession = false

    // The Host is the authority for selectable modes. These values only mirror
    // authenticated control responses for the connected settings surface.
    @Published private(set) var cursorOwnershipState: CursorOwnershipState?
    @Published private(set) var displayCapabilities: DisplayCapabilities?
    @Published private(set) var displayPreference = DisplayPreference.defaultValue
    @Published private(set) var effectiveDisplayState: DisplayReady?
    @Published private(set) var displayConfigurationFailureReason: DisplayConfigurationFailureReason?
    @Published private(set) var endRemoteOffer: UInt32?
    var displayConfigurationFailureMessage: String? {
        if endRemoteOffer != nil || isEndRemotePending, displayConfigurationFailureReason == .remoteControlOwnsScreen {
            return "Another device is controlling this PC. End that session to cast here."
        }
        return displayConfigurationFailureReason?.message
    }
    @Published private var pendingDisplay: (endingRemote: Bool, failure: DisplayConfigurationFailureReason?)?
    var isDisplayConfigurationPending: Bool { pendingDisplay != nil }
    var isEndRemotePending: Bool { pendingDisplay?.endingRemote == true }
    var displayOverlayFailure: DisplayConfigurationFailureReason? {
        displayConfigurationFailureReason ?? pendingDisplay?.failure
    }

    // MARK: Published stream settings
    /// Retained for compatibility with the existing telemetry surface. The
    /// persistent client settings contract is manual-only.
    @Published public var isAdaptiveBitrate: Bool   = false
    @Published public private(set) var desiredBitrateMbps: Double = 20
    @Published public private(set) var desiredAudioEnabled: Bool = true
    @Published public private(set) var desiredAdaptiveBitrateEnabled: Bool = false
    @Published public private(set) var effectiveBitrateMbps: Double = 20
    @Published public private(set) var effectiveAudioEnabled: Bool = true
    @Published public private(set) var settingsApplyStatus: String = ""
    @Published private(set) var trustedHostForgetOutcome: TrustedHostForgetOutcome?
    @Published public private(set) var settingsGeneration: UInt64 = 0
    private var nextSettingsRequestID: UInt32 = 1
    private var clientSettingsState = ClientSettingsStateModel(
        desired: .normalized(bitrateMbps: 20, audioEnabled: true))
    private var settingsReconciliationGate = ClientSettingsReconciliationGate()
    private var settingsSyncPolicy = ClientSettingsSyncPolicy()

    // Convenience computed properties so existing views don't break
    public var isConnected:  Bool { connectionState == .streaming }
    public var isListening:  Bool { connectionState == .listening }

    // MARK: Private
    private var connection: NWConnection? {
        didSet { if oldValue !== connection { refreshAutoAcceptPolicyOnQueue() } }
    }
    private var transportState: ConnectionState = .idle
    private var verifiedHostFingerprint: String?
    private var verifiedHostIdentityCode: String?
    private var hostIdentityConfirmationRequired = false
    private var wifiAuthentication = WifiAuthenticationState()
    private var pinResponseDeadline: DispatchWorkItem?
    private var hostIdentityConfirmed = false
    private var trustedCredential: TrustedHostCredential?
    private var trustedCredentialStore = TrustedHostCredentialStore()
    private var trustedHostFingerprintStore = TrustedHostFingerprintStore()
    private static let trustedHostCleanupKey = "trustedHostPendingCleanup"
    private var trustedHostCleanup: [String: Bool] // Network queue; value records PC confirmation.
    private struct PendingTrustedHostForget {
        let fingerprint: String
        let endpoint: NWEndpoint?
        let generation: UInt64
        let timeout: DispatchWorkItem
    }
    private var pendingTrustedHostForget: PendingTrustedHostForget?
    private var discoveredWifiEndpoints: [NWEndpoint] = []
    private var triedWifiReconnectTargets: Set<WifiReconnectTarget> = []
    private var fullCastingCycle = false
    private var expectedWifiReconnectFingerprint: String?
    private let trustedDeviceID = TrustedDeviceIdentity.loadOrCreate()
    private var isForegroundActive = true
    // Control Center, a banner or a system alert only makes the app inactive. The picture stays on screen.
    private var remoteBackgrounded = false {
        didSet { if oldValue != remoteBackgrounded { refreshRemoteUdpOnQueue() } }
    }
    private var reconnectEnabled = false
    private var reconnectAttempt = 0
    private var busyRetryCount = 0
    private var busyRetryDelay: TimeInterval?
    private var reconnectWorkItem: DispatchWorkItem?
    private var wifiBackgroundDisconnectWorkItem: DispatchWorkItem?
    private var wifiLifecycleTransitionGeneration: UInt64?
    private struct WifiWaitingOwner {
        let generation: UInt64
        let connectionID: ObjectIdentifier

        func owns(_ connection: NWConnection, generation: UInt64) -> Bool {
            self.generation == generation &&
                connectionID == ObjectIdentifier(connection)
        }
    }
    private var wifiWaitingOwner: WifiWaitingOwner?
    private var connectionTimeoutWorkItem: DispatchWorkItem?
    private var usbListener: NWListener?
    private var usbListenerExplicitlyStarted = false {
        didSet { if oldValue != usbListenerExplicitlyStarted { refreshAutoAcceptPolicyOnQueue() } }
    }
    private var usbScdpConnection: NWConnection?
    private var activeDirectTouchCommand: DirectTouchContactCommand?
    private var remoteDirectLifetime = InputLifetime()
    private var legacyInputLifetime = InputLifetime()
    private var cursorOwnerOnQueue: CursorOwnershipState?
    @Published private(set) var transferSnapshot = DataTransferManager.Snapshot()
    private var dataTransfers: DataTransferManager?
    private var cancelledCast: (id: UUID, generation: UInt64)?
    private var displayedInterruptionHost: Data?
    @Published private(set) var interruptedRemoteFiles: (outgoing: Bool, published: Int)?
    @Published private(set) var remoteFileStatus: String?
    @Published private(set) var remoteFileWaiting = false
    @Published private(set) var remoteFileCanStart = false
    @Published private(set) var remoteSecureDesktopSupported = false
    @Published private(set) var remoteSecureDesktopCovered = false
    @Published private(set) var remoteSecureCoverStatus = RemoteSecureDesktopState.CoverStatus.hidden
    @Published private(set) var remoteSecureDesktopControl = false
    @Published private(set) var remoteSecureDesktopCanSas = true
    @Published private(set) var secureSoftwareRoute: SecureSoftwareKeyboard.Route = .committed
    private(set) var unsupportedSecureCharacterCount = 0
    private var remoteSecureDesktop = RemoteSecureDesktopState()
    private var secureRetries = SecurePresentationRetries()
    private var automaticSecureRetry: (focus: FocusBinding?, offAdmitted: Bool)?

    // Network queue only. Keep no payload, endpoint, token or session identity.
    private struct PhoneReceiveDiagnostics {
        let generation: UInt64
        var deadline: DispatchWorkItem? = nil
        var context: (state: UInt8, desktop: UInt8)? = nil
        var sawOffer = false
        var sawVideo = false
    }
    private var phoneRx: PhoneReceiveDiagnostics?
    private let remoteSecureDesktopPublicationClock = ConnectionGenerationClock()
    // Opt-out must take effect even if networkQueue is busy and the user
    // re-enables the preference before the queued ControlOff can run.
    private var secureIntent = false // mirrorDecoderLock
    private var remoteSecureControlIntent: Bool {
        get {
            mirrorDecoderLock.lock(); defer { mirrorDecoderLock.unlock() }
            return secureIntent
        }
        set {
            mirrorDecoderLock.lock(); defer { mirrorDecoderLock.unlock() }
            secureIntent = newValue
        }
    }
    private var securePreferenceObserver: NSObjectProtocol?
    // Intent survives a reconnect. Only writer admission sets remoteSecureDesktop.control.
    private var secureControlPending = false
    private var secureControlRevision: UInt64 = 0
    private var secureControlWait: DispatchWorkItem?
    private var secureControlDeclined = false
    private var remoteTimedVideoLatched = false
    private var phoneRecovery: (generation: UInt64, started: TimeInterval, reason: String)?
    private var lastPhoneRecoverySend: TimeInterval?
    private var lastPhoneIDRArrival: TimeInterval?
    private var remoteTimedVideoNeedsIDR = false
    private var remoteTimedVideo = RemoteTimedVideoAssembler()
    private let remoteVideoTiming = RemoteVideoPresentationTiming()
    // Focus UI hooks are main-actor owned. Packet and decoder admission below
    // live on networkQueue, beside the existing DS6 and DS7 checks.
    @MainActor private(set) var focusManaged = false
    @MainActor private(set) var focusBinding: FocusBinding?
    @MainActor private(set) var focusInputTicket: SlotTicket?
    @MainActor var retireFocusInput: (() -> Void)?
    @MainActor var focusSnapshot: (() -> Data?)?
    @MainActor var retireFocusRenderer: (() -> Void)?
    @MainActor var focusPresented: (() -> Void)?
    @MainActor var focusAuthorityChanged: ((Bool) -> Void)?
    @MainActor var focusStage: ((FocusBinding, SlotTimelineExport.Event, UInt64) -> Void)?
    private var focusSawIDR = false
    private var focusSawDecode = false

    private func publishFocusStageOnQueue(_ event: SlotTimelineExport.Event) {
        guard let binding = focusMediaBinding, binding.transport == connectionGeneration else { return }
        let instant = DispatchTime.now().uptimeNanoseconds
        DispatchQueue.main.async { [weak self] in self?.focusStage?(binding, event, instant) }
    }

    @MainActor var focusConnectionEnded: ((UInt64, SlotFailure) -> Void)?
    private var focusParked = false {
        didSet {
            if focusParked && !oldValue { parkSecurePresentationOnQueue() }
            if oldValue != focusParked { resetHealth(); refreshRemoteUdpOnQueue() }
        }
    }
    private var focusOutputAllowed = true
    @MainActor private var lastFocusRevision: UInt64?
    private var focusRevision: UInt64?
    private var focusMediaBinding: FocusBinding?
    private var focusDecoder: UInt64?
    private var focusTransport: UInt64?

    @MainActor func enterFocusMode() {
        captureTargetRetireInput?()
        focusManaged = true
        networkQueue.sync {
            remoteUdpLane?.retire(.standby)
            focusParked = true
            parkRemoteAVCOnQueue()
            focusOutputAllowed = false
            updateRemoteAudioSuspensionOnQueue()
            remoteAudioPlayback.flushRevokedOutput()
            decoder.invalidate()
        }
    }

    @MainActor func acceptsFocusInput(_ ticket: SlotTicket?, terminal: Bool? = nil) -> Bool {
        guard focusManaged else { return true }
        // The shared input owner checks its ticket before encoding the event. Until
        // main retires it, let the typed network gate distinguish releases from starts.
        let routing = terminal ?? (remoteInputReady || releasingDecoderInput)
        let token = remoteInputContext?.token
        return ticket != nil && ticket == focusInputTicket &&
            focusBinding?.transport == remoteKeyboardGeneration &&
            networkQueue.sync { focusRevision == remoteFeatures.revision &&
                (remoteFeatures.inputReady || (routing && remoteFeatures.replacingAVCDecoder &&
                    token != nil && token == remoteFeatures.context?.token)) }
    }

    @MainActor func setFocusOutput(_ ticket: SlotTicket?) {
        focusInputTicket = ticket
        networkQueue.sync {
            focusOutputAllowed = ticket != nil
            updateRemoteAudioSuspensionOnQueue()
            if ticket == nil { remoteAudioPlayback.flushRevokedOutput() }
        }
    }

    private func secureFocusStateOnQueue(_ binding: FocusBinding) -> SecureFocusState {
        guard focusMediaBinding == binding, wireAuthenticatedGeneration == binding.transport,
              connectionGeneration == binding.transport else { return .ordinary }
        if remoteSecureDesktop.covered { return .covered }
        // Only an admitted Winlogon video grant can finish without an input context.
        if remoteSecureDesktop.desktop == .winlogon, remoteSecureDesktop.hasPresentedBarrier,
           permitsSecurePresentation, !remoteSecureDesktop.allowsScanAndPointer { return .viewOnly }
        return .ordinary
    }

    func secureFocusState(for binding: FocusBinding) -> SecureFocusState {
        networkQueue.sync { secureFocusStateOnQueue(binding) }
    }

    func focusContextReady(_ transport: UInt64) -> Bool {
        networkQueue.sync {
            guard transport == connectionGeneration, wireAuthenticatedGeneration == transport,
                  remoteInputConnection, isForegroundActive, !captureAvailability.inputBlocked, remoteFeatures.inputReady,
                  focusRevision == remoteFeatures.revision, let context = remoteFeatures.context else { return false }
            return context.token != 0 && context.width > 0 && context.height > 0 &&
                (1...3).contains(context.desktop) && (!remoteSecureDesktop.supported || remoteSecureDesktop.allowsScanAndPointer)
        }
    }

    @MainActor func takeFocusThumbnail(_ binding: FocusBinding) -> Data? {
        guard focusBinding == binding, focusPreviewAllowed(binding.transport) else { return nil }
        let preview = focusSnapshot?()
        return focusPreviewAllowed(binding.transport) ? preview : nil
    }

    func focusPreviewAllowed(_ transport: UInt64) -> Bool {
        networkQueue.sync {
            connectionGeneration == transport && wireAuthenticatedGeneration == transport &&
            focusRevision == remoteFeatures.revision && remoteFeatures.inputReady &&
            remoteFeatures.context?.desktop == 1 && remoteSecureDesktop.supported &&
            !remoteSecureDesktop.restrictsFeatures && isForegroundActive && !captureAvailability.inputBlocked
        }
    }

    func authenticatedRemoteIP(_ transport: UInt64) -> Bool {
        networkQueue.sync {
            transport == connectionGeneration && wireAuthenticatedGeneration == transport &&
                remoteInputConnection && activeTransportKind == .wifi
        }
    }

    func trackFocusTransport(_ generation: UInt64) {
        networkQueue.sync { focusTransport = generation }
    }

    // A direct FirstFrame may already be on the active renderer when
    // main learns about the fence. Revoke input without replacing it.
    func keepSecureFocus(_ binding: FocusBinding) -> SecureFocusState? {
        networkQueue.sync {
            let state = secureFocusStateOnQueue(binding)
            guard secureControlSurfaceSelected, state != .ordinary, !remoteFeatures.inputReady else { return nil }
            focusRevision = remoteFeatures.revision
            focusDecoder = decoder.currentSessionGeneration
            return state
        }
    }

    func focusAuthorityMatches(_ binding: FocusBinding) -> Bool {
        networkQueue.sync { connectionGeneration == binding.transport && focusRevision == remoteFeatures.revision }
    }

    @MainActor func installFocus(_ binding: FocusBinding, resume: Bool = false, presented: @escaping () -> Void) {
        focusBinding = binding
        focusPresented = presented
        networkQueue.sync {
            guard connectionGeneration == binding.transport else { return }
            focusMediaBinding = binding
            focusSawIDR = false
            focusSawDecode = false
            if resume { requestVideoStandbyOnQueue(park: false, generation: binding.transport) }
            focusRevision = remoteFeatures.revision
            focusTransport = binding.transport
            // No parked acknowledgement to trigger a host resume IDR.
            let requestIDR = focusParked && standby.phase == .idle && !remoteFeatures.selectedAVC
            let previous = decoder.currentSessionGeneration
            if focusParked || focusDecoder == previous {
                if securePresentation != nil { parkSecurePresentationOnQueue() }
                nextMirrorDecoder += 1
                // A post-Presented context can replace the decoder on the same connection.
                mirrorDecoderLock.lock()
                if secureDecoderOwner?.network == binding.transport, secureDecoderOwner?.decoder == previous {
                    secureDecoderOwner?.decoder = nextMirrorDecoder
                }
                focusDecoderOwner = (binding.transport, nextMirrorDecoder)
                mirrorDecoderLock.unlock()
                decoder.beginSession(generation: nextMirrorDecoder)
            }
            focusDecoder = decoder.currentSessionGeneration
            let wasParked = focusParked
            focusParked = false
            if wasParked { resumeRemoteAVCOnQueue() }
            if requestIDR { sendVideoFeedback(reportDecodeLoss: true) }
            requestSecureControlIfEligibleOnQueue()
        }
    }

    @MainActor func detachFocus(_ binding: FocusBinding, park: Bool) {
        guard focusBinding == binding else { return }
        retireFocusRenderer?()
        retireFocusRenderer = nil
        retireFocusInput = nil
        focusSnapshot = nil
        focusPresented = nil
        focusBinding = nil
        networkQueue.sync {
            focusMediaBinding = nil
            if park {
                remoteUdpLane?.retire(.standby)
                focusParked = true
                parkRemoteAVCOnQueue()
                resetRemoteTimedVideoOnQueue()
                decoder.invalidate()
            }
        }
    }

    @MainActor func leaveFocusMode() {
        guard focusManaged else { return }
        let generation = remoteKeyboardGeneration
        requestVideoStandby(park: false, expectedGeneration: generation)
        networkQueue.sync {
            let resuming = focusParked && generation == connectionGeneration
            if resuming {
                nextMirrorDecoder += 1
                mirrorDecoderLock.lock(); focusDecoderOwner = (generation, nextMirrorDecoder); mirrorDecoderLock.unlock()
                decoder.beginSession(generation: nextMirrorDecoder)
            }
            focusParked = false
            if resuming {
                if remoteFeatures.selectedAVC { resumeRemoteAVCOnQueue() }
                else { sendVideoFeedback(reportDecodeLoss: true) }
            }
            focusOutputAllowed = true
            focusRevision = nil
            focusTransport = nil
            focusDecoder = nil
            requestSecureControlIfEligibleOnQueue()
            updateRemoteAudioSuspensionOnQueue()
        }
        focusManaged = false
        objectWillChange.send()
    }

    func focusRoute(_ route: SlotRoute?) -> SlotTransportClass {
        networkQueue.sync { activeTransportKind == .usb ? .usb : (route == .tailscale ? .tailscale : .wifi) }
    }

    func singleSessionDiagnostics() -> Data { transportTelemetry.singleSessionBytes() }

    @discardableResult
    func beginFileSlotFocus(_ slot: SlotOrdinal, confirmed: TransferStopCheck? = nil) -> Bool {
        networkQueue.sync {
            if let confirmed, !confirmed.allows(generation: connectionGeneration, active: transferActivities) { return false }
            fileSlot = slot
            revokeRemoteFilesOnQueue()
            return true
        }
    }

    func promoteFileSlotFocus(epoch: UInt64) {
        networkQueue.sync {
            fileSlotEpoch = epoch
            _ = remoteFileActionClock.advance()
            fileSlotScope?.promote(epoch: epoch)
            publishRemoteFileAccessOnQueue()
        }
    }

    @discardableResult
    func cancelFileSlotFocus(epoch: UInt64, confirmed: TransferStopCheck? = nil) -> Bool {
        networkQueue.sync {
            if let confirmed, !confirmed.allows(generation: connectionGeneration, active: transferActivities) { return false }
            guard fileSlotEpoch == epoch else { return fileSlotEpoch == nil }
            fileSlotEpoch = nil
            fileSlotScope?.cancelOnSwap(epoch: epoch)
            revokeRemoteFilesOnQueue()
            return true
        }
    }

    func endFileSlotFocus() {
        networkQueue.sync {
            revokeRemoteFilesOnQueue()
            fileSlot = nil
            fileSlotEpoch = nil
        }
    }

    func requestFocusRecovery(_ transport: UInt64) {
        networkQueue.async { [weak self] in
            guard let self, !self.focusParked, self.connectionGeneration == transport else { return }
            self.sendVideoFeedback(reportDecodeLoss: true)
        }
    }

    private let remoteAudioPlayback = RemoteAudioPlayback()
    private var remoteAudio = RemoteAudioSession()
    private var remoteAudioRequested = false
    private var remoteAudioFeaturesReceived = false
    private var remoteAudioOutputFailed = false
    @Published private(set) var remoteAudioPreferred = false
    @Published private(set) var remoteAudioStatus: String?
    @Published private(set) var remoteAudioLocked = false
    private let remoteAudioPublicationClock = ConnectionGenerationClock()
    private var remoteSecureDesktopEnabled: Bool {
        streamSettingsDefaults.bool(forKey: RemoteSecureDesktopState.preferenceKey)
    }
    @Published private(set) var remoteFeatureOptions: (generation: UInt64, reconnect: UInt64, declined: UInt64, avc: Bool)?
    @Published private(set) var remoteClipboardEnabled: Bool
    @Published private(set) var automaticClipboardSending: Bool
    @Published private(set) var clipboardMissedCopyNotice: String?
    @MainActor private var clipboardNoticeTask: Task<Void, Never>?
    private let remoteClipboardAuthority = RemoteClipboardAuthority()
    private let remoteClipboardWorker = RemoteClipboardContentWorker()
    private var remoteClipboardLease = RemoteClipboardLease()
    private var remoteClipboardTimer: DispatchSourceTimer?
    private var remoteClipboardPresentation: ClipboardPresentation?
    private var remoteClipboardTransfer: RemoteClipboardTransfer?
    private var remoteClipboardCounter: UInt64 = 0
    private var remoteClipboardPeerOrigin: UUID?
    private var remoteClipboardPeerCounter: UInt64 = 0
    private var remoteClipboardSeenUpdates: [UUID] = []
    private var remoteClipboardStatusHistory = Set<UUID>()
    private static let clipboardStatusHistoryLimit = 4096
    private var remoteClipboardOutgoingAutomatic = false
    private var castingClipboardRoute: CastingClipboardRoute?
    private var castingClipboardChallenge: Data?
    private var castingClipboardDeadline: TimeInterval = 0
    private var castingClipboardParserGeneration: UInt64?
    #if targetEnvironment(simulator)
    @MainActor var clipboardReadSourceForTesting: RemoteClipboardPasteboard.ReadSource?
    private var castingClipboardTLSForTesting: Bool?
    #endif
    @MainActor lazy var remoteClipboardPasteboard = makeClipboardPasteboard()

    @MainActor private func makeClipboardPasteboard() -> RemoteClipboardPasteboard {
        #if targetEnvironment(simulator)
        let readSource = clipboardReadSourceForTesting
        #else
        let readSource: RemoteClipboardPasteboard.ReadSource? = nil
        #endif
        return RemoteClipboardPasteboard(
            authority: remoteClipboardAuthority, worker: remoteClipboardWorker,
            send: { [weak self] grant, revision, content, automatic in
                self?.networkQueue.async { [weak self] in
                    self?.offerRemoteClipboard(grant: grant, revision: revision, content: content, automatic: automatic)
                }
            },
            changed: { [weak self] grant, revision in
                self?.networkQueue.async { [weak self] in
                    guard let self, self.remoteClipboardGrant == grant,
                          self.remoteClipboardTransfer?.revision != revision else { return }
                    self.cancelRemoteClipboardTransfer(.superseded)
                }
            }, readSource: readSource)
    }
    private var remoteFileAccess: RemoteFileAccess?
    private var remoteFileActivity = UUID()
    private var remoteFileUpload = false
    private var interruptionHost: Data?
    private var interruption: (outgoing: Bool, published: Int)?
    private let remoteFileActionClock = ConnectionGenerationClock()
    // These fields and the file scope are isolated to networkQueue.
    private var fileSlot: SlotOrdinal?
    private var fileSlotEpoch: UInt64?
    private var fileSlotScope: RemoteFileSlotScope?
    private var remoteFileIO: DataTransferManager?
    private var remoteFileBackgrounded = false
    private var remoteFileTimer: DispatchSourceTimer?
    private var transferSpeed = TransferSpeed()
    private var remoteFilePacing = RemoteFileMediaPacing()
    private var cancelledUpload: (id: UUID, generation: UInt64)?
    private var pausedRemoteFileWrite: DispatchWorkItem?
    private var remoteFileResume: UUID?
    private var pendingRemoteFileWrite: DispatchWorkItem?
    private var remoteFileWriteToken: UUID?
    private var remoteFileWriteOwner: (UUID, UInt64)?
    private var remoteFileWriteCompletion: ((Bool) -> Void)?
    private let retainedTransferRoot: URL
    private let receivedFilesQueue = DispatchQueue(label: "ScreenCasting.ReceivedFiles.IO", qos: .utility)
    private var receivedStorage: ReceivedFileLibrary? // receivedFilesQueue only.
    private var pendingStorageClear: (id: UUID, token: ReceivedFileLibrary.Confirmation, fingerprint: Data, storageRevision: UInt64)?
    private let receivedActionClock = ConnectionGenerationClock() // Separate lock-backed storage/UI epoch, not a transport clock.
    private var receivedUIRevision: UInt64 = 0 // Main queue only.
    private var pendingReceivedClearID: UUID? // networkQueue only.
    private var receivedRefreshInFlight = false, receivedRefreshRequested = false
    private var receivedTransferEvent = ""
    struct ReceivedFilesViewState {
        var files: [URL] = [], eligibleNames: Set<String> = [], fileBytes: [URL: UInt64] = [:]
        var retainedCount = 0, eligibleCount = 0
        var retainedBytes: UInt64 = 0, eligibleBytes: UInt64 = 0
        var busy = false, loaded = false
        var storageWarning: String?
        var legacyCount: Int { max(0, retainedCount - eligibleCount) }
        var legacyBytes: UInt64 { retainedBytes >= eligibleBytes ? retainedBytes - eligibleBytes : 0 }
        init() {}
        init(_ data: ReceivedFileLibrary.Inventory) {
            files=data.files;eligibleNames=data.eligibleNames;fileBytes=data.fileBytes
            retainedCount=data.retainedCount;eligibleCount=data.eligibleCount
            retainedBytes=data.retainedBytes;eligibleBytes=data.eligibleBytes;busy=data.busy;loaded=true
        }
    }
    struct ReceivedClearPrompt: Identifiable {
        let id: UUID, count: Int, bytes: UInt64, legacyCount: Int, legacyBytes: UInt64
    }
    @Published private(set) var receivedFilesViewState = ReceivedFilesViewState()
    @Published private(set) var receivedClearPrompt: ReceivedClearPrompt?
    @Published private(set) var receivedClearMessage: String?
    private var retainedFileLibrary: ReceivedFileLibrary? // Strong across retired transport generations; networkQueue owned.
    private var transferReceivePending = 0
    private struct TransferReceiveSuffix {
        let data: Data
        let receivedAt: TimeInterval
        let generation: UInt64
        let connection: NWConnection
        let isComplete: Bool
        let terminalError: NWError?
    }
    private var transferReceiveSuffix: TransferReceiveSuffix?
    private var wireReceiveOutstanding: (generation: UInt64, connection: ObjectIdentifier)?
    private let connectionGenerationClock = ConnectionGenerationClock()
    private var connectionGeneration: UInt64 {
        connectionGenerationClock.current
    }
    var remoteKeyboardGeneration: UInt64 { connectionGenerationClock.current }
    private var remoteInputConnection = false {
        didSet {
            // Track the live dial before commit so a premature picture can report its rejection.
            if capabilities.family == .phone, !remoteInputConnection || phoneRx?.generation != connectionGeneration {
                phoneRx?.deadline?.cancel()
                phoneRx = remoteInputConnection ? PhoneReceiveDiagnostics(generation: connectionGeneration) : nil
            }
        }
    }
    // phoneCodec and phone recovery are shared by both classic Remote clients.
    private var classicRemote: Bool { remoteInputConnection && targetOnQueue == nil }
    private var offerRemoteAVC = false
    private var remoteAVCUnsupported = false
    private var remoteAVC = RemoteAVCStream()
    @Published private(set) var remoteVideo: (settings: RemoteVideoSettings, generation: UInt64, status: String,
                                              selectedAVC: Bool, liveUDP: Bool, transportHint: String)?
    private var remoteUdpRequested = false
    private var remoteUdpAVCGeneration: UInt64?
    private var remoteUdpLane: RemoteUdpLane?
    private var deferredAVCOffer: (header: Data, scheduled: Bool, queued: Bool)?
    private var remoteUdpAttempts = RemoteUdpLane.Attempts()
    private var remoteUdpTimer: DispatchSourceTimer?
    private var remoteUdpFastTimer = false
    private var remoteUdpInterface: NWInterface?
    private var remoteUdpDecoderOwner: (network: UInt64, decoder: UInt64)? // mirrorDecoderLock
    private var focusDecoderOwner: (network: UInt64, decoder: UInt64)? // mirrorDecoderLock
    private var secureDecoderOwner: (network: UInt64, decoder: UInt64)? // mirrorDecoderLock
    // Keep the last barrier identity after retirement. A late VT callback must
    // never reinterpret its IDR as an ordinary frame, even after auth resets.
    private struct SecureOutput {
        let presentation: SecurePresentation
        let winlogon: Bool
        var acknowledgmentFocus: FocusBinding?
        var acknowledgmentSurface: FocusSurfaceLifetime?
        var phase: Phase = .pending
        enum Phase { case pending, acknowledging, presented, retired }
    }
    // Network queue only. Neither renderer callbacks nor timeout closures own the compressed picture.
    private var reservedSecureIDR: (bytes: Data, lengthPrefixed: Bool)?
    private var secureOutput: SecureOutput? // mirrorDecoderLock
    private weak var secureRenderer: Renderer? // mirrorDecoderLock

    var securePresentation: SecurePresentation? {
        mirrorDecoderLock.lock(); defer { mirrorDecoderLock.unlock() }
        guard let output = secureOutput, output.phase == .pending || output.phase == .acknowledging else { return nil }
        return output.presentation
    }

    func bindSecureRenderer(_ renderer: Renderer) {
        // MTKView selects frames on main. A capture continuation must present its own root.
        renderer.remoteVideoTiming = remoteVideoTiming
        renderer.preferLatestRemote = { [weak self] in
            guard let self else { return false }
            return self.isRemoteControlSession && self.targetSession == nil && !self.captureInputBlocked
        }
        renderer.secureAdmission = { [weak self] generation, sequence in
            self?.secureFrameAdmission(generation, sequence) ?? .blocked
        }
        mirrorDecoderLock.lock()
        let old = secureRenderer
        if old !== renderer { old?.surfaceLifetime.retire() }
        secureRenderer = renderer
        mirrorDecoderLock.unlock()
        if old !== renderer { old?.setPresentationSurfaceActive(false) }
    }

    private func secureFrameAdmission(_ generation: UInt64, _ sequence: UInt32) -> SecureFrameAdmission {
        mirrorDecoderLock.lock()
        let output = secureOutput, intent = secureIntent
        mirrorDecoderLock.unlock()
        guard let output else { return .ordinary }
        if output.presentation.decoder != generation {
            // Focus can re-anchor the decoder while the desktop remains protected.
            guard output.winlogon, output.phase == .presented else { return .ordinary }
            return intent && remoteSecureDesktopEnabled ? .protectedVideo : .blocked
        }
        guard !output.winlogon || (intent && remoteSecureDesktopEnabled) else { return .blocked }
        switch output.phase {
        case .retired, .acknowledging: return .blocked
        case .pending: return output.presentation.sequence == sequence ? .barrier(output.presentation) : .blocked
        case .presented:
            if output.presentation.sequence == sequence { return .blocked }
            return output.winlogon ? .protectedVideo : .ordinary
        }
    }

    // Never take the renderer lock while holding mirrorDecoderLock. Delivery
    // and final submission both finish synchronously before authorization ends.
    private func retireSecureOutputOnQueue() {
        reservedSecureIDR = nil
        decoder.fenceCaptureContinuation()
        // A renderer can be bound while the decoder callbacks are being replaced.
        // Retire its retained barrier even if it missed onCaptureFenced.
        mirrorDecoderLock.lock()
        let renderer = secureRenderer, presentation = secureOutput?.presentation
        mirrorDecoderLock.unlock()
        if let presentation { renderer?.releaseSecureFrame(presentation) }
        mirrorDecoderLock.lock()
        secureOutput?.phase = .retired
        mirrorDecoderLock.unlock()
    }

    private func beginSecureAcknowledgmentOnQueue(_ presentation: SecurePresentation, surface: FocusSurfaceLifetime) -> Bool {
        mirrorDecoderLock.lock()
        guard secureOutput?.phase == .pending, secureRenderer?.surfaceLifetime === surface, surface.isLive else {
            mirrorDecoderLock.unlock()
            return false
        }
        let renderer = secureRenderer
        mirrorDecoderLock.unlock()
        renderer?.releaseSecureFrame(presentation)
        mirrorDecoderLock.lock()
        guard secureRenderer?.surfaceLifetime === surface, surface.isLive else {
            mirrorDecoderLock.unlock()
            return false
        }
        secureOutput?.acknowledgmentSurface = surface
        secureOutput?.acknowledgmentFocus = focusMediaBinding
        reservedSecureIDR = nil
        secureOutput?.phase = .acknowledging
        mirrorDecoderLock.unlock()
        return true
    }
    private var remoteUdpWrites = 0
    private var remoteUdpFeedbackPending = false
    private var queuedRemoteRecovery: Data?
    private var remoteRecoveryID: UInt64 = 0 // Two requests can have identical bytes.
    private var remoteRecoveryPending = false
    private var remoteUdpLastSequence: UInt32 = 0
    #if targetEnvironment(simulator)
    var remoteUdpTimeForTesting: TimeInterval?
    var manualUdpTicksForTesting = false
    var remoteUdpSocketForTesting: RemoteUdpTransport?
    var remoteUdpPeerForTesting: NWEndpoint?
    #endif
    private var standby = RemoteStandbyClient()
    @Published private(set) var videoStandby = RemoteStandbyStatus(generation: 0, negotiated: false, phase: .idle)
    private var remoteFeatures: RemoteFeatureNegotiation
    // Explicit iPad choice only. Support still requires a trusted, marked handshake.
    static let targetPickerEnabled = true
    private var targetOnQueue: RemoteTargetSession?
    private var targetTimeout: DispatchWorkItem?
    private var targetStartSent = false
    private var targetReceiptSent = false
    private var targetResetToken: UInt64?
    @Published private(set) var targetSession: RemoteTargetSession?
    @Published var targetNotice: String?
    private var remoteMonitors = RemoteMonitorState()
    private let remoteMonitorControl = RemoteMonitorControlAuthority()
    private var remoteMonitorAdmission: (requestId: UInt64, inputRevision: UInt64, controlRevision: UInt64)?
    private let remoteMonitorPublicationClock = ConnectionGenerationClock()
    @Published public private(set) var remoteMonitorState = RemoteMonitorState()
    struct CommandFailure: Identifiable {
        let id = UUID()
        let generation: UInt64
        let title: String
        let message: String

        func presentable(generation: UInt64, enabled: Bool) -> Self? {
            enabled && self.generation == generation ? self : nil
        }
    }
    @Published var commandFailure: CommandFailure?

    @MainActor func dismissCommandFailure(_ id: UUID) {
        if commandFailure?.id == id { commandFailure = nil }
    }
    @Published public private(set) var remoteInputFeatures: UInt64 = 0
    @Published public private(set) var remoteInputReady = false
    @MainActor fileprivate weak var decoderInput: RemoteSessionInputState?
    @MainActor private var releasingDecoderInput = false
    @Published public private(set) var remoteInputContext: RemoteInputContextCommand?
    @Published public private(set) var remoteInputRevision: UInt64 = 0

    private var listenerGeneration: UInt64 = 0
    private struct PendingUsbCandidate {
        let id: UInt64
        let candidate: NWConnection
        let candidateID: ObjectIdentifier
        let listenerGeneration: UInt64
        let incumbent: NWConnection
        let incumbentGeneration: UInt64
        let deadline: TimeInterval
        var livenessNonce: UInt64?
    }
    private var pendingUsbCandidate: PendingUsbCandidate?
    private var usbCandidateDeadlineWork: DispatchWorkItem?
    private var nextUsbCandidateID: UInt64 = 1
    private static let usbCandidateArbitrationTimeout: TimeInterval = 0.75
    #if targetEnvironment(simulator)
    var manualUsbCandidateDeadlineForTesting = false
    var usbCandidateInstalledForTesting: ((NWConnection) -> Void)?
    /// Called from the production listener handler; tests must not swap that handler after start.
    var usbListenerStateObservedForTesting: ((NWListener, NWListener.State) -> Void)?
    #endif
    private let mirrorControl = MirrorClientControl()
    @Published public private(set) var captureTargetState = CaptureTargetState()
    @Published private(set) var screenSwitchPermissionPending = false
    @Published private(set) var screenSwitchPermissionNotice: String?
    private var captureTargets = CaptureTargetState()
    private var captureTargetAdvertisementGeneration: UInt64?
    private var screenSwitchPermissionRequest: UUID?
    private var screenSwitchPermissionTimedOut = false
    private var captureAvailability = CaptureAvailabilityState()
    private var captureReadinessClock = CaptureReadinessClock()
    @Published public private(set) var captureAvailabilityNotice: String?
    @Published public private(set) var captureInputBlocked = false
    @Published private(set) var iPadPointerV2Supported = false
    @Published private(set) var iPadPointerV2Generation: UInt64 = 0
    private var captureTargetVideo = CaptureTargetVideoBuffer()
    private var captureTargetMirrorRevisionAtTap: UInt64 = 0
    private var captureTargetDecodeStarted = false
    private var captureTargetLastVideoSequence: UInt32?
    private var captureTargetH264ParameterSets: [Data]?
    private var captureTargetRecoveryToken: UUID?
    private var captureTargetRecoveryWork: [DispatchWorkItem] = []
    private struct CaptureTargetDecoderOwner: Equatable {
        let session: UUID
        let generation: UInt64, transaction: UInt64, owner: UInt64, epoch: UInt64, source: UInt64
        var decoder: UInt64
        let kind: CaptureTargetKind
        let mirrorEpoch: UInt64
    }
    // Protected by mirrorDecoderLock, including reads from the completed Metal callback.
    private var captureTargetDecoderOwner: CaptureTargetDecoderOwner?
    // Installed and invoked only by the main-thread presentation surface.
    var captureTargetRetireInput: (() -> Void)?
    #if targetEnvironment(simulator)
    var captureTargetScheduleForTesting: ((TimeInterval, @escaping () -> Void) -> Void)?
    var captureTargetDecodeForTesting: ((Data, UInt32, UInt64) -> Void)?
    #endif
    @Published public private(set) var mirrorControlState: MirrorControlState?
    @Published public private(set) var mirrorMonitorCatalogue: MirrorMonitorCatalogue?
    @Published public private(set) var mirrorMonitorSwitchPending=false
    @Published public private(set) var mirrorScreenPickerSupported=false
    private var currentMirrorCatalogue: MirrorMonitorCatalogue?
    private var mirrorCatalogueSource: (epoch:UInt64,source:UInt64)?
    private var lastMirrorCatalogueRevision:UInt64=0
    private var mirrorSwitchPending=false
    private var mirrorSwitchAttempt: UUID?
    private var mirrorSwitchDeadlineToken:UUID?
    private var mirrorSwitchAdvertised=false
    private struct MirrorTerminalSend {
        let attempt:UUID, nonce:UInt64, generation:UInt64, connection:NWConnection, payload:Data
        let catalogueReceivedAt:TimeInterval
        var written=false
    }
    private var mirrorTerminalSend:MirrorTerminalSend?
    private var nextMirrorTerminalNonce:UInt64=0
    private var mirrorCatalogueReceivedAt:TimeInterval=0
    @Published public private(set) var mirrorInputRevision: UInt64 = 0
    private struct MirrorDecoderOwner: Equatable {
        let connection: UInt64
        var decoder: UInt64
        let epoch: UInt64, source: UInt64
    }
    private let mirrorDecoderLock = NSLock()
    private var mirrorDecoderOwner: MirrorDecoderOwner?
    private var nextMirrorDecoder: UInt64 = 0x8000_0000_0000_0000
    private let networkQueueKey = DispatchSpecificKey<Bool>()
    private let networkQueue = DispatchQueue(label: "com.iPadCasting.network", qos: .userInteractive)
    // Connection control is confined to networkQueue. Published state never contains proof secrets.
    @Published private(set) var connectionSwitchState = ConnectionSwitchState()
    private var connectionSwitch = ConnectionSwitchState()
    private var committedConnectionRoute: ConnectionRoute = .unknown
    private var connectionAdvertisement: UInt16 = 0
    private var pairedControlGeneration: UInt64?
    private var wakeInfoGeneration: UInt64?
    private var trustedProofGeneration: UInt64?
    private var connectionProof: ConnectionProofContext?
    private var connectionUSBProbe: NWConnection?
    private var connectionUSBProbeFrame: Data?
    private var connectionUSBProbeDeadline: TimeInterval?
    private var connectionUSBProbeAttempted = false
    private var connectionUSBCandidate: NWConnection?
    @Published private(set) var dialedTailnet = false
    private var connectionSelectedEndpoint: NWEndpoint?
    private var castingPreflight: NWConnection?
    private var connectionSelectedCredential: TrustedHostCredential?
    @Published private(set) var retainedSwitchRoute: ConnectionRoute?
    private var switchPictureTarget: ConnectionRoute?
    private var switchDiagnosticStart: TimeInterval?
    private var wifiRollbackAttempt = 0
    private var connectionExpectedRetirement = false
    private var routeApprovedTransfers = Set<UUID>()
    private var connectionHandoffInProgress = false
    private var connectionOperation = UUID()
    private var connectionRollbackRetry: DispatchWorkItem?
    private var connectionLastInputFence = false
    private var connectionStatusTimer: DispatchSourceTimer?
    private var usbIdentity = USBSessionIdentityProof()
    private var usbReadinessPongWrittenGeneration: UInt64?
    private var usbIdentityDeadline: DispatchWorkItem?
    private var usbControlTLSUpgrade: USBControlTLSUpgrade?
    // Remember offers across in-process retries. Only proven TLS is saved in the credential.
    private var usbTLSAdvertisedHosts = Set<String>()
    private var connectionListenerCompletion: (() -> Void)?
    private var connectionListenerPreparationAt: TimeInterval?
    private var connectionVideo = CaptureTargetVideoBuffer()
    private var connectionVideoStarted = false
    private var connectionVideoInFlight: UInt32?
    private var connectionVideoPresentationRoot: UInt32?
    private var connectionVideoHasPresentedRoot = false
    private var connectionVideoNeedsIDR = false
    private var connectionCompleted: ConnectionSelectResult?
    private var connectionDisplayRequest: UInt32?
    private var connectionDisplayReady = false
    private var connectionReadyDisplay: DisplayReady?
    private var connectionDecoder: (network: UInt64, decoder: UInt64, domain: ConnectionFrameDomain)? // mirrorDecoderLock
    #if targetEnvironment(simulator)
    var connectionControlNowForTesting: (() -> TimeInterval)?
    var connectionListenerPortForTesting: UInt16?
    var connectionListenerReadyForTesting: (() -> Void)?
    var routePreflightForTesting: ((@escaping () -> Void) -> Void)?
    var usbIdentityCredentialLoadForTesting: (() -> TrustedHostCredential?)?
    var usbServerTLSIdentityForTesting: USBServerTLSIdentity?
    var connectionVideoReceivedAtForTesting: TimeInterval?
    #endif
    private lazy var controlChannelWriter = ControlChannelWriter(
        queue: networkQueue,
        sender: { [weak self] data, diagnostic, completion in
            guard let self else {
                completion(.posix(.ECANCELED))
                return
            }
            if self.capabilities.family == .pad {
                // Cast uses its Mirror ticket or Extend lifetime, independent of cursor ownership.
                let enabled = !self.remoteInputConnection ||
                    (self.remoteFeatures.accepted & 2 != 0 && self.cursorOwnerOnQueue == .hostActive)
                guard IPadTrackpadPolicy.permitsWrite(data, enabled: enabled) else { completion(nil); return }
            }
            guard self.castFilePacketIsCurrent(data),
                  self.remoteFilePacketIsCurrent(data, startingWrite: true),
                  self.remoteClipboardPacketIsCurrent(data, startingWrite: true) else { completion(.posix(.ECANCELED)); return }
            if self.captureAvailability.inputBlocked && (CaptureAvailabilityProtocol.isNewInputPacket(data) || self.isNewRemoteV2InputPacket(data)) {
                completion(nil); return
            }
            if self.mirrorControl.isLegacyVirtualInputSuspended,
               (data.count == TouchWireProtocol.packetSize && data.loadLittleEndian(UInt16.self, at: 0) == TouchWireProtocol.magic ||
                data.count >= WireProtocol.headerSize && MirrorInputKind(rawValue: data[5]) != nil),
               CaptureAvailabilityProtocol.isNewInputPacket(data) {
                completion(nil); return
            }
            if !self.remoteInputPacketIsCurrent(data) || !self.captureTargetPacketIsCurrent(data) || !self.connectionControlPacketIsCurrent(data) {
                completion(nil)
                return
            }
            guard self.admitWifiAuthenticationWrite(data) else {
                completion(.posix(.ECANCELED))
                self.handleStreamError("Unexpected authentication request stage."); return
            }
            #if targetEnvironment(simulator)
            if let controlSendForAudioTesting = self.controlSendForAudioTesting {
                controlSendForAudioTesting(data, completion)
                return
            }
            #endif
            let connection = self.activeControlConnection
            if let diagnostic {
                self.recordUsbTouchSendDiagnostic(
                    "[USB_TOUCH_SEND_ATTEMPT]",
                    diagnostic: diagnostic,
                    payloadLength: data.count,
                    error: nil)
            }
            guard let connection else {
                if let diagnostic {
                    self.recordUsbTouchSendDiagnostic(
                        "[USB_TOUCH_SEND_FAILURE]",
                        diagnostic: diagnostic,
                        payloadLength: data.count,
                        error: "no_active_control_connection")
                }
                completion(.posix(.ENOTCONN))
                return
            }
            let pointerWrite = self.capabilities.family == .phone && self.remoteInputConnection
                && data.count >= WireProtocol.headerSize && data.loadLittleEndian(UInt32.self, at: 0) == WireProtocol.magic
                && (data[5] == WireMessageType.remotePointer.rawValue || data[5] == WireMessageType.pointerInput.rawValue)
            let writeGeneration = self.connectionGeneration
            connection.send(
                content: data,
                completion: .contentProcessed { [weak self] error in
                    if pointerWrite, error == nil, let self, self.connectionGeneration == writeGeneration {
                        self.transportTelemetry.recordPhonePointer(sent: true)
                    }
                    if let diagnostic, let self {
                        self.recordUsbTouchSendDiagnostic(
                            error == nil
                                ? "[USB_TOUCH_SEND_SUCCESS]"
                                : "[USB_TOUCH_SEND_FAILURE]",
                            diagnostic: diagnostic,
                            payloadLength: data.count,
                            error: error.map { String(describing: $0) })
                    }
                    completion(error)
                })
        })
    private lazy var wireParser = WireParserQueueDomain(
        generation: connectionGeneration,
        queue: networkQueue,
        // Keep direction, size and prefix checks after a feature result timeout.
        // handleWireMessage drops them before any feature handler runs.
        allowsRemoteFiles: { [weak self] in
            self?.mayReceiveRemoteFiles == true || self?.remoteFeatures.discardLate(RemoteFeatureNegotiation.remoteFileFeature) == true
        },
        extendedCredit: { [weak self] in self?.remoteFeatures.extendedCredit == true },
        allowsSecureDesktop: { [weak self] in
            self?.remoteSecureDesktop.supported == true ||
                self?.remoteFeatures.discardLate(RemoteFeatureNegotiation.remoteSecureDesktopFeature) == true
        },
        allowsSasAvailability: { [weak self] in
            self?.remoteSecureDesktop.sasAvailabilitySupported == true ||
                self?.remoteFeatures.discardLate(RemoteFeatureNegotiation.remoteSasAvailabilityFeature) == true
        },
        allowsRemoteAudio: { [weak self] in
            self?.mayReceiveRemoteAudio == true || self?.remoteFeatures.discardLate(RemoteFeatureNegotiation.remoteAudioFeature) == true
        },
        allowsRemoteAVC: { [weak self] in
            self?.awaitingRemoteAVCConfig == true || self?.remoteFeatures.discardLate(RemoteFeatureNegotiation.videoSelection) == true
        },
        allowsRemoteTargets: { [weak self] in
            // A late offer/state must still pass full target decoding. Never create a picker here.
            self?.targetsNegotiated == true || self?.remoteFeatures.resultTimedOut == true
        },
        allowsRemoteClipboard: { [weak self] in
            guard let self else { return false }
            return self.remoteClipboardNegotiated || self.castingClipboardParserGeneration == self.connectionGeneration ||
                self.remoteFeatures.discardLate(Clipboard.features)
        })
    private var wireReceiveActiveGeneration: UInt64?
    #if targetEnvironment(simulator)
    private var testingSimulatedWifiSession = false
    private var testingInitialReceiveStarts = 0
    private var testingWriterBegins = 0
    private var testingClientHelloCount = 0
    private var testingPingAttempts = 0
    #endif
    private var wireAuthenticatedGeneration: UInt64? {
        didSet { if oldValue != wireAuthenticatedGeneration {
            refreshAutoAcceptPolicyOnQueue()
            mirrorControl.beginSession(wireAuthenticatedGeneration ?? 0, preservingUserStop: connectionHandoffInProgress)
            mirrorControl.setConnectionInputBlocked(connectionSwitch.inputBlocked)
            captureAvailability.begin(generation: wireAuthenticatedGeneration ?? 0)
            captureReadinessClock.setSuspended(false, at: connectionControlNow())
            decoder.resetCaptureOutputFence()
            wifiMediaReceiver.setCaptureSuspended(false)
            captureTargets.begin(generation: wireAuthenticatedGeneration ?? 0)
            captureTargetAdvertisementGeneration = nil
            screenSwitchPermissionRequest = nil
            screenSwitchPermissionTimedOut = false
            deferredSourceDisplay = nil
            captureTargetVideo.reset();captureTargetDecodeStarted=false
            captureTargetH264ParameterSets=nil
            cancelCaptureTargetRecoveryOnQueue()
            mirrorDecoderLock.lock();captureTargetDecoderOwner=nil;mirrorDecoderLock.unlock()
            currentMirrorCatalogue=nil;mirrorCatalogueSource=nil;lastMirrorCatalogueRevision=0
            mirrorSwitchAdvertised=false;mirrorSwitchPending=false
            mirrorSwitchAttempt=nil;mirrorSwitchDeadlineToken=nil
            mirrorTerminalSend=nil;mirrorCatalogueReceivedAt=0
            mirrorDecoderLock.lock(); mirrorDecoderOwner = nil; mirrorDecoderLock.unlock()
            publishMirrorStateOnQueue()
        } }
    }
    private var committedTransportGeneration: UInt64? {
        didSet { if oldValue != committedTransportGeneration { refreshAutoAcceptPolicyOnQueue(); resetAdaptiveMediaOnQueue() } }
    }
    private func adaptiveNow() -> TimeInterval {
        #if targetEnvironment(simulator)
        if let clock=adaptiveMediaClockForTesting { return clock() }
        #endif
        return CACurrentMediaTime()
    }
    #if targetEnvironment(simulator)
    var adaptiveMediaClockForTesting: (() -> TimeInterval)?
    #endif
    private var qualityProbe = AdaptiveMediaProbe()
    private var qualityBaselinePresented = false
    private var qualityBaselineDecoder: UInt64?
    private var qualityBaselineIDRs: Set<UInt32> = []
    private var qualitySession: AdaptiveMediaSession?
    private var sourceRollback: (request: CaptureTargetRequest, identity: AdaptiveMediaIdentity, firstFrame: UInt32, decoder: UInt64)?
    private var qualityProbeDeadline: DispatchWorkItem?
    private var qualityFeedbackTimer: DispatchSourceTimer?
    private var qualityFeedbackIdentity: AdaptiveMediaIdentity?
    private var qualityWindow = AdaptiveMediaWindow(started: 0)
    private var manualReconnectPresentation: (
        identity: AdaptiveMediaIdentity, decoder: UInt64, frame: UInt64, started: TimeInterval, at: TimeInterval
    )?
    private var manualReconnectHealthy = false
    private var qualityRttSeconds: TimeInterval = 0
    private var qualityConnectionID: ObjectIdentifier?
    private var qualityHostID: Data?
    private var qualityAutoOptIn = false
    private var qualityPolicyDirty = false
    private var castingPolicyRequest: (id: UInt32, revision: UInt32, expired: Bool)?
    private var retriedStalePolicy = false
    private var qualityOwnsPolicy = false
    private var remoteSettings = RemoteSettingsExchange()
    private let streamSettingsDefaults: UserDefaults
    @Published public private(set) var adaptiveQualityAvailable = false
    @Published public private(set) var autoQualityEnabled = false
    @Published public private(set) var savedAutoQualityEnabled = false
    @Published private(set) var adaptiveQualityBackoffActive = false
    @Published private(set) var legacyAutomaticBitrateUnavailable = false
    @Published public private(set) var adaptiveQualityUnavailableReason = "Auto quality requires a streaming connection."
    @Published public private(set) var effectiveQualitySummary: String?
    @Published public private(set) var adaptiveDesktopSize: CGSize?
    private var audioDiagnosticGeneration: UInt64?
    private var audioDiagnosticPublishedAt: TimeInterval = 0
    private var pendingTransportOffer: TransportOffer?
    private var activeVideoCodec: VideoDecoderCodec = .hevc
    private var wifiCommitGate = WifiCommitGate()
    private var usbSplitCommitGate = UsbSplitCommitGate()
    private var advertisedClientCapabilities: ClientCapabilities?
    private var negotiationFallbackToken: UInt64 = 0
    private lazy var wifiMediaReceiver = WifiMediaReceiver(
        networkQueue: networkQueue,
        currentDecoderGeneration: { [weak self] in self?.decoder.currentSessionGeneration },
        decoder: { [weak self] data, sequence, isIDR, receivedAt in
            guard let self,
                  self.committedTransportGeneration == self.connectionGeneration,
                  self.committedRealtimeMode == RealtimeTransportMode.wifiRTP else { return }
            guard self.adaptiveIncomingOnQueue(data, sequence: sequence, isIDR: isIDR, receivedAt: receivedAt, receiveUs: self.transportTelemetry.adaptiveReceiveDuration(sequence:sequence,generation:self.connectionGeneration)) else { return }
            self.captureAvailability.noteFrameReceived(sequence: sequence)
            if self.consumeConnectionVideoOnQueue(data, sequence: sequence, isIDR: isIDR,
                lengthPrefixed: true, receivedAt: receivedAt, domain: .rtp) { return }
            if self.captureTargetOwnsPresentation {
                self.recordVideoPayloadReceived(data.count, sequence: sequence)
                _=self.consumeCaptureTargetVideoOnQueue(data, sequence: sequence, isIDR: isIDR,
                    lengthPrefixed: true, receivedAt: receivedAt)
                return
            }
            guard self.mirrorControl.permitsVideoSequence(sequence) else { return }
            self.recordVideoPayloadReceived(data.count, sequence: sequence)
            guard self.admitCaptureContinuationOnQueue(sequence: sequence, decoder: self.decoder.currentSessionGeneration, isIDR: isIDR) else { return }
            self.submitVideoOnQueue(data, sequence: sequence, isIDR: isIDR,
                lengthPrefixed: true, receivedAt: receivedAt)
        },
        audioConsumer: { [weak self] data, sequence, timestamp, generation in
            guard let self, self.connectionGeneration == generation else { return }
            self.castingAudio?.playOpusData(
                data,
                sequence: sequence,
                timestamp: timestamp,
                generation: generation)
        },
        onProbeAuthenticated: { [weak self] generation, sessionID in
            self?.handleWifiProbeAuthenticated(
                generation: generation,
                sessionID: sessionID)
        },
        onCommittedFailure: { [weak self] generation, error in
            self?.handleWifiCommittedFailure(
                generation: generation,
                error: error)
        },
        framePacketObserver: {
            [weak self] generation, sequence, marker, isIDR, bytes, arrivalTime in
            guard let self else { return }
            self.transportTelemetry.recordWifiPacket(
                sequence: sequence,
                marker: marker,
                isIDR: isIDR,
                bytes: bytes,
                arrivalTime: arrivalTime,
                generation: generation)
        },
        timedOutcomeObserver: {
            [weak self] generation, outcome, observedAt in
            guard let self else { return }
            self.transportTelemetry.recordWifiReassembly(
                outcome: outcome,
                observedAt: observedAt,
                generation: generation)
            if generation == self.connectionGeneration, self.castingAdaptiveRoute == .wifiRTP, self.qualitySession != nil,
               case .expired = outcome {
                self.qualityWindow.drop(0)
                self.sendAdaptiveFeedbackOnQueue()
            }
        },
        securityDropObserver: { [weak self] counters in
            self?.transportTelemetry.recordWifiSecurityDrops(counters)
        },
        rttObserver: { [weak self] durationMs in
            guard let self else { return }
            self.transportTelemetry.recordRtt(durationMs: durationMs)
            self.qualityRttSeconds = durationMs/1000
            self.qualityWindow.recordRtt(us:AdaptiveMediaWindow.us(durationMs/1000),now:CACurrentMediaTime())
        },
        telemetryProvider: { [weak self] in
            guard let self else { return .zero }
            self.publishHudSnapshotIfDue()
            self.publishAudioDiagnosticsIfDue()
            let feedback = self.transportTelemetry.makeFeedback()
            return WifiFeedbackTelemetry(
                lastDecoded: feedback.1,
                lastPresented: feedback.0,
                jitterMs: 0,
                rttP95Ms: feedback.2,
                queueAgeP95Ms: feedback.4,
                decodeP95Ms: feedback.3)
        })
    private var usbLaneConnections: [UsbLaneKind: NWConnection] = [:]
    private lazy var usbLaneServer = UsbLaneServer(
        networkQueue: networkQueue,
        parametersProvider: { [weak self] in
            guard let self else { throw USBListenerError.identityUnavailable }
            return try self.buildUSBListenerParameters()
        },
        onBound: { [weak self] token, _, connection in
            guard let self else {
                connection.cancel()
                return
            }
            self.adoptUsbLane(token, connection: connection)
        },
        onFailure: { [weak self] error in
            guard let self else { return }
            // Aborting the split-lane listeners is queued. Ignore a retired USB listener's late failure.
            if self.connectionHandoffInProgress && (self.committedConnectionRoute != .usb || self.connection == nil) { return }
            self.handleStreamError(
                "USB media lane failed: \(error.localizedDescription)")
        })

    // Telemetry timer: fires 2× per second while streaming.
    private var telemetryTimer: DispatchSourceTimer?
    private var performanceFeedbackTimer: DispatchSourceTimer?
    private var performanceFeedbackSequence: UInt32 = 0
    private var adaptiveTelemetryTimer: DispatchSourceTimer?
    private var committedRealtimeMode: UInt8? {
        didSet { if oldValue != committedRealtimeMode {
            _ = realtimeModeClock.advance()
            captureAvailability.resetMediaDomain()
            wifiMediaReceiver.setCaptureSuspended(captureAvailability.wireSuspended)
            if oldValue != nil, committedRealtimeMode != nil, captureTargets.enabled {
                if captureAvailability.negotiated {
                    captureTargets.retireRoute(preserveAppliedSource: captureAvailability.negotiated)
                } else { captureTargets.retireRoute() }
                retireCaptureTargetDecoderOnQueue()
                mirrorControl.setCaptureTargetInputBlocked(true)
                refreshCaptureTargetsOnQueue();publishMirrorStateOnQueue()
            }
        } }
    }
    // Lock-protected epoch of committedRealtimeMode so main-thread closures never read the queue-owned value.
    private let realtimeModeClock = ConnectionGenerationClock()
    private var committedTransportAudioAvailable = false
    private var committedRealtimeSessionID: SessionID?
    private var wifiLegacyFallbackGeneration: UInt64?
    private var wifiLegacyFallbackRequestGeneration: UInt64?
    // Main can invalidate a queued publication before the network queue sees a lifecycle change.
    private let healthRevision = ConnectionGenerationClock()
    private var healthEpoch: UInt64 = 0
    @Published private var publishedHealth = (generation: UInt64(0), revision: UInt64(0), snapshot: ConnectionHealthSnapshot())
    var connectionHealth: ConnectionHealthSnapshot {
        guard publishedHealth.generation == connectionGenerationClock.current,
              publishedHealth.revision == healthRevision.current else { return ConnectionHealthSnapshot() }
        return publishedHealth.snapshot
    }
    private var health = ConnectionHealth()
    private var healthAt: TimeInterval = 0
    private var healthPresented = false
    private var healthPause = false {
        didSet { if healthPause { transportTelemetry.resetHealthSource() } }
    }
    private var healthAVC: (rate: UInt32, fps: Double, lowestMbps: Double)?
    private var healthUdpLoss = 0, healthPendingLoss = 0
    private var healthVerdict = HealthVerdict.waiting
    private var healthRtt: (at: TimeInterval, ms: Double)?
    private let transportTelemetry = TransportTelemetry()
    private var videoPayloadCounter = VideoPayloadCounter()
    private var videoRxSampler = VideoPayloadRateSampler()
    private var clientDebugLoggingEnabled = false
    private var lastHudSnapshotPublishedAt: TimeInterval = 0
    private var lastClientPingSentAt: TimeInterval = 0
    private var nextClientPingNonce: UInt64 = 1
    private var lastUploadPingSentAt: TimeInterval = 0
    private enum ClientPingPurpose { case telemetry, upload, usbLegacyPcmFreshFence, usbCandidateLiveness }
    private struct PendingClientPing {
        let sentAt: TimeInterval
        let purpose: ClientPingPurpose
        let generation: UInt64
        let connectionID: ObjectIdentifier
    }
    private var pendingClientPings: [UInt64: PendingClientPing] = [:]
    private var usbLegacyPcmFreshFenceNonce: UInt64?
    private var usbLegacyPcmFreshFenceGeneration: UInt64?
    private var legacyUsbPlaybackEnabledGeneration: UInt64?
    private var activeDisplayCapabilities: DisplayCapabilities?
    private var desiredPipelineMode: PipelineMode = .office
    private var committedPipelineMode = CommittedPipelineModeState()
    private var activeDisplayPreference = DisplayPreference.defaultValue
    private var displayRequestGate = DisplayRequestGate()
    private var pendingDisplayPreference: DisplayPreference?
    private var latestDisplayPreference: DisplayPreference?
    private var observedInterfaceOrientation: ClientDisplayOrientation?
    private var orientationDebounceWorkItem: DispatchWorkItem?
    private struct DisplayRotationDiagnostic {
        let request: DisplayConfigurationRequest
        let chainID: UInt32
        let transport: ActiveTransportKind
        let startedAt: TimeInterval
        var sentAt: TimeInterval?
        var readyAt: TimeInterval?
        var presentedAt: TimeInterval?
    }
    private var usbRotationRecovery: (request: UInt32, display: DisplayReady, ack: TimeInterval)?
    private var displayRotationDiagnostic: DisplayRotationDiagnostic?
    private var displayRotationChainID: UInt32?
    #if targetEnvironment(simulator)
    var displayRotationDiagnosticSinkForTesting: ((String) -> Void)?
    var usbRotationScheduleForTesting: ((TimeInterval, @escaping () -> Void) -> Void)?
    #endif
    private static let usbTouchMoveDiagnosticInterval: TimeInterval = 0.25
    private var usbTouchDiagnosticSequence: UInt64 = 0
    private var lastUsbTouchMoveDiagnosticAt: TimeInterval = 0
    private static let wifiBackgroundDisconnectGrace =
        WifiLifecyclePolicy.backgroundGrace
    private var pendingUsbForegroundDecoderRearmGeneration: UInt64?

    #if targetEnvironment(simulator)
    private var testingVideoFeedbackCount = 0
    var videoFeedbackCountForTesting: Int { testingVideoFeedbackCount }
    #endif

    public let role: RemoteSlotRole
    private var castingAudio: AudioManager? { role == .primary ? AudioManager.shared : nil }
    private var secondaryRetryEndpoint: NWEndpoint?
    // Keep the user's dial across setup failures without persisting an unverified PC.
    private let primaryRetryLock = NSLock()
    private var primaryRetryValue: NWEndpoint?
    private var primaryRetryEndpoint: NWEndpoint? {
        get { primaryRetryLock.lock(); defer { primaryRetryLock.unlock() }; return primaryRetryValue }
        set { primaryRetryLock.lock(); primaryRetryValue = newValue; primaryRetryLock.unlock() }
    }

    let capabilities: ClientDeviceCapabilities
    @Published private(set) var admissionError: RemoteAdmissionRejection?
    private static let phoneResumeKey = "ScreenCasting.phone.remoteResume.v1"
    #if targetEnvironment(simulator)
    var usbListenerFactoryForTesting: (() -> Void)?
    var dialForTesting: ((NWEndpoint, String?) -> Void)?
    var scheduleConnectionWorkForTesting: ((TimeInterval, DispatchWorkItem) -> Void)?
    var wifiSocketForTesting: (start: (NWConnection, String?) -> Void, cancel: (NWConnection) -> Void)?
    private(set) var verifyWifiFingerprintForTesting: ((String, (Bool) -> Void) -> Void)?
    var phoneResumeCandidateForTesting: ((NWEndpoint) -> Void)?
    var remoteAVCProbeForTesting: (() -> Bool)?
    #endif

    public convenience init(userDefaults: UserDefaults = .standard, receivedFilesDirectory: URL? = nil,
                            role: RemoteSlotRole = .primary) {
        self.init(userDefaults: userDefaults, receivedFilesDirectory: receivedFilesDirectory,
                  role: role, capabilities: .init(family: .pad))
    }

    init(userDefaults: UserDefaults = .standard, receivedFilesDirectory: URL? = nil,
                role: RemoteSlotRole = .primary, capabilities: ClientDeviceCapabilities) {
        self.capabilities = capabilities
        remoteFeatures = RemoteFeatureNegotiation(requestedFeatures: capabilities.remoteInputFeatureMask | RemoteFeatureNegotiation.remoteVideoStandby)
        self.role = role
        streamSettingsDefaults = userDefaults
        trustedHostCleanup = userDefaults.dictionary(forKey: Self.trustedHostCleanupKey) as? [String: Bool] ?? [:]
        remoteClipboardEnabled = userDefaults.bool(forKey: Clipboard.preferenceKey)
        automaticClipboardSending = Self.automaticClipboardPreference(in: userDefaults)
        retainedTransferRoot = receivedFilesDirectory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ScreenCasting Transfers")
        networkQueue.setSpecific(key: networkQueueKey, value: true)
        clientDebugLoggingEnabled = ClientDebugLoggingPreference.load(
            defaults: userDefaults)
        ClientStreamSettingsStore.migrateCastingBitrate(defaults: userDefaults)
        ClientStreamSettingsStore.migrateRemoteBitrate(defaults: userDefaults)
        let desired = ClientStreamSettingsStore.load(defaults: userDefaults)
        clientSettingsState = ClientSettingsStateModel(desired: desired)
        desiredBitrateMbps = desired.bitrateMbps
        desiredAudioEnabled = desired.audioEnabled
        desiredAdaptiveBitrateEnabled = desired.adaptiveBitrateEnabled
        reconnectEnabled = role == .primary && RecentWifiResumeStore.consumeIfValid(defaults: userDefaults)
        print(
            "[IPAD][APP_LIFECYCLE] state=relaunch_resume " +
            "intent=\(reconnectEnabled ? "accepted" : "expired_or_absent")")
        let savedDisplayPreference = DisplayPreferenceStore.load()
        displayPreference = savedDisplayPreference
        activeDisplayPreference = savedDisplayPreference
        decoder.diagnosticSink = { [weak self] line in
            self?.recordDiagnosticLine(line)
        }
        decoder.onDecodeLatency = {
            [weak self] sequence, generation, decodeStartedAt, latencyMs in
            guard let self, self.decoder.currentSessionGeneration == generation else { return }
            self.transportTelemetry.recordDecodeCallback(
                sequence: sequence,
                generation: self.telemetryGeneration(forDecoder: generation),
                decodeStartedAt: decodeStartedAt,
                durationMs: latencyMs)
        }
        decoder.onAdaptiveDecoded = { [weak self] sequence, generation, queueUs, decodeUs in
            self?.networkQueue.async { [weak self] in
                guard let self, self.decoder.currentSessionGeneration == generation,
                      let frame = self.adaptiveFrameOnQueue(sequence) else { return }
                self.qualityWindow.decoded(frame:frame,queueUs:queueUs,decodeUs:decodeUs)
                if self.qualityWindow.hasPressureSpike { self.sendAdaptiveFeedbackOnQueue() }
            }
        }
        decoder.onDecodeCompleted = {
            [weak self] sequence, generation, succeeded in
            guard let self else { return }
            self.networkQueue.async {
                if self.remoteFeatures.selectedAVC, self.decoder.currentSessionGeneration != generation { return }
                if succeeded, self.focusMediaBinding != nil, !self.focusSawDecode,
                   self.focusDecoder == generation, self.decoder.currentSessionGeneration == generation {
                    self.focusSawDecode = true
                    self.publishFocusStageOnQueue(.decoded)
                }
                let networkGeneration = self.telemetryGeneration(forDecoder: generation)
                guard networkGeneration & 0x8000_0000_0000_0000 == 0 else { return }
                if succeeded {
                    self.observeCaptureContinuationOnQueue(sequence: sequence, decoder: generation, decoded: true, presented: false)
                }
                self.adaptiveDecodeCompletedOnQueue(sequence: sequence, decoder: generation, succeeded: succeeded)
                self.wifiMediaReceiver.decoderDidComplete(
                    sequence: sequence,
                    generation: networkGeneration,
                    succeeded: succeeded,
                    decoderGeneration: generation)
                if succeeded, let owner = self.currentConnectionDecoder, owner.decoder == generation,
                   owner.network == self.connectionGeneration, self.connectionVideoInFlight == sequence {
                    self.connectionVideoInFlight = nil
                    self.drainConnectionVideoOnQueue()
                }
            }
        }
        decoder.onPhoneDecodeWait = { [weak self] ms in self?.transportTelemetry.recordPhoneDecodeWait(ms) }
        decoder.onDropReason = { [weak self] sequence, generation, reason in
            guard let self else { return }
            let connection = self.telemetryGeneration(forDecoder: generation)
            self.remoteVideoTiming.discard(sequence: sequence, generation: generation)
            self.transportTelemetry.recordDropped(sequence: sequence, reason: reason.rawValue, generation: connection)
            let failed = reason == .decodeFailed || reason == .expired ? self.securePresentation : nil
            self.networkQueue.async { [weak self] in
                guard let self else { return }
                if let failed, failed.matches(connection: connection, revision: self.remoteSecureDesktop.revision,
                                              sequence: sequence, decoder: generation) {
                    self.repairSecurePresentationOnQueue(failed)
                }
                self.connectionVideoDroppedOnQueue(sequence: sequence, decoder: generation)
            }
        }
        decoder.onMailboxAge = { [weak self] sequence, ageMs in
            self?.transportTelemetry.recordMailboxAge(sequence: sequence, ageMs: ageMs)
        }
        decoder.onPhoneRecovery = { [weak self] generation, reason in
            let started = ProcessInfo.processInfo.systemUptime
            self?.networkQueue.async { [weak self] in
                guard let self, self.decoder.currentSessionGeneration == generation,
                      self.lastPhoneIDRArrival.map({ $0 < started }) ?? true else { return }
                self.beginPhoneRecoveryOnQueue(reason: String(describing: reason), started: started)
            }
        }
        decoder.onRecoveryNeeded = { [weak self] in
            guard let self else { return }
            let generation = self.connectionGeneration
            self.networkQueue.async {
                guard self.connectionGeneration == generation, self.wireAuthenticatedGeneration == generation, !self.captureAvailability.wireSuspended else { return }
                // The sequence-bearing drop callback owns recovery during handoff and its drain.
                if self.currentConnectionDecoder?.network == self.connectionGeneration,
                   self.connectionVideoStarted && (self.connectionHandoffInProgress || self.connectionVideoDraining) { return }
                if self.captureTargets.applied != nil {
                    self.recoverCaptureTargetDecodeRootOnQueue()
                } else {
                    self.requestVideoRecoveryOnQueue()
                }
            }
        }
        for pin in trustedHostCleanup.keys { RemoteWakeAttempts.shared.beginCleanup(pin) }
        if let pcConfirmed = trustedHostCleanup.values.first {
            trustedHostForgetOutcome = .cleanupIncomplete(pcConfirmed: pcConfirmed)
        }
        // A parked slot may have no view. Observe the opt-out at its source and
        // remember the edge even if the preference is switched back on immediately.
        securePreferenceObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: userDefaults, queue: nil
        ) { [weak self] _ in
            guard let self, !self.remoteSecureDesktopEnabled else { return }
            self.remoteSecureControlIntent = false
            self.networkQueue.async { [weak self] in self?.disableSecureControlOnQueue() }
        }
        refreshReceivedFiles()
    }

    // MARK: - Public API

    deinit {
        if let securePreferenceObserver { NotificationCenter.default.removeObserver(securePreferenceObserver) }
        secureControlWait?.cancel()
        pendingTrustedHostForget?.timeout.cancel()
        remoteClipboardTimer?.cancel()
        connectionStatusTimer?.cancel()
        qualityFeedbackTimer?.cancel()
        connectionProof?.erase()
        usbIdentityDeadline?.cancel()
        usbControlTLSUpgrade?.removeRegistration()
    }

    public func setDesiredPipelineMode(_ mode: PipelineMode) {
        guard capabilities.allowsCasting else { return }
        networkQueue.async { [weak self] in
            guard let self else { return }
            self.desiredPipelineMode = mode
            self.committedPipelineMode.request(mode)
            if !self.remoteInputConnection, self.qualitySession?.current != nil {
                self.qualityPolicyDirty=true; self.sendAdaptivePolicyOnQueue(auto:self.qualityAutoOptIn); return
            }
            guard self.wireAuthenticatedGeneration ==
                    self.connectionGeneration else { return }
            self.sendDesiredPipelineMode(reason: "user_preference")
        }
    }

    /// Connect to the Windows host over TLS using an NWEndpoint directly (e.g. from Bonjour discovery).
    /// - Parameter endpoint: The resolved NWEndpoint (service endpoint or hostPort)
    public func connect(to endpoint: NWEndpoint) {
        guard capabilities.allowsCasting else { connect(remote: .discovered(serviceType: nil, resolved: nil)); return }
        guard role.permits(endpoint) else { return }
        networkQueue.async { [weak self] in
            guard let self else { return }
            self.beginDialOnQueue(endpoint, intent: nil)
        }
    }

    private func rejectAdmission(_ error: RemoteAdmissionRejection) {
        DispatchQueue.main.async { self.admissionError = error }
    }

    private var phoneResumeRecord: [String: String]? {
        streamSettingsDefaults.dictionary(forKey: Self.phoneResumeKey) as? [String: String]
    }

    private var currentResumeContext: RemoteIntent.ResumeContext? {
        guard let fingerprint = phoneResumeRecord?["fingerprint"] else { return nil }
        return .init(generation: connectionGeneration, fingerprint: fingerprint)
    }

    private func admittedEndpoint(_ intent: RemoteIntent) -> NWEndpoint? {
        dispatchPrecondition(condition: .onQueue(networkQueue))
        guard role == .primary || capabilities.allowsSecondPC else { rejectAdmission(.pairSelection); return nil }
        let current: RemoteIntent.ResumeContext?
        if case .resume = intent { current = currentResumeContext } else { current = nil }
        switch RemoteSessionPolicy.admit(intent, for: capabilities, current: current) {
        case .failure(let reason):
            rejectAdmission(reason)
            return nil
        case .success(let address):
            guard let endpoint = RemoteSessionPolicy.endpoint(for: address, intent: intent) else {
                rejectAdmission(.unresolvedService)
                return nil
            }
            return endpoint
        }
    }

    func connect(remote intent: RemoteIntent) {
        networkQueue.async {
            guard let endpoint = self.admittedEndpoint(intent) else { return }
            if case .resume = intent, !self.capabilities.allowsCasting,
               self.phoneResumeRecord?["host"] != WifiReconnectTargetPolicy.target(from: endpoint)?.host {
                self.rejectAdmission(.staleResume)
                return
            }
            self.beginDialOnQueue(endpoint, intent: intent)
        }
    }

    func chooseRemoteTarget(_ intent: RemoteIntent?, ifCurrent peer: DashboardPeer? = nil) {
        networkQueue.async { [weak self] in
            guard let self, Self.targetPickerEnabled, self.capabilities.family == .pad,
                  self.role == .primary, self.focusTransport == nil, self.isForegroundActive,
                  self.transportState == .idle || self.isDisconnectedOnQueue else { return }
            if let peer, !self.matchesDashboardPeer(peer) { return }
            let endpoint: NWEndpoint?
            if let intent { endpoint = self.admittedEndpoint(intent) }
            else { endpoint = self.loadWifiReconnectEndpoint() }
            guard let endpoint, RemoteSessionPolicy.isRemoteControl(endpoint: endpoint),
                  let pin = self.trustedHostFingerprintStore.load(endpoint: endpoint),
                  self.trustedCredentialStore.load(fingerprint: pin) != nil else {
                DispatchQueue.main.async { self.targetNotice = "Verify and pair this PC before choosing a screen." }
                return
            }
            self.beginDialOnQueue(endpoint, intent: intent, targetPin: pin)
        }
    }

    private func beginDialOnQueue(_ endpoint: NWEndpoint, intent: RemoteIntent?, targetPin: String? = nil) {
        guard role.permits(endpoint), transportState == .idle || isDisconnectedOnQueue,
              self.pendingTrustedHostForget == nil,
              !self.wifiTargetHasPendingCleanup(endpoint) else { return }
        self.remoteSecureControlIntent = false
        secureRetries.resetWinlogon()
        if self.role == .secondaryRemote {
            self.secondaryRetryEndpoint = endpoint
        } else if capabilities.allowsCasting && !connectionHandoffInProgress {
            primaryRetryEndpoint = targetPin == nil ? endpoint : nil
        }
        resetReconnectAttempts()
        var fingerprint: String?
        if case .some(.resume(_, _, let saved)) = intent { fingerprint = saved.fingerprint }
        let kind: ConnectionJournal.EndpointKind
        switch intent {
        case .recent?: kind = .recent
        case .discovered?: kind = .bonjour
        case .resume?: kind = .persistedTarget
        default: kind = .manual
        }
        self.connectOnQueue(to: endpoint, expectedFingerprint: targetPin ?? fingerprint, intent: intent,
                            journalKind: kind, target: targetPin != nil)
    }

    /// A pinned dial takes precedence over the saved PC until Stop.
    public var hasReconnectTarget: Bool {
        capabilities.allowsCasting ? dashboardReconnectTarget?.endpoint != nil : phoneResumeRecord != nil
    }

    var dashboardSavedPeer: DashboardPeer? {
        if capabilities.allowsCasting {
            guard let endpoint = dashboardReconnectTarget?.endpoint else { return nil }
            return DashboardPeer(endpoint: endpoint, pin: trustedHostFingerprintStore.load(endpoint: endpoint))
        }
        guard let record = phoneResumeRecord, let host = record["host"], let pin = record["fingerprint"],
              let endpoint = DashboardPeer.endpoint(host, port: Self.remoteControlPort) else { return nil }
        return DashboardPeer(endpoint: endpoint, pin: pin)
    }

    var dashboardReconnectTarget: WifiReconnectTarget? {
        wifiReconnectTarget(automatic: false)
    }

    private func wifiReconnectTarget(automatic: Bool) -> WifiReconnectTarget? {
        guard let dial = primaryRetryEndpoint else { return savedWifiReconnectTarget }
        return WifiReconnectTargetSelection.retry(WifiReconnectTargetPolicy.target(from: dial),
            pinned: trustedHostFingerprintStore.load(endpoint: dial) != nil,
            automatic: automatic, saved: savedWifiReconnectTarget)
    }

    private var savedWifiReconnectTarget: WifiReconnectTarget? {
        guard role == .primary else { return nil }
        return WifiReconnectTargetSelection.preferred(
            structured: WifiReconnectTargetStore.load(defaults: streamSettingsDefaults),
            legacyHost: streamSettingsDefaults.string(forKey: Self.lastKnownHostKey))
    }

    func updateDiscoveredWifiEndpoints(_ endpoints: [NWEndpoint]) {
        guard role == .primary else { return }
        guard capabilities.allowsCasting else { return }
        networkQueue.async { [weak self] in self?.discoveredWifiEndpoints = endpoints }
    }

    /// One-tap Reconnect uses the PC shown on the dashboard.
    public func reconnectLastPC() { reconnectSavedPeer(nil) }

    func reconnectLastPC(ifCurrent peer: DashboardPeer) { reconnectSavedPeer(peer) }

    private func matchesDashboardPeer(_ peer: DashboardPeer) -> Bool {
        guard dashboardSavedPeer == peer else { return false }
        let pinned = trustedHostFingerprintStore.load(endpoint: peer.endpoint)
        return pinned == peer.pin || (!capabilities.allowsCasting && pinned == nil)
    }

    private func reconnectSavedPeer(_ peer: DashboardPeer?) {
        networkQueue.async { [weak self] in
            guard let self else { return }
            if let peer, !self.matchesDashboardPeer(peer) { return }
            if self.capabilities.allowsCasting { self.resetReconnectAttempts() }
            self.connectSavedWifiOnQueue(explicit: true)
        }
    }

    private func resetReconnectAttempts() {
        triedWifiReconnectTargets.removeAll()
        fullCastingCycle = false
        reconnectAttempt = 0
        busyRetryCount = 0
        busyRetryDelay = nil
        publishAutoReconnectAttempt(0)
    }

    private func publishAutoReconnectAttempt(_ attempt: Int) {
        DispatchQueue.main.async { self.autoReconnectAttempt = attempt }
    }

    private func connectOnQueue(to endpoint: NWEndpoint, expectedFingerprint: String? = nil, intent: RemoteIntent? = nil,
                                journalKind: ConnectionJournal.EndpointKind = .persistedTarget, target: Bool = false,
                                savedCastingLimit: TimeInterval? = nil) {
        guard !target || capabilities.family == .pad else { return }
        if intent != nil || !capabilities.allowsCasting {
            guard admittedEndpoint(intent ?? .discovered(serviceType: nil, resolved: nil)) == endpoint else { return }
            DispatchQueue.main.async { self.admissionError = nil }
        }
        guard role.permits(endpoint) else { return }
        dispatchPrecondition(condition: .onQueue(networkQueue))
        if let expectedFingerprint, trustedHostCleanup[expectedFingerprint] != nil { return }
        guard !wifiTargetHasPendingCleanup(endpoint) else { return }
        let rollingBack = connectionSwitch.pending?.rollingBack == true
        guard !rollingBack || connectionSwitch.pending?.rollbackRoute == .wifi && endpoint == connectionSelectedEndpoint else { return }
        guard transportState == .idle || isDisconnectedOnQueue else { return }
        reconnectEnabled = !connectionHandoffInProgress && !target
        busyRetryDelay = nil
        committedConnectionRoute = .wifi
        pairedControlGeneration = nil; trustedProofGeneration = nil; connectionAdvertisement = 0
        usbIdentity = USBSessionIdentityProof(); usbReadinessPongWrittenGeneration = nil
        usbIdentityDeadline?.cancel(); usbIdentityDeadline = nil
        if !connectionHandoffInProgress { resetConnectionControlOnQueue() }
        connectionSelectedEndpoint = endpoint
        expectedWifiReconnectFingerprint = expectedFingerprint

        wifiLifecycleTransitionGeneration = nil
        wifiWaitingOwner = nil
        _ = advanceConnectionGeneration()
        resetAutoAcceptOnQueue()
        advanceReceivedRevisionOnQueue()
        resetPointerSessionOnQueue()
        #if targetEnvironment(simulator)
        testingSimulatedWifiSession = false
        #endif
        // Settings generations are scoped to the Host credential/session.
        // After Forget Host (or a fresh pairing), the Host may legitimately
        // start again at generation zero; retaining the old value would cause
        // the client to discard the authoritative state and send stale writes.
        clientSettingsState.resetHostGeneration()
        settingsReconciliationGate.reset()
        settingsSyncPolicy.reset()
        let isRemoteControl = RemoteSessionPolicy.isRemoteControl(endpoint: endpoint)
        remoteInputConnection = isRemoteControl
        journal(.dial(endpoint, kind: journalKind))
        resetRemoteInputOnQueue()
        if target {
            beginTargetOnQueue(endpoint: endpoint)
        } else {
            remoteUdpRequested = isRemoteControl && remoteUDPPreferred(hostID: nil)
        }

        DispatchQueue.main.async {
            self.dialedTailnet = WifiReconnectTargetPolicy.isTailnet(endpoint)
            self.isRemoteControlSession = isRemoteControl
            self.settingsGeneration = 0
            self.settingsApplyStatus = ""
            self.hostIdentityCode = nil
        }
        verifiedHostFingerprint = nil
        verifiedHostIdentityCode = nil
        hostIdentityConfirmationRequired = false
        hostIdentityConfirmed = false
        wifiAuthentication = WifiAuthenticationState()
        reconnectWorkItem?.cancel()
        resetDisplaySession()
        #if targetEnvironment(simulator)
        if let dialForTesting {
            setState(.connecting)
            dialForTesting(endpoint, expectedFingerprint)
            return
        }
        #endif
        let parameters = buildTLSParameters(for: endpoint, expectedFingerprint: expectedFingerprint)
        let newConnection = makeWifiConnection(to: endpoint, using: parameters)
        connection = newConnection
        if connectionHandoffInProgress { logSwitch(.dial, route: .wifi) }

        setupStateHandler(for: newConnection)
        setState(.connecting)
        if !connectionHandoffInProgress { print("[IPAD][TCP_CONNECT] transport=wifi generation=\(connectionGeneration)") }
        connectionTimeoutWorkItem?.cancel()
        let generation = connectionGeneration
        let limit = savedCastingLimit ?? 8
        let timeout = DispatchWorkItem { [weak self] in
            guard let self, self.connectionGeneration == generation, self.transportState == .connecting else { return }
            if self.targetOnQueue != nil {
                if self.wireAuthenticatedGeneration != generation { self.expireTarget(generation) }
                return
            }
            self.journal(.failure("setup_timeout", limit == 2.5 ? "tcp_tls_deadline_2.5s" : "tcp_tls_deadline_8s"))
            if self.connectionHandoffInProgress {
                if self.connectionSwitch.pending?.rollingBack == true { self.recoverConnectionControlOnQueue(.connectionLost) }
                else { self.recoverConnectionControlOnQueue(.peerTimeout) }
                return
            }
            print("[IPAD][TIMEOUT] stage=TCP/TLS timeout=\(limit)s")
            if limit == 2.5, let expectedFingerprint, self.isForegroundActive, self.reconnectEnabled,
               self.activeTransportKind != .usb, !self.usbListenerExplicitlyStarted,
               self.pendingTrustedHostForget == nil, !self.connectionSwitch.offersReconnect,
               let saved = self.loadWifiReconnectEndpoint(automatic: true),
               self.trustedHostFingerprintStore.load(endpoint: saved) == expectedFingerprint {
                // Retire only the uncommitted dial. Keep the published state connecting.
                self.connection?.stateUpdateHandler = nil
                self.cancelWifiSetup()
                self.connection = nil
                self.transportState = .idle
                self.connectSavedWifiOnQueue(continuing: expectedFingerprint)
                if self.connectionGeneration != generation { return }
                self.setState(.disconnected(reason: "Timed out connecting to Windows host."))
                self.scheduleAutoReconnect()
                return
            }
            self.cancelWifiSetup()
            self.setState(.disconnected(reason: "Timed out connecting to Windows host."))
        }
        connectionTimeoutWorkItem = timeout
        scheduleConnectionWork(after: limit, execute: timeout)
        #if targetEnvironment(simulator)
        if let socket = wifiSocketForTesting { socket.start(newConnection, expectedFingerprint); return }
        #endif
        connection?.start(queue: networkQueue)
    }

    private func cancelWifiSetup() {
        #if targetEnvironment(simulator)
        if let socket = wifiSocketForTesting, let connection { socket.cancel(connection); return }
        #endif
        connection?.cancel()
    }

    private func scheduleConnectionWork(after delay: TimeInterval, execute work: DispatchWorkItem) {
        #if targetEnvironment(simulator)
        if let schedule = scheduleConnectionWorkForTesting { schedule(delay, work); return }
        #endif
        networkQueue.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// Port of the remote control service (ScreenCastingRemoteHost) — same protocol, the PC's real screen.
    public static let remoteControlPort: UInt16 = 27020

    /// Connect to the Windows host over TLS using host String IP & port.
    /// - Parameters:
    ///   - host: Host IP or mDNS hostname (e.g. "192.168.1.10" or "my-pc.local")
    ///   - port: TCP port the Windows NetworkManager listens on (default 27015)
    public func connect(to host: String, port: UInt16 = 27015) {
        guard capabilities.allowsCasting else {
            if port == Self.remoteControlPort { connect(remote: .discovered(serviceType: nil, resolved: nil)) }
            else { connect(remote: .manual(.init(host: host, port: port))) }
            return
        }
        guard let port = NWEndpoint.Port(rawValue: port) else { return }
        let endpoint = NWEndpoint.hostPort(
            host: RemoteHostAddress.networkHost(host),
            port: port
        )
        connect(to: endpoint)
    }

    public func applicationDidBecomeActive() {
        _ = healthRevision.advance()
        setMirrorInputForeground(true)
        networkQueue.async { [weak self] in
            guard let self else { return }
            self.journal(.appState("foreground"))
            let diagnosticForegroundBefore = self.isForegroundActive
            self.recordAppAudioLifecycleDiagnostic(event: "did_become_active", phase: "received", foregroundBefore: diagnosticForegroundBefore)
            defer { self.recordAppAudioLifecycleDiagnostic(event: "did_become_active", phase: "applied", foregroundBefore: diagnosticForegroundBefore) }
            let wasForegroundActive = self.isForegroundActive
            self.isForegroundActive = true
            self.resetHealth()
            self.remoteBackgrounded = false
            self.requestSecureControlIfEligibleOnQueue()
            self.refreshClipboardOnQueue()
            self.updateRemoteAudioSuspensionOnQueue()
            self.remoteFileBackgrounded = false
            self.publishRemoteFileAccessOnQueue()
            if !wasForegroundActive,
               self.connection != nil,
               self.transportState == .streaming,
               self.wireAuthenticatedGeneration == self.connectionGeneration,
               self.committedTransportGeneration == self.connectionGeneration {
                self.transportTelemetry.beginFreshFrameRate(
                    generation: self.connectionGeneration, at: self.performanceFeedbackTime())
            }
            let inactiveGeneration = self.wifiLifecycleTransitionGeneration
            self.wifiLifecycleTransitionGeneration = nil
            if self.connectionSwitch.pending != nil {
                self.connectionStatusTickOnQueue()
                return
            }
            if inactiveGeneration == self.connectionGeneration,
               self.wifiBackgroundDisconnectWorkItem == nil,
               self.isCurrentCommittedWifiRtpStreamingSessionOnQueue(),
               let currentConnection = self.connection,
               !self.isWifiConnectionReadyOnQueue(
                   currentConnection, generation: self.connectionGeneration) {
                self.recordWifiLifecycleDiagnostic(
                    "generation=\(self.connectionGeneration) event=foreground " +
                    "action=terminal_fallback reason=inactive_without_grace")
                self.handleStreamError(
                    "Wi-Fi connection remained unavailable after inactive transition.")
                return
            }
            if self.isCurrentCommittedWifiRtpStreamingSessionOnQueue(),
               self.wifiBackgroundDisconnectWorkItem != nil,
               let currentConnection = self.connection,
               !self.isWifiConnectionReadyOnQueue(
                   currentConnection, generation: self.connectionGeneration) {
                self.recordWifiLifecycleDiagnostic(
                    "generation=\(self.connectionGeneration) event=foreground " +
                    "nw_state=waiting action=defer_same_session_resume")
                return
            }
            self.wifiBackgroundDisconnectWorkItem?.cancel()
            self.wifiBackgroundDisconnectWorkItem = nil
            if self.role == .primary { RecentWifiResumeStore.clear(defaults: self.streamSettingsDefaults) }

            if let generation = self.consumeUsbForegroundDecoderRearmIfEligibleOnQueue() {
                self.recordUsbLifecycleDiagnostic(
                    "[USB_MEDIA_RECOVERY] generation=\(generation) " +
                    "action=decoder_invalidate_begin")
                self.decoder.invalidate(waitForCompletion: false)
                guard self.isCurrentCommittedUsbStreamingSessionOnQueue(
                    generation: generation) else {
                    self.recordUsbLifecycleDiagnostic(
                        "[USB_MEDIA_RECOVERY] scheduled_generation=\(generation) " +
                        "current_generation=\(self.connectionGeneration) action=skip_stale")
                    return
                }
                self.armLegacyUsbPcmFreshFence(generation: generation)
                self.beginOwnedDecoderSession(networkGeneration: generation)
                self.sendVideoFeedback()
                self.recordUsbLifecycleDiagnostic(
                    "[USB_MEDIA_RECOVERY] generation=\(generation) " +
                    "action=decoder_rearmed recovery_requested=true")
                return
            }

            if !wasForegroundActive,
               self.usbLegacyPcmFreshFenceGeneration == self.connectionGeneration,
               self.isCurrentCommittedUsbStreamingSessionOnQueue() {
                self.armLegacyUsbPcmFreshFence(generation: self.connectionGeneration)
            }

            if !wasForegroundActive,
               self.isCurrentCommittedWifiRtpStreamingSessionOnQueue(),
               let currentConnection = self.connection {
                if self.resumeCommittedWifiSessionOnQueue(
                    connection: currentConnection,
                    generation: self.connectionGeneration) {
                    return
                }
            }

            if !self.usbListenerExplicitlyStarted, self.activeTransportKind == .wifi,
               self.connection != nil,
               self.transportState == .streaming,
               self.wireAuthenticatedGeneration == self.connectionGeneration {
                if self.committedRealtimeMode == RealtimeTransportMode.wifiRTP {
                    self.wifiMediaReceiver.requestImmediateRecoveryFeedback(
                        generation: self.connectionGeneration)
                }
                self.sendClientPingIfDue()
                print(
                    "[IPAD][APP_LIFECYCLE] state=active transport=wifi " +
                    "action=resume_preserved generation=\(self.connectionGeneration)")
                return
            }

            print("[IPAD][APP_LIFECYCLE] state=active")
            if self.connection == nil || self.isDisconnectedOnQueue {
                print("[IPAD][APP_LIFECYCLE] state=active transport=wifi action=reconnect")
                self.scheduleAutoReconnect()
            }
        }
    }

    public func applicationWillResignActive() {
        _ = healthRevision.advance()
        setMirrorInputForeground(false)
        networkQueue.async { [weak self] in
            guard let self else { return }
            let diagnosticForegroundBefore = self.isForegroundActive
            self.recordAppAudioLifecycleDiagnostic(event: "will_resign_active", phase: "received", foregroundBefore: diagnosticForegroundBefore)
            defer { self.recordAppAudioLifecycleDiagnostic(event: "will_resign_active", phase: "applied", foregroundBefore: diagnosticForegroundBefore) }
            self.cancelActiveDirectTouchOnQueue()
            self.isForegroundActive = false
            self.resetHealth()
            self.invalidateReconnectQuestion()
            if self.targetOnQueue != nil { self.finishTarget(nil); return }
            self.refreshClipboardOnQueue(forceDisable: true)
            self.updateRemoteAudioSuspensionOnQueue()
            self.publishRemoteFileAccessOnQueue()
            self.manualReconnectPresentation = nil
            // Foreground eligibility is closed first; discard its old sample window.
            self.transportTelemetry.beginFreshFrameRate(
                generation: self.connectionGeneration, at: self.performanceFeedbackTime())
            self.reconnectWorkItem?.cancel()
            self.reconnectWorkItem = nil
            if self.isCurrentCommittedWifiRtpStreamingSessionOnQueue() {
                self.wifiLifecycleTransitionGeneration = self.connectionGeneration
                self.recordWifiLifecycleDiagnostic(
                    "generation=\(self.connectionGeneration) event=inactive " +
                    "action=arm_transition_preservation")
            } else {
                self.wifiLifecycleTransitionGeneration = nil
            }
            print("[IPAD][APP_LIFECYCLE] state=inactive action=preserve_session")
        }
    }

    public func applicationDidEnterBackground() {
        _ = healthRevision.advance()
        setMirrorInputForeground(false)
        networkQueue.async { [weak self] in
            guard let self else { return }
            self.remoteUdpLane?.retire(.background)
            self.journal(.appState("background"))
            let diagnosticForegroundBefore = self.isForegroundActive
            self.recordAppAudioLifecycleDiagnostic(event: "did_enter_background", phase: "received", foregroundBefore: diagnosticForegroundBefore)
            defer { self.recordAppAudioLifecycleDiagnostic(event: "did_enter_background", phase: "applied", foregroundBefore: diagnosticForegroundBefore) }
            self.cancelActiveDirectTouchOnQueue()
            self.isForegroundActive = false
            self.resetHealth()
            self.invalidateReconnectQuestion()
            self.remoteBackgrounded = true
            if self.targetOnQueue != nil { self.finishTarget(nil); return }
            self.refreshClipboardOnQueue(forceDisable: true)
            self.updateRemoteAudioSuspensionOnQueue()
            self.backgroundRemoteFilesOnQueue()
            self.manualReconnectPresentation = nil
            // Foreground eligibility is closed first; discard its old sample window.
            self.transportTelemetry.beginFreshFrameRate(
                generation: self.connectionGeneration, at: self.performanceFeedbackTime())
            self.reconnectWorkItem?.cancel()
            self.reconnectWorkItem = nil
            self.wifiBackgroundDisconnectWorkItem?.cancel()
            self.wifiBackgroundDisconnectWorkItem = nil

            // The handoff owns its listener, decoder and deadline across this transition.
            if self.connectionSwitch.pending != nil {
                self.wifiLifecycleTransitionGeneration = nil
                self.connectionStatusTickOnQueue()
                return
            }

            guard !self.usbListenerExplicitlyStarted, self.activeTransportKind != .usb else {
                self.wifiLifecycleTransitionGeneration = nil
                if self.isCurrentCommittedUsbStreamingSessionOnQueue() {
                    if self.legacyUsbPlaybackEnabledGeneration == self.connectionGeneration {
                        self.cancelLegacyUsbPcmFreshFence()
                        self.usbLegacyPcmFreshFenceGeneration = self.connectionGeneration
                        self.castingAudio?.suspendLegacySessionForLifecycle(
                            generation: self.connectionGeneration,
                            newBackgroundCycle: self.pendingUsbForegroundDecoderRearmGeneration != self.connectionGeneration)
                    }
                    self.pendingUsbForegroundDecoderRearmGeneration =
                        self.connectionGeneration
                    print(
                        "[IPAD][APP_LIFECYCLE] state=background transport=usb " +
                        "action=preserve_session " +
                        "decoder_rearm_generation=\(self.connectionGeneration)")
                } else {
                    print(
                        "[IPAD][APP_LIFECYCLE] state=background transport=usb " +
                        "action=preserve_session")
                }
                return
            }

            guard let currentConnection = self.connection else {
                self.wifiLifecycleTransitionGeneration = nil
                print("[IPAD][APP_LIFECYCLE] state=background transport=wifi connection=none")
                return
            }

            let generation = self.connectionGeneration
            self.markRecentWifiResumeIntentIfEligible()
            let work = DispatchWorkItem { [weak self, weak currentConnection] in
                guard let self,
                      let currentConnection,
                      WifiLifecyclePolicy.shouldTearDownAfterGrace(
                        isForegroundActive: self.isForegroundActive,
                        isUSB: self.activeTransportKind == .usb,
                        scheduledGeneration: generation,
                        currentGeneration: self.connectionGeneration,
                        hasSameConnection: self.connection === currentConnection,
                        isWaiting: !self.isWifiConnectionReadyOnQueue(
                            currentConnection, generation: generation)) else {
                    return
                }
                self.recordWifiLifecycleDiagnostic(
                    "generation=\(generation) event=grace_expired " +
                    "foreground=\(self.isForegroundActive) " +
                    "waiting=\(self.wifiWaitingOwner?.owns(currentConnection, generation: generation) == true) " +
                    "action=terminal_fallback")
                self.handleStreamError(
                    "Application remained backgrounded; reconnecting on resume.")
            }
            self.wifiBackgroundDisconnectWorkItem = work
            self.networkQueue.asyncAfter(
                deadline: .now() + Self.wifiBackgroundDisconnectGrace,
                execute: work)
            if self.wifiLifecycleTransitionGeneration == generation {
                self.wifiLifecycleTransitionGeneration = nil
                self.recordWifiLifecycleDiagnostic(
                    "generation=\(generation) event=background " +
                    "action=handoff_to_grace")
            }
            print(
                "[IPAD][APP_LIFECYCLE] state=background transport=wifi " +
                "action=graceful_preserve grace_s=\(Self.wifiBackgroundDisconnectGrace)")
        }
    }

    public func connectDiscoveredHostIfNeeded(_ endpoint: NWEndpoint) {
        guard role == .primary else { return }
        guard capabilities.allowsCasting else { connect(remote: .discovered(serviceType: nil, resolved: nil)); return }
        networkQueue.async { [weak self] in
            guard let self,
                  self.isForegroundActive,
                  self.reconnectEnabled,
                  !self.usbListenerExplicitlyStarted,
                  self.activeTransportKind != .usb,
                  self.transportState == .idle || self.isDisconnectedOnQueue else { return }
            guard let saved = self.loadWifiReconnectEndpoint(automatic: true), WifiReconnectTargetPolicy.isCasting(endpoint: saved),
                  WifiReconnectTargetPolicy.isCasting(endpoint: endpoint) else { return }
            if !self.discoveredWifiEndpoints.contains(endpoint) { self.discoveredWifiEndpoints.append(endpoint) }
            self.connectSavedWifiOnQueue()
        }
    }

    /// Confirms the displayed Wi-Fi Host identity after the user compares it
    /// with the identity code shown by the Windows Host.
    public func confirmHostIdentity() {
        networkQueue.async { [weak self] in
            guard let self,
                  self.hostIdentityConfirmationRequired,
                  self.verifiedHostFingerprint != nil,
                  self.verifiedHostIdentityCode != nil,
                  self.transportState == .awaitingHostIdentity else { return }
            guard self.wifiAuthentication.confirm() else { return }
            self.hostIdentityConfirmed = true
            self.hostIdentityConfirmationRequired = false
            self.sendTrustedClientHello(generation: self.connectionGeneration)
        }
    }

    /// Sends the 4-digit PIN to the server as an 8-byte AuthPacketHeader.
    /// A rejected PIN can be retried. A pending submission owns the next result.
    public func sendAuthPIN(_ pin: String) {
        networkQueue.async { [weak self] in
            guard let self,
                  (self.transportState == .awaitingPIN || self.isAuthFailedOnQueue),
                  self.activeTransportKind == .wifi, self.hostIdentityConfirmed,
                  self.wifiAuthentication.stage == .pin,
                  let pinValue = UInt32(pin), pin.count == 4 else { return }
            self.setState(.submittingPIN)
            var packet = Data(count: AuthProtocol.packetSize)
            packet.withUnsafeMutableBytes { buf in
                buf.storeBytes(of: AuthProtocol.magic.littleEndian, toByteOffset: 0, as: UInt32.self)
                buf.storeBytes(of: pinValue.littleEndian, toByteOffset: 4, as: UInt32.self)
            }
            let generation = self.connectionGeneration
            let deadline = DispatchWorkItem { [weak self] in
                guard let self, generation == self.connectionGeneration,
                      self.transportState == .submittingPIN else { return }
                self.handleStreamError("PIN response timed out.")
            }
            self.pinResponseDeadline = deadline
            self.networkQueue.asyncAfter(deadline: .now() + 30, execute: deadline)
            self.enqueueControlData(packet) { [weak self] error in
                guard let self, generation == self.connectionGeneration,
                      self.pinResponseDeadline === deadline else { return }
                if error != nil {
                    self.handleStreamError("PIN send failed.")
                } else {
                    self.receiveAuthResponse(generation: generation)
                }
            }
        }
    }

    /// Sends raw data back to the host.
    /// ⚠️ Legacy method — prefer `sendTouchEvent(type:x:y:pressure:)` for typed packets.
    public func sendData(_ data: Data) {
        networkQueue.async { [weak self] in
            guard let self, self.transportState == .streaming else { return }
            self.enqueueControlData(data) { error in
                if let error {
                    print("[NetworkManager] sendData error: \(error)")
                }
            }
        }
    }

    // MARK: - Public API: Touch Input Sender

    /// Sends one 8-byte Touch Input packet to the C# host over the active TLS stream.
    ///
    /// ## Concurrency Safety
    /// `NWConnection.send` is internally serialised onto its private dispatch queue
    /// (`networkQueue`). Calling this from ANY thread — including the 240Hz Pencil
    /// callback or a SwiftUI gesture handler — is safe and does **not** block.
    /// The incremental SCST receive loop runs on the same
    /// `NWConnection` but TCP full-duplex means TX and RX are independent at the OS level.
    ///
    /// ## Wire Format (8 bytes, little-endian)
    /// ```
    /// ┌────────┬──────────┬──────────┬──────┬──────┐
    /// │ Magic  │ EventType│ Pressure │  X   │  Y   │
    /// │ UInt16 │  UInt8   │  UInt8   │UInt16│UInt16│
    /// │ 0x5449 │  0–3     │  0–255   │      │      │
    /// └────────┴──────────┴──────────┴──────┴──────┘
    /// ```
    /// - Parameters:
    ///   - type:     Touch event kind (`.move`, `.down`, `.up`, `.force`).
    ///   - x:        Horizontal position in logical pixels (0–65535 for normalised use).
    ///   - y:        Vertical position in logical pixels (0–65535 for normalised use).
    ///   - pressure: Normalised pressure mapped to 0–255 byte range.
    public func sendTouchEvent(type: TouchEventType, x: UInt16, y: UInt16, pressure: UInt8) {
        guard capabilities.family != .pad else { return }
        let requestedGeneration = connectionGenerationClock.current
        let requestedRevision = mirrorControl.gestureRevision
        let mayStart = mirrorControl.allowsLegacyVirtualInput
        // Build the 8-byte packet inline — stack allocation, no heap alloc.
        var packet = Data(count: TouchWireProtocol.packetSize)
        packet.withUnsafeMutableBytes { buf in
            // Bytes 0-1: Magic 0x5449 LE
            buf.storeBytes(of: TouchWireProtocol.magic.littleEndian,
                           toByteOffset: 0, as: UInt16.self)
            // Byte 2: EventType
            buf.storeBytes(of: type.rawValue,
                           toByteOffset: 2, as: UInt8.self)
            // Byte 3: Pressure (0–255)
            buf.storeBytes(of: pressure,
                           toByteOffset: 3, as: UInt8.self)
            // Bytes 4-5: X LE
            buf.storeBytes(of: x.littleEndian,
                           toByteOffset: 4, as: UInt16.self)
            // Bytes 6-7: Y LE
            buf.storeBytes(of: y.littleEndian,
                           toByteOffset: 6, as: UInt16.self)
        }

        networkQueue.async { [weak self] in
            guard let self, requestedGeneration == self.connectionGeneration else { return }
            let generation = requestedGeneration
            let isUsb = self.activeTransportKind == .usb
            let diagnostic = isUsb
                ? self.nextUsbTouchDiagnostic(type: type)
                : nil
            let isCommittedGeneration =
                self.committedTransportGeneration == generation
            let dropReason: String?
            if self.transportState != .streaming {
                dropReason = "transport_state_\(self.transportState)"
            } else if !isCommittedGeneration {
                dropReason = "generation_not_committed"
            } else if type != .up && self.displayRequestGate.isInputSuppressed {
                dropReason = "input_suppressed"
            } else {
                dropReason = nil
            }
            if let diagnostic, diagnostic.shouldLog {
                self.recordUsbTouchGuardDiagnostic(
                    diagnostic: diagnostic.context,
                    generation: generation,
                    payloadLength: packet.count,
                    result: dropReason == nil ? "pass" : "drop",
                    reason: dropReason ?? "none")
            }
            guard dropReason == nil else { return }
            guard self.legacyInputLifetime.accept(kind: .pencil, payload: packet,
                generation: requestedGeneration, revision: 0,
                mayStart: mayStart && requestedRevision == self.mirrorControl.gestureRevision && self.mirrorControl.allowsLegacyVirtualInput && !self.displayRequestGate.isInputSuppressed) else { return }
            let delivery = InputDeliveryPolicy.forEvent(type)
            if self.committedRealtimeMode == RealtimeTransportMode.wifiRTP,
               delivery == .unreliableLatest {
                self.wifiMediaReceiver.enqueueInput(
                    packet,
                    generation: generation)
                return
            }
            let completion: (NWError?) -> Void = { error in
                if let error {
                    print("[NetworkManager] Touch send error: \(error)")
                }
            }
            if delivery == .unreliableLatest {
                self.controlChannelWriter.enqueueMovement(
                    packet,
                    diagnostic: diagnostic?.shouldLog == true
                        ? diagnostic?.context : nil,
                    completion: completion)
            } else if !self.controlChannelWriter.enqueue(
                packet,
                diagnostic: diagnostic?.shouldLog == true
                    ? diagnostic?.context : nil,
                completion: completion) {
                self.handleStreamError(
                    "Control queue reached its 64-message bound.")
            }
        }
    }

    /// Convenience overload that maps **normalised float coordinates** (0.0–1.0)
    /// into the full UInt16 space (0–65535), making the packet resolution-independent.
    ///
    /// Use this from SwiftUI `DragGesture` or any view where you only have
    /// view-relative fractional coordinates rather than absolute pixel values.
    ///
    /// - Parameters:
    ///   - type:         Touch event kind.
    ///   - normX:        Horizontal position in [0.0, 1.0]. Clamped automatically.
    ///   - normY:        Vertical position in [0.0, 1.0]. Clamped automatically.
    ///   - pressure01:   Normalised pressure in [0.0, 1.0]. Clamped automatically.
    public func sendTouchEventNormalized(
        type:       TouchEventType,
        normX:      Float,
        normY:      Float,
        pressure01: Float = 1.0
    ) {
        // Map [0.0, 1.0] → [0, 65535] with clamping to prevent UInt16 overflow.
        let x        = UInt16(clamping: Int((normX.clamped(0, 1) * 65535).rounded()))
        let y        = UInt16(clamping: Int((normY.clamped(0, 1) * 65535).rounded()))
        let pressure = UInt8 (clamping: Int((pressure01.clamped(0, 1) * 255).rounded()))
        sendTouchEvent(type: type, x: x, y: y, pressure: pressure)
    }

    public func sendTextCommit(_ text: String) {
        guard mirrorControl.allowsLegacyVirtualInput else { return }
        let requestedGeneration = connectionGenerationClock.current
        let requestedRevision = mirrorControl.gestureRevision
        let requestedInputToken = remoteInputContext?.token
        networkQueue.async { [weak self] in
            guard let self, requestedGeneration == self.connectionGeneration,
                  requestedRevision == self.mirrorControl.gestureRevision, self.mirrorControl.allowsLegacyVirtualInput else { return }
            let generation = requestedGeneration
            guard self.transportState == .streaming,
                  self.committedTransportGeneration == generation,
                  TextCommitDeliveryPolicy.maySend(inputSuppressed: self.displayRequestGate.isInputSuppressed) else { return }
            guard !self.remoteInputConnection || (self.remoteSecureDesktop.softwareRoute == .committed &&
                (self.remoteFeatures.context == nil || self.remoteFeatures.context?.desktop == 1)) else { return }
            for command in TextCommitCommand.chunks(text) {
                if self.remoteInputConnection, self.remoteFeatures.accepted & 1 != 0 {
                    guard let token = requestedInputToken,
                          self.remoteFeatures.maySend(feature: 1, token: token),
                          let payload = RemoteCommittedTextCommand(token: token, text: command.text).encode() else { return }
                    self.sendWireMessage(type: .remoteCommittedText, payload: payload, sequence: 0)
                } else {
                    guard let payload = command.encode() else { return }
                    self.sendWireMessage(type: .textCommit, payload: payload, sequence: 0, movement: false)
                }
            }
        }
    }

    /// Remote control only. Recheck the negotiated capability on the active transport before sending.
    public func sendRemoteCommand(_ command: RemoteHostCommand, confirmed: Bool = false) {
        guard isRemoteControlSession else { return }
        let requestedGeneration = connectionGenerationClock.current
        networkQueue.async { [weak self] in
            guard let self, requestedGeneration == self.connectionGeneration,
                  self.transportState == .streaming,
                  self.committedTransportGeneration == requestedGeneration,
                  command.allowed(features: self.remoteFeatures.accepted, confirmed: confirmed) else { return }
            self.sendWireMessage(type: .remoteCommand, payload: command.encode(confirmed: confirmed), sequence: 0)
        }
    }

    public func sendKeyboardInput(_ command: KeyboardInputCommand) {
        let requestedGeneration = connectionGenerationClock.current
        let requestedRevision = mirrorControl.gestureRevision
        let mayStart = mirrorControl.allowsLegacyVirtualInput
        networkQueue.async { [weak self] in
            guard let self, requestedGeneration == self.connectionGeneration else { return }
            let generation = requestedGeneration
            guard self.transportState == .streaming,
                  self.committedTransportGeneration == generation,
                  command.virtualKey != 0,
                  KeyboardInputDeliveryPolicy.maySend(
                    action: command.action,
                    inputSuppressed: self.displayRequestGate.isInputSuppressed) else { return }
            guard !self.remoteInputConnection || self.remoteFeatures.accepted & 1 == 0 else { return }
            guard self.legacyInputLifetime.accept(kind: .keyboard, payload: command.encode(),
                generation: requestedGeneration, revision: 0,
                mayStart: mayStart && requestedRevision == self.mirrorControl.gestureRevision && self.mirrorControl.allowsLegacyVirtualInput && !self.displayRequestGate.isInputSuppressed) else { return }
            self.sendWireMessage(
                type: .keyboardInput,
                payload: command.encode(),
                sequence: 0,
                movement: false)
        }
    }

    // MARK: - Staged Remote selection (networkQueue)

    private var targetsNegotiated: Bool {
        targetOnQueue?.generation == connectionGeneration && remoteInputConnection &&
            pairedControlGeneration == connectionGeneration && wireAuthenticatedGeneration == connectionGeneration &&
            RemoteTargetProtocol.validFeatures(remoteFeatures.accepted)
    }

    private func beginTargetOnQueue(endpoint: NWEndpoint) {
        guard capabilities.family == .pad else { return }
        // Only the saved route can auto-resume. A picker attempt elsewhere must leave it alone.
        if reconnectTargetBelongsTo(endpoint: endpoint, fingerprint: nil) {
            streamSettingsDefaults.set(true, forKey: Self.savedRemoteRequiresSelection)
        }
        reconnectEnabled = false
        reconnectWorkItem?.cancel()
        RecentWifiResumeStore.clear(defaults: streamSettingsDefaults)
        // Request compatible offers. TargetStart carries the explicit screen and mode.
        remoteFeatures = RemoteFeatureNegotiation(requestedFeatures: RemoteTargetSession.requestedFeatures)
        targetStartSent = false
        targetReceiptSent = false
        targetResetToken = nil
        deferredAVCOffer = nil
        targetOnQueue = RemoteTargetSession(generation: connectionGeneration)
        publishRemoteVideoPreference()
        publishTarget()
        armTargetTimeout(30)
    }

    private func armTargetTimeout(_ seconds: TimeInterval) {
        targetTimeout?.cancel()
        let generation = connectionGeneration
        let work = DispatchWorkItem { [weak self] in self?.expireTarget(generation) }
        targetTimeout = work
        networkQueue.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    private func expireTarget(_ generation: UInt64) {
        guard let session = targetOnQueue, session.generation == generation else { return }
        if session.stopping { finishTarget(RemoteTargetProtocol.Status.cleanupPending.guidance) }
        else if session.status == nil { finishTarget("Target selection unavailable.") }
        else { finishTarget(RemoteTargetProtocol.Status.timedOut.guidance) }
    }

    private func publishTarget() {
        guard let session = targetOnQueue else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.connectionGenerationClock.current == session.generation else { return }
            if self.remoteVideo != nil { self.remoteVideo = nil }
            self.targetSession = session
        }
    }

    private func clearTargetOnQueue(_ notice: String?) {
        targetTimeout?.cancel()
        targetTimeout = nil
        targetOnQueue = nil
        targetResetToken = nil
        reconnectEnabled = false
        DispatchQueue.main.async { [weak self] in
            self?.targetSession = nil
            self?.targetNotice = notice
            self?.remoteInputReady = false
            self?.remoteInputContext = nil
            self?.remoteInputFeatures = 0
            self?.cursorOwnershipState = nil
        }
    }

    private func finishTarget(_ notice: String?) {
        guard targetOnQueue != nil else { return }
        clearTargetOnQueue(notice)
        stopOnQueue()
    }

    private func sendTarget(_ packet: RemoteTargetProtocol.Packet) {
        guard targetsNegotiated, let body = RemoteTargetProtocol.encode(packet) else {
            finishTarget("Invalid screen selection.")
            return
        }
        sendWireMessage(type: packet.type, payload: body, sequence: 0)
    }

    func startTarget(_ selection: RemoteTargetSession, target: UInt64, mode: RemoteTargetProtocol.Mode,
                     access: RemoteTargetProtocol.Access) {
        networkQueue.async { [weak self] in
            guard let self, self.targetsNegotiated, self.isForegroundActive,
                  self.connectionGeneration == selection.generation, self.targetOnQueue?.revision == selection.revision,
                  self.targetOnQueue?.access == nil else { return }
            guard let packet = self.targetOnQueue?.start(target: target, mode: mode, access: access,
                now: ProcessInfo.processInfo.systemUptime) else {
                self.finishTarget(RemoteTargetProtocol.Status.stale.guidance)
                return
            }
            self.publishTarget()
            self.armTargetTimeout(20)
            self.sendTarget(packet)
        }
    }

    func cancelTarget(_ generation: UInt64) {
        networkQueue.async { [weak self] in
            guard let self, self.targetOnQueue?.generation == generation else { return }
            self.cancelTargetOnQueue()
        }
    }

    private func cancelTargetOnQueue() {
        guard targetOnQueue?.stopping == false else { return }
        // Before Start reaches the writer, EOF releases the pending chooser without an unknown request ID.
        guard targetStartSent, let packet = targetOnQueue?.cancel() else { finishTarget(nil); return }
        fenceTargetOnQueue()
        sendTarget(packet)
    }

    private func fenceTargetOnQueue() {
        remoteFeatures.invalidateInput()
        publishRemoteInputOnQueue()
        publishTarget()
        decoder.invalidate(waitForCompletion: false)
        armTargetTimeout(5)
    }

    private func receiveTarget(_ packet: RemoteTargetProtocol.Packet) {
        if case let .state(_, status, _, _, _, _, _, _, _, _) = packet {
            guard targetStartSent || targetOnQueue?.stopping == true,
                  status != .active || targetReceiptSent else {
                finishTarget("Unexpected screen selection response.")
                return
            }
        }
        let previous = targetOnQueue?.status
        let wasStopping = targetOnQueue?.stopping == true
        guard targetOnQueue?.receive(packet, features: remoteFeatures.accepted,
                                     now: ProcessInfo.processInfo.systemUptime) == true,
              let session = targetOnQueue, let status = session.status else {
            finishTarget("Unexpected screen selection response.")
            return
        }
        guard previous != status || status == .available else { return }
        switch status {
        case .available:
            armTargetTimeout(max(0, session.deadline - ProcessInfo.processInfo.systemUptime))
        case .preparing: break
        case .bound:
            // No Cast capability exchange, warm video, settings, files or auxiliary transports.
            committedTransportGeneration = connectionGeneration
            committedRealtimeMode = RealtimeTransportMode.legacyTLS
            committedTransportAudioAvailable = false
            decoder.invalidate(waitForCompletion: false)
            decoder.clearAdaptiveMedia()
            beginOwnedDecoderSession(networkGeneration: connectionGeneration)
            publishTarget()
            setState(.streaming)
            return
        case .presenting: armTargetTimeout(5)
        case .active:
            remoteFeatures.acknowledgePresentation(session)
            publishRemoteInputOnQueue(contextChanged: false)
            if session.access == .view || remoteFeatures.inputReady || session.inputRevoked { targetTimeout?.cancel() }
        case .retiring:
            if !wasStopping { fenceTargetOnQueue() }
            return
        case .ended, .cancelled: finishTarget(nil); return
        default: finishTarget(status.guidance); return
        }
        publishTarget()
    }

    func deliverTargetFrame(route: UInt64, sequence: UInt32, decoder: UInt64, size: CGSize,
                            render: @escaping () -> Void) {
        networkQueue.async { [weak self] in
            guard let self, self.connectionGeneration == route, self.decoder.currentSessionGeneration == decoder,
                  let session = self.targetOnQueue, session.showsPicture, self.isForegroundActive else { return }
            guard session.matchesPicture(decoder: decoder, sequence: sequence, size: size) else {
                self.finishTarget("The picture does not match the selected display.")
                return
            }
            render()
        }
    }

    func recordTargetPresentation(route: UInt64, sequence: UInt32, decoder: UInt64, size: CGSize) {
        networkQueue.async { [weak self] in
            guard let self, self.targetsNegotiated, self.connectionGeneration == route,
                  self.decoder.currentSessionGeneration == decoder,
                  let packet = self.targetOnQueue?.present(route: route, decoder: decoder, sequence: sequence,
                                                           size: size, visible: self.isForegroundActive) else { return }
            self.sendTarget(packet)
        }
    }

    private func receiveTargetContext(_ header: WireHeader, payload: Data) {
        guard let session = targetOnQueue, !session.stopping else { return }
        guard header.flags == 0, let value = RemoteInputContextCommand.decode(payload) else {
            finishTarget("Invalid control context."); return
        }
        if value.state == 0 {
            guard value.desktop == 0 || value.desktop == 1 else {
                finishTarget("The desktop changed. Connect again after unlocking the PC.")
                return
            }
            if session.presented && session.access == .control {
                guard remoteFeatures.inputReady || targetResetToken != nil || session.inputRevoked else {
                    finishTarget("Control is unavailable. Choose View only to watch this screen.")
                    return
                }
                targetOnQueue?.revokeInput()
                if session.active { targetTimeout?.cancel() }
                publishTarget()
            }
            remoteFeatures.invalidateInput()
        } else {
            guard targetReceiptSent, session.accepts(value), value.token != targetResetToken,
                  remoteFeatures.context == nil,
                  remoteFeatures.receiveContext(flags: header.flags, payload: payload) else {
                finishTarget("Control is unavailable for this screen."); return
            }
            remoteFeatures.acknowledgePresentation(session)
            if remoteFeatures.inputReady { targetTimeout?.cancel() }
        }
        targetResetToken = nil
        publishRemoteInputOnQueue()
    }

    private func beginRemoteFeaturesAfterAuthentication(generation: UInt64) {
        guard remoteInputConnection else { return }
        let pairingPending = activeTransportKind == .wifi &&
            (wifiAuthentication.stage == .paired || wifiAuthentication.stage == .trusted)
        offerRemoteAVC = offerRemoteAVC && trustedProofGeneration == generation && targetOnQueue == nil
        if capabilities.family == .pad, trustedProofGeneration == generation, targetOnQueue == nil {
            remoteUdpRequested = remoteUDPPreferred(hostID: trustedCredential?.hostID)
        }
        let repairingKnownPC = capabilities.family == .pad && targetOnQueue == nil &&
            wifiAuthentication.stage == .paired && trustedCredential != nil &&
            trustedCredential?.fingerprint == verifiedHostFingerprint
        if (remoteClipboardPreference || repairingKnownPC) && pairingPending && !offerRemoteAVC {
            // The host sends AuthResult before PairingSuccess or TrustedAuthResult.
            // Keep enhanced input available if an older host omits that second message.
            networkQueue.asyncAfter(deadline: .now() + 2) { [weak self] in
                self?.beginRemoteFeaturesOnQueue(generation: generation)
            }
        } else {
            beginRemoteFeaturesOnQueue(generation: generation)
        }
    }

    private func beginRemoteFeaturesOnQueue(generation: UInt64) {
        guard generation == connectionGeneration, wireAuthenticatedGeneration == generation,
              remoteInputConnection, remoteFeatures.begin(now: connectionControlNow(), offerAVC: offerRemoteAVC) else { return }
        if remoteFeatures.blocksLegacyControls { handleRemoteSettings(.available(.unavailable)) }
        _ = sendClientPing(force: true, purpose: .telemetry, remoteFeaturesProbe: true)
        scheduleRemoteFeaturesTimeout(generation: generation)
    }

    private func scheduleRemoteFeaturesTimeout(generation: UInt64) {
        #if targetEnvironment(simulator)
        if connectionControlNowForTesting != nil { return }
        #endif
        guard let deadline = remoteFeatures.nextPongDeadline ?? remoteFeatures.controlResumeAt else { return }
        let delay = max(0, deadline - connectionControlNow())
        networkQueue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, (self.remoteFeatures.nextPongDeadline ?? self.remoteFeatures.controlResumeAt) == deadline else { return }
            self.expireRemoteFeaturesOnQueue(generation: generation, now: self.connectionControlNow())
        }
    }

    private func expireRemoteFeaturesOnQueue(generation: UInt64, now: TimeInterval) {
        guard connectionGeneration == generation, wireAuthenticatedGeneration == generation,
              remoteInputConnection, !remoteFeatures.negotiationSettled || remoteFeatures.controlResumeAt != nil else { return }
        let pending = remoteFeatures.offeringAVC || remoteFeatures.controlResumeAt != nil
        if remoteFeatures.expire(now: now) {
            _ = sendClientPing(force: true, purpose: .telemetry, remoteFeaturesProbe: true)
        }
        if targetOnQueue != nil {
            if remoteFeatures.negotiationSettled { expireTarget(generation) }
        } else if remoteFeatures.resultTimedOut || (pending && !remoteFeatures.offeringAVC) {
            resumeLegacyVideoOnQueue()
        } else if remoteFeatures.negotiationSettled {
            publishRemoteVideoPreference()
            if remoteSecureDesktopEnabled { beginAdaptiveProbeOnQueue() }
        }
        scheduleRemoteFeaturesTimeout(generation: generation)
    }

    private func publishRemoteInputOnQueue(contextChanged: Bool = true) {
        publishRemoteFileAccessOnQueue()
        if remoteClipboardLease.nonce != nil { tickRemoteClipboard() }
        let generation = connectionGeneration, context = remoteFeatures.context
        if context == nil { remoteDirectLifetime = InputLifetime() }
        let features = targetOnQueue == nil ? remoteFeatures.accepted : remoteFeatures.accepted & 0x1b
        let ready = remoteFeatures.inputReady
        let replacingDecoder = remoteFeatures.replacingAVCDecoder
        let retiring = replacingDecoder ? decoder.currentSessionGeneration : nil
        if let retiring { remoteFeatures.retiringDecoder = retiring }
        // Remote video already includes the Windows cursor. Only Cast sends ownership messages.
        if remoteInputConnection { cursorOwnerOnQueue = features & 2 != 0 ? .hostActive : nil }
        let remote = remoteInputConnection, owner = cursorOwnerOnQueue
        let revision = remoteFeatures.revision
        remoteMonitors.receiveContext(context, session: remoteMonitors.session)
        publishRemoteMonitorsOnQueue()
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            guard self.connectionGenerationClock.current == generation else { return }
            if remote { self.cursorOwnershipState = owner }
            self.remoteInputContext = context; self.remoteInputFeatures = features; self.remoteInputReady = ready
            if contextChanged { self.remoteInputRevision &+= 1 }
            // SwiftUI can coalesce the two readiness publications. Deliver both
            // edges to the existing owners before the new picture can rearm them.
            if replacingDecoder {
                self.releasingDecoderInput = true
                self.captureTargetRetireInput?()
                self.decoderInput?.decoderReady(false, network: self)
                self.releasingDecoderInput = false
                if let retiring {
                    self.networkQueue.async {
                        guard self.connectionGeneration == generation, self.remoteFeatures.revision == revision,
                              self.remoteFeatures.retiringDecoder == retiring else { return }
                        self.remoteFeatures.retiringDecoder = nil
                    }
                }
            } else if ready {
                self.decoderInput?.decoderReady(true, network: self)
            }
            if self.focusManaged {
                let changed = self.lastFocusRevision != revision
                self.lastFocusRevision = revision
                self.focusAuthorityChanged?(changed)
            }
        }
    }
    private var standbyNegotiated: Bool {
        remoteInputConnection && wireAuthenticatedGeneration == connectionGeneration &&
            remoteFeatures.accepted & RemoteFeatureNegotiation.remoteVideoStandby != 0
    }

    private func publishStandbyOnQueue() {
        refreshRemoteUdpOnQueue()
        let status = RemoteStandbyStatus(generation: connectionGeneration, negotiated: standbyNegotiated, phase: standby.phase)
        DispatchQueue.main.async { [weak self] in
            guard let self, self.connectionGeneration == status.generation else { return }
            self.videoStandby = status
        }
    }

    func requestVideoStandby(park: Bool, expectedGeneration: UInt64? = nil) {
        let generation = expectedGeneration ?? connectionGeneration
        networkQueue.async { [weak self] in
            self?.requestVideoStandbyOnQueue(park: park, generation: generation)
        }
    }

    private func requestVideoStandbyOnQueue(park: Bool, generation: UInt64) {
        guard connectionGeneration == generation, standbyNegotiated else { return }
        guard standby.serial < UInt64.max else { handleStreamError("Standby serial exhausted."); return }
        guard let message = standby.request(park: park), let bytes = message.encode() else { return }
        resetHealth()
        if park {
            parkSecurePresentationOnQueue()
            remoteUdpLane?.retire(.standby)
        }
        resetRemoteTimedVideoOnQueue()
        decoder.fenceCaptureContinuation(requiringAuthorization: false)
        publishStandbyOnQueue()
        if !park { publishFocusStageOnQueue(.request) }
        sendWireMessage(type: .remoteVideoStandby, payload: bytes, sequence: 0)
    }

    private func parkSecurePresentationOnQueue() {
        if automaticSecureRetry != nil { cancelPendingControlOnQueue() }
        guard let pending = securePresentation else { return }
        _ = remoteSecureDesktop.expirePresentation(sequence: pending.sequence, decoder: pending.decoder)
        retireSecureOutputOnQueue()
        publishRemoteSecureDesktopOnQueue()
    }

    private func resetRemoteInputOnQueue() {
        if remoteSecureDesktop.restrictsFeatures || securePresentation != nil {
            retireSecureOutputOnQueue()
        }
        remoteUdpLane?.retire(.disconnect)
        remoteUdpTimer?.cancel()
        remoteUdpTimer = nil
        retireHealthLane()
        remoteUdpLane = nil
        deferredAVCOffer = nil
        remoteUdpInterface = nil
        mirrorDecoderLock.lock()
        remoteUdpDecoderOwner = nil
        secureDecoderOwner = nil
        mirrorDecoderLock.unlock()
        remoteUdpAttempts = RemoteUdpLane.Attempts(clock: { [weak self] in
            self?.remoteUdpNow ?? ProcessInfo.processInfo.systemUptime
        })
        remoteUdpWrites = 0
        remoteUdpFeedbackPending = false
        queuedRemoteRecovery = nil
        remoteRecoveryPending = false
        remoteUdpLastSequence = 0
        remoteUdpRequested = false
        castingClipboardRoute = nil
        castingClipboardParserGeneration = nil
        resetRemoteClipboard()
        cancelSecureControlWaitOnQueue()
        secureControlDeclined = false
        cancelPendingControlOnQueue()
        remoteSecureDesktop = RemoteSecureDesktopState()
        phoneRecovery = nil
        lastPhoneRecoverySend = nil
        lastPhoneIDRArrival = nil
        remoteTimedVideoLatched = false
        remoteTimedVideoNeedsIDR = false
        remoteTimedVideo.reset()
        remoteVideoTiming.reset()
        remoteAudio = RemoteAudioSession()
        remoteAudioRequested = false
        remoteAudioFeaturesReceived = false
        remoteAudioOutputFailed = false
        updateRemoteAudioPlaybackOnQueue()
        publishRemoteSecureDesktopOnQueue()
        remoteFileAccess = nil
        DispatchQueue.main.async { [weak self] in
            self?.displayedInterruptionHost = nil
            self?.interruptedRemoteFiles = nil
        }
        remoteFileTimer?.cancel()
        remoteFileTimer = nil
        retireRemoteFileIOOnQueue()
        remoteFilePacing = RemoteFileMediaPacing()
        offerRemoteAVC = false
        remoteAVC = RemoteAVCStream()
        healthAVC = nil
        activeVideoCodec = .hevc
        remoteFeatures = RemoteFeatureNegotiation(requestedFeatures: capabilities.remoteInputFeatureMask | RemoteFeatureNegotiation.remoteVideoStandby)
        // This reset precedes the generation advance on stop and disconnect.
        DispatchQueue.main.async { [weak self] in
            self?.phoneFixedRemoteBitrate = false
            self?.remoteBitrateUnconfirmed = false
            self?.remoteVideo = nil
            self?.commandFailure = nil
            self?.remoteFeatureOptions = nil
        }
        standby = RemoteStandbyClient()
        publishStandbyOnQueue()
        remoteMonitors.begin(session: UUID(), acceptedFeatures: 0)
        remoteMonitorControl.update(generation: 0, context: nil, enabled: false)
        remoteMonitorAdmission = nil
        publishRemoteInputOnQueue()
    }

    // The selected surface can negotiate while input still waits for
    // a successful presentation and a fresh host context.
    private var secureControlSurfaceSelected: Bool {
        guard isForegroundActive, !focusParked, remoteInputConnection,
              wireAuthenticatedGeneration == connectionGeneration else { return false }
        guard let focusTransport else { return focusOutputAllowed }
        return focusTransport == connectionGeneration && focusMediaBinding?.transport == focusTransport
    }

    @MainActor func setRemoteSecureControl(_ enabled: Bool) {
        let generation = connectionGenerationClock.current, binding = focusBinding
        if !enabled { remoteSecureControlIntent = false }
        networkQueue.async { [weak self] in
            guard let self, self.connectionGeneration == generation else { return }
            guard enabled else { self.disableSecureControlOnQueue(); return }
            guard self.remoteSecureDesktopEnabled, self.secureControlSurfaceSelected,
                  self.focusMediaBinding == binding, self.remoteSecureDesktop.supported else { return }
            self.remoteSecureControlIntent = true
            self.requestSecureControlIfEligibleOnQueue()
        }
    }

    private func requestSecureControlIfEligibleOnQueue() {
        guard remoteSecureControlIntent, remoteSecureDesktopEnabled, secureControlSurfaceSelected,
              remoteSecureDesktop.supported, !remoteSecureDesktop.control, !secureControlPending else { return }
        secureControlPending = true
        sendRemoteSecureDesktopOnQueue(.request(operation: .controlOn, videoSequence: 0,
                                                captureRevision: 0, sourceEpoch: 0))
    }

    private func cancelPendingControlOnQueue() {
        guard secureControlPending || automaticSecureRetry != nil else { return }
        secureControlPending = false
        secureControlRevision &+= 1
        automaticSecureRetry = nil
        controlChannelWriter.discardPending(where: Self.isControlOn)
    }

    private static func isControlOn(_ data: Data) -> Bool {
        guard data.count >= WireProtocol.headerSize, data[5] == WireMessageType.remoteSecureDesktopRequest.rawValue,
              case let .request(operation, _, _, _)? = RemoteSecureDesktopProtocol.decode(
                type: .remoteSecureDesktopRequest, payload: Data(data.dropFirst(WireProtocol.headerSize))) else { return false }
        return operation == .controlOn
    }

    private func disableSecureControlOnQueue() {
        remoteSecureControlIntent = false
        cancelSecureControlWaitOnQueue()
        let retryHasOff = automaticSecureRetry != nil
        let pending = secureControlPending || retryHasOff
        cancelPendingControlOnQueue()
        let off = remoteSecureDesktop.setControl(false)
        guard off != nil || pending else { return }
        if remoteSecureDesktop.desktop != .standard {
            secureControlDeclined = remoteSecureDesktop.desktop == .winlogon
            fenceRemoteSecureDesktopOnQueue(.fence)
        } else {
            publishRemoteSecureDesktopOnQueue()
        }
        if !retryHasOff, wireAuthenticatedGeneration == connectionGeneration {
            sendRemoteSecureDesktopOnQueue(off ?? .request(operation: .controlOff, videoSequence: 0,
                                                          captureRevision: 0, sourceEpoch: 0))
        }
    }

    private func cancelSecureControlWaitOnQueue() {
        secureControlWait?.cancel()
        secureControlWait = nil
    }

    private func awaitSecureControlOnQueue() {
        guard remoteSecureDesktop.desktop == .winlogon, remoteSecureDesktop.control,
              secureControlWait == nil else { return }
        // The host can suppress a duplicate Hidden/NoControl publication.
        // An Off/On retry can also produce an intermediate Hidden reply.
        let wait = DispatchWorkItem { [weak self] in self?.expireSecureControlOnQueue() }
        secureControlWait = wait
        networkQueue.asyncAfter(deadline: .now() + 5, execute: wait)
    }

    private func expireSecureControlOnQueue() {
        if secureControlWait != nil { disableSecureControlOnQueue() }
    }

    private var permitsSecurePresentation: Bool {
        remoteSecureDesktop.desktop == .standard ||
            (remoteSecureDesktop.desktop == .winlogon && remoteSecureDesktopEnabled &&
                remoteSecureControlIntent && remoteSecureDesktop.control)
    }

    private func publishRemoteSecureDesktopOnQueue() {
        refreshRemoteUdpOnQueue()
        let secure = remoteSecureDesktop, generation = connectionGeneration
        if classicRemote, secure.supported || remoteFeatures.selectedAVCBitrate {
            handleRemoteSettings(.available(remoteSettingsAvailability))
        }
        let publication = remoteSecureDesktopPublicationClock.advance()
        let status: RemoteSecureDesktopState.CoverStatus
        if secureControlWait != nil || automaticSecureRetry != nil { status = .opening }
        else if secureControlDeclined { status = .noControl }
        else { status = secure.coverStatus }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.connectionGenerationClock.current == generation,
                  self.remoteSecureDesktopPublicationClock.current == publication else { return }
            if secure.desktop == .winlogon, !secure.covered,
               !self.remoteSecureDesktopEnabled || !self.remoteSecureControlIntent { return }
            self.remoteSecureDesktopSupported = secure.supported
            self.remoteSecureCoverStatus = status
            self.remoteSecureDesktopCovered = secure.covered
            self.secureSoftwareRoute = secure.softwareRoute
            self.remoteSecureDesktopControl = secure.control
            self.remoteSecureDesktopCanSas = secure.canSas
            if self.focusManaged { self.focusAuthorityChanged?(false) }
        }
    }

    private func sendRemoteSecureDesktopOnQueue(_ message: RemoteSecureDesktopProtocol.Message) {
        guard let payload = RemoteSecureDesktopProtocol.encode(message) else { return }
        guard case .request(.presented, _, _, _) = message else {
            sendWireMessage(type: message.type, payload: payload, sequence: 0)
            return
        }
        let generation = connectionGeneration, presentation = securePresentation
        sendWireMessage(type: message.type, payload: payload, sequence: 0) { [weak self] error in
            guard let self, let presentation else { return }
            if error != nil {
                self.recordDiagnosticLine(presentation.diagnostic(.ackFailed))
                return
            }
            // A stale packet discarded by the writer also completes with nil.
            guard generation == self.connectionGeneration,
                  self.remoteSecureDesktop.revision == presentation.revision,
                  self.remoteSecureDesktop.hasPresentedBarrier else { return }
            self.recordDiagnosticLine(presentation.diagnostic(.ackWritten))
        }
    }

    private func submitSecureIDROnQueue(_ presentation: SecurePresentation, idr: (bytes: Data, lengthPrefixed: Bool),
                                        receivedAt: TimeInterval) {
        reservedSecureIDR = idr
        mirrorDecoderLock.lock()
        secureOutput = SecureOutput(presentation: presentation, winlogon: remoteSecureDesktop.desktop == .winlogon)
        mirrorDecoderLock.unlock()
        let remaining = presentation.started + SecurePresentation.timeout - CACurrentMediaTime()
        guard remaining > 0, permitsSecurePresentation else {
            expireSecurePresentationOnQueue(presentation)
            return
        }
        networkQueue.asyncAfter(deadline: .now() + remaining) { [weak self] in
            self?.expireSecurePresentationOnQueue(presentation)
        }
        recordDiagnosticLine(presentation.diagnostic(.admitted))
        decoder.authorizeCaptureOutput(sequence: presentation.sequence, generation: presentation.decoder)
        #if targetEnvironment(simulator)
        if let decode = captureTargetDecodeForTesting {
            decode(idr.bytes, presentation.sequence, presentation.decoder)
            return
        }
        #endif
        decoder.processInputData(idr.bytes, sequence: presentation.sequence, isIDR: true,
                                 isLengthPrefixed: idr.lengthPrefixed, receivedAt: receivedAt,
                                 phoneCodec: classicRemote ? activeVideoCodec : nil,
                                 lifetime: SecurePresentation.timeout)
    }

    private func currentSecurePresentation(_ presentation: SecurePresentation) -> Bool {
        guard let current = securePresentation, current.decoder == decoder.currentSessionGeneration else { return false }
        return presentation.matches(connection: connectionGeneration, revision: remoteSecureDesktop.revision,
                                    sequence: current.sequence, decoder: current.decoder)
    }

    private func repairSecurePresentationOnQueue(_ failed: SecurePresentation) {
        guard currentSecurePresentation(failed), let idr = reservedSecureIDR else { return }
        guard secureControlSurfaceSelected, !standby.dropsVideo, permitsSecurePresentation,
              nextMirrorDecoder < UInt64.max,
              let next = remoteSecureDesktop.repair(failed, decoder: nextMirrorDecoder + 1, now: CACurrentMediaTime()) else {
            expireSecurePresentationOnQueue(failed)
            return
        }
        retireSecureOutputOnQueue()
        rebuildSecureDecoderOnQueue()
        if focusDecoder == failed.decoder { focusDecoder = next.decoder }
        recordDiagnosticLine("[REMOTE] secure.repair local=\(next.repairs)")
        submitSecureIDROnQueue(next, idr: idr, receivedAt: CACurrentMediaTime())
    }

    private func expireSecurePresentationOnQueue(_ presentation: SecurePresentation) {
        guard currentSecurePresentation(presentation),
              remoteSecureDesktop.expirePresentation(sequence: presentation.sequence, decoder: presentation.decoder) else { return }
        recordDiagnosticLine(presentation.diagnostic(.expired))
        retireSecureOutputOnQueue()
        retrySecurePresentationOnQueue(automatic: true)
    }

    @MainActor func retrySecurePresentation() {
        let generation = connectionGenerationClock.current, binding = focusBinding
        networkQueue.async { [weak self] in
            guard let self, self.connectionGeneration == generation, self.focusMediaBinding == binding,
                  self.secureControlSurfaceSelected, self.remoteSecureDesktop.presentationFailed else { return }
            self.secureRetries.resetWinlogon()
            self.retrySecurePresentationOnQueue(automatic: false)
        }
    }

    private func retrySecurePresentationOnQueue(automatic: Bool) {
        guard secureControlSurfaceSelected, !automatic || !standby.dropsVideo, permitsSecurePresentation else {
            publishRemoteSecureDesktopOnQueue()
            return
        }
        if remoteSecureDesktop.desktop == .standard {
            // Default has no request for a replacement pair.
            guard !automatic || secureRetries.takeReconnect(now: CACurrentMediaTime()) else {
                publishRemoteSecureDesktopOnQueue()
                return
            }
            if automatic { recordDiagnosticLine("[REMOTE] secure.repair reconnect") }
            manualReconnectHealthy = false
            handleStreamError("Secure desktop first picture was not presented.")
            return
        }
        guard !automatic || secureRetries.takeWinlogon(), let off = remoteSecureDesktop.setControl(false) else {
            publishRemoteSecureDesktopOnQueue()
            return
        }
        if automatic {
            automaticSecureRetry = (focusMediaBinding, false)
            recordDiagnosticLine("[REMOTE] secure.repair off_on=\(secureRetries.winlogon)")
        }
        fenceRemoteSecureDesktopOnQueue(.fence)
        sendRemoteSecureDesktopOnQueue(off)
        requestSecureControlIfEligibleOnQueue()
    }

    private func beginPhoneReceiveDiagnostics(generation: UInt64) {
        guard phoneRx?.generation == generation else { return }
        let deadline = DispatchWorkItem { [weak self] in
            self?.summarizePhoneReceive(generation: generation)
        }
        phoneRx?.deadline = deadline
        scheduleConnectionWork(after: 5, execute: deadline)
    }

    private func summarizePhoneReceive(generation: UInt64) {
        guard let rx = phoneRx, rx.generation == generation, generation == connectionGeneration,
              committedTransportGeneration == generation, let deadline = rx.deadline else { return }
        deadline.cancel()
        phoneRx?.deadline = nil
        guard !rx.sawOffer || !rx.sawVideo else { return }
        phoneReceiveLine(.missing(offer: !rx.sawOffer, video: !rx.sawVideo), generation: generation)
    }

    private func phoneReceiveLine(_ receipt: ConnectionJournal.PhoneReceive, generation: UInt64) {
        journal(.phoneReceive(receipt), generation: generation)
        let line = "[REMOTE] \(receipt.name) generation=\(generation) \(receipt.details)"
        #if targetEnvironment(simulator)
        phoneRxDiagnosticForTesting?(line)
        #endif
        recordDiagnosticLine(line)
    }

    private func recordPhoneDesktop(from previous: RemoteSecureDesktopProtocol.Desktop,
                                    context: RemoteInputContextCommand?, changed: Bool) {
        guard let rx = phoneRx, rx.generation == connectionGeneration else { return }
        if let context {
            guard changed || rx.context?.state != context.state || rx.context?.desktop != context.desktop else { return }
            phoneRx?.context = (context.state, context.desktop)
        } else if !changed { return }
        phoneReceiveLine(.desktop(secure: remoteSecureDesktop.supported, context: context?.state ?? rx.context?.state,
            old: previous, new: remoteSecureDesktop.desktop, fromContext: context != nil,
            covered: remoteSecureDesktop.covered, expectsIDR: remoteSecureDesktop.expectsIDR,
            decoder: decoder.currentSessionGeneration), generation: rx.generation)
    }

    private func recordPhoneMediaRejection(_ message: WireMessage, generation: UInt64, reason: StaticString) {
        switch message.header.type {
        case .remoteUdpLane where message.payload.count == 128: recordPhoneOffer(reason, generation: generation)
        case .video, .remoteTimedVideo: recordPhoneVideo(reason, generation: generation)
        default: break
        }
    }

    private func recordPhoneOffer(_ decision: StaticString, generation: UInt64) {
        guard let rx = phoneRx, !rx.sawOffer, rx.generation == generation, generation == connectionGeneration else { return }
        phoneRx?.sawOffer = true
        phoneReceiveLine(.offer(decision), generation: generation)
    }

    private func recordPhoneVideo(_ decision: StaticString, generation: UInt64) {
        guard let rx = phoneRx, !rx.sawVideo, rx.generation == generation, generation == connectionGeneration else { return }
        phoneRx?.sawVideo = true
        phoneReceiveLine(.video(decision), generation: generation)
    }

    private func receiveRemoteSecureDesktopOnQueue(_ header: WireHeader, payload: Data) {
        guard remoteInputConnection, remoteSecureDesktop.supported,
              let message = RemoteSecureDesktopProtocol.decode(type: header.type, payload: payload, flags: header.flags) else {
            handleStreamError("Invalid secure desktop state."); return
        }
        if case let .sasAvailability(available) = message {
            remoteSecureDesktop.updateSasAvailability(available)
            publishRemoteSecureDesktopOnQueue()
            return
        }
        let previous = remoteSecureDesktop.desktop
        let change = remoteSecureDesktop.receive(message, adaptiveOwner: hasAdaptiveDesktopOwner,
                                                timedVideo: remoteTimedVideoLatched)
        if change != .unchanged, case let .state(desktop, phase, _, _, reason, revision, _, sequence) = message {
            secureRetries.observe(desktop)
            // Only the intermediate response to our own Off belongs to a queued retry.
            if let retry = automaticSecureRetry, !retry.offAdmitted || desktop != .winlogon || reason != .noControl {
                cancelPendingControlOnQueue()
            }
            // A late response after opt-out cannot revive the opening spinner.
            secureControlDeclined = desktop == .winlogon && !remoteSecureDesktop.control &&
                (phase == .preparing || phase == .firstFrame)
            if desktop == .winlogon, reason == .noControl {
                awaitSecureControlOnQueue()
            } else {
                cancelSecureControlWaitOnQueue()
            }
            if phase == .preparing {
                let generation = connectionGeneration
                networkQueue.asyncAfter(deadline: .now() + 9) { [weak self] in
                    guard let self, self.connectionGeneration == generation,
                          self.remoteSecureDesktop.expirePreparation(revision: revision) else { return }
                    self.publishRemoteSecureDesktopOnQueue()
                }
            }
            recordDiagnosticLine("[REMOTE] secure.state desktop=\(desktop) phase=\(phase) reason=\(reason) " +
                                 "revision=\(revision) sequence=\(sequence)")
        }
        fenceRemoteSecureDesktopOnQueue(change, previous: previous)
        if change != .reconnect, case let .state(_, .firstFrame, _, _, _, _, _, sequence) = message {
            let generation = connectionGeneration, revision = remoteSecureDesktop.revision
            networkQueue.asyncAfter(deadline: .now() + 5) { [weak self] in
                guard let self, self.connectionGeneration == generation,
                      self.remoteSecureDesktop.revision == revision,
                      self.remoteSecureDesktop.awaitsWireIDR(sequence: sequence) else { return }
                self.handleStreamError("Missing secure desktop first picture.")
            }
        }
    }

    // A pending probe also consumes the host's single negotiation opportunity.
    private var hasAdaptiveDesktopOwner: Bool { qualitySession != nil || qualityProbe.phase == .waiting }

    private func fenceRemoteSecureDesktopOnQueue(_ change: RemoteSecureDesktopState.Change,
                                                  previous: RemoteSecureDesktopProtocol.Desktop? = nil,
                                                  context: RemoteInputContextCommand? = nil) {
        guard change != .unchanged else { return }
        healthPause = true
        func recordFence() {
            if let previous { recordPhoneDesktop(from: previous, context: context, changed: true) }
        }
        retireSecureOutputOnQueue()
        if remoteSecureDesktop.desktop != .winlogon {
            cancelSecureControlWaitOnQueue()
            secureControlDeclined = false
        }
        if change == .retireAdaptive {
            resetAdaptiveMediaOnQueue(preserveHostPreference: true)
        }
        remoteUdpLane?.retire(.desktop)
        resetRemoteTimedVideoOnQueue()
        updateRemoteAudioSuspensionOnQueue()
        if remoteSecureDesktop.needsKeyframe && !remoteSecureDesktop.covered {
            beginPhoneRecoveryOnQueue(reason: "secureDesktopInvalidated", started: ProcessInfo.processInfo.systemUptime)
        }
        captureTargetVideo.reset()
        connectionVideo.reset()
        remoteFeatures.invalidateInput()
        remoteMonitorAdmission = nil
        revokeRemoteFilesOnQueue()
        publishRemoteSecureDesktopOnQueue()
        publishRemoteInputOnQueue()
        if change == .reconnect {
            recordFence()
            manualReconnectHealthy = false
            handleStreamError("Reconnecting after Windows desktop change.")
            return
        }
        guard nextMirrorDecoder != UInt64.max else {
            recordFence()
            handleStreamError("Decoder identity exhausted."); return
        }
        rebuildSecureDecoderOnQueue()
        recordFence()
    }

    private func rebuildSecureDecoderOnQueue() {
        nextMirrorDecoder += 1
        decoder.invalidate(waitForCompletion: false)
        decoder.clearAdaptiveMedia()
        mirrorDecoderLock.lock()
        remoteUdpDecoderOwner = nil
        secureDecoderOwner = (connectionGeneration, nextMirrorDecoder)
        mirrorDecoderLock.unlock()
        decoder.beginSession(generation: nextMirrorDecoder)
    }

    private func remoteUDPPreferred(hostID: Data?) -> Bool {
        guard capabilities.family == .pad, let hostID else { return RemoteUdpLane.preferred(in: streamSettingsDefaults) }
        return ClientStreamSettingsStore.remoteVideoSettings(hostID: hostID, defaults: streamSettingsDefaults).usesUDP
    }

    private var fixedRemoteBitrateOnQueue: Bool {
        BitrateSliderState.requiresUpdate(remote: classicRemote,
            h264: remoteFeatures.selectedAVC || activeVideoCodec == .h264,
            supportsChange: remoteFeatures.selectedAVCBitrate)
    }

    private func publishRemoteVideoPreference() {
        let generation = connectionGeneration
        let fixed = fixedRemoteBitrateOnQueue
        let unconfirmed = remoteFeatures.selectedAVCBitrate && !remoteSettings.confirmed
        DispatchQueue.main.async { [weak self] in
            guard let self, self.connectionGenerationClock.current == generation else { return }
            if self.remoteBitrateUnconfirmed != unconfirmed { self.remoteBitrateUnconfirmed = unconfirmed }
            if self.phoneFixedRemoteBitrate != fixed { self.phoneFixedRemoteBitrate = fixed }
        }
        guard capabilities.family == .pad, targetOnQueue == nil, let id = remoteAudioHostID else { return }
        let settings = ClientStreamSettingsStore.remoteVideoSettings(hostID: id, defaults: streamSettingsDefaults)
        let status: String
        let selectedAVC = remoteFeatures.selectedAVC || activeVideoCodec == .h264
        let negotiated = remoteUdpRequested && remoteFeatures.accepted & RemoteFeatureNegotiation.realtimeVideo != 0
        let liveUDP = negotiated && (remoteUdpLane.map { lane in
            switch lane.state {
            case .aborted, .tcpLocked: return remoteUdpAttempts.mayRetry(after: lane)
            default: return true
            }
        } ?? true)
        var hint = liveUDP ? "Changes transport without reconnecting." : "Applies at the next connection."
        let codec = selectedAVC ? "H.264" : "HEVC"
        let nextConnection = selectedAVC ? "H.264 over TCP. UDP applies at the next connection." :
            "UDP applies at the next connection."
        if remoteFeatures.offeringAVC {
            status = "Checking H.264 support"
        } else if settings.usesUDP && remoteUdpLane?.preferenceFailed == true {
            status = nextConnection
            hint = status
        } else {
            switch remoteUdpLane?.state {
            case .active: status = "\(codec) over UDP"
            case .probing, .switchPending, .committed:
                status = selectedAVC ? "H.264 over TCP. Trying UDP." : "Trying UDP"
            case .fallbackPending, .waitingForIDR: status = "Recovering over TCP"
            case .aborted, .tcpLocked:
                if !settings.usesUDP { status = "\(codec) over TCP" }
                else if remoteUdpLane?.retryPending == true && !liveUDP {
                    status = nextConnection
                    hint = status
                } else if remoteUdpLane?.retryPending == true {
                    status = selectedAVC ? "H.264 over TCP. UDP retry pending." : "UDP retry pending"
                    hint = "Waiting to retry UDP."
                } else if remoteUdpLane?.startedSocket == true {
                    status = selectedAVC ? "H.264 fell back to TCP" : "Fell back to TCP"
                    if liveUDP { hint = "Using TCP after UDP stopped." }
                } else {
                    status = nextConnection
                    hint = status
                }
            case nil:
                if settings.usesUDP && !remoteUdpRequested {
                    status = nextConnection
                    hint = status
                } else if settings.usesUDP && remoteFeatures.declinedUDP {
                    status = remoteFeatures.offeredAVC ? "\(codec) over TCP. UDP unavailable for H.264." :
                        "UDP is unavailable on this PC. Using TCP."
                    hint = status
                } else {
                    status = "\(codec) over TCP"
                }
            }
        }
        DispatchQueue.main.async { [weak self, hint] in
            guard let self, self.connectionGenerationClock.current == generation else { return }
            let previous = self.remoteVideo
            self.remoteVideo = (settings, generation, status, selectedAVC, liveUDP, hint)
            if let previous, previous.generation == generation, previous.status != status,
               UIAccessibility.isVoiceOverRunning {
                UIAccessibility.post(notification: .announcement, argument: status)
            }
        }
    }

    func setRemoteUDP(_ enabled: Bool, generation: UInt64) {
        networkQueue.async { [weak self] in
            guard let self, generation == self.connectionGeneration, self.capabilities.family == .pad,
                  self.targetOnQueue == nil, self.activeTransportKind == .wifi, let id = self.remoteAudioHostID,
                  let fingerprint = self.verifiedHostFingerprint, self.trustedCredential?.fingerprint == fingerprint else { return }
            let current = ClientStreamSettingsStore.remoteVideoSettings(hostID: id, defaults: self.streamSettingsDefaults)
            guard current.prefersUDP != enabled else { return }
            ClientStreamSettingsStore.saveRemoteUDP(enabled, hostID: id, defaults: self.streamSettingsDefaults)
            self.applyRemoteUDPPreference(enabled, generation: generation)
            self.publishRemoteVideoPreference()
        }
    }

    private func applyRemoteUDPPreference(_ enabled: Bool, generation: UInt64) {
        if deferredAVCOffer != nil {
            if enabled { acceptDeferredAVCRetryOnQueue() }
            return
        }
        // Keep the negotiated request and lane identity for Restored and RetryScheduled.
        guard let lane = remoteUdpLane else { return }
        lane.setPreferred(enabled)
        monitorRemoteUdpOnQueue(lane, generation: generation)
        requestRemoteUdpRecoveryIfDue(lane)
    }

    // Resolve the pairing again on every edit. A stale row must not recreate a forgotten pin.
    func savedRemoteVideo(for endpoint: NWEndpoint, setting preference: RemoteVideoPreference? = nil,
                          udp: Bool? = nil, completion: @escaping (RemoteVideoSettings?) -> Void) {
        networkQueue.async { [weak self] in
            guard let self, self.capabilities.family == .pad,
                  self.transportState == .idle || self.isDisconnectedOnQueue,
                  RemoteSessionPolicy.isRemoteControl(endpoint: endpoint),
                  !self.wifiTargetHasPendingCleanup(endpoint),
                  let fingerprint = self.trustedHostFingerprintStore.load(endpoint: endpoint),
                  let id = self.trustedCredentialStore.load(fingerprint: fingerprint)?.hostID else {
                DispatchQueue.main.async { completion(nil) }
                return
            }
            if let preference {
                ClientStreamSettingsStore.saveRemoteVideo(preference, hostID: id, defaults: self.streamSettingsDefaults)
            }
            if let udp {
                ClientStreamSettingsStore.saveRemoteUDP(udp, hostID: id, defaults: self.streamSettingsDefaults)
            }
            let current = ClientStreamSettingsStore.remoteVideoSettings(hostID: id, defaults: self.streamSettingsDefaults)
            DispatchQueue.main.async { completion(current) }
        }
    }

    private func publishRemoteFeatureOptions() {
        guard targetOnQueue == nil, remoteAudioHostID != nil else { return }
        let generation = connectionGeneration, reconnect = remoteFeatures.reconnectFeatures
        let declined = remoteFeatures.declinedFeatures, avc = remoteFeatures.offeredAVC
        DispatchQueue.main.async { [weak self] in
            guard let self, self.connectionGenerationClock.current == generation else { return }
            self.remoteFeatureOptions = (generation, reconnect, declined, avc)
        }
    }

    @MainActor final class ReconnectConfirmation: Identifiable {
        private var action: (() -> Void)?
        var onDismiss: (() -> Void)?
        var isPending: Bool { action != nil }

        fileprivate init(_ action: @escaping () -> Void) { self.action = action }

        func cancel() {
            action = nil
            let dismiss = onDismiss
            onDismiss = nil
            dismiss?()
        }

        func reconnect() {
            let retry = action
            cancel()
            retry?()
        }
    }

    typealias ConfirmReconnect = @MainActor (ReconnectConfirmation) -> Void
    private let reconnectQuestionClock = ConnectionGenerationClock()
    @MainActor private weak var reconnectQuestion: ReconnectConfirmation?

    private func advanceConnectionGeneration() -> UInt64 {
        deferredAVCOffer = nil
        invalidateReconnectQuestion()
        let generation = connectionGenerationClock.advance()
        resetHealth(newConnection: true)
        return generation
    }

    // Serialize replacement with confirmation on networkQueue, including questions still en route to main.
    private func invalidateReconnectQuestion() {
        _ = reconnectQuestionClock.advance()
        DispatchQueue.main.async { [weak self] in self?.reconnectQuestion?.cancel() }
    }

    private var transferActivities: Set<UUID> {
        var active = dataTransfers?.transferActivities ?? []
        if let remoteFileIO { active.formUnion(remoteFileIO.transferActivities) }
        if remoteFileAccess?.waiting == true { active.insert(remoteFileActivity) }
        return active
    }

    struct TransferStopCheck {
        let generation: UInt64
        let activities: Set<UUID>
        let message: String?

        init(generation: UInt64, activities: Set<UUID>, owner: UUID?, state: DataTransferManager.Snapshot) {
            self.generation = generation
            self.activities = activities
            guard !activities.isEmpty else { message = nil; return }
            guard let owner, owner == state.transferID, TransferPresentation.active(state.phase), state.count > 0 else {
                message = "The pending file request will stop."
                return
            }
            let saved = min(state.published, state.count)
            let remaining = state.count - saved
            let action = state.outgoing ? "Sending files." : "Receiving files."
            let effect = remaining == 0 ? "Final confirmation will stop." :
                remaining == 1 ? "The last file will stop." : "The remaining \(remaining) will stop."
            message = "\(action) \(saved) of \(state.count) saved. \(effect)"
        }

        // Completion is safe. A replacement transfer needs its own confirmation.
        func allows(generation: UInt64, active: Set<UUID>) -> Bool {
            generation == self.generation && active.isSubset(of: activities)
        }
    }

    @MainActor func transferStopCheck() -> TransferStopCheck {
        let state = transferSnapshot
        return networkQueue.sync {
            TransferStopCheck(generation: connectionGeneration, activities: transferActivities,
                              owner: (remoteFileIO ?? dataTransfers)?.activeTransferID, state: state)
        }
    }

    func allowsTransferStop(_ check: TransferStopCheck) -> Bool {
        networkQueue.sync { check.allows(generation: connectionGeneration, active: transferActivities) }
    }

    private func needsTransferConfirmation(generation: UInt64, confirmed: Set<UUID>, confirm: ConfirmReconnect?,
                                           retry: @escaping (NetworkManager, Set<UUID>) -> Void) -> Bool {
        guard connectionGeneration == generation, isForegroundActive else { return true }
        let active = transferActivities
        guard !active.isSubset(of: confirmed) else { return false }
        guard let confirm else { return true }
        let ticket = reconnectQuestionClock.current
        DispatchQueue.main.async { [weak self] in
            guard let self, self.connectionGenerationClock.current == generation,
                  self.reconnectQuestionClock.current == ticket else { return }
            let prompt = ReconnectConfirmation { [weak self] in
                self?.networkQueue.async { [weak self] in
                    guard let self, self.connectionGeneration == generation, self.isForegroundActive,
                          self.reconnectQuestionClock.current == ticket else { return }
                    retry(self, active)
                }
            }
            self.reconnectQuestion = prompt
            confirm(prompt)
        }
        return true
    }

    func setRemoteVideoPreference(_ preference: RemoteVideoPreference, generation: UInt64? = nil,
                                  confirm: ConfirmReconnect? = nil) {
        let generation = generation ?? connectionGenerationClock.current
        networkQueue.async { [weak self] in
            guard let self, self.connectionGeneration == generation else { return }
            self.invalidateReconnectQuestion()
            self.reconnectVerifiedPC(generation: generation, codec: preference, confirm: confirm)
        }
    }

    func reconnectForFeature(_ feature: UInt64, generation: UInt64, confirm: @escaping ConfirmReconnect) {
        networkQueue.async { [weak self] in
            guard let self, self.connectionGeneration == generation else { return }
            self.invalidateReconnectQuestion()
            self.reconnectVerifiedPC(generation: generation, feature: feature, confirm: confirm)
        }
    }

    private func reconnectVerifiedPC(generation: UInt64, codec: RemoteVideoPreference? = nil,
                                     feature: UInt64 = 0, enableAudio: Bool = false, confirmed: Set<UUID> = [],
                                     confirm: ConfirmReconnect? = nil) {
        guard connectionGeneration == generation,
              targetOnQueue == nil, activeTransportKind == .wifi, let id = remoteAudioHostID,
              let endpoint = connectionSelectedEndpoint, let fingerprint = verifiedHostFingerprint,
              trustedCredential?.fingerprint == fingerprint else { return }
        if let codec {
            guard capabilities.family == .pad,
                  ClientStreamSettingsStore.remoteVideo(hostID: id, defaults: streamSettingsDefaults) != codec else { return }
        } else if enableAudio {
            guard remoteAudioFeaturesReceived, !remoteFeatures.selectedAVC, !remoteAudioNeedsHEVC,
                  !remoteAudio.preferred, !mayReceiveRemoteAudio else { return }
        } else {
            guard remoteFeatures.reconnectFeatures & feature != 0 else { return }
            switch feature {
            case RemoteFeatureNegotiation.enhancedInput: guard remoteFeatures.resultTimedOut else { return }
            case Clipboard.features: guard remoteClipboardPreference else { return }
            case RemoteFeatureNegotiation.remoteSecureDesktopFeature: guard remoteSecureDesktopEnabled else { return }
            default: return
            }
        }
        if !capabilities.allowsCasting {
            guard pendingTrustedHostForget == nil, trustedHostCleanup[fingerprint] == nil,
                  let current = currentResumeContext, current.fingerprint == fingerprint,
                  let savedHost = phoneResumeRecord?["host"],
                  let saved = admittedEndpoint(.resume(.init(host: savedHost, port: Self.remoteControlPort),
                      remoteControl: true, saved: current)),
                  role.permits(saved), !wifiTargetHasPendingCleanup(saved),
                  let host = WifiReconnectTargetPolicy.target(from: endpoint)?.host,
                  admittedEndpoint(.resume(.init(host: host, port: Self.remoteControlPort),
                      remoteControl: true, saved: current)) == endpoint else {
                if enableAudio { rejectAdmission(.staleResume) }
                return
            }
        }
        if needsTransferConfirmation(generation: generation, confirmed: confirmed, confirm: confirm, retry: { network, active in
            network.reconnectVerifiedPC(generation: generation, codec: codec, feature: feature,
                                        enableAudio: enableAudio, confirmed: active, confirm: confirm)
        }) { return }

        let reason: String
        if let codec {
            ClientStreamSettingsStore.saveRemoteVideo(codec, hostID: id, defaults: streamSettingsDefaults)
            reason = "Reconnecting to change video mode"
        } else if enableAudio {
            ClientStreamSettingsStore.saveRemoteAudio(true, hostID: id, defaults: streamSettingsDefaults)
            journal(.disconnect("remote_audio_reconnect"))
            reason = "Reconnecting to enable PC audio"
        } else {
            reason = "Reconnecting"
        }
        teardownCurrentSession()
        setState(.disconnected(reason: reason))
        if capabilities.allowsCasting {
            connectOnQueue(to: endpoint, expectedFingerprint: fingerprint)
        } else {
            connectSavedWifiOnQueue()
        }
    }

    private func resumeLegacyVideoOnQueue() {
        remoteFeatures.lockLegacyVideo()
        publishRemoteVideoPreference()
        publishRemoteAudioOnQueue()
        requestCurrentSettingsIfNeeded(generation: connectionGeneration)
        guard !remoteFeatures.blocksLegacyControls else { return }
        beginAdaptiveProbeOnQueue()
    }

    private var awaitingRemoteAVCConfig: Bool {
        remoteInputConnection && remoteFeatures.selectedAVC && remoteAVC.preferencesSent && remoteAVC.deadline != nil &&
            targetOnQueue == nil && remoteAudioHostID != nil && activeTransportKind == .wifi
    }

    private func failRemoteAVCOnQueue() {
        reconnectEnabled = false
        handleStreamError("H.264 video unavailable on this PC. Choose HEVC and reconnect.")
    }

    private func receiveRemoteAVCConfig(_ payload: Data, generation: UInt64) {
        guard awaitingRemoteAVCConfig, let config = RemoteAVCConfiguration(payload),
              remoteAVC.prepare(config, now: ProcessInfo.processInfo.systemUptime) else {
            failRemoteAVCOnQueue()
            return
        }
        let ready = decoder.configureH264(sps: config.sps, pps: config.pps)
        guard let ack = remoteAVC.installed(serial: config.serial, generation: decoder.currentSessionGeneration,
                                            ready: ready) else { failRemoteAVCOnQueue(); return }
        if ready {
            healthAVC = (payload.loadLittleEndian(UInt32.self, at: 28), Double(payload.loadLittleEndian(UInt16.self, at: 24)),
                         Double((config.width * config.height + 449_999) / 450_000))
            activeVideoCodec = .h264
            if focusParked { parkRemoteAVCOnQueue(); decoder.invalidate() }
        } else {
            reconnectEnabled = false
        }
        sendWireMessage(type: .videoConfigAckV2, payload: ack, sequence: 0) { [weak self] error in
            guard let self, self.connectionGeneration == generation else { return }
            if !ready { self.failRemoteAVCOnQueue() }
            else if error != nil { self.handleStreamError("Video configuration acknowledgement failed.") }
            else if self.avcSettingsReady {
                self.requestCurrentSettingsIfNeeded(generation: generation)
            }
        }
    }

    private func parkRemoteAVCOnQueue() {
        guard remoteFeatures.selectedAVC else { return }
        remoteAVC.park()
        handleRemoteSettings(.available(.unavailable))
        remoteFeatures.parkAVC()
        publishRemoteInputOnQueue(contextChanged: false)
    }

    private func resumeRemoteAVCOnQueue() {
        guard remoteFeatures.selectedAVC, let config = remoteAVC.configuration else { return }
        guard decoder.configureH264(sps: config.sps, pps: config.pps),
              remoteAVC.resume(serial: config.serial, generation: decoder.currentSessionGeneration) else {
            failRemoteAVCOnQueue()
            return
        }
        requestCurrentSettingsIfNeeded(generation: connectionGeneration)
        sendVideoFeedback(reportDecodeLoss: true)
    }

    private var remoteAudioHostID: Data? {
        guard remoteInputConnection, wireAuthenticatedGeneration == connectionGeneration,
              pairedControlGeneration == connectionGeneration else { return nil }
        return trustedCredential?.hostID
    }

    private var mayReceiveRemoteAudio: Bool {
        remoteAudioHostID != nil && remoteFeatures.accepted & RemoteFeatureNegotiation.remoteAudioFeature != 0
    }

    /// Runs on main once every setting change requested so far was applied, refused or needs a confirmation.
    func afterRequestedChanges(_ done: @escaping () -> Void) {
        networkQueue.async { DispatchQueue.main.async(execute: done) }
    }

    func setRemoteAudioPreferred(_ enabled: Bool, generation: UInt64? = nil, confirm: ConfirmReconnect? = nil) {
        let generation = generation ?? connectionGenerationClock.current
        networkQueue.async { [weak self] in
            guard let self, self.connectionGeneration == generation else { return }
            self.invalidateReconnectQuestion()
            guard !self.remoteFeatures.selectedAVC, let hostID = self.remoteAudioHostID,
                  self.remoteAudioFeaturesReceived || (self.remoteAudioRequested && !self.remoteFeatures.negotiationSettled),
                  self.remoteAudio.preferred != enabled else { return }
            if enabled, self.remoteAudioFeaturesReceived, !self.mayReceiveRemoteAudio {
                // SCST 61/62 is a one-time negotiation on each TLS connection.
                self.reconnectVerifiedPC(generation: generation, enableAudio: true, confirm: confirm)
                return
            }
            ClientStreamSettingsStore.saveRemoteAudio(enabled, hostID: hostID, defaults: self.streamSettingsDefaults)
            if !enabled { self.remoteAudioOutputFailed = false }
            self.sendRemoteAudioOnQueue(self.remoteAudio.prefer(enabled))
            self.updateRemoteAudioSuspensionOnQueue()
        }
    }

    private var remoteAudioNeedsHEVC: Bool {
        guard capabilities.family == .pad, !remoteAVCUnsupported, let id = remoteAudioHostID,
              !mayReceiveRemoteAudio else { return false }
        return ClientStreamSettingsStore.remoteVideo(hostID: id, defaults: streamSettingsDefaults) == .compatibility
    }

    private func publishRemoteAudioOnQueue() {
        let preferred = remoteAudio.preferred
        let status: String?
        let denied = "PC audio was declined. Turn PC audio off and on to reconnect and retry."
        if remoteAudioHostID == nil || remoteFeatures.selectedAVC || targetOnQueue != nil {
            status = nil
        } else if !remoteAudioFeaturesReceived {
            status = remoteAudioRequested && !remoteFeatures.negotiationSettled
                ? (preferred ? "Requesting PC audio…" : "") : nil
        } else if remoteAudioNeedsHEVC {
            status = "PC audio requires HEVC. Choose HEVC in Video codec."
        } else if !preferred {
            status = mayReceiveRemoteAudio ? "" : "Turning on PC audio reconnects to the PC."
        } else if !mayReceiveRemoteAudio {
            status = remoteAudioRequested ? denied : "Choose HEVC and reconnect to request PC audio."
        } else if remoteAudioOutputFailed {
            status = "PC audio output is unavailable. Turn PC audio off and on to retry."
        } else if remoteAudio.suspended {
            status = "PC audio paused."
        } else if remoteAudio.pending != nil || remoteAudio.phase == .pending {
            status = "Waiting for PC audio…"
        } else {
            switch remoteAudio.phase {
            case .streaming: status = remoteAudio.activeEpoch == 0 ? "PC audio paused." : "PC audio is playing."
            case .paused, .denied:
                switch remoteAudio.reason {
                case .policy: status = "PC audio was declined. Turn PC audio off and on to retry."
                case .revoked: status = "PC audio was stopped. Turn PC audio off and on to retry."
                case .desktop, .session: status = "PC audio is paused."
                case .budget: status = "PC audio paused for connection bandwidth."
                default: status = "PC audio output is unavailable."
                }
            case .off, .pending: status = "PC audio is off."
            }
        }
        let locked = remoteAudioNeedsHEVC && !preferred
        let publication = remoteAudioPublicationClock.advance()
        DispatchQueue.main.async { [weak self] in
            guard let self, self.remoteAudioPublicationClock.current == publication else { return }
            if self.remoteAudioLocked != locked { self.remoteAudioLocked = locked }
            if self.remoteAudioPreferred != preferred { self.remoteAudioPreferred = preferred }
            if self.remoteAudioStatus != status { self.remoteAudioStatus = status }
        }
    }

    private func updateRemoteAudioSuspensionOnQueue() {
        let request = remoteAudio.suspend(!focusOutputAllowed || !isForegroundActive || remoteSecureDesktop.restrictsFeatures || remoteAudioOutputFailed)
        sendRemoteAudioOnQueue(request)
        updateRemoteAudioPlaybackOnQueue()
    }

    private func updateRemoteAudioPlaybackOnQueue() {
        let epoch = focusOutputAllowed ? remoteAudio.activeEpoch : 0, generation = connectionGeneration
        let failed = { [weak self] () -> Void in
            self?.networkQueue.async { [weak self] in
                guard let self, self.connectionGeneration == generation, self.remoteAudio.activeEpoch == epoch else { return }
                self.remoteAudioOutputFailed = true
                self.recordDiagnosticLine("[REMOTE_AUDIO] output=unavailable")
                self.updateRemoteAudioSuspensionOnQueue()
            }
        }
        #if targetEnvironment(simulator)
        if let remoteAudioOutputForTesting {
            remoteAudioOutputForTesting(epoch, failed)
            publishRemoteAudioOnQueue()
            return
        }
        #endif
        if let timing = remoteAudioPlayback.setEpoch(epoch, failed: failed) {
            recordDiagnosticLine("[REMOTE_AUDIO] startupMs=\(timing.startupMs ?? -1) maximumVideoHoldMs=\(timing.maximumVideoHoldMs)")
        }
        publishRemoteAudioOnQueue()
    }

    private func sendRemoteAudioOnQueue(_ request: RemoteAudioSession.Request?) {
        guard let request, mayReceiveRemoteAudio,
              let payload = RemoteAudioProtocol.encode(.set(operation: request.operation, requestId: request.id)) else { return }
        sendWireMessage(type: .remoteAudioSet, payload: payload, sequence: 0)
    }

    private func admitRemoteAudioOnQueue(_ request: RemoteAudioSession.Request) -> Bool {
        guard remoteAudio.admit(request, now: ProcessInfo.processInfo.systemUptime) else { return false }
        let generation = connectionGeneration
        networkQueue.asyncAfter(deadline: .now() + 2.05) { [weak self] in
            guard let self, self.connectionGeneration == generation, self.remoteAudio.pending == request else { return }
            let retry = self.remoteAudio.tick(now: ProcessInfo.processInfo.systemUptime)
            self.sendRemoteAudioOnQueue(retry)
            self.publishRemoteAudioOnQueue()
        }
        return true
    }

    private func resetRemoteTimedVideoOnQueue() {
        remoteTimedVideo.reset()
        remoteVideoTiming.reset()
    }

    private func recoverRemoteTimedVideoOnQueue() {
        resetRemoteTimedVideoOnQueue()
        remoteTimedVideoNeedsIDR = true
        decoder.fenceCaptureContinuation(requiringAuthorization: false)
        beginPhoneRecoveryOnQueue(reason: "timedVideoInvalidated", started: ProcessInfo.processInfo.systemUptime)
    }

    func remoteVideoPresentationDeadline(sequence: UInt32, generation: UInt64, now: TimeInterval) -> TimeInterval {
        remoteVideoTiming.deadline(sequence: sequence, generation: generation, now: now, playback: remoteAudioPlayback)
    }

    private func receiveRemoteAudioOnQueue(_ message: WireMessage, generation: UInt64) {
        let header = message.header
        guard mayReceiveRemoteAudio, let value = RemoteAudioProtocol.decode(type: header.type, payload: message.payload,
                                                                           flags: header.flags, sequence: header.sequence) else {
            if header.type == .remoteTimedVideo { recordPhoneVideo("framing", generation: generation) }
            handleStreamError("Invalid PC audio framing.")
            return
        }
        switch value {
        case let .state(phase, reason, requestID, epoch, startUs):
            if phase == .streaming && !remoteTimedVideoLatched {
                guard !remoteSecureDesktop.restrictsFeatures else {
                    handleStreamError("Timed video started during a secure desktop transition.")
                    return
                }
                if !remoteUdpTimedNegotiated { remoteUdpLane?.retire(.timed) }
                remoteTimedVideoLatched = true
                // An active timed lane already has an IDR anchor and the host capture clock.
                if remoteUdpLane?.state != .active { recoverRemoteTimedVideoOnQueue() }
            }
            let previous = (remoteAudio.phase, remoteAudio.reason)
            let request = remoteAudio.receive(phase, reason: reason, requestID: requestID, epoch: epoch, startUs: startUs)
            if previous != (remoteAudio.phase, remoteAudio.reason) {
                recordDiagnosticLine("[REMOTE_AUDIO] phase=\(remoteAudio.phase.rawValue) reason=\(remoteAudio.reason.rawValue)")
            }
            sendRemoteAudioOnQueue(request)
            updateRemoteAudioPlaybackOnQueue()
        case let .packet(sequence, epoch, captureUs, opus):
            if remoteAudio.acceptPacket(sequence: sequence, epoch: epoch, captureUs: captureUs) {
                remoteAudioPlayback.enqueue(epoch: epoch, packet: .init(sequence: sequence, captureUs: captureUs, opus: opus))
            }
        case let .timedVideo(flags, frame, total, offset, captureUs, fragment):
            guard remoteTimedVideoLatched else {
                recordPhoneVideo("negotiation", generation: generation)
                handleStreamError("Timed video arrived before PC audio streaming.")
                return
            }
            if standby.dropsVideo || focusParked { recordPhoneVideo("standby", generation: generation); return }
            if remoteUdpLane?.state == .active || remoteUdpLane?.state == .fallbackPending {
                recordPhoneVideo("transport", generation: generation); return
            }
            if offset == 0 && remoteTimedVideo.hasPartial {
                transportTelemetry.recordTimedLoss(frame: remoteTimedVideo.partialFrame, generation: generation)
                recoverRemoteTimedVideoOnQueue()
            }
            switch remoteTimedVideo.push(flags: flags, frame: frame, total: total, offset: offset,
                                         captureUs: captureUs, fragment: fragment, receivedAt: message.firstByteAt) {
            case .partial:
                break
            case .recover:
                transportTelemetry.recordTimedLoss(frame: frame, generation: generation)
                recordPhoneVideo("reassembly", generation: generation)
                recoverRemoteTimedVideoOnQueue()
            case .complete(let unit):
                let header = WireHeader(type: .video, flags: UInt16(unit.flags), payloadLength: unit.bytes.count, sequence: unit.frame)
                receiveWireVideoOnQueue(WireMessage(header: header, payload: unit.bytes, firstByteAt: unit.firstByteAt),
                                        generation: generation, timedCaptureUs: unit.captureUs)
            }
        case .set:
            handleStreamError("Unexpected client-direction PC audio request.")
        }
    }

    private func publishRemoteMonitorsOnQueue() {
        let snapshot = remoteMonitors
        let publication = remoteMonitorPublicationClock.advance()
        DispatchQueue.main.async { [weak self] in
            guard let self, self.remoteMonitorPublicationClock.current == publication else { return }
            self.remoteMonitorState = snapshot
        }
    }
    // MARK: - Session clipboard

    private typealias Clipboard = RemoteClipboardProtocol

    private struct CastingClipboardRoute: Equatable {
        let generation: UInt64
        let owner: ObjectIdentifier
        let mode: UInt8
    }

    private struct ClipboardPresentation: Equatable {
        let generation: UInt64
        let supported: Bool
        let grant: RemoteClipboardAuthority.Grant?
        let reason: Clipboard.Reason
    }

    @MainActor func setRemoteClipboardEnabled(_ enabled: Bool) {
        remoteClipboardEnabled = enabled
        streamSettingsDefaults.set(enabled, forKey: Clipboard.preferenceKey)
        if !enabled {
            remoteClipboardAuthority.update(nil, deadline: 0, transfer: nil)
            remoteClipboardPasteboard.setAutomatic(false)
            remoteClipboardPasteboard.update(supported: remoteClipboardPasteboard.supported, grant: nil, reason: .ok)
            clearClipboardMissedCopyNotice()
        }
        networkQueue.async { [weak self] in self?.refreshClipboardOnQueue(forceDisable: !enabled) }
    }

    @MainActor func setAutomaticClipboardSending(_ enabled: Bool) {
        automaticClipboardSending = enabled
        streamSettingsDefaults.set(enabled, forKey: Clipboard.automaticPreferenceKey)
        remoteClipboardPasteboard.setAutomatic(enabled)
        if !enabled {
            networkQueue.async { [weak self] in
                guard let self, self.remoteClipboardOutgoingAutomatic else { return }
                self.cancelRemoteClipboardTransfer(.superseded)
            }
        }
    }

    @MainActor func setRemoteClipboardSceneActive(_ active: Bool) {
        remoteClipboardAuthority.setSceneActive(active)
        if !active {
            remoteClipboardPasteboard.sceneDidResign()
            clearClipboardMissedCopyNotice()
        }
        networkQueue.async { [weak self] in self?.refreshClipboardOnQueue(forceDisable: !active) }
    }

    private var remoteClipboardPreference: Bool {
        streamSettingsDefaults.bool(forKey: Clipboard.preferenceKey)
    }

    private static func automaticClipboardPreference(in defaults: UserDefaults) -> Bool {
        defaults.object(forKey: Clipboard.automaticPreferenceKey) as? Bool ?? true
    }

    private var wantsRemoteClipboard: Bool { remoteAudioHostID != nil && remoteClipboardPreference }

    private var remoteClipboardNegotiated: Bool {
        remoteAudioHostID != nil && remoteFeatures.accepted & Clipboard.features == Clipboard.features
    }

    private var currentCastingClipboardRoute: CastingClipboardRoute? {
        guard !remoteInputConnection, wireAuthenticatedGeneration == connectionGeneration,
              pairedControlGeneration == connectionGeneration, committedTransportGeneration == connectionGeneration,
              let owner = activeControlConnection, let mode = committedRealtimeMode else { return nil }
        return CastingClipboardRoute(generation: connectionGeneration, owner: ObjectIdentifier(owner), mode: mode)
    }

    private var castingClipboardNegotiated: Bool {
        guard let route = castingClipboardRoute else { return false }
        return route == currentCastingClipboardRoute && remoteClipboardLease.nonce != nil
    }

    private var clipboardNegotiated: Bool { remoteClipboardNegotiated || castingClipboardNegotiated }

    private var mayNegotiateCastingClipboard: Bool {
        remoteClipboardPreference && remoteClipboardAuthority.sceneActive && isForegroundActive &&
            !connectionSwitch.inputBlocked && !connectionHandoffInProgress && !captureAvailability.inputBlocked
    }

    private func refreshClipboardOnQueue(forceDisable: Bool = false) {
        if let route = castingClipboardRoute, route != currentCastingClipboardRoute ||
            (castingClipboardChallenge != nil && (forceDisable || !mayNegotiateCastingClipboard)) {
            castingClipboardRoute = nil
            resetRemoteClipboard()
        }
        if !forceDisable, castingClipboardRoute == nil, mayNegotiateCastingClipboard,
           let route = currentCastingClipboardRoute {
            let nonce = UUID().uuid
            let challenge = withUnsafeBytes(of: nonce) { Data($0) }
            castingClipboardRoute = route
            castingClipboardChallenge = challenge
            castingClipboardDeadline = ProcessInfo.processInfo.systemUptime + 2
            sendWireMessage(type: .ping, payload: challenge, sequence: 0, flags: Clipboard.castingCapability)
        }
        tickRemoteClipboard(forceDisable: forceDisable)
    }

    private func receiveCastingClipboardPong(_ payload: Data, flags: UInt16) -> Bool {
        guard !remoteInputConnection else { return false }
        let capability = flags == Clipboard.castingCapability
        guard let route = castingClipboardRoute, route == currentCastingClipboardRoute,
              let owner = activeControlConnection, let challenge = castingClipboardChallenge,
              capability || challenge == payload else {
            return capability
        }
        castingClipboardChallenge = nil
        guard capability, challenge == payload,
              ProcessInfo.processInfo.systemUptime < castingClipboardDeadline else { return true }
        guard mayNegotiateCastingClipboard else {
            castingClipboardRoute = nil
            return true
        }
        // USB identity can be proved over raw TCP. Only the nonsensitive probe may use that stream.
        #if targetEnvironment(simulator)
        let tls = castingClipboardTLSForTesting ?? (owner.metadata(definition: NWProtocolTLS.definition) is NWProtocolTLS.Metadata)
        #else
        let tls = owner.metadata(definition: NWProtocolTLS.definition) is NWProtocolTLS.Metadata
        #endif
        if tls { beginRemoteClipboard(casting: true) }
        return true
    }

    private var remoteClipboardEligible: Bool {
        guard clipboardNegotiated, remoteClipboardPreference, remoteClipboardAuthority.sceneActive,
              isForegroundActive, committedTransportGeneration == connectionGeneration,
              !captureAvailability.inputBlocked else { return false }
        if castingClipboardNegotiated {
            return mayNegotiateCastingClipboard && mirrorControl.ownsClipboardControl
        }
        return remoteFeatures.inputReady && remoteFeatures.context?.desktop == 1 && !remoteSecureDesktop.restrictsFeatures
    }

    private var remoteClipboardGrant: RemoteClipboardAuthority.Grant? {
        guard let state = remoteClipboardLease.grant, remoteClipboardEligible,
              ProcessInfo.processInfo.systemUptime < remoteClipboardLease.validUntil else { return nil }
        return RemoteClipboardAuthority.Grant(token: state.token, epoch: state.epoch,
                                               directions: state.directions, maxBytes: state.maxBytes)
    }

    private func beginRemoteClipboard(casting: Bool = false) {
        guard casting || remoteClipboardNegotiated, let hello = remoteClipboardLease.start(),
              let nonce = remoteClipboardLease.nonce else { return }
        // On a same-stream route change, parse bounded late frames and drop them in the lease handler.
        if casting { castingClipboardParserGeneration = connectionGeneration }
        sendWireMessage(type: casting ? .castingClipboardHello : hello.type, payload: hello.encode(), sequence: 0) { [weak self] error in
            guard let self, error != nil, self.remoteClipboardLease.nonce == nonce else { return }
            if casting { self.castingClipboardRoute = nil }
            self.resetRemoteClipboard()
        }
        let timer = DispatchSource.makeTimerSource(queue: networkQueue)
        timer.schedule(deadline: .now() + .milliseconds(200), repeating: .milliseconds(200), leeway: .milliseconds(10))
        timer.setEventHandler { [weak self] in self?.tickRemoteClipboard() }
        remoteClipboardTimer = timer
        timer.resume()
        publishRemoteClipboard(supported: true)
    }

    private func resetRemoteClipboard() {
        castingClipboardChallenge = nil
        castingClipboardDeadline = 0
        remoteClipboardTimer?.cancel()
        remoteClipboardTimer = nil
        remoteClipboardLease = RemoteClipboardLease()
        remoteClipboardCounter = 0
        retireRemoteClipboardGrant()
        publishRemoteClipboard(supported: false)
    }

    private func retireRemoteClipboardGrant() {
        clearRemoteClipboardTransfer()
        remoteClipboardPeerOrigin = nil
        remoteClipboardPeerCounter = 0
        remoteClipboardSeenUpdates.removeAll()
        remoteClipboardStatusHistory.removeAll()
    }

    private func updateRemoteClipboardFence() {
        let state = remoteClipboardGrant != nil ? remoteClipboardLease.grant : nil
        remoteClipboardAuthority.update(state, deadline: remoteClipboardLease.validUntil,
                                        transfer: remoteClipboardTransfer)
    }

    private func publishRemoteClipboard(supported: Bool) {
        updateRemoteClipboardFence()
        let result = ClipboardPresentation(generation: connectionGeneration, supported: supported,
                                           grant: remoteClipboardGrant, reason: remoteClipboardLease.reason)
        let remote = remoteInputConnection
        let previous = remoteClipboardPresentation
        guard previous != result else { return }
        remoteClipboardPresentation = result
        DispatchQueue.main.async { [weak self] in
            guard let self, !result.supported || self.connectionGenerationClock.current == result.generation else { return }
            self.remoteClipboardPasteboard.update(supported: result.supported, grant: result.grant, reason: result.reason)
            if previous?.grant != result.grant {
                self.clearClipboardMissedCopyNotice()
                if result.grant != nil {
                    self.remoteClipboardPasteboard.setAutomatic(self.automaticClipboardSending, restoring: remote)
                }
            }
        }
    }

    private func tickRemoteClipboard(forceDisable: Bool = false) {
        guard remoteClipboardLease.nonce != nil else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let previous = remoteClipboardLease.grant
        let signal = remoteClipboardLease.tick(eligible: !forceDisable && remoteClipboardEligible, now: now,
                                               requestTimeout: castingClipboardNegotiated ? 15 : 3)
        if previous != remoteClipboardLease.grant { retireRemoteClipboardGrant() }
        if let signal { sendWireMessage(type: signal.type, payload: signal.encode(), sequence: 0) }
        publishRemoteClipboard(supported: clipboardNegotiated)
        if remoteClipboardTransfer?.expired(now: now) == true {
            cancelRemoteClipboardTransfer(.timeout)
        }
    }

    private func remoteClipboardPacketIsCurrent(_ data: Data, startingWrite: Bool = false) -> Bool {
        guard data.count >= WireProtocol.headerSize, Self.isClipboardPacket(data[5], flags: Self.wireFlags(data)),
              let type = WireMessageType(rawValue: data[5]) else { return true }
        let now = ProcessInfo.processInfo.systemUptime
        let payload = data.dropFirst(WireProtocol.headerSize)
        if type == .ping {
            return castingClipboardRoute == currentCastingClipboardRoute && castingClipboardChallenge == payload &&
                now < castingClipboardDeadline && mayNegotiateCastingClipboard
        }
        let codecType = type == .castingClipboardHello ? .clipboardHello : type
        guard clipboardNegotiated, let message = Clipboard.decode(type: codecType, payload: payload) else { return false }
        switch message {
        case .hello(_, _, _, let nonce):
            return remoteClipboardLease.nonce == nonce && (type == .castingClipboardHello
                ? castingClipboardNegotiated && now < castingClipboardDeadline && mayNegotiateCastingClipboard
                : remoteClipboardNegotiated)
        case .control(let action, _, let id, _, let nonce):
            guard remoteClipboardLease.nonce == nonce, action == .disable || remoteClipboardEligible,
                  remoteClipboardLease.mayWrite(action, id: id, now: now) else { return false }
            if startingWrite, action == .renew {
                guard remoteClipboardLease.admitRenew(id, now: now) else { return false }
                updateRemoteClipboardFence()
            }
            return true
        default:
            guard let grant = remoteClipboardGrant, let prefix = message.prefix,
                  grant.token == prefix.token, grant.epoch == prefix.epoch else { return false }
            switch message {
            case .cancel, .result, .response(_, false, _, _): return true
            default:
                return remoteClipboardTransfer?.offer.prefix == prefix &&
                    (!remoteClipboardOutgoingAutomatic || Self.automaticClipboardPreference(in: streamSettingsDefaults))
            }
        }
    }

    private static func wireFlags(_ data: Data) -> UInt16 { UInt16(data[6]) | UInt16(data[7]) << 8 }

    private static func isClipboardPacket(_ type: UInt8, flags: UInt16) -> Bool {
        (84...92).contains(type) || type == WireMessageType.castingClipboardHello.rawValue ||
            (type == WireMessageType.ping.rawValue && flags == Clipboard.castingCapability)
    }

    private func sendRemoteClipboard(_ message: Clipboard.Message, completion: @escaping (Bool) -> Void = { _ in }) {
        sendWireMessage(type: message.type, payload: message.encode(), sequence: 0, bulk: true) { error in
            completion(error == nil)
        }
    }

    @MainActor private func clearClipboardMissedCopyNotice() {
        clipboardNoticeTask?.cancel()
        clipboardNoticeTask = nil
        if clipboardMissedCopyNotice != nil { clipboardMissedCopyNotice = nil }
    }

    private func noticeMissedClipboardCopy(grant: RemoteClipboardAuthority.Grant) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.remoteClipboardAuthority.allows(grant, direction: 2) else { return }
            self.clipboardMissedCopyNotice = "A copy on the PC was missed - copy it again"
            self.clipboardNoticeTask?.cancel()
            self.clipboardNoticeTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 4_000_000_000)
                guard !Task.isCancelled else { return }
                self?.clearClipboardMissedCopyNotice()
            }
        }
    }

    private func recordClipboardUpdate(_ id: UUID) -> Bool {
        guard !remoteClipboardSeenUpdates.contains(id), !remoteClipboardStatusHistory.contains(id) else { return false }
        remoteClipboardSeenUpdates.append(id)
        if remoteClipboardSeenUpdates.count > 128 { remoteClipboardSeenUpdates.removeFirst() }
        // A late transfer cancel must not become a missed-copy notice after replay-cache eviction.
        if remoteClipboardStatusHistory.count < Self.clipboardStatusHistoryLimit {
            remoteClipboardStatusHistory.insert(id)
        }
        return true
    }

    private func noticeRemoteClipboard(_ notice: String?, grant: RemoteClipboardAuthority.Grant) {
        let generation = connectionGeneration
        DispatchQueue.main.async { [weak self] in
            guard let self, self.connectionGenerationClock.current == generation else { return }
            self.remoteClipboardPasteboard.setTransferNotice(notice, grant: grant)
        }
    }

    private func clearRemoteClipboardTransfer() {
        let hadTransfer = remoteClipboardTransfer != nil
        remoteClipboardTransfer = nil
        remoteClipboardOutgoingAutomatic = false
        updateRemoteClipboardFence()
        if hadTransfer {
            controlChannelWriter.discardPending(where: { [weak self] data in
                guard let self, data.count >= WireProtocol.headerSize, (87...92).contains(data[5]) else { return false }
                return !self.remoteClipboardPacketIsCurrent(data)
            }, error: .posix(.ECANCELED))
        }
    }

    private func cancelRemoteClipboardTransfer(_ reason: Clipboard.Reason) {
        guard let transfer = remoteClipboardTransfer else { return }
        clearRemoteClipboardTransfer()
        if let grant = remoteClipboardGrant {
            sendRemoteClipboard(.cancel(transfer.offer.prefix, reason))
            if reason != .superseded { noticeRemoteClipboard("Clipboard transfer ended.", grant: grant) }
        }
    }

    private func offerRemoteClipboard(grant: RemoteClipboardAuthority.Grant, revision: Int, content: RemoteClipboardContent,
                                      automatic: Bool) {
        guard remoteClipboardGrant == grant, grant.directions & 1 != 0,
              !automatic || Self.automaticClipboardPreference(in: streamSettingsDefaults),
              let state = remoteClipboardLease.grant, state.formats & content.format.rawValue != 0,
              content.bytes.count <= state.maxBytes, let origin = remoteClipboardLease.nonce else { return }
        let prefix = Clipboard.Prefix(token: grant.token, epoch: grant.epoch, update: UUID())
        guard recordClipboardUpdate(prefix.update) else { return }
        cancelRemoteClipboardTransfer(.superseded)
        remoteClipboardCounter += 1
        let offer = Clipboard.Offer(prefix: prefix, format: content.format, formats: content.formats,
                                    length: content.bytes.count, origin: origin, counter: remoteClipboardCounter,
                                    revision: UInt64(truncatingIfNeeded: revision), digest: content.digest)
        remoteClipboardTransfer = RemoteClipboardTransfer(offer: offer, outgoingBytes: content.bytes,
                                                          now: ProcessInfo.processInfo.systemUptime)
        remoteClipboardOutgoingAutomatic = automatic
        updateRemoteClipboardFence()
        noticeRemoteClipboard("Sending clipboard?", grant: grant)
        sendRemoteClipboard(.offer(offer)) { [weak self] sent in self?.remoteClipboardSendCompleted(prefix, sent: sent) }
    }

    private func remoteClipboardSendCompleted(_ prefix: Clipboard.Prefix, sent: Bool) {
        if !sent, remoteClipboardTransfer?.offer.prefix == prefix { cancelRemoteClipboardTransfer(.busy) }
    }

    private func sendNextRemoteClipboardChunk(_ prefix: Clipboard.Prefix) {
        guard remoteClipboardGrant != nil, let state = remoteClipboardLease.grant,
              let transfer = remoteClipboardTransfer, transfer.offer.prefix == prefix,
              let next = transfer.next(maxChunk: state.maxChunk, now: ProcessInfo.processInfo.systemUptime) else { return }
        sendRemoteClipboard(next) { [weak self] sent in
            guard let self else { return }
            if sent { self.sendNextRemoteClipboardChunk(prefix) }
            else { self.remoteClipboardSendCompleted(prefix, sent: false) }
        }
    }

    private func receiveRemoteClipboard(type: WireMessageType, flags: UInt16, payload: Data) {
        if !remoteInputConnection, !castingClipboardNegotiated { return }
        guard clipboardNegotiated, let message = Clipboard.decode(type: type, payload: payload, flags: flags) else {
            handleStreamError("Invalid remote clipboard frame.")
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        if case .state(let state) = message {
            let previous = remoteClipboardLease.grant
            remoteClipboardLease.receive(state, eligible: remoteClipboardEligible, now: now)
            if previous != remoteClipboardLease.grant { retireRemoteClipboardGrant() }
            tickRemoteClipboard()
            return
        }
        guard let grant = remoteClipboardGrant, let state = remoteClipboardLease.grant,
              let prefix = message.prefix, grant.token == prefix.token, grant.epoch == prefix.epoch else { return }

        if case .offer(let offer) = message {
            acceptRemoteClipboardOffer(offer, grant: grant, state: state, now: now)
            return
        }
        guard let transfer = remoteClipboardTransfer, transfer.offer.prefix == prefix else {
            if case .cancel(_, let reason) = message, grant.directions & 2 != 0,
               reason == .clipboardBusy || reason == .timeout,
               remoteClipboardStatusHistory.count < Self.clipboardStatusHistoryLimit,
               remoteClipboardStatusHistory.insert(prefix.update).inserted {
                noticeMissedClipboardCopy(grant: grant)
            }
            return
        }
        if transfer.expired(now: now) { cancelRemoteClipboardTransfer(.timeout); return }
        switch message {
        case .response(_, let accepted, _, _):
            guard transfer.outgoing else { return }
            if !accepted {
                clearRemoteClipboardTransfer()
                noticeRemoteClipboard("The PC declined this clipboard item.", grant: grant)
            } else if transfer.accept(revision: 0, now: now) {
                sendNextRemoteClipboardChunk(prefix)
            }
        case .chunk(_, let index, let offset, let data):
            guard transfer.append(index: index, offset: offset, data: data, maxChunk: state.maxChunk, now: now) else {
                cancelRemoteClipboardTransfer(.invalidChunk); return
            }
        case .end(_, let length, let digest):
            guard let revision = transfer.revision, let bytes = transfer.finish(length: length, digest: digest, now: now) else {
                cancelRemoteClipboardTransfer(.hashMismatch); return
            }
            updateRemoteClipboardFence()
            prepareRemoteClipboardApply(transfer.offer, bytes: bytes, revision: revision, grant: grant)
        case .result(_, let applied, _, _):
            guard transfer.awaitingResult else { return }
            clearRemoteClipboardTransfer()
            noticeRemoteClipboard(applied ? "Clipboard sent to PC." : "The PC couldn't apply this clipboard item.", grant: grant)
        case .cancel:
            clearRemoteClipboardTransfer()
            noticeRemoteClipboard(nil, grant: grant)
        default: break
        }
    }

    private func acceptRemoteClipboardOffer(_ offer: Clipboard.Offer, grant: RemoteClipboardAuthority.Grant,
                                           state: Clipboard.State, now: TimeInterval) {
        guard grant.directions & 2 != 0, (remoteClipboardPeerOrigin == nil || remoteClipboardPeerOrigin == offer.origin),
              offer.origin != remoteClipboardLease.nonce, offer.counter > remoteClipboardPeerCounter,
              recordClipboardUpdate(offer.prefix.update) else { return }
        remoteClipboardPeerOrigin = offer.origin
        remoteClipboardPeerCounter = offer.counter
        guard state.formats & offer.format.rawValue != 0, offer.length <= state.maxBytes else {
            sendRemoteClipboard(.response(offer.prefix, false, offer.length > state.maxBytes ? .tooLarge : .unsupportedFormat, 0))
            return
        }

        // The host serializes valid Offers across directions. This later Offer supersedes the old one.
        clearRemoteClipboardTransfer()
        remoteClipboardTransfer = RemoteClipboardTransfer(offer: offer, now: now)
        updateRemoteClipboardFence()
        noticeRemoteClipboard("Receiving clipboard?", grant: grant)
        let generation = connectionGeneration
        DispatchQueue.main.async { [weak self] in
            guard let self, self.connectionGenerationClock.current == generation else { return }
            let revision = self.remoteClipboardPasteboard.revision(grant: grant, prefix: offer.prefix)
            self.networkQueue.async { [weak self] in
                guard let self, self.connectionGeneration == generation, self.remoteClipboardGrant == grant,
                      let transfer = self.remoteClipboardTransfer, transfer.offer.prefix == offer.prefix else { return }
                guard let revision, transfer.accept(revision: revision, now: ProcessInfo.processInfo.systemUptime) else {
                    self.cancelRemoteClipboardTransfer(.staleGrant)
                    return
                }
                self.sendRemoteClipboard(.response(offer.prefix, true, .ok, UInt64(truncatingIfNeeded: revision))) {
                    [weak self] sent in self?.remoteClipboardSendCompleted(offer.prefix, sent: sent)
                }
            }
        }
    }

    private func prepareRemoteClipboardApply(_ offer: Clipboard.Offer, bytes: Data, revision: Int,
                                             grant: RemoteClipboardAuthority.Grant) {
        let generation = connectionGeneration
        let authority = remoteClipboardAuthority
        let queued = remoteClipboardWorker.submit { [weak self] in
            guard authority.allows(grant, direction: 2, prefix: offer.prefix) else { return }
            let content = RemoteClipboardContent.prepare(bytes, format: offer.format, formats: offer.formats, fromWire: true)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.connectionGenerationClock.current == generation else { return }
                let finish: (Clipboard.Reason, Int) -> Void = { [weak self] reason, appliedRevision in
                    self?.networkQueue.async { [weak self] in
                        guard let self, self.connectionGeneration == generation, self.remoteClipboardGrant == grant,
                              self.remoteClipboardTransfer?.offer.prefix == offer.prefix else { return }
                        self.clearRemoteClipboardTransfer()
                        self.sendRemoteClipboard(.result(offer.prefix, reason == .ok, reason, UInt64(truncatingIfNeeded: appliedRevision)))
                        self.noticeRemoteClipboard(reason == .ok ? "Clipboard received from PC." : "This clipboard item couldn't be applied.", grant: grant)
                    }
                }
                if let content {
                    self.remoteClipboardPasteboard.apply(content, revision: revision, grant: grant, prefix: offer.prefix, completion: finish)
                } else { finish(.unsupportedFormat, revision) }
            }
        }
        if !queued { cancelRemoteClipboardTransfer(.busy) }
    }

    private func requestRemoteCatalogueOnQueue() {
        guard remoteInputConnection, remoteFeatures.accepted & 7 == 7,
              wireAuthenticatedGeneration == connectionGeneration,
              let request = remoteMonitors.catalogueRequest(session: remoteMonitors.session) else { return }
        sendWireMessage(type: .remoteMonitorCatalogueRequest, payload: request.encode(), sequence: 0)
    }
    public func refreshRemoteScreens() {
        let generation = connectionGenerationClock.current, session = remoteMonitorState.session
        networkQueue.async { [weak self] in
            guard let self, self.connectionGeneration == generation, self.remoteMonitors.session == session else { return }
            self.requestRemoteCatalogueOnQueue()
        }
    }
    @MainActor func updateRemoteMonitorControl(configuration: RemoteSessionInputConfiguration?, enabled: Bool, available: Bool) {
        remoteMonitorControl.update(generation: configuration?.generation ?? 0, context: configuration?.context,
            enabled: enabled, available: available)
    }
    private func remoteMonitorControlEnabled(_ control: RemoteMonitorControlAuthority.Snapshot) -> Bool {
        guard control.generation == connectionGeneration else { return false }
        if remoteMonitors.isSourceRecovery { return control.available }
        return control.enabled && control.context == remoteFeatures.context
    }
    private func mayWriteRemoteMonitorSelection(_ request: RemoteMonitorSelectCommand) -> Bool {
        let control = remoteMonitorControl.snapshot
        guard let admission = remoteMonitorAdmission, admission.requestId == request.requestId,
              admission.inputRevision == remoteFeatures.revision, admission.controlRevision == control.revision,
              wireAuthenticatedGeneration == connectionGeneration, committedTransportGeneration == connectionGeneration,
              transportState == .streaming, !displayRequestGate.isInputSuppressed else { return false }
        let inputReady = remoteFeatures.context.map { remoteFeatures.maySend(feature: 3, token: $0.token) } ?? false
        return remoteMonitors.mayWriteSelection(request, session: remoteMonitors.session,
            inputReady: inputReady, controlEnabled: remoteMonitorControlEnabled(control))
    }
    @MainActor public func requestRemoteMonitor(_ id: UInt64, catalogue: RemoteMonitorCatalogueCommand) {
        captureTargetRetireInput?()
        let generation = connectionGenerationClock.current, session = remoteMonitorState.session
        networkQueue.async { [weak self] in
            guard let self, self.connectionGeneration == generation, self.remoteMonitors.session == session,
                  self.remoteInputConnection, self.remoteFeatures.accepted & 7 == 7,
                  self.wireAuthenticatedGeneration == generation, self.committedTransportGeneration == generation,
                  self.transportState == .streaming, let connection = self.activeControlConnection else { return }
            let control = self.remoteMonitorControl.snapshot
            guard !self.displayRequestGate.isInputSuppressed,
                  let request = self.remoteMonitors.select(targetId: id, catalogue: catalogue, session: session,
                    inputReady: self.remoteFeatures.inputReady, controlEnabled: self.remoteMonitorControlEnabled(control)),
                  let payload = request.encode() else {
                self.publishRemoteMonitorsOnQueue()
                if self.remoteMonitors.needsCatalogueRefresh { self.requestRemoteCatalogueOnQueue() }
                return
            }
            self.healthPause = true
            self.remoteMonitorAdmission = (request.requestId, self.remoteFeatures.revision, control.revision)
            self.publishRemoteMonitorsOnQueue()
            // The service publishes paused/new contexts; the existing context/IDR rule owns input.
            self.sendWireMessage(type: .remoteMonitorSelectRequest, payload: payload, sequence: 0) { [weak self] error in
                guard let self, error != nil, self.connectionGeneration == generation,
                      self.activeControlConnection === connection, self.remoteMonitors.session == session else { return }
                self.remoteMonitors.selectionFailed(requestId: request.requestId, session: session)
                self.publishRemoteMonitorsOnQueue()
                self.requestRemoteCatalogueOnQueue()
            }
            self.networkQueue.asyncAfter(deadline: .now() + 10) { [weak self] in
                guard let self, self.connectionGeneration == generation, self.activeControlConnection === connection,
                      self.remoteMonitors.session == session,
                      self.remoteMonitors.pending?.request.requestId == request.requestId else { return }
                self.remoteMonitors.selectionFailed(requestId: request.requestId, session: session)
                self.publishRemoteMonitorsOnQueue()
                self.requestRemoteCatalogueOnQueue()
            }
        }
    }

    func retireIPadInputScope(expectedGeneration: UInt64) {
        networkQueue.async { [weak self] in
            guard let self, self.connectionGeneration == expectedGeneration else { return }
            self.controlChannelWriter.discardPending { data in
                CaptureAvailabilityProtocol.isNewInputPacket(data) || self.isNewRemoteV2InputPacket(data)
            }
        }
    }

    private func isNewRemoteV2InputPacket(_ data: Data) -> Bool {
        guard data.count >= 16 else { return false }
        let payload = Data(data.dropFirst(16))
        if data[5] == WireMessageType.remoteDirectTouch.rawValue { return RemoteDirectTouchCommand.decode(payload)?.terminal != true }
        if data[5] == WireMessageType.remotePointer.rawValue { return RemotePointerCommand.decode(payload).map { !($0.kind == 2 && $0.a == 1) } ?? true }
        if data[5] == WireMessageType.remoteScanKey.rawValue { return RemoteScanKeyCommand.decode(payload)?.action != 1 }
        if data[5] == WireMessageType.remoteCommittedText.rawValue { return true }
        return false
    }

    private func remoteInputPacketIsCurrent(_ data: Data) -> Bool {
        // RemoteNetworkLoad (127) has no Swift sender or enum case.
        if remoteFeatures.blocksLegacyControls, data.count >= WireProtocol.headerSize,
           data.loadLittleEndian(UInt32.self, at: 0) == WireProtocol.magic,
           data[5] == 127 || Self.isAdaptiveControlPacket(data) { return false }
        guard data.count >= 16, let type = WireMessageType(rawValue: data[5]) else { return targetOnQueue == nil }
        if remoteInputConnection, targetOnQueue == nil, type == .videoFeedback, data.count == WireProtocol.headerSize + 16,
           data.loadLittleEndian(UInt16.self, at: WireProtocol.headerSize + 14) != 0 {
            guard admitRemoteRecoveryWrite() else { return false }
        }
        if let session = targetOnQueue {
            guard data.loadLittleEndian(UInt32.self, at: 0) == WireProtocol.magic else { return false }
            switch type {
            case .targetHello, .trustedDeviceProof: return true
            case .ping, .pong, .remoteFeaturesRequest: return pairedControlGeneration == connectionGeneration
            case .targetStart:
                guard targetsNegotiated, session.access != nil, !session.stopping, !targetStartSent else { return false }
                targetStartSent = true
                return true
            case .targetCancel: return targetsNegotiated && session.stopping
            case .targetPresented:
                guard targetsNegotiated, session.presented, !session.stopping, !targetReceiptSent else { return false }
                targetReceiptSent = true
                return true
            case .remoteInputReset: return targetsNegotiated
            case .remotePointer, .remoteScanKey, .remoteDirectTouch, .remoteCommittedText:
                guard session.active, !session.inputRevoked, remoteFeatures.inputReady else { return false }
            default: return false
            }
        } else if (129...134).contains(type.rawValue) { return false }
        if remoteFeatures.selectedAVC && type == .videoPreferencesV1 {
            guard remoteAVC.deadline != nil, !remoteAVC.preferencesSent else { return false }
            remoteAVC.preferencesSent = true
            return true
        }
        if remoteFeatures.selectedAVC && type == .videoConfigAckV2 {
            return remoteAVC.startACK(Data(data.dropFirst(WireProtocol.headerSize)))
        }
        if remoteInputConnection, type == .settingsGet || type == .settingsUpdate {
            guard data.count == WireProtocol.headerSize + 24 else { return false }
            let id = data.loadLittleEndian(UInt32.self, at: WireProtocol.headerSize + 4)
            let message: RemoteSettingsExchange.Ticket = type == .settingsGet ? .read(id) : .update(id)
            guard remoteSettings.admit(message, when: remoteSettingsAvailability) else {
                handleRemoteSettings(.dropped(id))
                return false
            }
        }
        if remoteFeatures.blocksLegacyControls {
            switch type {
            case .remoteAudioSet: return false
            case .remoteUdpLane: guard avcLaneReady else { return false }
            default: break
            }
        }
        if remoteFeatures.blocksLegacyMedia {
            switch type {
            case .remoteVideoStandby, .remoteSecureDesktopRequest, .remoteMonitorCatalogueRequest,
                 .remoteMonitorSelectRequest, .keyboardInput, .pointerInput, .textCommit,
                 .directTouchContact, .iPadPointerV2: return false
            case .remoteCommand where !remoteFeatures.inputReady || remoteFeatures.retiringDecoder != nil: return false
            default: break
            }
        }
        if type == .remoteUdpLane {
            guard activeControlConnection != nil else { return false }
            let payload = Data(data.dropFirst(WireProtocol.headerSize))
            if let deferred = deferredAVCOffer, deferred.queued,
               RemoteUdpProtocol.Control(payload, header: deferred.header)?.opcode == .retryAccepted {
                guard deferredAVCRetryAllowed else { return false }
                deferredAVCOffer = nil
                return true
            }
            guard remoteUdpLane?.permitsWrite(payload) == true else { return false }
            return payload[1] != RemoteUdpProtocol.Opcode.requestIdr.rawValue || admitRemoteRecoveryWrite()
        }
        if type == .remoteAudioSet {
            guard mayReceiveRemoteAudio,
                  case let .set(operation, id)? = RemoteAudioProtocol.decode(type: type, payload: Data(data.dropFirst(16))),
                  operation != .enable || !remoteSecureDesktop.restrictsFeatures else { return false }
            return admitRemoteAudioOnQueue(.init(operation: operation, id: id))
        }
        if remoteInputConnection, focusTransport != nil,
           !focusOutputAllowed || focusTransport != connectionGeneration || focusRevision != remoteFeatures.revision {
            if isNewRemoteV2InputPacket(data) || CaptureAvailabilityProtocol.isNewInputPacket(data) ||
                type == .remoteCommand || type == .remoteMonitorSelectRequest { return false }
        }
        if !remoteInputConnection { return !(61...71).contains(type.rawValue) && type != .remoteDirectTouch }
        let payload = Data(data.dropFirst(16))
        if type == .remoteSecureDesktopRequest {
            guard wireAuthenticatedGeneration == connectionGeneration, remoteSecureDesktop.supported,
                  let request = RemoteSecureDesktopProtocol.decode(type: type, payload: payload) else { return false }
            switch request {
            case .request(.controlOn, _, _, _):
                guard secureControlPending else { return false }
                secureControlPending = false
                let retry = automaticSecureRetry
                automaticSecureRetry = nil
                if let retry, !retry.offAdmitted || retry.focus != focusMediaBinding || standby.dropsVideo {
                    publishRemoteSecureDesktopOnQueue()
                    return false
                }
                guard remoteSecureDesktopEnabled, remoteSecureControlIntent, secureControlSurfaceSelected,
                      remoteSecureDesktop.setControl(true) == request else {
                    publishRemoteSecureDesktopOnQueue()
                    return false
                }
                secureControlDeclined = false
                awaitSecureControlOnQueue()
            case .request(.presented, _, _, _):
                guard secureControlSurfaceSelected, permitsSecurePresentation,
                      let presentation = securePresentation,
                      decoder.currentSessionGeneration == presentation.decoder,
                      CACurrentMediaTime() < presentation.started + SecurePresentation.timeout else { return false }
                var accepted = remoteSecureDesktop
                guard accepted.presented(sequence: presentation.sequence, decoder: presentation.decoder) == request,
                      accepted.admitRequest(request) else { return false }
                mirrorDecoderLock.lock()
                guard secureOutput?.phase == .acknowledging, secureOutput?.acknowledgmentFocus == focusMediaBinding,
                      let surface = secureOutput?.acknowledgmentSurface,
                      secureRenderer?.surfaceLifetime === surface, surface.isLive else {
                    mirrorDecoderLock.unlock()
                    return false
                }
                secureOutput?.phase = .presented
                mirrorDecoderLock.unlock()
                remoteSecureDesktop = accepted
                // A repaired IDR resolves the decoder failure. Skipped pictures still need a keyframe.
                remoteRecoveryPending = accepted.needsKeyframe
                secureRetries.resetWinlogon()
                recordDiagnosticLine(presentation.diagnostic(.ackAdmitted))
                decoder.resetCaptureOutputFence()
                beginAdaptiveProbeOnQueue()
                updateRemoteAudioSuspensionOnQueue()
                if remoteSecureDesktop.softwareRoute == .scan, remoteFeatures.context?.desktop == 2 {
                    remoteFeatures.keyframeArrived()
                    publishRemoteInputOnQueue(contextChanged: false)
                }
            case .request(.controlOff, _, _, _):
                // Only the paired On is conditional. Cancellation must still withdraw host intent.
                automaticSecureRetry?.offAdmitted = true
            default: return false
            }
            publishRemoteSecureDesktopOnQueue()
            return true
        }
        if type == .remoteCommand, payload.count == 3, payload[1] == RemoteHostCommand.secureAttention.rawValue {
            return remoteSecureDesktop.canSas &&
                (!remoteSecureDesktop.supported || (remoteSecureDesktopEnabled && remoteSecureControlIntent))
        }
        if remoteSecureDesktop.restrictsFeatures {
            switch type {
            case .remoteScanKey, .remotePointer:
                guard permitsSecurePresentation, remoteSecureDesktop.allowsScanAndPointer else { return false }
            case .keyboardInput, .pointerInput, .textCommit, .directTouchContact, .remoteCommittedText,
                 .remoteDirectTouch, .iPadPointerV2, .remoteMonitorSelectRequest:
                return false
            default: break
            }
        }
        switch type {
        case .remoteMonitorCatalogueRequest:
            return remoteMonitors.enabled && remoteFeatures.accepted & 7 == 7 && RemoteMonitorCatalogueRequest.decode(payload) != nil
        case .remoteMonitorSelectRequest:
            guard remoteMonitors.enabled, remoteFeatures.accepted & 7 == 7,
                  let request = RemoteMonitorSelectCommand.decode(payload) else { return false }
            guard mayWriteRemoteMonitorSelection(request) else {
                // A context or shared-control retirement also retires a queued selection.
                remoteMonitors.selectionFailed(requestId: request.requestId, session: remoteMonitors.session)
                publishRemoteMonitorsOnQueue()
                return false
            }
            return true
        case .remoteScanKey:
            guard let key = RemoteScanKeyCommand.decode(payload) else { return false }
            return remoteFeatures.maySend(feature: 1, token: key.token, terminal: key.action == 1)
        case .remotePointer:
            guard let pointer = RemotePointerCommand.decode(payload) else { return false }
            if pointer.kind == 0 {
                guard capabilities.family == .pad, remoteFeatures.context?.desktop == 1,
                      targetOnQueue == nil || remoteFeatures.accepted & 8 != 0 else { return false }
            }
            return remoteFeatures.maySend(feature: pointer.kind == 4 ? 0x12 : 2, token: pointer.token,
                                          terminal: pointer.kind == 2 && pointer.a == 1)
        case .remoteDirectTouch:
            guard capabilities.family == .pad, let command = RemoteDirectTouchCommand.decode(payload),
                  remoteFeatures.context?.desktop == 1,
                  command.terminal || !displayRequestGate.isInputSuppressed else { return false }
            return remoteFeatures.maySend(feature: 8, token: command.token, terminal: command.terminal)
        case .remoteCommittedText:
            guard let text = RemoteCommittedTextCommand.decode(payload) else { return false }
            return remoteFeatures.maySend(feature: 1, token: text.token)
        case .keyboardInput, .textCommit: return remoteFeatures.accepted & 1 == 0
        case .pointerInput: return remoteFeatures.accepted & 2 == 0
        default: return true
        }
    }

    func sendSecureSoftwareText(_ text: String, context: RemoteInputContextCommand, generation: UInt64,
                                rejected: (String) -> Void) {
        guard secureSoftwareRoute == .scan, context.desktop == 2 else { return }
        let dropped = SecureSoftwareKeyboard.emit(text, token: context.token, rejected: rejected) { command in
            enqueueRemoteScanKey(command, generation: generation, secureContext: context)
        }
        unsupportedSecureCharacterCount &+= dropped
    }

    public func sendRemoteScanKey(_ command: RemoteScanKeyCommand, expectedGeneration: UInt64) {
        enqueueRemoteScanKey(command, generation: expectedGeneration, secureContext: nil)
    }

    private func enqueueRemoteScanKey(_ command: RemoteScanKeyCommand, generation expectedGeneration: UInt64,
                                      secureContext: RemoteInputContextCommand?) {
        networkQueue.async { [weak self] in
            guard let self, self.remoteInputConnection, self.connectionGeneration == expectedGeneration,
                  self.transportState == .streaming, self.committedTransportGeneration == expectedGeneration,
                  (command.action == 1 || !self.displayRequestGate.isInputSuppressed),
                  self.remoteFeatures.maySend(feature: 1, token: command.token, terminal: command.action == 1),
                  let payload = command.encode() else { return }
            if let secureContext {
                guard self.remoteSecureDesktop.softwareRoute == .scan,
                      self.remoteFeatures.context == secureContext else { return }
            }
            self.sendWireMessage(type: .remoteScanKey, payload: payload, sequence: 0)
        }
    }
    public func sendRemotePointer(_ command: RemotePointerCommand, expectedGeneration: UInt64) {
        guard capabilities.family == .pad || command.kind != 0 else { return }
        networkQueue.async { [weak self] in
            guard let self, self.remoteInputConnection, self.connectionGeneration == expectedGeneration,
                  self.transportState == .streaming, self.committedTransportGeneration == expectedGeneration,
                  (command.kind == 2 && command.a == 1 || !self.displayRequestGate.isInputSuppressed),
                  self.remoteFeatures.maySend(feature: command.kind == 4 ? 0x12 : 2, token: command.token,
                                              terminal: command.kind == 2 && command.a == 1),
                  let payload = command.encode() else { return }
            // Preserve relative deltas, wheels and move-before-button ordering.
            self.sendWireMessage(type: .remotePointer, payload: payload, sequence: 0)
        }
    }
    public func sendRemoteInputReset(_ command: RemoteInputResetCommand, expectedGeneration: UInt64) {
        networkQueue.async { [weak self] in
            guard let self, self.remoteInputConnection, self.connectionGeneration == expectedGeneration,
                  self.wireAuthenticatedGeneration == expectedGeneration, self.remoteFeatures.accepted != 0,
                  self.remoteFeatures.context?.token == command.token, let payload = command.encode() else { return }
            // A local pause retires the input token. Only the host can revoke control.
            if self.targetOnQueue != nil { self.targetResetToken = command.token }
            self.remoteFeatures.invalidateInput()
            self.publishRemoteInputOnQueue()
            self.sendWireMessage(type: .remoteInputReset, payload: payload, sequence: 0)
        }
    }

    @MainActor func endRemoteFileControl(generation: UInt64, background: Bool) {
        networkQueue.async { [weak self] in
            guard let self, self.connectionGeneration == generation else { return }
            // On a phone the panel also sends this reset on ordinary dismissal.
            if background && (self.capabilities.family == .pad || !self.isForegroundActive) {
                self.backgroundRemoteFilesOnQueue()
            } else { self.revokeRemoteFilesOnQueue() }
        }
    }

    private func resetPointerSessionOnQueue() {
        legacyInputLifetime = InputLifetime()
        activeDirectTouchCommand = nil
        remoteDirectLifetime = InputLifetime()
        cursorOwnerOnQueue = nil
        let generation = connectionGenerationClock.current
        DispatchQueue.main.async { [weak self] in
            guard let self, self.connectionGenerationClock.current == generation else { return }
            self.cursorOwnershipState = nil
        }
    }

    func sendIPadPointerV2(_ command: IPadPointerV2Command, expectedGeneration: UInt64, revision: UInt64) {
        guard capabilities.family == .pad || command.kind != 0 else { return }
        networkQueue.async { [weak self] in
            guard let self, self.connectionGeneration == expectedGeneration,
                  self.wireAuthenticatedGeneration == expectedGeneration,
                  self.committedTransportGeneration == expectedGeneration, self.transportState == .streaming,
                  !self.remoteInputConnection, self.connectionAdvertisement & IPadPointerV2Command.capability != 0,
                  let payload = command.encode(),
                  command.terminal || !self.displayRequestGate.isInputSuppressed,
                  self.legacyInputLifetime.accept(kind: .iPadPointerV2, payload: payload,
                    generation: expectedGeneration, revision: 0,
                    mayStart: revision == self.mirrorControl.gestureRevision && self.mirrorControl.allowsLegacyVirtualInput && !self.captureAvailability.inputBlocked) else { return }
            self.sendWireMessage(type: .iPadPointerV2, payload: payload, sequence: 0)
        }
    }

    private func cancelActiveDirectTouchOnQueue() {
        guard let command = activeDirectTouchCommand else { return }
        activeDirectTouchCommand = nil
        guard transportState == .streaming, committedTransportGeneration == connectionGeneration else { return }
        let cancel = DirectTouchContactCommand(phase: .cancel, pressure: command.pressure,
            contactID: command.contactID, x: command.x, y: command.y)
        _ = legacyInputLifetime.accept(kind: .directTouch, payload: cancel.encode(),
            generation: connectionGeneration, revision: 0, mayStart: false)
        sendWireMessage(type: .directTouchContact, payload: cancel.encode(), sequence: 0)
    }

    func sendRemoteDirectTouch(_ command: RemoteDirectTouchCommand, expectedGeneration: UInt64) {
        guard capabilities.family == .pad else { return }
        networkQueue.async { [weak self] in
            guard let self, self.remoteInputConnection, self.connectionGeneration == expectedGeneration,
                  self.transportState == .streaming, self.committedTransportGeneration == expectedGeneration,
                  self.remoteFeatures.maySend(feature: 8, token: command.token, terminal: command.terminal),
                  self.remoteFeatures.context?.desktop == 1,
                  command.terminal || (!self.displayRequestGate.isInputSuppressed && !self.captureAvailability.inputBlocked),
                  let payload = command.encode() else { return }
            let identity = DirectTouchContactCommand(phase: command.phase, pressure: 255, contactID: command.contactID, x: command.x,y: command.y)
            guard self.remoteDirectLifetime.accept(kind: .directTouch, payload: identity.encode(),
                generation: expectedGeneration, revision: command.token, mayStart: !self.captureAvailability.inputBlocked) else { return }
            self.sendWireMessage(type: .remoteDirectTouch, payload: payload, sequence: 0)
        }
    }

    public func sendDirectTouchContact(_ command: DirectTouchContactCommand) {
        guard capabilities.family == .pad else { return }
        let requestedGeneration = connectionGenerationClock.current
        let requestedRevision = mirrorControl.gestureRevision
        let mayStart = mirrorControl.allowsLegacyVirtualInput
        networkQueue.async { [weak self] in
            guard let self, !self.remoteInputConnection, requestedGeneration == self.connectionGeneration,
                  self.transportState == .streaming,
                  self.committedTransportGeneration == requestedGeneration,
                  command.contactID != 0,
                  DirectTouchDeliveryPolicy.maySend(phase: command.phase,
                    inputSuppressed: self.displayRequestGate.isInputSuppressed) else { return }
            if command.phase == .down {
                guard self.activeDirectTouchCommand == nil else { return }
            } else {
                guard self.activeDirectTouchCommand?.contactID == command.contactID else { return }
            }
            guard self.legacyInputLifetime.accept(kind: .directTouch, payload: command.encode(),
                generation: requestedGeneration, revision: 0,
                mayStart: mayStart && !self.captureAvailability.inputBlocked && requestedRevision == self.mirrorControl.gestureRevision && self.mirrorControl.allowsLegacyVirtualInput && !self.displayRequestGate.isInputSuppressed) else { return }
            self.activeDirectTouchCommand = command.phase == .up || command.phase == .cancel ? nil : command
            self.sendWireMessage(type: .directTouchContact, payload: command.encode(), sequence: 0,
                movement: command.phase == .update)
        }
    }

    public func sendPointerInput(_ command: PointerInputCommand) {
        let requestedGeneration = connectionGenerationClock.current
        let requestedRevision = mirrorControl.gestureRevision
        let mayStart = mirrorControl.allowsLegacyVirtualInput
        networkQueue.async { [weak self] in
            guard let self, requestedGeneration == self.connectionGeneration else { return }
            let generation = requestedGeneration
            guard self.transportState == .streaming,
                  self.committedTransportGeneration == generation,
                  PointerInputDeliveryPolicy.maySend(
                    action: command.action,
                    inputSuppressed: self.displayRequestGate.isInputSuppressed) else {
                return
            }
            guard !self.remoteInputConnection || (self.capabilities.family == .phone && self.remoteFeatures.accepted & 2 == 0) else { return }
            guard self.legacyInputLifetime.accept(kind: .pointer, payload: command.encode(),
                generation: requestedGeneration, revision: 0,
                mayStart: mayStart && requestedRevision == self.mirrorControl.gestureRevision && self.mirrorControl.allowsLegacyVirtualInput && !self.displayRequestGate.isInputSuppressed) else { return }
            self.sendWireMessage(
                type: .pointerInput,
                payload: command.encode(),
                sequence: 0,
                movement: command.action == .move)
        }
    }

    public func setClientDebugLoggingEnabled(_ enabled: Bool) {
        networkQueue.async { [weak self] in
            guard let self else { return }
            self.clientDebugLoggingEnabled = enabled
            if enabled {
                guard self.transportState == .streaming else { return }
                self.startPersistentTelemetryLoggingIfEnabled()
            } else {
                self.transportTelemetry.stopLogging()
            }
        }
    }

    public func deleteClientDebugLogs(
        completion: @escaping (Result<Int, Error>) -> Void
    ) {
        transportTelemetry.deleteStoredLogs { result in
            DispatchQueue.main.async {
                completion(result)
            }
        }
    }

    private func startPersistentTelemetryLoggingIfEnabled(
        directoryURL: URL? = nil,
        completion: ((URL?) -> Void)? = nil
    ) {
        guard clientDebugLoggingEnabled else {
            completion?(nil)
            return
        }
        _ = transportTelemetry.startLogging(
            directoryURL: directoryURL,
            completion: completion)
    }

    // MARK: - Public API: Bitrate Control Sender

    /// Sends a legacy 8-byte frame-stage packet to the host.
    /// - Parameters:
    ///   - frameReceiveDurationMs: Header-and-payload receive duration, not RTT.
    ///   - decodeLatencyMs:  Last-frame VideoToolbox decode latency in milliseconds.
    public func sendLegacyFrameStagePacket(frameReceiveDurationMs: UInt16, decodeLatencyMs: UInt16) {
        networkQueue.async { [weak self] in
            guard let self, self.transportState == .streaming else { return }
            var pkt = Data(count: TelemetryWireProtocol.packetSize)
            pkt.withUnsafeMutableBytes { buf in
                buf.storeBytes(of: TelemetryWireProtocol.magic.littleEndian, toByteOffset: 0, as: UInt16.self)
                buf.storeBytes(of: UInt16(0), toByteOffset: 2, as: UInt16.self)
                buf.storeBytes(of: frameReceiveDurationMs.littleEndian, toByteOffset: 4, as: UInt16.self)
                buf.storeBytes(of: decodeLatencyMs.littleEndian, toByteOffset: 6, as: UInt16.self)
            }
            self.enqueueControlData(pkt, telemetry: true)
        }
    }

    @Published private var phoneFixedRemoteBitrate = false
    @Published private(set) var remoteBitrateUnconfirmed = false

    @MainActor var fixedRemoteBitrate: Bool { phoneFixedRemoteBitrate }

    private var avcSettingsReady: Bool {
        remoteFeatures.selectedAVCBitrate && remoteAVC.streaming && !focusParked && !remoteSecureDesktop.restrictsFeatures
    }

    public func setDesiredStreamSettings(
        bitrateMbps: Double,
        audioEnabled: Bool,
        adaptiveBitrateEnabled: Bool,
        bitrateEdited: Bool = true,
        disableAutoQuality: Bool = false,
        expectedGeneration: UInt64? = nil
    ) {
        let desired = ClientStreamSettingsPreference.normalized(
            bitrateMbps: bitrateMbps,
            audioEnabled: audioEnabled,
            adaptiveBitrateEnabled: adaptiveBitrateEnabled)
        let generation = expectedGeneration ?? connectionGenerationClock.current
        networkQueue.async { [weak self] in
            guard let self, self.connectionGeneration == generation,
                  !self.awaitingCastingSettingsIdentity else { return }
            if disableAutoQuality {
                guard !self.fixedRemoteBitrateOnQueue else { return }
                if self.qualityAutoOptIn, let hostID = self.qualityHostID {
                    ClientStreamSettingsStore.saveAutoQuality(false, hostID: hostID, remote: self.remoteInputConnection,
                                                              defaults: self.streamSettingsDefaults)
                    self.qualityAutoOptIn = false
                    self.qualityPolicyDirty = false
                    if self.remoteInputConnection { self.qualitySession?.permitRemoteAutoRequestAgain() }
                    self.publishAdaptiveStateOnQueue()
                }
            }
            if self.remoteInputConnection {
                let manual = desired.forSession(remote: true)
                if let hostID = self.qualityHostID {
                    ClientStreamSettingsStore.save(manual, hostID: hostID, remote: true, bitrateEdited: bitrateEdited, defaults: self.streamSettingsDefaults)
                }
                self.clientSettingsState.setDesired(manual)
                DispatchQueue.main.async {
                    guard self.connectionGenerationClock.current == generation else { return }
                    self.desiredBitrateMbps = manual.bitrateMbps
                }
                // Editing the fallback in Auto does not override host adaptation.
                guard self.remoteSettingsPolicy != .auto else { return }
                self.handleRemoteSettings(.edit(manual.bitrateMbps))
                return
            }
            let policyOnly = desired.canUseQualityPolicy(replacing: self.clientSettingsState.desired,
                                                        disableAutoQuality: disableAutoQuality)
            ClientStreamSettingsStore.save(desired, hostID: self.qualityHostID, bitrateEdited: bitrateEdited,
                                           defaults: self.streamSettingsDefaults)
            self.clientSettingsState.setDesired(desired)
            DispatchQueue.main.async {
                guard self.connectionGenerationClock.current == generation else { return }
                self.desiredBitrateMbps = desired.bitrateMbps
                self.desiredAudioEnabled = desired.audioEnabled
                self.desiredAdaptiveBitrateEnabled = desired.adaptiveBitrateEnabled
            }
            if self.qualitySession?.current != nil, policyOnly {
                self.qualityPolicyDirty = true
                self.sendAdaptivePolicyOnQueue(auto:self.qualityAutoOptIn)
                return
            }
            if !self.remoteInputConnection, self.qualitySession?.current != nil {
                self.qualityPolicyDirty=self.qualityAutoOptIn; self.qualityOwnsPolicy=false
            }
            print(
                "[IPAD][SETTINGS_DESIRED] bitrate_mbps=\(Int(desired.bitrateMbps)) " +
                "audio=\(desired.audioEnabled) adaptive=\(desired.adaptiveBitrateEnabled) source=user")
            _ = self.sendDesiredSettingsIfPossible(reason: "user_change")
        }
    }

    public func sendSettingsUpdate(bitrateMbps: Double, audioEnabled: Bool) {
        setDesiredStreamSettings(
            bitrateMbps: bitrateMbps,
            audioEnabled: audioEnabled,
            adaptiveBitrateEnabled: ClientStreamSettingsStore.load(defaults: streamSettingsDefaults).adaptiveBitrateEnabled)
    }

    private var desiredSettingsForUpdate: ClientStreamSettingsPreference? {
        let desired = clientSettingsState.desired.forSession(remote: remoteInputConnection, manualFallback: usesManualQualityFallback)
        guard !remoteInputConnection, activeTransportKind == .wifi,
              !ClientStreamSettingsStore.hasExplicitCastingBitrate(hostID: qualityHostID, defaults: streamSettingsDefaults)
        else { return desired }
        // Only the host knows the actual route cap. An audio or Auto change must carry its exact bitrate.
        guard clientSettingsState.hasReceivedHostState else { return nil }
        return ClientStreamSettingsPreference(bitrateMbps: clientSettingsState.effective.bitrateMbps,
            audioEnabled: desired.audioEnabled, adaptiveBitrateEnabled: desired.adaptiveBitrateEnabled)
    }

    @discardableResult
    private func sendDesiredSettingsIfPossible(
        reason: String
    ) -> DesiredSettingsSendResult {
        dispatchPrecondition(condition: .onQueue(networkQueue))
        guard !remoteFeatures.blocksLegacyControls || avcSettingsReady, transportState == .streaming,
              wireAuthenticatedGeneration == connectionGeneration,
              committedTransportGeneration == connectionGeneration,
              !awaitingCastingSettingsIdentity, let desired = desiredSettingsForUpdate else {
            let result = DesiredSettingsSendResult.waitingForHost
            DispatchQueue.main.async {
                self.settingsApplyStatus = DesiredSettingsSendPolicy.status(for: result)
            }
            print("[IPAD][SETTINGS_SEND] result=waiting_for_host reason=\(reason)")
            return result
        }
        if remoteInputConnection { return handleRemoteSettings(.edit(desired.bitrateMbps)) }
        // Host effective DS2 bitrate/FPS is not a changed saved manual target.
        if qualityOwnsPolicy, qualitySession?.current != nil, reason != "user_change" {
            return .waitingForHost
        }
        let requestID = nextSettingsRequestID
        nextSettingsRequestID &+= 1
        return writeSettingsUpdate(requestID, generation: clientSettingsState.generation, desired: desired, reason: reason)
    }

    private func writeSettingsUpdate(_ requestID: UInt32, generation: UInt64,
                                     desired: ClientStreamSettingsPreference, reason: String) -> DesiredSettingsSendResult {
        let payload = ClientSettingsWireCodec.update(requestID: requestID,
            generation: generation, desired: desired, remote: remoteInputConnection)
        let result = DesiredSettingsSendResult.sent(requestID: requestID)
        DispatchQueue.main.async {
            self.settingsApplyStatus = DesiredSettingsSendPolicy.status(for: result)
        }
        print(
            "[IPAD][SETTINGS_UPDATE] request=\(requestID) " +
            "expected_generation=\(generation) " +
            "bitrate_bps=\(UInt32(desired.bitrateMbps * 1_000_000)) " +
            "audio=\(desired.audioEnabled) adaptive=\(desired.adaptiveBitrateEnabled) reason=\(reason)")
        sendWireMessage(
            type: .settingsUpdate,
            payload: payload,
            sequence: requestID)
        return result
    }

    private var remoteSettingsAvailability: RemoteSettingsExchange.Availability {
        guard classicRemote, wireAuthenticatedGeneration == connectionGeneration,
              committedTransportGeneration == connectionGeneration else { return .unavailable }
        if remoteSecureDesktop.restrictsFeatures { return .covered }
        if avcSettingsReady { return .h264 }
        return activeVideoCodec == .hevc && !remoteFeatures.blocksLegacyControls ? .hevc : .unavailable
    }

    private var remoteSettingsPolicy: RemoteSettingsExchange.Policy {
        if qualityProbe.phase == .waiting || (qualityProbe.phase == .enabled && !remoteQualityNegotiated) {
            return .waiting
        }
        return remoteQualityNegotiated && qualityAutoOptIn && qualitySession?.supportsAuto == true ? .auto : .manual
    }

    @discardableResult
    private func handleRemoteSettings(_ event: RemoteSettingsExchange.Event) -> DesiredSettingsSendResult {
        let confirmed = remoteSettings.confirmed
        let actions = remoteSettings.handle(event, policy: remoteSettingsPolicy, nextID: &nextSettingsRequestID)
        if remoteFeatures.selectedAVCBitrate, confirmed != remoteSettings.confirmed { publishRemoteVideoPreference() }
        return performRemoteSettings(actions)
    }

    @discardableResult
    private func performRemoteSettings(_ actions: [RemoteSettingsExchange.Action]) -> DesiredSettingsSendResult {
        let generation = connectionGeneration
        var result = DesiredSettingsSendResult.waitingForHost
        for action in actions {
            switch action {
            case let .read(id):
                writeSettingsGet(id)
            case let .update(id, revision, mbps):
                let desired = ClientStreamSettingsPreference(bitrateMbps: mbps, audioEnabled: false, adaptiveBitrateEnabled: false)
                result = writeSettingsUpdate(id, generation: revision, desired: desired, reason: "remote_manual_target")
            case let .schedule(delay, ticket):
                scheduleConnectionWork(after: delay, execute: DispatchWorkItem { [weak self] in
                    guard let self, self.connectionGeneration == generation else { return }
                    self.handleRemoteSettings(.due(ticket))
                })
            }
        }
        return result
    }

    private func requestCurrentSettingsIfNeeded(generation: UInt64) {
        dispatchPrecondition(condition: .onQueue(networkQueue))
        guard generation == connectionGeneration,
              wireAuthenticatedGeneration == generation,
              committedTransportGeneration == generation else { return }
        if remoteInputConnection {
            handleRemoteSettings(.available(remoteSettingsAvailability))
            return
        }
        guard !remoteFeatures.blocksLegacyControls,
              settingsSyncPolicy.shouldRequestSettings(committedGeneration: generation) else { return }
        let requestID = nextSettingsRequestID
        nextSettingsRequestID &+= 1
        writeSettingsGet(requestID)
    }

    private func writeSettingsGet(_ requestID: UInt32) {
        print("[IPAD][SETTINGS_SYNC_REQUEST] generation=\(connectionGeneration) request=\(requestID)")
        sendWireMessage(
            type: .settingsGet,
            payload: ClientSettingsWireCodec.get(requestID: requestID),
            sequence: requestID)
    }

    // A dashboard confirmation is offline and immutable. Never resolve it via the current session.
    func forgetTrustedHost(_ request: DashboardForget) {
        networkQueue.async { [weak self] in
            guard let self, self.transportState == .idle || self.isDisconnectedOnQueue,
                  self.pendingTrustedHostForget == nil,
                  request.matches(saved: self.dashboardSavedPeer, pin: self.trustedHostFingerprintStore.load(endpoint:))
            else { return }
            if let pin = request.peer.pin {
                self.removeLocalTrust(pin, endpoint: request.peer.endpoint, confirmed: false, closeSession: false,
                                      confirmedSaved: request.saved)
            } else {
                if let saved = request.saved, saved.endpoint == request.peer.endpoint {
                    let persisted = self.primaryRetryEndpoint == nil || saved.endpoint == self.savedWifiReconnectTarget?.endpoint
                    self.clearSavedReconnectTarget(persisted: persisted, retry: true)
                }
                DashboardCleanup(pin: nil, endpoints: [request.peer.endpoint], defaults: self.streamSettingsDefaults,
                                 lookup: self.trustedHostFingerprintStore.load(endpoint:))
                    .apply(defaults: self.streamSettingsDefaults)
                self.publishTrustedHostForgetOutcome(.savedTargetRemoved)
            }
        }
    }

    public func forgetTrustedHost(host: String, port: UInt16) {
        guard let port = NWEndpoint.Port(rawValue: port) else { return }
        forgetTrustedHost(endpoint: .hostPort(host: RemoteHostAddress.networkHost(host), port: port))
    }
    public func forgetTrustedHost(endpoint requestedEndpoint: NWEndpoint? = nil) {
        requestTrustedHostForget(endpoint: requestedEndpoint, useCurrentSession: false)
    }

    func forgetCurrentTrustedHost(expectedGeneration: UInt64? = nil, confirmed: TransferStopCheck? = nil,
                                  onChanged: (@MainActor () -> Void)? = nil) {
        requestTrustedHostForget(endpoint: nil, useCurrentSession: true, expectedGeneration: expectedGeneration,
                                 confirmed: confirmed, onChanged: onChanged)
    }

    private func requestTrustedHostForget(endpoint requestedEndpoint: NWEndpoint?, useCurrentSession: Bool,
                                          expectedGeneration: UInt64? = nil, confirmed: TransferStopCheck? = nil,
                                          onChanged: (@MainActor () -> Void)? = nil) {
        networkQueue.async { [weak self] in
            guard let self else { return }
            let current = expectedGeneration.map { expectedGeneration in
                self.connectionGeneration == expectedGeneration && self.transportState == .streaming
            } ?? true
            guard current, confirmed?.allows(generation: self.connectionGeneration, active: self.transferActivities) ?? true else {
                DispatchQueue.main.async { onChanged?() }
                return
            }
            let incumbent = self.trustedCredential
            let endpoint: NWEndpoint?
            let currentFingerprint: String?
            if useCurrentSession {
                endpoint = self.connection != nil && self.activeTransportKind == .wifi ? self.connectionSelectedEndpoint : nil
                currentFingerprint = incumbent.map(\.fingerprint).flatMap {
                    self.ownsTrustedHostSession($0) ? $0 : nil
                }
            } else {
                endpoint = requestedEndpoint ?? self.loadWifiReconnectEndpoint()
                currentFingerprint = nil
            }
            let fingerprint = currentFingerprint ?? endpoint.flatMap { self.trustedHostFingerprintStore.load(endpoint: $0) }
            guard let fingerprint else {
                let persisted = self.reconnectTargetBelongsTo(endpoint: endpoint, fingerprint: nil)
                let retry = endpoint != nil && endpoint == self.primaryRetryEndpoint
                if persisted || retry { self.clearSavedReconnectTarget(persisted: persisted, retry: retry) }
                self.publishTrustedHostForgetOutcome(persisted || retry ? .savedTargetRemoved : .noSavedPairing)
                return
            }
            RemoteWakeAttempts.shared.cancel(fingerprint)

            let generation = self.connectionGeneration
            guard self.transportState == .streaming, self.wireAuthenticatedGeneration == generation,
                  self.pairedControlGeneration == generation, !self.connectionHandoffInProgress,
                  let incumbent, incumbent.fingerprint == fingerprint,
                  self.ownsTrustedHostSession(fingerprint) else {
                self.removeLocalTrust(fingerprint, endpoint: endpoint, confirmed: false, closeSession: true)
                return
            }
            guard self.pendingTrustedHostForget == nil else { return }

            let timeout = DispatchWorkItem { [weak self] in
                self?.finishPendingTrustedHostForget(generation: generation, confirmed: false)
            }
            self.pendingTrustedHostForget = PendingTrustedHostForget(
                fingerprint: fingerprint, endpoint: endpoint, generation: generation, timeout: timeout)
            self.networkQueue.asyncAfter(deadline: .now() + 2, execute: timeout)
            self.sendWireMessage(type: .forgetDevice, payload: Data([1]) + incumbent.deviceID, sequence: 0) { [weak self] error in
                if error != nil { self?.finishPendingTrustedHostForget(generation: generation, confirmed: false) }
            }
        }
    }

    @MainActor func dismissTrustedHostForgetOutcome() { trustedHostForgetOutcome = nil }

    func retryTrustedHostCleanup() {
        networkQueue.async { [weak self] in
            guard let self, self.transportState.canChooseHost || self.transportState == .streaming,
                  let (fingerprint, pcConfirmed) = self.trustedHostCleanup.first else { return }
            self.removeLocalTrust(fingerprint, endpoint: nil, confirmed: pcConfirmed, closeSession: true)
        }
    }

    // Keep the original confirmation map readable across upgrades. Save its inventory first.
    private func pendingCleanupTargets(for fingerprint: String, saved: DashboardPeer?) throws -> [WifiReconnectTarget] {
        let key = Self.trustedHostCleanupKey + "." + fingerprint
        if trustedHostCleanup[fingerprint] != nil, let data = streamSettingsDefaults.data(forKey: key) {
            return try JSONDecoder().decode([WifiReconnectTarget].self, from: data)
        }
        var targets = try trustedHostFingerprintStore.cleanupTargets(for: fingerprint)
        // Older endpoint records lack a target. Recover only aliases whose stored owner matches.
        for entry in RecentRemoteHostStore.load(defaults: streamSettingsDefaults) {
            let target = WifiReconnectTarget.hostPort(host: entry.host, port: entry.port)
            guard !targets.contains(target), let endpoint = target.endpoint,
                  try trustedHostFingerprintStore.cleanupOwner(endpoint: endpoint) == fingerprint else { continue }
            targets.append(target)
        }
        if let saved, let target = WifiReconnectTargetPolicy.target(from: saved.endpoint), !targets.contains(target) {
            targets.append(target)
        }
        streamSettingsDefaults.set(try JSONEncoder().encode(targets), forKey: key)
        return targets
    }

    private func finishTrustedHostCleanup(_ fingerprint: String) {
        trustedHostCleanup.removeValue(forKey: fingerprint)
        saveTrustedHostCleanup()
        streamSettingsDefaults.removeObject(forKey: Self.trustedHostCleanupKey + "." + fingerprint)
        RemoteWakeAttempts.shared.finishCleanup(fingerprint)
    }

    private func saveTrustedHostCleanup() {
        streamSettingsDefaults.set(trustedHostCleanup, forKey: Self.trustedHostCleanupKey)
    }

    private func wifiTargetHasPendingCleanup(_ endpoint: NWEndpoint) -> Bool {
        guard !trustedHostCleanup.isEmpty,
              let fingerprint = trustedHostFingerprintStore.fingerprintForCleanup(endpoint: endpoint) else { return false }
        return trustedHostCleanup[fingerprint] != nil
    }

    private func publishTrustedHostForgetOutcome(_ outcome: TrustedHostForgetOutcome) {
        DispatchQueue.main.async { self.trustedHostForgetOutcome = outcome }
    }

    private func ownsTrustedHostSession(_ fingerprint: String) -> Bool {
        guard connection != nil else { return false }
        if activeTransportKind == .wifi { return verifiedHostFingerprint == fingerprint }
        return pairedControlGeneration == connectionGeneration && trustedCredential?.fingerprint == fingerprint
    }

    private func reconnectTargetBelongsTo(endpoint: NWEndpoint?, fingerprint: String?) -> Bool {
        if !capabilities.allowsCasting {
            guard let record = phoneResumeRecord else { return false }
            if let fingerprint { return record["fingerprint"] == fingerprint }
            guard let endpoint, let host = WifiReconnectTargetPolicy.target(from: endpoint)?.host else { return false }
            return record["host"] == host
        }
        guard let target = savedWifiReconnectTarget, let savedEndpoint = target.endpoint else { return false }
        return endpoint.flatMap(WifiReconnectTargetPolicy.target(from:)) == target ||
            fingerprint != nil && trustedHostFingerprintStore.fingerprintForCleanup(endpoint: savedEndpoint) == fingerprint
    }

    private func clearSavedReconnectTarget(persisted: Bool, retry: Bool) {
        guard role == .primary else { return }
        if persisted {
            if !capabilities.allowsCasting { streamSettingsDefaults.removeObject(forKey: Self.phoneResumeKey) }
            WifiReconnectTargetStore.clear(defaults: streamSettingsDefaults)
            streamSettingsDefaults.removeObject(forKey: Self.savedRemoteRequiresSelection)
            streamSettingsDefaults.removeObject(forKey: Self.lastKnownHostKey)
        }
        if retry { primaryRetryEndpoint = nil }
        guard primaryRetryEndpoint == nil else { return }
        RecentWifiResumeStore.clear(defaults: streamSettingsDefaults)
        reconnectEnabled = false
        triedWifiReconnectTargets.removeAll()
        fullCastingCycle = false
        reconnectWorkItem?.cancel()
        reconnectWorkItem = nil
        publishAutoReconnectAttempt(0)
    }

    private func removeLocalTrust(_ fingerprint: String, endpoint: NWEndpoint?, confirmed: Bool, closeSession: Bool,
                                  confirmedSaved: DashboardPeer? = nil) {
        RemoteWakeAttempts.shared.beginCleanup(fingerprint)
        let ownsSelectedEndpoint = expectedWifiReconnectFingerprint == fingerprint ||
            connectionSelectedEndpoint.flatMap { trustedHostFingerprintStore.load(endpoint: $0) } == fingerprint
        let ownsSession = ownsTrustedHostSession(fingerprint) ||
            (ownsSelectedEndpoint && activeTransportKind == .wifi && connection != nil)
        let ownsSavedTarget = (confirmedSaved != nil && primaryRetryEndpoint == nil) ||
            reconnectTargetBelongsTo(endpoint: confirmedSaved?.endpoint ?? endpoint, fingerprint: fingerprint)
        let ownsRetryTarget = primaryRetryEndpoint.map {
            confirmedSaved != nil || $0 == endpoint || trustedHostFingerprintStore.fingerprintForCleanup(endpoint: $0) == fingerprint
        } ?? false
        let wasPending = trustedHostCleanup[fingerprint] != nil
        let pcConfirmed = confirmed || trustedHostCleanup[fingerprint] == true
        let cleanup: DashboardCleanup
        do {
            let targets = try pendingCleanupTargets(for: fingerprint, saved: confirmedSaved)
            // Read both ports before deletion. A read failure cannot be treated as an unowned alias.
            var owners: [NWEndpoint: String] = [:]
            for host in Set(targets.compactMap(\.host)) {
                for port in [UInt16(27015), Self.remoteControlPort] {
                    guard let endpoint = DashboardPeer.endpoint(host, port: port) else { continue }
                    owners[endpoint] = try trustedHostFingerprintStore.cleanupOwner(endpoint: endpoint)
                }
            }
            let aliases = targets.compactMap(\.endpoint).filter { endpoint in
                guard let owner = owners[endpoint] else { return true }
                return owner == fingerprint
            }
            cleanup = DashboardCleanup(pin: fingerprint, endpoints: aliases, defaults: streamSettingsDefaults,
                                       lookup: { owners[$0] })
        } catch {
            trustedHostCleanup[fingerprint] = pcConfirmed
            saveTrustedHostCleanup()
            if closeSession && ownsSession { closeForgottenSession() }
            publishTrustedHostForgetOutcome(.cleanupIncomplete(pcConfirmed: pcConfirmed))
            return
        }
        // Record which pairing to block and retry before invalidating its lookup keys.
        trustedHostCleanup[fingerprint] = pcConfirmed
        saveTrustedHostCleanup()
        if let credential = trustedCredentialStore.load(fingerprint: fingerprint) {
            ClientStreamSettingsStore.saveRemoteVideo(nil, hostID: credential.hostID, defaults: streamSettingsDefaults)
        }
        let credentialRemoved = trustedCredentialStore.delete(fingerprint: fingerprint)
        var outcome: TrustedHostForgetOutcome
        if credentialRemoved {
            RemoteWakeStore().forget(fingerprint)
            usbTLSAdvertisedHosts.remove(fingerprint)
            if ownsSavedTarget || ownsRetryTarget {
                clearSavedReconnectTarget(persisted: ownsSavedTarget, retry: ownsRetryTarget)
            }
            if ownsSelectedEndpoint {
                connectionSelectedEndpoint = nil
                expectedWifiReconnectFingerprint = nil
            }
            if trustedCredential?.fingerprint == fingerprint { trustedCredential = nil }
            if connectionSelectedCredential?.fingerprint == fingerprint { connectionSelectedCredential = nil }
            if trustedHostFingerprintStore.delete(fingerprint: fingerprint),
               cleanup.apply(defaults: streamSettingsDefaults) {
                finishTrustedHostCleanup(fingerprint)
                outcome = pcConfirmed ? .both : .localOnly
                if let remainingConfirmation = trustedHostCleanup.values.first {
                    outcome = .cleanupIncomplete(pcConfirmed: remainingConfirmation)
                }
            } else {
                outcome = .cleanupIncomplete(pcConfirmed: pcConfirmed)
            }
        } else if wasPending {
            outcome = .cleanupIncomplete(pcConfirmed: pcConfirmed)
        } else {
            finishTrustedHostCleanup(fingerprint)
            outcome = .localFailed(pcConfirmed: pcConfirmed)
        }
        if closeSession && ownsSession { closeForgottenSession() }
        publishTrustedHostForgetOutcome(outcome)
    }

    private func closeForgottenSession() {
        if activeTransportKind == .usb, let connection {
            teardownUsbSession(connection: connection, generation: connectionGeneration, reason: "pairing_removed")
        } else {
            journal(.disconnect("pairing_removed"))
            sendCastingStopIfNeeded()
            teardownCurrentSession()
            setState(.idle)
        }
    }

    private func finishPendingTrustedHostForget(generation: UInt64, confirmed: Bool, closeSession: Bool = true) {
        guard let pending = pendingTrustedHostForget, pending.generation == generation else { return }
        pendingTrustedHostForget = nil
        pending.timeout.cancel()
        removeLocalTrust(pending.fingerprint, endpoint: pending.endpoint, confirmed: confirmed,
                         closeSession: closeSession && generation == connectionGeneration)
    }

    /// Gracefully tears down the connection and resets to .idle.
    public func stop() {
        // Serialize explicit Stop with accept, receive and state callbacks.
        if DispatchQueue.getSpecific(key: networkQueueKey) == nil {
            networkQueue.async { [weak self] in self?.stopOnQueue() }
            return
        }
        stopOnQueue()
    }

    private func sendCastingStopIfNeeded() {
        let generation = connectionGeneration
        guard let socket = connection, capabilities.allowsCasting,
              WifiLifecyclePolicy.shouldSendCastingStop(isUSB: activeTransportKind == .usb, remote: remoteInputConnection,
                  committedGeneration: committedTransportGeneration, currentGeneration: generation) else { return }

        // Detach now. Only this final write can still use the old socket.
        connection = nil
        let packet = wirePacket(type: .castingStop, payload: Data(), sequence: 0, flags: 0)
        #if targetEnvironment(simulator)
        let queue = networkQueue
        let testSend = controlSendForAudioTesting
        let testCancel = wifiSocketForTesting?.cancel
        #endif
        var finished = false
        func finish(_ result: StaticString) {
            guard !finished else { return }
            finished = true
            ConnectionJournal.shared.record(.castingStop(result), generation: generation, role: "casting")
            #if targetEnvironment(simulator)
            if let testCancel { testCancel(socket); return }
            #endif
            socket.cancel()
        }
        scheduleConnectionWork(after: 0.25, execute: DispatchWorkItem { finish("timeout") })
        controlChannelWriter.afterCurrentWrite {
            guard !finished else { return }
            let completion: (NWError?) -> Void = { error in
                finish(error == nil ? "sent" : "failed")
            }
            #if targetEnvironment(simulator)
            if let testSend {
                testSend(packet) { error in queue.async { completion(error) } }
                return
            }
            #endif
            socket.send(content: packet, completion: .contentProcessed(completion))
        }
    }

    private func stopOnQueue() {
        if targetOnQueue != nil { cancelTargetOnQueue(); return }
        recordRemoteDisconnect("local_stop")
        sendCastingStopIfNeeded()
        if let pending = connectionSwitch.pending { logSwitch(.userStop, route: pending.request.target, reason: .localOperation) }
        finishPendingTrustedHostForget(generation: connectionGeneration, confirmed: false, closeSession: false)
        resetUsbControlTLSOnQueue()
        resetConnectionControlOnQueue()
        committedConnectionRoute = .unknown
        resetRemoteInputOnQueue()
        remoteSecureControlIntent = false
        secureRetries.resetWinlogon()
        remoteInputConnection = false
        cancelUsbCandidateArbitration(reason: "explicit_stop")
        dispatchPrecondition(condition: .onQueue(networkQueue))
        cancelLegacyUsbPcmFreshFence()
        legacyUsbPlaybackEnabledGeneration = nil
        pendingClientPings.removeAll(keepingCapacity: true)
        let wasUSB = usbListenerExplicitlyStarted
        usbListenerExplicitlyStarted = false
        reconnectEnabled = false
        resetReconnectAttempts()
        reconnectWorkItem?.cancel()
        reconnectWorkItem = nil
        wifiBackgroundDisconnectWorkItem?.cancel()
        wifiBackgroundDisconnectWorkItem = nil
        wifiLifecycleTransitionGeneration = nil
        wifiWaitingOwner = nil
        pendingUsbForegroundDecoderRearmGeneration = nil
        #if targetEnvironment(simulator)
        testingSimulatedWifiSession = false
        #endif
        if role == .primary { RecentWifiResumeStore.clear(defaults: streamSettingsDefaults) }
        secondaryRetryEndpoint = nil
        primaryRetryEndpoint = nil
        let stoppedGeneration = advanceConnectionGeneration()
        publishStandbyOnQueue()
        resetAutoAcceptOnQueue()
        advanceReceivedRevisionOnQueue()
        resetPointerSessionOnQueue()
        listenerGeneration &+= 1
        decoder.invalidate()
        self.castingAudio?.reset()
        connection?.cancel()
        connection = nil
        usbListener?.cancel()
        usbListener = nil
        usbScdpConnection?.cancel()
        usbScdpConnection = nil
        usbLaneServer.abort()
        usbLaneConnections.values.forEach { $0.cancel() }
        usbLaneConnections.removeAll()
        wireReceiveActiveGeneration = nil
        wireReceiveOutstanding = nil
        transferReceiveSuffix = nil
        wireAuthenticatedGeneration = nil
        committedTransportGeneration = nil
        committedRealtimeMode = nil
        committedTransportAudioAvailable = false
        committedRealtimeSessionID = nil
        // Mirror teardownCurrentSession: Stop must also retire the Wi-Fi media path.
        connectionTimeoutWorkItem?.cancel()
        connectionTimeoutWorkItem = nil
        wifiLegacyFallbackGeneration = nil
        wifiLegacyFallbackRequestGeneration = nil
        wifiMediaReceiver.cancel()
        advertisedClientCapabilities = nil
        settingsSyncPolicy.reset()
        resetDisplaySession()
        clearPendingTransportOffer()
        wireParser.reset(generation: stoppedGeneration)
        dataTransfers?.retire(); dataTransfers = nil; transferReceivePending = 0
        controlChannelWriter.abandonConnection()
        stopTelemetryTimer()
        if wasUSB {
            recordUsbLifecycleDiagnostic("[USB_LISTENER_STATE] state=cancelled reason=explicit_stop")
        }
        setState(.idle)
    }

    func applyDisplayPreference(
        _ preference: DisplayPreference,
        interfaceOrientation: ClientDisplayOrientation
    ) {
        networkQueue.async { [weak self] in
            self?.requestDisplayConfiguration(
                preference: preference,
                interfaceOrientation: interfaceOrientation)
        }
    }

    func applyDisplayPreference(_ preference: DisplayPreference) {
        networkQueue.async { [weak self] in
            guard let self else { return }
            guard let orientation = self.observedInterfaceOrientation else { return }
            self.requestDisplayConfiguration(
                preference: preference,
                interfaceOrientation: orientation)
        }
    }

    func retryInitialDisplayConfiguration(endingRemoteAfter refusal: UInt32? = nil) {
        networkQueue.async { [weak self] in
            guard let self, self.displayRequestGate.effective == nil, self.displayRequestGate.pending == nil,
                  let preference = self.latestDisplayPreference, let orientation = self.observedInterfaceOrientation else { return }
            self.requestDisplayConfiguration(preference: preference, interfaceOrientation: orientation,
                                             endingRemoteAfter: refusal)
        }
    }

    func updateInterfaceOrientation(_ orientation: ClientDisplayOrientation) {
        guard capabilities.allowsCasting else { return }
        networkQueue.async { [weak self] in
            guard let self else { return }
            self.observedInterfaceOrientation = orientation
            guard self.activeDisplayCapabilities != nil,
                  self.activeDisplayPreference.orientationMode == .automatic else {
                return
            }
            self.orientationDebounceWorkItem?.cancel()
            let generation = self.connectionGeneration
            let workItem = DispatchWorkItem { [weak self] in
                guard let self,
                      generation == self.connectionGeneration,
                      self.observedInterfaceOrientation == orientation,
                      self.activeDisplayPreference.orientationMode == .automatic else {
                    return
                }
                self.requestDisplayConfiguration(
                    preference: self.activeDisplayPreference,
                    interfaceOrientation: orientation)
            }
            self.orientationDebounceWorkItem = workItem
            self.networkQueue.asyncAfter(
                deadline: .now() + .milliseconds(250),
                execute: workItem)
        }
    }

    /// Stops the USB listener/session before deleting the imported Keychain
    /// identity. The bundled identity is imported again on the next explicit
    /// listener start; the Windows host must also explicitly reset its pin.
    public func resetUSBPairing() {
        guard role == .primary else { return }
        stop()
        USBServerIdentityStore.delete()
        DispatchQueue.main.async { self.usbServerFingerprint = nil }
    }

    /// Starts the fixed-port TCP endpoint used to carry SCDP through iproxy.
    public func startListening(port: UInt16 = 42042) {
        guard capabilities.allowsUSB else { connect(remote: .usb); return }
        networkQueue.async { [weak self] in
            self?.startListeningOnQueue(port: port)
        }
    }

    private func startListeningOnQueue(port: UInt16) {
        guard role == .primary else { return }
        guard capabilities.allowsUSB else { rejectAdmission(.usbTransport); return }
        dispatchPrecondition(condition: .onQueue(networkQueue))
        // Repeated Start must not create a gap in an already owned listener.
        guard !usbListenerExplicitlyStarted || usbListener == nil else { return }
        stop()
        usbListenerExplicitlyStarted = true
        DispatchQueue.main.async {
            self.isRemoteControlSession = false
            self.dialedTailnet = false
            self.bytesReceived = 0
            self.lastFrameReceiveDurationMs = 0
            self.lastDecodeLatencyMs = 0
            self.hudTelemetry = TransportHudSnapshot(frameReceiveMs: 0, decodeMs: 0)
        }
        createOrdinaryUsbListenerOnQueue(port: port)
    }

    private func createOrdinaryUsbListenerOnQueue(port: UInt16) {
        guard role == .primary else { return }
        guard capabilities.allowsUSB else { rejectAdmission(.usbTransport); return }
        dispatchPrecondition(condition: .onQueue(networkQueue))
        listenerGeneration &+= 1
        let generation = listenerGeneration

        do {
            let parameters = NWParameters.tcp
            parameters.defaultProtocolStack.applicationProtocols.insert(
                NWProtocolFramer.Options(definition: USBControlTLSFramer.definition), at: 0)
            guard let listenerPort = NWEndpoint.Port(rawValue: port) else { throw USBListenerError.invalidPort }
            parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: listenerPort)
            #if targetEnvironment(simulator)
            if let usbListenerFactoryForTesting { usbListenerFactoryForTesting(); return }
            #endif
            let listener = try NWListener(using: parameters)
            usbListener = listener

            listener.stateUpdateHandler = { [weak self, weak listener] state in
                guard let self, let listener,
                      self.usbListener === listener,
                      generation == self.listenerGeneration else { return }
                #if targetEnvironment(simulator)
                self.usbListenerStateObservedForTesting?(listener, state)
                #endif
                switch state {
                case .ready:
                    let activePort = listener.port?.rawValue ?? port
                    print("[IPAD][USB_SCDP_LISTENING] port=\(activePort)")
                    self.recordUsbLifecycleDiagnostic("[USB_LISTENER_STATE] state=ready port=\(activePort)")
                    if self.usbListenerExplicitlyStarted && self.connection == nil { self.setState(.listening) }
                    let completion = self.connectionListenerCompletion; self.connectionListenerCompletion = nil
                    self.connectionListenerPreparationAt = nil
                    completion?()
                    #if targetEnvironment(simulator)
                    self.connectionListenerReadyForTesting?()
                    #endif
                case .failed(let error):
                    if self.retireUSBListenerDuringWifiAttemptOnQueue() { return }
                    if self.connectionHandoffInProgress { self.recoverConnectionControlOnQueue(.listenerClosed); return }
                    if !self.usbListenerExplicitlyStarted {
                        self.rejectConnectionPreflightOnQueue(.listenerClosed); return
                    }
                    self.stop()
                    self.recordUsbLifecycleDiagnostic("[USB_LISTENER_STATE] state=failed port=\(port) reason=\(error)")
                    self.setState(.disconnected(
                        reason: "USB listener failed: \(error.localizedDescription)"))
                case .cancelled:
                    if self.retireUSBListenerDuringWifiAttemptOnQueue() { return }
                    if self.connectionHandoffInProgress { self.recoverConnectionControlOnQueue(.listenerClosed); return }
                    if !self.usbListenerExplicitlyStarted {
                        self.rejectConnectionPreflightOnQueue(.listenerClosed); return
                    }
                    self.stop()
                    self.recordUsbLifecycleDiagnostic("[USB_LISTENER_STATE] state=cancelled port=\(port) reason=listener_cancelled")
                default:
                    break
                }
            }

            listener.newConnectionHandler = { [weak self, weak listener] newConnection in
                guard let self, let listener,
                      self.usbListener === listener,
                      generation == self.listenerGeneration else {
                    newConnection.cancel()
                    return
                }
                if self.handleConnectionSwitchUSBCandidateOnQueue(newConnection) { return }
                guard self.usbListenerExplicitlyStarted else { newConnection.cancel(); return }
                if self.pendingUsbCandidate != nil {
                    self.recordUsbLifecycleDiagnostic("[USB_CANDIDATE_ARBITRATION] action=reject_extra_pending candidate=\(ObjectIdentifier(newConnection))")
                    newConnection.cancel()
                    return
                }
                let currentConnectionId = self.usbScdpConnection.map {
                    String(describing: ObjectIdentifier($0))
                } ?? "none"
                let currentState = self.usbScdpConnection.map {
                    String(describing: $0.state)
                } ?? "none"
                self.recordUsbLifecycleDiagnostic(
                    "[USB_CANDIDATE_EVALUATION] " +
                    "candidateConnectionId=\(ObjectIdentifier(newConnection)) " +
                    "currentConnectionId=\(currentConnectionId) " +
                    "currentState=\(currentState) " +
                    "transportState=\(self.transportState) " +
                    "listenerGeneration=\(generation) " +
                    "connectionGeneration=\(self.connectionGeneration) " +
                    "wireAuthenticatedGeneration=\(self.wireAuthenticatedGeneration.map { String($0) } ?? "none") " +
                    "committedGeneration=\(self.committedTransportGeneration.map { String($0) } ?? "none")")
                if self.usbScdpConnection != nil, let current = self.usbScdpConnection {
                    let isCommitted = (self.committedTransportGeneration == self.connectionGeneration)
                    let isHealthy = isCommitted && (current.state == .ready || current.state == .setup)
                    let isConnecting = (self.transportState == .connecting && self.committedTransportGeneration == nil && (current.state == .setup || current.state == .preparing || current.state == .ready))
                    if isHealthy || isConnecting {
                        self.holdUsbCandidate(newConnection, incumbent: current)
                        return
                    }
                    self.teardownUsbSession(
                        connection: current,
                        generation: self.connectionGeneration,
                        reason: "replacement_candidate_accepted")
                }
                self.installUsbCandidate(newConnection)
            }
            listener.start(queue: networkQueue)
        } catch {
            if connectionSwitch.pending?.rollbackRoute == .usb {
                failConnectionControlOnQueue(.listenerClosed); return
            }
            if !usbListenerExplicitlyStarted { rejectConnectionPreflightOnQueue(.listenerClosed); return }
            usbListenerExplicitlyStarted = false
            usbListener = nil
            setState(.disconnected(
                reason: "Unable to start USB listener: \(error.localizedDescription)"))
        }
    }

    private func installUsbCandidate(_ candidate: NWConnection, preserveContinuation: Bool = false) {
        guard role == .primary else { candidate.cancel(); return }
        guard capabilities.allowsUSB else { candidate.cancel(); return }
        dispatchPrecondition(condition: .onQueue(networkQueue))
        if !preserveContinuation { resetConnectionControlOnQueue() }
        usbIdentity = USBSessionIdentityProof(); usbReadinessPongWrittenGeneration = nil
        usbIdentityDeadline?.cancel(); usbIdentityDeadline = nil
        pairedControlGeneration = nil; connectionAdvertisement = 0
        committedConnectionRoute = .usb
        DispatchQueue.main.async { self.dialedTailnet = false }
        _ = advanceConnectionGeneration()
        resetAutoAcceptOnQueue()
        advanceReceivedRevisionOnQueue()
        resetPointerSessionOnQueue()
        clientSettingsState.resetHostGeneration()
        settingsReconciliationGate.reset()
        usbScdpConnection = candidate
        connection = candidate
        if connectionHandoffInProgress { logSwitch(.dial, route: .usb) }
        prepareUsbControlTLSOnQueue(candidate)
        recordUsbLifecycleDiagnostic("[USB_RECOVERY_CANDIDATE] attempt=\(connectionGeneration) generation=\(connectionGeneration) state=start")
        recordUsbLifecycleDiagnostic("[USB_SESSION_ACCEPT] generation=\(connectionGeneration) connectionId=\(ObjectIdentifier(candidate))")
        setupStateHandler(for: candidate)
        setState(.connecting)
        if connectionSwitch.pending?.rollbackRoute == .usb {
            // A peer can leave the readiness framer preparing without delivering EOF.
            // Bound that dial independently of the TLS handshake and proof deadlines.
            let generation = connectionGeneration
            networkQueue.asyncAfter(deadline: .now() + USBControlTLSUpgrade.budget) { [weak self, weak candidate] in
                guard let self, let candidate, self.connectionGeneration == generation,
                      self.connection === candidate, self.usbScdpConnection === candidate,
                      self.connectionSwitch.pending?.rollbackRoute == .usb,
                      self.usbIdentity.phase == .initial,
                      !self.usbControlTLSAwaitingProof else { return }
                self.recoverConnectionControlOnQueue(.connectionLost)
            }
        }
        #if targetEnvironment(simulator)
        usbCandidateInstalledForTesting?(candidate)
        #endif
        candidate.start(queue: networkQueue)
    }

    private func ownsUsbCandidate(_ pending: PendingUsbCandidate) -> Bool {
        usbListenerExplicitlyStarted && usbListener != nil &&
        listenerGeneration == pending.listenerGeneration &&
        connectionGeneration == pending.incumbentGeneration &&
        usbScdpConnection === pending.incumbent && connection === pending.incumbent &&
        ObjectIdentifier(pending.candidate) == pending.candidateID
    }

    private func holdUsbCandidate(_ candidate: NWConnection, incumbent: NWConnection) {
        guard role == .primary else { candidate.cancel(); return }
        guard capabilities.allowsUSB else { candidate.cancel(); return }
        let id = nextUsbCandidateID
        nextUsbCandidateID &+= 1
        pendingUsbCandidate = PendingUsbCandidate(id: id, candidate: candidate,
            candidateID: ObjectIdentifier(candidate), listenerGeneration: listenerGeneration,
            incumbent: incumbent, incumbentGeneration: connectionGeneration,
            deadline: ProcessInfo.processInfo.systemUptime + Self.usbCandidateArbitrationTimeout)
        let work = DispatchWorkItem { [weak self] in self?.expireUsbCandidate(id: id) }
        usbCandidateDeadlineWork = work
        recordUsbLifecycleDiagnostic("[USB_CANDIDATE_ARBITRATION] arbitration=\(id) action=hold generation=\(connectionGeneration) committed=\(committedTransportGeneration == connectionGeneration) candidate=\(ObjectIdentifier(candidate))")
        #if targetEnvironment(simulator)
        if !manualUsbCandidateDeadlineForTesting {
            networkQueue.asyncAfter(deadline: .now() + Self.usbCandidateArbitrationTimeout, execute: work)
        }
        #else
        networkQueue.asyncAfter(deadline: .now() + Self.usbCandidateArbitrationTimeout, execute: work)
        #endif
        challengeUsbCandidateIfCommitted()
    }

    private func challengeUsbCandidateIfCommitted() {
        guard var pending = pendingUsbCandidate, ownsUsbCandidate(pending),
              pending.livenessNonce == nil,
              committedTransportGeneration == pending.incumbentGeneration,
              wireAuthenticatedGeneration == pending.incumbentGeneration else { return }
        pending.livenessNonce = sendClientPing(force: true, purpose: .usbCandidateLiveness)
        pendingUsbCandidate = pending
        recordUsbLifecycleDiagnostic("[USB_CANDIDATE_ARBITRATION] arbitration=\(pending.id) action=challenge nonce=\(pending.livenessNonce.map { String($0) } ?? "none")")
    }

    @discardableResult
    private func takeUsbCandidate() -> PendingUsbCandidate? {
        let pending = pendingUsbCandidate
        pendingUsbCandidate = nil
        usbCandidateDeadlineWork?.cancel()
        usbCandidateDeadlineWork = nil
        if let nonce = pending?.livenessNonce { pendingClientPings.removeValue(forKey: nonce) }
        return pending
    }

    private func cancelUsbCandidateArbitration(reason: String) {
        guard let pending = takeUsbCandidate() else { return }
        pending.candidate.cancel()
        recordUsbLifecycleDiagnostic("[USB_CANDIDATE_ARBITRATION] arbitration=\(pending.id) action=reject_candidate reason=\(reason)")
    }

    private func expireUsbCandidate(id: UInt64) {
        guard let pending = pendingUsbCandidate, pending.id == id, ownsUsbCandidate(pending) else { return }
        teardownUsbSession(connection: pending.incumbent, generation: pending.incumbentGeneration,
                           reason: "candidate_arbitration_deadline")
    }

    private func nextUsbTouchDiagnostic(
        type: TouchEventType
    ) -> (context: ControlChannelWriter.DiagnosticContext, shouldLog: Bool) {
        dispatchPrecondition(condition: .onQueue(networkQueue))
        usbTouchDiagnosticSequence &+= 1
        let context = ControlChannelWriter.DiagnosticContext(
            sequence: usbTouchDiagnosticSequence,
            event: String(describing: type).capitalized)
        guard type == .move else { return (context, true) }
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastUsbTouchMoveDiagnosticAt >=
                Self.usbTouchMoveDiagnosticInterval else {
            return (context, false)
        }
        lastUsbTouchMoveDiagnosticAt = now
        return (context, true)
    }

    private func recordUsbTouchGuardDiagnostic(
        diagnostic: ControlChannelWriter.DiagnosticContext,
        generation: UInt64,
        payloadLength: Int,
        result: String,
        reason: String
    ) {
        dispatchPrecondition(condition: .onQueue(networkQueue))
        let identity = activeControlConnection.map {
            String(describing: ObjectIdentifier($0))
        } ?? "none"
        recordDiagnosticLine(
            "[USB_TOUCH_SEND_GUARD] event=\(diagnostic.event) " +
            "diagnosticSequence=\(diagnostic.sequence) activeTransportKind=usb " +
            "usbConnectionPresent=\(usbScdpConnection != nil) " +
            "connectionIdentity=\(identity) clientGeneration=\(generation) " +
            "committedGeneration=\(committedTransportGeneration.map { String($0) } ?? "none") " +
            "inputSuppressed=\(displayRequestGate.isInputSuppressed) " +
            "payloadLength=\(payloadLength) result=\(result) reason=\(reason)")
    }

    private func recordUsbTouchSendDiagnostic(
        _ marker: String,
        diagnostic: ControlChannelWriter.DiagnosticContext,
        payloadLength: Int,
        error: String?
    ) {
        dispatchPrecondition(condition: .onQueue(networkQueue))
        let identity = activeControlConnection.map {
            String(describing: ObjectIdentifier($0))
        } ?? "none"
        recordDiagnosticLine(
            "\(marker) event=\(diagnostic.event) " +
            "diagnosticSequence=\(diagnostic.sequence) activeTransportKind=usb " +
            "usbConnectionPresent=\(usbScdpConnection != nil) " +
            "connectionIdentity=\(identity) clientGeneration=\(connectionGeneration) " +
            "committedGeneration=\(committedTransportGeneration.map { String($0) } ?? "none") " +
            "inputSuppressed=\(displayRequestGate.isInputSuppressed) " +
            "payloadLength=\(payloadLength) error=\(error ?? "none")")
    }

    // MARK: - Private: TLS Configuration

    private func makeWifiConnection(to endpoint: NWEndpoint, using parameters: NWParameters) -> NWConnection {
        #if targetEnvironment(simulator)
        if endpoint == .hostPort(host: .ipv4(.loopback), port: 27015), let port = castingFixturePort {
            return NWConnection(host: .ipv4(.loopback), port: port, using: parameters)
        }
        #endif
        return NWConnection(to: endpoint, using: parameters)
    }

    private static func certificateFingerprint(_ certificate: SecCertificate) -> String {
        SHA256.hash(data: SecCertificateCopyData(certificate) as Data)
            .map { String(format: "%02X", $0) }.joined(separator: ":")
    }

    /// Builds the Wi-Fi client TLS parameters.
    ///
    /// Wi-Fi uses the Windows host's self-signed, session-scoped certificate.
    /// USB identity is authenticated separately by the Windows DPAPI-backed
    /// selected-device pin and must never share this callback.
    private func buildTLSParameters(for endpoint: NWEndpoint, expectedFingerprint: String?) -> NWParameters {
        let verificationGeneration = connectionGeneration
        let tlsOptions = NWProtocolTLS.Options()

        sec_protocol_options_set_min_tls_protocol_version(
            tlsOptions.securityProtocolOptions, .TLSv12)

        // Substitute only leaf extraction in simulator tests. Generation and pin checks stay shared.
        let verifyFingerprint: (() -> String?, (Bool) -> Void) -> Void =
            { [weak self] leafFingerprint, completionHandler in
                guard let self, self.connectionGeneration == verificationGeneration else {
                    completionHandler(false)
                    return
                }
                guard let fingerprint = leafFingerprint() else {
                    self.journal(.failure("tls", "missing_certificate"))
                    completionHandler(false)
                    return
                }
                if self.trustedHostCleanup[fingerprint] != nil {
                    self.journal(.failure("pin", "forget_pending"))
                    completionHandler(false)
                    return
                }
                // Reconnect candidates must prove the saved PC's identity before any SCST exchange.
                if let expectedFingerprint, fingerprint != expectedFingerprint {
                    self.journal(.failure("pin", "fingerprint_mismatch"))
                    completionHandler(false)
                    return
                }
                if self.connectionSwitch.pending?.rollingBack == true,
                   fingerprint != self.connectionSelectedCredential?.fingerprint {
                    self.journal(.failure("pin", "rollback_mismatch"))
                    completionHandler(false)
                    return
                }
                let decision = WifiHostIdentityPolicy.decide(
                    presentedFingerprint: fingerprint,
                    pinnedFingerprint: self.trustedHostFingerprintStore.load(endpoint: endpoint) ?? expectedFingerprint ??
                        self.trustedHostFingerprintStore.migrateLegacy(endpoint: endpoint, presented: fingerprint,
                            credential: self.trustedCredentialStore.load(fingerprint: fingerprint)))
                guard let identityCode = WifiHostIdentityPolicy.identityCode(
                    for: fingerprint) else {
                    self.journal(.failure("pin", "invalid_identity"))
                    completionHandler(false)
                    return
                }
                self.wifiAuthentication.begin(confirmed: decision == .trusted)
                self.verifiedHostFingerprint = fingerprint
                self.verifiedHostIdentityCode = identityCode
                DispatchQueue.main.async {
                    self.hostFingerprint = fingerprint
                    self.hostIdentityCode = identityCode
                }
                switch decision {
                case .trusted:
                    self.hostIdentityConfirmationRequired = false
                    self.hostIdentityConfirmed = true
                    if !self.connectionHandoffInProgress { print("[IPAD][TLS_VERIFY] identity=known accepted=true") }
                    completionHandler(true)
                case .requiresFirstPairingConfirmation:
                    if self.targetOnQueue != nil { completionHandler(false); return }
                    self.hostIdentityConfirmationRequired = true
                    self.hostIdentityConfirmed = false
                    if !self.connectionHandoffInProgress { print("[IPAD][TLS_VERIFY] identity=unknown awaiting_confirmation") }
                    completionHandler(true)
                case .rejected:
                    self.journal(.failure("pin", "fingerprint_mismatch"))
                    self.hostIdentityConfirmationRequired = false
                    self.hostIdentityConfirmed = false
                    if !self.connectionHandoffInProgress { print("[IPAD][TLS_VERIFY] identity=mismatch accepted=false") }
                    completionHandler(false)
                }
            }
        #if targetEnvironment(simulator)
        if wifiSocketForTesting != nil {
            verifyWifiFingerprintForTesting = { fingerprint, complete in
                verifyFingerprint({ fingerprint }, complete)
            }
        }
        #endif

        sec_protocol_options_set_verify_block(
            tlsOptions.securityProtocolOptions,
            { _, securityTrust, completionHandler in
                verifyFingerprint({
                    let trust = sec_trust_copy_ref(securityTrust).takeRetainedValue()
                    guard let certificate = SecTrustGetCertificateAtIndex(trust, 0) else { return nil }
                    return Self.certificateFingerprint(certificate)
                }, completionHandler)
            },
            networkQueue
        )

        let parameters = NWParameters(tls: tlsOptions, tcp: NWProtocolTCP.Options())
        parameters.allowLocalEndpointReuse = true
        return parameters
    }

    private func buildUSBListenerParameters() throws -> NWParameters {
        guard capabilities.allowsUSB else { throw USBListenerError.identityUnavailable }
        guard let identity = USBServerTLSIdentity() else {
            throw USBListenerError.identityUnavailable
        }

        let fingerprint = identity.leafHash.map { String(format: "%02X", $0) }.joined()
        DispatchQueue.main.async {
            self.usbServerFingerprint = fingerprint
        }

        let parameters = NWParameters(
            tls: identity.makeOptions(),
            tcp: NWProtocolTCP.Options())
        parameters.allowLocalEndpointReuse = true
        return parameters
    }

    // MARK: - Private: Connection Lifecycle

    private var isDisconnectedOnQueue: Bool {
        dispatchPrecondition(condition: .onQueue(networkQueue))
        if case .disconnected = transportState { return true }
        return false
    }

    private var isAuthFailedOnQueue: Bool {
        dispatchPrecondition(condition: .onQueue(networkQueue))
        if case .authFailed = transportState { return true }
        return false
    }

    private func setupStateHandler(for connection: NWConnection) {
        let generation = connectionGeneration
        // The verified pairing can override a disabled app-wide default after TLS setup.
        if remoteUdpRequested || (capabilities.family == .pad && remoteInputConnection && targetOnQueue == nil) {
            connection.pathUpdateHandler = { [weak self, weak connection] path in
                guard let self, let connection, self.connection === connection,
                      self.connectionGeneration == generation, let previous = self.remoteUdpInterface else { return }
                if path.status != .satisfied || path.availableInterfaces.first != previous {
                    self.remoteUdpLane?.retire(.interface)
                }
            }
        }
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self, let connection else { return }
            let ownsCurrentGeneration =
                generation == self.connectionGeneration &&
                self.connection === connection &&
                (self.activeTransportKind != .usb ||
                    self.usbScdpConnection === connection)
            if !ownsCurrentGeneration {
                if case .failed = state {
                    self.recordUsbLifecycleDiagnostic(
                        "[USB_TERMINAL_CALLBACK] action=ignored_stale " +
                        "state=failed callbackGeneration=\(generation) " +
                        "currentGeneration=\(self.connectionGeneration) " +
                        "callbackConnectionId=\(ObjectIdentifier(connection)) " +
                        "activeConnectionId=\(self.connection.map { String(describing: ObjectIdentifier($0)) } ?? "none")")
                } else if case .cancelled = state {
                    self.recordUsbLifecycleDiagnostic(
                        "[USB_TERMINAL_CALLBACK] action=ignored_stale " +
                        "state=cancelled callbackGeneration=\(generation) " +
                        "currentGeneration=\(self.connectionGeneration) " +
                        "callbackConnectionId=\(ObjectIdentifier(connection)) " +
                        "activeConnectionId=\(self.connection.map { String(describing: ObjectIdentifier($0)) } ?? "none")")
                }
            }
            guard generation == self.connectionGeneration,
                  self.connection === connection else { return }
            if self.activeTransportKind == .usb,
               self.usbScdpConnection !== connection { return }
            switch state {
            case .waiting(let error), .failed(let error): self.journalSetupFailure(.networkError(error))
            default: break
            }
            if self.usbControlTLSAwaitingProof {
                switch state {
                case .failed, .cancelled, .waiting:
                    self.failSecureUsbOnQueue(.connectionLost)
                    return
                default: break
                }
            }
            switch state {
            case .failed, .cancelled:
                if self.handleConnectionRetirementOnQueue(connection: connection, generation: generation, source: .socket) { return }
                if self.connectionSwitch.pending != nil {
                    if case .failed(let error) = state, case .tls = error {
                        self.logSwitch(.tlsFailed, route: self.committedConnectionRoute, reason: .identityUnavailable)
                    }
                    self.handleStreamError("Connection change transport lost.", setupFailure: nil)
                    return
                }
            default: break
            }
            switch state {
            case .setup:
                print("[IPAD][NW_STATE] setup")
            case .preparing:
                print("[IPAD][NW_STATE] preparing")
            case .waiting(let error):
                if self.targetOnQueue != nil { self.finishTarget("Connection lost. Choose a screen again."); return }
                if self.connectionHandoffInProgress {
                    if self.handleConnectionRetirementOnQueue(connection: connection, generation: generation, source: .waiting) { return }
                    if self.connectionSwitch.pending?.request.target == .wifi,
                       self.connectionSwitch.pending?.rollingBack == false,
                       WifiNetworkErrorPolicy.disposition(for: error) == .terminal {
                        // The failed Wi-Fi dial may already have a USB restore dial queued.
                        self.recoverConnectionControlOnQueue(.connectionLost)
                        return
                    }
                    // Network.framework may still reach ready. TCP/auth and handoff deadlines remain armed.
                    self.logSwitch(.targetWaiting, route: self.committedConnectionRoute, source: .waiting)
                    return
                }
                print("[IPAD][NW_STATE] waiting error=\(error)")
                if self.shouldPreserveTransientWifiControlError(
                    error, generation: generation, connection: connection) {
                    if case .ready = connection.state {
                        self.recordWifiLifecycleDiagnostic(
                            "generation=\(generation) event=waiting " +
                            "action=ignore_stale_ready_callback")
                        return
                    }
                    self.wifiWaitingOwner = WifiWaitingOwner(
                        generation: generation,
                        connectionID: ObjectIdentifier(connection))
                    self.recordWifiLifecycleDiagnostic(
                        "generation=\(generation) event=waiting " +
                        "action=preserve_same_session " +
                        "grace_active=\(self.wifiBackgroundDisconnectWorkItem != nil)")
                    return
                }
                self.handleStreamError(
                    "Waiting for Windows host: \(error.localizedDescription)", setupFailure: nil)
            case .ready:
                self.connectionTimeoutWorkItem?.cancel()
                if self.connectionHandoffInProgress && !self.connectionExpectedRetirement {
                    self.logSwitch(.connected, route: self.committedConnectionRoute)
                    if self.activeTransportKind == .wifi { self.logSwitch(.tlsOK, route: .wifi) }
                }
                print("[IPAD][NW_STATE] ready TLS_VERIFY_COMPLETE accepted")
                if self.isCurrentCommittedWifiRtpStreamingSessionOnQueue(
                    generation: generation) {
                    let wasWaiting = self.wifiWaitingOwner?.owns(
                        connection, generation: generation) == true
                    if wasWaiting {
                        self.wifiWaitingOwner = nil
                    }
                    if self.isForegroundActive,
                       (wasWaiting || self.wifiBackgroundDisconnectWorkItem != nil) {
                        _ = self.resumeCommittedWifiSessionOnQueue(
                            connection: connection, generation: generation)
                    }
                    return
                }
                let telemetryKind: StreamingTransportKind =
                    self.activeTransportKind == .usb ? .usbTypeC : .wifi
                self.transportTelemetry.setSessionContext(TransportTelemetryContext(
                    transportKind: telemetryKind,
                    transportBackend: self.activeTransportKind == .usb
                        ? "localhost_scdp"
                        : "network_framework",
                    connectionGeneration: generation))
                #if targetEnvironment(simulator)
                self.testingWriterBegins += 1
                #endif
                self.controlChannelWriter.begin(generation: generation)
                if self.activeTransportKind == .wifi {
                    self.startWireReceiveLoop(generation: generation)
                    if self.hostIdentityConfirmationRequired {
                        if self.connectionHandoffInProgress { self.recoverConnectionControlOnQueue(.identityUnavailable); return }
                        print("[IPAD][PAIRING_GATED] reason=host_identity_confirmation")
                        self.setState(.awaitingHostIdentity)
                    } else {
                        self.sendTrustedClientHello(generation: generation)
                    }
                } else {
                    self.startWireReceiveLoop(generation: generation)
                    if self.usbControlTLSAwaitingProof {
                        self.beginUsbControlTLSProofOnQueue(connection, generation: generation)
                    }
                    self.recordUsbLifecycleDiagnostic(
                        "[USB_SCDP_PROVISIONAL] generation=\(generation)")
                }

            case .failed(let error):
                self.connectionTimeoutWorkItem?.cancel()
                print("[IPAD][NW_STATE] failed error=\(error)")
                if self.usbListenerExplicitlyStarted {
                    self.teardownUsbSession(
                        connection: connection, generation: generation,
                        reason: "failed: \(error)")
                    return
                }
                self.recordRemoteDisconnect("network_failed")
                self.teardownCurrentSession()
                if self.usbListener != nil {
                    self.setState(.listening)
                } else {
                    self.setState(.disconnected(reason: error.localizedDescription))
                    self.scheduleAutoReconnect()
                }

            case .cancelled:
                self.connectionTimeoutWorkItem?.cancel()
                print("[IPAD][NW_STATE] cancelled")
                if self.usbListenerExplicitlyStarted {
                    self.teardownUsbSession(
                        connection: connection, generation: generation,
                        reason: "cancelled")
                    return
                }
                let wasIdle = self.transportState == .idle
                self.recordRemoteDisconnect("network_cancelled")
                self.teardownCurrentSession()
                if self.usbListener != nil {
                    self.setState(.listening)
                } else if !wasIdle {
                    self.setState(.disconnected(reason: "Connection cancelled."))
                    self.scheduleAutoReconnect()
                }

            default:
                break
            }
        }
    }

    // MARK: - Private: Auth Handshake

    private func admitWifiAuthenticationWrite(_ data: Data) -> Bool {
        guard activeTransportKind == .wifi else { return true }
        // Advance only at the writer's actual send boundary, not when a UI action queues it.
        if data.count == AuthProtocol.packetSize,
           data.loadLittleEndian(UInt32.self, at: 0) == AuthProtocol.magic {
            return hostIdentityConfirmed && wifiAuthentication.sentPIN()
        }
        guard data.count >= WireProtocol.headerSize,
              data.loadLittleEndian(UInt32.self, at: 0) == WireProtocol.magic else { return true }
        if data[5] == WireMessageType.clientHello.rawValue || data[5] == WireMessageType.targetHello.rawValue {
            guard (data[5] == WireMessageType.targetHello.rawValue) == (targetOnQueue != nil) else { return false }
            return hostIdentityConfirmed && !hostIdentityConfirmationRequired && wifiAuthentication.sentHello()
        }
        if data[5] == WireMessageType.trustedDeviceProof.rawValue {
            return hostIdentityConfirmed && wifiAuthentication.sentProof()
        }
        return true
    }

    private func sendTrustedClientHello(generation: UInt64) {
        dispatchPrecondition(condition: .onQueue(networkQueue))
        #if targetEnvironment(simulator)
        testingClientHelloCount += 1
        #endif
        guard generation == connectionGeneration,
              hostIdentityConfirmed, !hostIdentityConfirmationRequired,
              let fingerprint = verifiedHostFingerprint else {
            handleStreamError("TLS host identity was unavailable after verification.", setupFailure: .failure("tls", "identity_unavailable"))
            return
        }
        let stored = trustedCredentialStore.load(fingerprint: fingerprint)
        if connectionHandoffInProgress && !connectionPairingMatches(stored) {
            journal(.failure("auth", "credential_mismatch"))
            recoverConnectionControlOnQueue(.identityUnavailable); return
        }
        if targetOnQueue != nil {
            guard let stored, stored.fingerprint == fingerprint, stored.secret.count == 32,
                  let body = WireProtocol.clientHello(deviceID: stored.deviceID, sessionID: stored.sessionID, name: "iPad"),
                  let payload = RemoteTargetProtocol.encode(.hello(body)) else {
                finishTarget("Verify and pair this PC before choosing a screen.")
                return
            }
            trustedCredential = stored
            sendWireMessage(type: .targetHello, payload: payload, sequence: 0)
            return
        }
        trustedCredential = stored
        if remoteInputConnection, capabilities.family == .pad, activeTransportKind == .wifi,
           let stored, stored.fingerprint == fingerprint {
            let preference = ClientStreamSettingsStore.remoteVideo(hostID: stored.hostID, defaults: streamSettingsDefaults)
            offerRemoteAVC = preference.offersAVC {
                #if targetEnvironment(simulator)
                if let probe = remoteAVCProbeForTesting { return probe() }
                #endif
                return DecoderManager.canDecodeRemoteAVC()
            }
            remoteAVCUnsupported = preference == .compatibility && !offerRemoteAVC
        }
        let deviceID = stored?.deviceID ?? trustedDeviceID
        let sessionID = stored?.sessionID ?? Data(repeating: 0, count: 16)
        guard let payload = WireProtocol.clientHello(deviceID: deviceID, sessionID: sessionID, name: UIDevice.current.name) else {
            handleStreamError("Trusted device identity is malformed.", setupFailure: .failure("auth", "malformed_identity"))
            return
        }
        print(stored == nil
            ? "[IPAD][PAIRING_REQUIRED] credential=absent"
            : "[IPAD][TRUSTED_CREDENTIAL_FOUND] credential=present")
        if connectionHandoffInProgress { logSwitch(.authSent, route: .wifi) }
        sendWireMessage(type: .clientHello, payload: payload, sequence: 0)
    }

    private func markRecentWifiResumeIntentIfEligible() {
        guard role == .primary else { return }
        dispatchPrecondition(condition: .onQueue(networkQueue))
        guard reconnectEnabled,
              !usbListenerExplicitlyStarted, activeTransportKind == .wifi,
              connection != nil,
              transportState == .streaming else {
            RecentWifiResumeStore.clear(defaults: streamSettingsDefaults)
            return
        }
        RecentWifiResumeStore.mark(defaults: streamSettingsDefaults)
    }

    private func loadWifiReconnectEndpoint(automatic: Bool = false) -> NWEndpoint? {
        dispatchPrecondition(condition: .onQueue(networkQueue))
        if !capabilities.allowsCasting {
            guard let host = phoneResumeRecord?["host"], let current = currentResumeContext else { return nil }
            return admittedEndpoint(.resume(.init(host: host, port: Self.remoteControlPort), remoteControl: true, saved: current))
        }
        if role == .secondaryRemote { return secondaryRetryEndpoint }
        guard let target = wifiReconnectTarget(automatic: automatic) else { return nil }
        if let dial = primaryRetryEndpoint, WifiReconnectTargetPolicy.target(from: dial) == target { return dial }
        guard let endpoint = target.endpoint else { return nil }
        if WifiReconnectTargetStore.load(defaults: streamSettingsDefaults) == nil,
           target.kind == .hostPort {
            WifiReconnectTargetStore.save(target, defaults: streamSettingsDefaults)
        }
        return endpoint
    }

    private func connectSavedWifiOnQueue(explicit: Bool = false, continuing pin: String? = nil) {
        guard targetOnQueue == nil else { return }
        var knownRoutes = Set<NWEndpoint>()
        func journalKind(_ endpoint: NWEndpoint, saved: NWEndpoint) -> ConnectionJournal.EndpointKind {
            if endpoint == saved { return .persistedTarget }
            return knownRoutes.contains(endpoint) ? .known : .recent
        }
        if !capabilities.allowsCasting {
            guard let host = phoneResumeRecord?["host"], let context = currentResumeContext else {
                journal(.skipped("no_target", detail: "stale_resume"))
                rejectAdmission(.staleResume)
                return
            }
            func resume(_ host: String) -> RemoteIntent {
                .resume(.init(host: host, port: Self.remoteControlPort), remoteControl: true, saved: context)
            }
            guard let saved = admittedEndpoint(resume(host)), pendingTrustedHostForget == nil,
                  transportState == .idle || isDisconnectedOnQueue else {
                journal(.skipped(pendingTrustedHostForget == nil ? "no_target" : "forget_pending"))
                return
            }
            let candidates = reconnectEndpoints(saved: saved, fingerprint: context.fingerprint) { knownRoutes = Set($0) }
            var seen = Set<NWEndpoint>()
            for endpoint in [saved] + candidates where seen.insert(endpoint).inserted {
                #if targetEnvironment(simulator)
                // A duplicate hidden by the tried set is invisible at the socket boundary.
                phoneResumeCandidateForTesting?(endpoint)
                #endif
                guard let target = WifiReconnectTargetPolicy.target(from: endpoint), let name = target.host,
                      target.port == Self.remoteControlPort, admittedEndpoint(resume(name)) == endpoint,
                      !triedWifiReconnectTargets.contains(target) else { continue }
                triedWifiReconnectTargets.insert(target)
                connectOnQueue(to: endpoint, expectedFingerprint: context.fingerprint, intent: resume(name), journalKind: journalKind(endpoint, saved: saved))
                return
            }
            // The first dial of a new cycle must also count as tried.
            triedWifiReconnectTargets.removeAll()
            if let target = WifiReconnectTargetPolicy.target(from: saved) { triedWifiReconnectTargets.insert(target) }
            connectOnQueue(to: saved, expectedFingerprint: context.fingerprint, intent: resume(host))
            return
        }
        guard transportState == .idle || isDisconnectedOnQueue,
              pendingTrustedHostForget == nil, let saved = loadWifiReconnectEndpoint(automatic: !explicit),
              !wifiTargetHasPendingCleanup(saved) else {
            journal(.skipped(pendingTrustedHostForget == nil ? "no_target" : "forget_pending"))
            return
        }
        if explicit, primaryRetryEndpoint != saved { primaryRetryEndpoint = nil }
        if Self.targetPickerEnabled, role == .primary, capabilities.family == .pad,
           RemoteSessionPolicy.isRemoteControl(endpoint: saved),
           streamSettingsDefaults.bool(forKey: Self.savedRemoteRequiresSelection),
           primaryRetryEndpoint == nil, savedWifiReconnectTarget?.endpoint == saved {
            // An explicit reconnect chose the classic session. Its retries must not wait for the picker.
            if explicit {
                if trustedHostFingerprintStore.load(endpoint: saved) != nil { primaryRetryEndpoint = saved }
            } else {
                reconnectEnabled = false
                return
            }
        }
        let fingerprint = trustedHostFingerprintStore.load(endpoint: saved)
        if let pin, fingerprint != pin { return }
        let pinnedCast = fingerprint != nil && role == .primary && !connectionHandoffInProgress &&
            WifiReconnectTargetPolicy.isCasting(endpoint: saved)
        let endpoints = role == .secondaryRemote ? [saved] : (fingerprint.map { reconnectEndpoints(saved: saved, fingerprint: $0, journalKnown: { knownRoutes = Set($0) }) } ?? [saved])
        let routes = endpoints.compactMap { endpoint in
            WifiReconnectTargetPolicy.target(from: endpoint).map { ($0, endpoint) }
        }
        if routes.allSatisfy({ triedWifiReconnectTargets.contains($0.0) }) {
            guard pin == nil else { return }
            if pinnedCast { fullCastingCycle = true }
            triedWifiReconnectTargets.removeAll()
        }
        guard let (target, endpoint) = routes.first(where: { !triedWifiReconnectTargets.contains($0.0) }) else {
            journal(.skipped("no_target"))
            return
        }
        triedWifiReconnectTargets.insert(target)
        #if targetEnvironment(simulator)
        if let reconnectRouteForTesting {
            reconnectRouteForTesting(endpoint, fingerprint)
            return
        }
        #endif
        let limit = pinnedCast ? TrustedReconnectPolicy.castingSetupLimit(firstCycle: !fullCastingCycle,
            tailnet: WifiReconnectTargetPolicy.isTailnet(endpoint),
            hasNext: routes.contains { !triedWifiReconnectTargets.contains($0.0) }) : nil
        connectOnQueue(to: endpoint, expectedFingerprint: fingerprint, journalKind: journalKind(endpoint, saved: saved),
                       savedCastingLimit: limit)
    }

    private func reconnectEndpoints(saved: NWEndpoint, fingerprint: String, journalKnown: ([NWEndpoint]) -> Void) -> [NWEndpoint] {
        if WifiReconnectTargetPolicy.isCasting(endpoint: saved) {
            return castingReconnectEndpoints(saved: [saved], fingerprint: fingerprint, journalKnown: journalKnown)
        }
        guard case .hostPort(let host, let port) = saved,
              let address = RemoteHostAddress.parse(String(describing: host)), address.kind != .dnsName else {
            return [saved]
        }
        // Remote reconnect retains its DNS-alias policy and its original service port.
        let known = trustedHostFingerprintStore.targets(for: fingerprint).compactMap { target -> NWEndpoint? in
            guard target.kind == .hostPort, target.port == port.rawValue,
                  target.host.flatMap(RemoteHostAddress.parse)?.kind == .dnsName else { return nil }
            return target.endpoint
        }
        journalKnown(known)
        // Older pin records do not store the endpoint. Recover known DNS names from recent entries.
        let recentDNS = RecentRemoteHostStore.load(defaults: streamSettingsDefaults).compactMap { entry -> NWEndpoint? in
            guard entry.port == port.rawValue, let address = RemoteHostAddress.parse(entry.host),
                  address.kind == .dnsName else { return nil }
            let endpoint = NWEndpoint.hostPort(host: RemoteHostAddress.networkHost(address.host), port: port)
            if !capabilities.allowsCasting, admittedEndpoint(.recent(entry)) != endpoint { return nil }
            return trustedHostFingerprintStore.load(endpoint: endpoint) == fingerprint ? endpoint : nil
        }
        return known + recentDNS + [saved]
    }

    private func castingReconnectEndpoints(saved: [NWEndpoint], fingerprint: String,
                                           journalKnown: ([NWEndpoint]) -> Void = { _ in }) -> [NWEndpoint] {
        let known = trustedHostFingerprintStore.targets(for: fingerprint).compactMap(\.endpoint)
            .filter(WifiReconnectTargetPolicy.isCasting)
        journalKnown(known)
        let recent = RecentRemoteHostStore.load(defaults: streamSettingsDefaults).compactMap { entry -> NWEndpoint? in
            guard entry.port == 27015, let address = RemoteHostAddress.parse(entry.host) else { return nil }
            let endpoint = NWEndpoint.hostPort(host: RemoteHostAddress.networkHost(address.host), port: 27015)
            return trustedHostFingerprintStore.load(endpoint: endpoint) == fingerprint ? endpoint : nil
        }
        let services = discoveredWifiEndpoints.filter { endpoint in
            guard case .service = endpoint else { return false }
            return WifiReconnectTargetPolicy.isCasting(endpoint: endpoint)
        }
        let verified = services.filter { trustedHostFingerprintStore.load(endpoint: $0) == fingerprint }
        let unfamiliar = services.filter { trustedHostFingerprintStore.load(endpoint: $0) == nil }
        let savedRoutes = saved.filter { endpoint in
            guard WifiReconnectTargetPolicy.isCasting(endpoint: endpoint) else { return false }
            let pin = trustedHostFingerprintStore.load(endpoint: endpoint)
            return pin == nil || pin == fingerprint
        }
        let routes = verified + known + savedRoutes + recent
        let bonjour = routes.filter { endpoint in
            if case .service = endpoint { return true }
            return false
        }
        let addresses = routes.filter { endpoint in
            if case .hostPort = endpoint { return true }
            return false
        }
        let lan = addresses.filter { !WifiReconnectTargetPolicy.isTailnet($0) }
        let tailnet = addresses.filter(WifiReconnectTargetPolicy.isTailnet)
        var seen = Set<WifiReconnectTarget>()
        return (bonjour + lan + unfamiliar + tailnet).filter { endpoint in
            guard let target = WifiReconnectTargetPolicy.target(from: endpoint) else { return false }
            return seen.insert(target).inserted
        }
    }

    private func journal(_ event: ConnectionJournal.Event, generation: UInt64? = nil) {
        dispatchPrecondition(condition: .onQueue(networkQueue))
        let journalRole: StaticString?
        if role == .secondaryRemote { journalRole = "secondaryRemote" }
        else if remoteInputConnection || !capabilities.allowsCasting { journalRole = "remote" }
        else if connection != nil { journalRole = "casting" }
        else if case .begin = event { journalRole = "casting" }
        else { journalRole = nil }
        ConnectionJournal.shared.record(event, generation: generation ?? connectionGeneration, role: journalRole)
    }

    private func journalSetupFailure(_ event: ConnectionJournal.Event) {
        if committedTransportGeneration != connectionGeneration { journal(event) }
    }

    private func scheduleAutoReconnect() {
        dispatchPrecondition(condition: .onQueue(networkQueue))
        guard !connectionHandoffInProgress, !connectionSwitch.offersReconnect else {
            journal(.skipped(connectionHandoffInProgress ? "handoff" : "offers_reconnect"))
            return
        }
        let target = wifiReconnectTarget(automatic: true)
        let available = capabilities.allowsCasting ? target?.endpoint != nil : phoneResumeRecord != nil
        guard isForegroundActive,
              reconnectEnabled,
              pendingTrustedHostForget == nil, (role == .secondaryRemote ? secondaryRetryEndpoint != nil : available) else {
            if !isForegroundActive { journal(.skipped("background")) }
            else if !reconnectEnabled { journal(.skipped("disabled")) }
            else if pendingTrustedHostForget != nil { journal(.skipped("forget_pending")) }
            else { journal(.skipped("no_target")) }
            publishAutoReconnectAttempt(0) // Nothing is scheduled, so the screen must not say "Reconnecting".
            return
        }
        reconnectWorkItem?.cancel()
        if let target,
           TailnetCastingDirectory.exhausted(host: target.host, port: target.port, attempts: reconnectAttempt),
           triedWifiReconnectTargets.contains(target) || connectionSelectedEndpoint == target.endpoint {
            journal(.skipped("exhausted"))
            reconnectEnabled = false
            reconnectAttempt = 0
            reconnectWorkItem = nil
            publishAutoReconnectAttempt(0)
            setState(.disconnected(reason: "Casting unavailable. Open ScreenCasting on the PC and allow casting."))
            return
        }
        let delay = busyRetryDelay ?? TrustedReconnectPolicy.delay(forAttempt: reconnectAttempt)
        reconnectAttempt += 1
        publishAutoReconnectAttempt(reconnectAttempt)
        journal(.scheduled(reconnectAttempt, delay))
        print("[IPAD][AUTO_RECONNECT_ATTEMPT] attempt=\(reconnectAttempt) delay=\(delay)")
        let generation = connectionGeneration
        let resumeContext = capabilities.allowsCasting ? nil : currentResumeContext
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.connectionGeneration == generation, self.isForegroundActive, self.reconnectEnabled else {
                if let self {
                    if self.connectionGeneration != generation {
                        self.journal(.skipped("no_target", detail: "superseded"), generation: generation)
                    } else {
                        self.journal(.skipped(self.isForegroundActive ? "disabled" : "background"), generation: generation)
                    }
                } else {
                    ConnectionJournal.shared.record(.skipped("disabled", detail: "manager_released"), generation: generation, role: nil)
                }
                return
            }
            guard self.capabilities.allowsCasting || self.currentResumeContext == resumeContext else {
                self.journal(.skipped("no_target", detail: "stale_resume"), generation: generation)
                self.rejectAdmission(.staleResume)
                return
            }
            guard self.connection == nil else {
                self.journal(.skipped("no_target", detail: "already_connected"), generation: generation)
                return
            }
            print("[IPAD][AUTO_RECONNECT_BEGIN] endpoint=persisted_target")
            self.connectSavedWifiOnQueue()
        }
        reconnectWorkItem = work
        scheduleConnectionWork(after: delay, execute: work)
    }

    private func answerTrustedChallenge(_ payload: Data, generation: UInt64) {
        guard payload.count == 112,
              let fingerprint = verifiedHostFingerprint,
              let credential = trustedCredential,
              credential.fingerprint == fingerprint,
              credential.deviceID == payload.subdata(in: 16..<32),
              credential.hostID == payload.subdata(in: 32..<48),
              credential.secret.count == 32 else {
            journal(.failure("auth", "credential_mismatch"))
            if targetOnQueue != nil { finishTarget("Verify pairing on the PC."); return }
            if connectionHandoffInProgress { failConnectionControlOnQueue(.identityUnavailable); return }
            setState(.authFailed(reason: "Trusted Host credential is missing or does not match."))
            return
        }
        var context = Data()
        context.append(payload.subdata(in: 48..<80))
        context.append(payload.subdata(in: 80..<112))
        context.append(payload.subdata(in: 0..<16))
        context.append(payload.subdata(in: 16..<32))
        context.append(payload.subdata(in: 32..<48))
        context.append(WireProtocol.version)
        let key = SymmetricKey(data: credential.secret)
        let proof = Data(HMAC<SHA256>.authenticationCode(for: context, using: key))
        var response = payload.subdata(in: 0..<16)
        response.append(proof)
        print("[IPAD][TRUSTED_AUTH_BEGIN] generation=\(generation)")
        trustedProofGeneration = generation
        sendWireMessage(type: .trustedDeviceProof, payload: response, sequence: 0)
    }

    private func storePairingCredential(_ payload: Data) {
        guard payload.count == 80, hostIdentityConfirmed, !hostIdentityConfirmationRequired,
              wifiAuthentication.mayPersistPairing,
              let fingerprint = verifiedHostFingerprint,
              let endpoint = connectionSelectedEndpoint else {
            handleStreamError("Unexpected pairing credential."); return
        }
        guard wifiAuthentication.receive(.pairingSuccess) else { handleStreamError("Unexpected pairing credential."); return }
        let credential = TrustedHostCredential(
            fingerprint: fingerprint,
            hostID: payload.subdata(in: 0..<16),
            deviceID: payload.subdata(in: 16..<32),
            secret: payload.subdata(in: 48..<80),
            sessionID: payload.subdata(in: 32..<48),
            usbControlTLSSeen: trustedCredential?.fingerprint == fingerprint ? trustedCredential?.usbControlTLSSeen : nil)
        guard credential.deviceID == (trustedCredential?.deviceID ?? trustedDeviceID) else {
            handleStreamError("Pairing credential does not match this device."); return
        }
        let previousPin = trustedHostFingerprintStore.load(endpoint: endpoint)
        let isNewPairing = trustedCredential?.hostID != credential.hostID
        var credentialSaved: Bool?
        let pinsSaved = trustedHostFingerprintStore.save(fingerprint, endpoint: endpoint, hostID: credential.hostID) {
            let saved = trustedCredentialStore.save(credential)
            credentialSaved = saved
            return saved
        }
        guard pinsSaved else {
            if credentialSaved == true {
                if let previous = trustedCredential { _ = trustedCredentialStore.save(previous) }
                else { trustedCredentialStore.delete(fingerprint: fingerprint) }
            }
            handleStreamError(credentialSaved == false
                ? "Unable to save the trusted Host credential in Keychain."
                : "Unable to save the trusted Host identity in Keychain.")
            return
        }
        if isNewPairing, remoteInputConnection {
            if let previousID = trustedCredential?.hostID {
                ClientStreamSettingsStore.saveRemoteVideo(nil, hostID: previousID, defaults: streamSettingsDefaults)
            }
            ClientStreamSettingsStore.saveRemoteVideo(nil, hostID: credential.hostID, defaults: streamSettingsDefaults)
        }
        RemoteWakeAttempts.shared.resetTrust(previous: previousPin, current: fingerprint)
        trustedCredential = credential
        if isNewPairing {
            ClientStreamSettingsStore.initializeCastingBitrateForNewPairing(hostID: credential.hostID,
                remote: remoteInputConnection, phone: capabilities.family == .phone, defaults: streamSettingsDefaults)
        }
        if activeTransportKind == .wifi {
            pairedControlGeneration = connectionGeneration
            refreshAdaptiveQualityPreferenceOnQueue()
            negotiateConnectionControlOnQueue()
        }
        print("[IPAD][PAIRING_SUCCESS] credential=keychain")
    }

    private func updateResumedSession(_ payload: Data) {
        guard payload.count == 17, var credential = trustedCredential else { return }
        credential.sessionID = payload.subdata(in: 1..<17)
        if trustedCredentialStore.save(credential) {
            trustedCredential = credential
            print(payload[0] == 1
                ? "[IPAD][SESSION_RESUMED] result=resumed"
                : "[IPAD][SESSION_NOT_FOUND] result=new_session")
        }
    }

    func receiveSettingsState(
        _ payload: Data,
        outcome: ClientSettingsApplyOutcome
    ) {
        let decoded = TrustedSettingsState.decode(payload,
            remoteReadID: outcome == .state ? remoteSettings.hevcReadID : nil)
        let showAVCRate = remoteFeatures.selectedAVCBitrate && !remoteSettings.hasPendingEdit
        var actions: [RemoteSettingsExchange.Action] = []
        if remoteInputConnection {
            guard payload.count == 24 else { return }
            let id = payload.loadLittleEndian(UInt32.self, at: 4)
            if case .rejected = outcome, remoteSettings.isReading(id) {
                // Between encoders there may be no rate or generation to report.
                var unavailable = ClientSettingsWireCodec.get(requestID: id)
                unavailable[2] = TrustedSettingsRejectReason.runtimeApplyFailed.rawValue
                guard payload == unavailable || (decoded.map {
                    !$0.audioEnabled && !$0.adaptiveBitrateEnabled && $0.rejectionReason != .none &&
                        $0.generation >= clientSettingsState.generation
                } ?? false) else { return }
                handleRemoteSettings(.refused(id))
                return
            }
            guard let state = decoded, state.generation >= clientSettingsState.generation,
                  !remoteFeatures.selectedAVC || (!state.audioEnabled && !state.adaptiveBitrateEnabled) else { return }
            let reply: RemoteSettingsExchange.Reply
            switch outcome {
            case .state: reply = .state
            case .applied: reply = .applied
            case .rejected: reply = .rejected
            }
            guard (reply == .rejected) == (state.rejectionReason != .none) else { return }
            guard let accepted = remoteSettings.receive(reply, id: id, generation: state.generation,
                mbps: state.preference.bitrateMbps, policy: remoteSettingsPolicy, nextID: &nextSettingsRequestID) else { return }
            actions = accepted
        }
        guard let state = decoded, state.generation >= clientSettingsState.generation else { return }
        let previousAudioEnabled = clientSettingsState.effective.audioEnabled
        let bitrateMbps = Double(state.bitrateBps) / 1_000_000
        let effective = state.preference
        if clientSettingsState.hasReceivedHostState && !effective.adaptiveBitrateEnabled &&
            !(qualityAutoOptIn && qualitySession?.current != nil) && clientSettingsState.effective.bitrateMbps != bitrateMbps {
            healthPause = true
        }
        clientSettingsState.receiveHostState(
            effective,
            generation: state.generation)
        if previousAudioEnabled != state.audioEnabled,
           let committedGeneration = committedTransportGeneration,
           let committedMode = committedRealtimeMode {
            reconcileRealtimeAudioPlayback(
                generation: committedGeneration,
                mode: committedMode,
                audioEnabled: state.audioEnabled)
        }
        let resolvedOutcome: ClientSettingsApplyOutcome
        if case .rejected = outcome {
            resolvedOutcome = .rejected(state.rejectionReason)
        } else {
            resolvedOutcome = outcome
        }
        guard let desiredForSession = desiredSettingsForUpdate else { return }
        let decision = settingsReconciliationGate.decision(
            hostGeneration: state.generation,
            desired: desiredForSession,
            effective: effective,
            outcome: resolvedOutcome,
            remote: remoteInputConnection)
        if !remoteInputConnection, case .rejected(.runtimeApplyFailed) = resolvedOutcome {
            let desired = clientSettingsState.desired
            print(
                "[IPAD][SETTINGS_RUNTIME_RECOVERY_ARMED] " +
                "generation=\(state.generation) " +
                "desired_bitrate=\(UInt32(desired.bitrateMbps * 1_000_000)) " +
                "desired_audio=\(desired.audioEnabled)")
        }
        let isInSync = desiredForSession.matchesReportedSettings(effective)
        let rejected: Bool
        if case .rejected = resolvedOutcome { rejected = true } else { rejected = false }
        let status: String
        if remoteInputConnection {
            switch resolvedOutcome {
            case .state: status = "PC settings received"
            case .applied where showAVCRate && bitrateMbps > desiredForSession.bitrateMbps:
                status = "\(Int(bitrateMbps)) Mbps is the lowest for H.264 at this screen size."
            case .applied: status = "Applied"
            case .rejected: status = "Rejected by Host"
            }
        } else if isInSync {
            status = "Applied"
        } else if rejected && decision == .suppressHardRejection {
            status = "Rejected by Host"
        } else {
            status = "Waiting for Host"
        }
        let generation = connectionGeneration
        DispatchQueue.main.async {
            guard self.connectionGenerationClock.current == generation else { return }
            if showAVCRate { self.desiredBitrateMbps = bitrateMbps }
            self.settingsGeneration = state.generation
            // Settings carries the saved manual fallback. Existing .bitrate
            // packets remain authoritative for the live target while Auto runs.
            if !state.adaptiveBitrateEnabled || !self.isAdaptiveBitrate {
                self.effectiveBitrateMbps = bitrateMbps
            }
            self.effectiveAudioEnabled = state.audioEnabled
            self.isAdaptiveBitrate = state.adaptiveBitrateEnabled
            self.transportTelemetry.recordBitrateMbps(self.effectiveBitrateMbps)
            self.settingsApplyStatus = status
        }
        print("[IPAD][SETTINGS_RESULT] generation=\(state.generation) bitrate_bps=\(state.bitrateBps) audio=\(state.audioEnabled) adaptive=\(state.adaptiveBitrateEnabled) rejected=\(rejected) reason=\(state.rejectionReason)")
        if decision == .send {
            let isRuntimeRecovery = resolvedOutcome == .state &&
                settingsReconciliationGate.runtimeReadyRetryGeneration ==
                    state.generation
            let reason: String
            if isRuntimeRecovery {
                reason = "runtime_ready_recovery"
            } else if state.rejectionReason == .staleGeneration {
                reason = "stale_generation_retry"
            } else {
                reason = "host_mismatch"
            }
            if isRuntimeRecovery {
                print(
                    "[IPAD][SETTINGS_RUNTIME_RECOVERY] " +
                    "generation=\(state.generation) action=retry")
            }
            _ = sendDesiredSettingsIfPossible(reason: reason)
        } else if rejected && !isInSync {
            print(
                "[IPAD][SETTINGS_RECONCILE_SUPPRESS] reason=\(state.rejectionReason) " +
                "generation=\(state.generation) decision=\(decision)")
        } else if resolvedOutcome == .state &&
                    settingsReconciliationGate.runtimeReadyRetryGeneration != nil &&
                    !isInSync {
            print(
                "[IPAD][SETTINGS_RUNTIME_RECOVERY] " +
                "generation=\(state.generation) " +
                "action=suppress_already_retried")
        }
        if remoteInputConnection {
            if outcome == .state, remoteFeatures.selectedAVCBitrate { publishRemoteVideoPreference() }
            performRemoteSettings(actions)
            sendAdaptivePolicyOnQueue(auto: qualityAutoOptIn)
        }
    }

    /// Reads exactly the minimum response bytes for AUTH_SUCCESS or AUTH_FAILED.
    private func receiveAuthResponse(generation: UInt64) {
        startWireReceiveLoop(generation: generation)
    }

    // MARK: - Private: Video Stream Receive Loop (2-Phase Framed Protocol)

    // Decoder instance — lazy-created on first streaming connection.
    // Exposed so ContentView can wire onFrameDecoded → MetalVideoView.
    public private(set) lazy var decoder = DecoderManager()

    /// Kicks off the framed 120Hz receive loop immediately after AUTH_SUCCESS.
    private func startVideoReceiveLoop(generation: UInt64) {
        startTelemetryTimer()
    }

    private func retireUsbAudioLane(_ connection: NWConnection, generation: UInt64, reason: String) {
        dispatchPrecondition(condition: .onQueue(networkQueue))
        guard generation == connectionGeneration,
              committedTransportGeneration == generation,
              committedRealtimeMode == RealtimeTransportMode.usbSplitTLS,
              usbLaneConnections[.audio] === connection else { return }
        usbLaneConnections.removeValue(forKey: .audio)
        connection.cancel()
        committedTransportAudioAvailable = false
        reconcileRealtimeAudioPlayback(generation: generation,
            mode: RealtimeTransportMode.usbSplitTLS,
            audioEnabled: clientSettingsState.effective.audioEnabled)
        recordDiagnosticLine("[USB_AUDIO_RUNTIME] generation=\(generation) available=0 reason=\(reason)")
    }

    private func adoptUsbLane(_ token: UsbLaneBindToken, connection: NWConnection) {
        guard capabilities.allowsUSB else { connection.cancel(); return }
        dispatchPrecondition(condition: .onQueue(networkQueue))
        guard usbLaneServer.owns(token, connection: connection),
              token.connectionGeneration == connectionGeneration,
              pendingTransportOffer?.sessionID == token.sessionID,
              pendingTransportOffer?.mode == RealtimeTransportMode.usbSplitTLS else {
            connection.cancel()
            return
        }
        let lane = token.lane
        usbLaneConnections[lane]?.cancel()
        usbLaneConnections[lane] = connection
        startUsbLaneReceiveLoop(connection, lane: lane, generation: token.connectionGeneration)
    }

    private func startUsbLaneReceiveLoop(
        _ connection: NWConnection,
        lane: UsbLaneKind, generation: UInt64)
    {
        dispatchPrecondition(condition: .onQueue(networkQueue))
        let parser = WireStreamParser(generation: generation)
        var terminated = false

        func receiveNext() {
            guard !terminated else { return }
            connection.receive(
                minimumIncompleteLength: 1,
                maximumLength: parser.suggestedReceiveLength)
            { [weak self] data, _, isComplete, error in
                guard !terminated, let self,
                      generation == self.connectionGeneration,
                      self.usbLaneConnections[lane] === connection else { return }
                func terminate(_ reason: String) {
                    guard !terminated else { return }
                    terminated = true
                    if lane == .audio,
                       self.committedTransportGeneration == generation,
                       self.committedRealtimeMode == RealtimeTransportMode.usbSplitTLS {
                        self.retireUsbAudioLane(connection, generation: generation, reason: reason)
                    } else {
                        connection.cancel()
                        self.handleStreamError("USB media lane terminal: \(reason)")
                    }
                }
                if error != nil { terminate("receive_error"); return }
                if let data, !data.isEmpty {
                    parser.consume(
                        data, generation: generation,
                        receivedAt: CACurrentMediaTime())
                    { event in
                        guard !terminated,
                              generation == self.connectionGeneration,
                              self.usbLaneConnections[lane] === connection else { return }
                        switch event {
                        case .failure:
                            terminate("wire_parser_failure")
                        case .discardedFixedControl:
                            // Only video/audio messages are legal on bound data lanes.
                            terminate("discarded_fixed_control_on_data_lane")
                        case .message(let message):
                            let expected: WireMessageType = lane == .video ? .video : .audio
                            guard message.header.type == expected else {
                                terminate("unexpected_type"); return
                            }
                            self.handleWireMessage(message, generation: generation)
                        }
                    }
                }
                guard !terminated,
                      generation == self.connectionGeneration,
                      self.usbLaneConnections[lane] === connection else { return }
                if isComplete { terminate("eof"); return }
                receiveNext()
            }
        }
        receiveNext()
    }

    // MARK: Telemetry Timer (2 Hz)

    private func startTelemetryTimer() {
        stopTelemetryTimer()
        pendingClientPings = pendingClientPings.filter { $0.value.purpose != .telemetry }
        lastClientPingSentAt = 0
        healthAt = ProcessInfo.processInfo.systemUptime
        transportTelemetry.beginHealth(generation: connectionGeneration)
        videoPayloadCounter.begin(generation: connectionGeneration)
        videoRxSampler.reset()
        lastHudSnapshotPublishedAt = 0
        transportTelemetry.beginRuntimeSession()
        if committedPipelineMode.active != nil {
            transportTelemetry.beginFreshFrameRate(generation: connectionGeneration)
        }
        let generation = connectionGeneration
        let performanceTimer = DispatchSource.makeTimerSource(queue: networkQueue)
        performanceTimer.schedule(deadline: .now() + 1, repeating: 1)
        performanceTimer.setEventHandler { [weak self] in
            guard let self, self.connectionGeneration == generation else { return }
            self.publishConnectionHealth(self.sampleConnectionHealth(at: ProcessInfo.processInfo.systemUptime))
            self.sendPerformanceFeedback()
        }
        performanceTimer.resume()
        performanceFeedbackTimer = performanceTimer
        startPersistentTelemetryLoggingIfEnabled()
        if committedRealtimeMode == RealtimeTransportMode.wifiRTP {
            return
        }
        startLegacyTelemetryTimers()
    }

    private func startLegacyTelemetryTimers() {
        let timer = DispatchSource.makeTimerSource(queue: networkQueue)
        timer.schedule(deadline: .now() + 0.5, repeating: 0.5)   // 2× per second
        timer.setEventHandler { [weak self] in
            guard let self,
                  self.wireAuthenticatedGeneration == self.connectionGeneration else { return }
            self.sendVideoFeedback()
        }
        timer.resume()
        telemetryTimer = timer

        // Keep the legacy half-second cadence, and add the latency controller's
        // 200 ms feedback cadence without changing the v1 payload schema.
        let adaptiveTimer = DispatchSource.makeTimerSource(queue: networkQueue)
        adaptiveTimer.schedule(deadline: .now() + 0.2, repeating: 0.2)
        adaptiveTimer.setEventHandler { [weak self] in
            guard let self,
                  self.wireAuthenticatedGeneration == self.connectionGeneration else { return }
            self.sendVideoFeedback()
        }
        adaptiveTimer.resume()
        adaptiveTelemetryTimer = adaptiveTimer
    }

    private func retireHealthLane() {
        healthPendingLoss += max(0, (remoteUdpLane?.discardedPictures ?? 0) - healthUdpLoss)
        healthUdpLoss = 0
    }

    private func sampleConnectionHealth(at now: TimeInterval) -> ConnectionHealthSnapshot {
        dispatchPrecondition(condition: .onQueue(networkQueue))
        let active = wireAuthenticatedGeneration == connectionGeneration &&
            committedTransportGeneration == connectionGeneration && isForegroundActive &&
            remoteVideoDue && standby.phase == .idle && !connectionHandoffInProgress
        let secure = remoteSecureDesktop.restrictsFeatures || remoteFeatures.context?.desktop == 2
        let switching = screenSwitchInProgressOnQueue || remoteMonitors.pending != nil
        let transition = healthPause || secure || switching
        var sample = transportTelemetry.healthSample(seconds: now - healthAt, resetTiming: transition || !active)
        healthAt = now
        sample.pause = transition
        healthPause = false
        if !active || secure { healthPresented = false }
        else if (sample.shownFps ?? 0) > 0 { healthPresented = true }
        sample.waiting = !healthPresented
        if transition { healthRtt = nil }
        if let rtt = sample.rttMs { healthRtt = (now, rtt) }
        if let rtt = healthRtt, now - rtt.at < 2 {
            sample.rttMs = rtt.ms
            sample.rttAt = rtt.at
        }
        let remoteUDP = remoteUdpLane?.state == .active
        let udp = remoteUDP || committedRealtimeMode == RealtimeTransportMode.wifiRTP
        if activeTransportKind == .wifi { sample.lane = udp ? .udp : .tcp }
        let lost = remoteUdpLane?.discardedPictures ?? 0
        sample.lost += healthPendingLoss + max(0, lost - healthUdpLoss)
        healthPendingLoss = 0
        healthUdpLoss = lost
        let adjustable = avcSettingsReady && remoteSettings.confirmed && clientSettingsState.hasReceivedHostState
        if activeVideoCodec == .h264, let config = healthAVC {
            // The Config keeps its default rate. The settings reply names the rate after a change.
            if adjustable { sample.bitrateMbps = clientSettingsState.effective.bitrateMbps }
            else if config.rate > 0 { sample.bitrateMbps = Double(config.rate) / 1_000_000 }
            if config.fps > 0 { sample.fps = config.fps }
        } else if let effective = qualitySession?.applied,
                  effective.identity == qualitySession?.current?.identity {
            sample.bitrateMbps = Double(effective.bitrate) / 1_000_000
            sample.fps = Double(effective.fps)
        } else if qualitySession?.current == nil && clientSettingsState.hasReceivedHostState && !clientSettingsState.effective.adaptiveBitrateEnabled {
            sample.bitrateMbps = clientSettingsState.effective.bitrateMbps
        }
        let fixed = remoteInputConnection && !adjustable && (remoteFeatures.selectedAVC || activeVideoCodec == .h264)
        sample.lower = !fixed && !(qualityAutoOptIn && (remoteQualityNegotiated || qualitySession?.current != nil)) &&
            !clientSettingsState.effective.adaptiveBitrateEnabled &&
            (!remoteFeatures.blocksLegacyControls || adjustable) && !awaitingCastingSettingsIdentity &&
            (!remoteInputConnection || remoteSettings.confirmed) && clientSettingsState.hasReceivedHostState &&
            (sample.bitrateMbps ?? 0) > max(ClientStreamSettingsPreference.minimumBitrateMbps, adjustable ? healthAVC?.lowestMbps ?? 0 : 0)
        let canSwitch = capabilities.family == .pad && targetOnQueue == nil && remoteAudioHostID != nil &&
            verifiedHostFingerprint != nil && trustedCredential?.fingerprint == verifiedHostFingerprint &&
            remoteUdpAuthorized
        sample.tcp = canSwitch && remoteUDP
        sample.udp = canSwitch && remoteUdpLane?.canResumePreference == true
        // A Wi-Fi interface alone establishes neither the route nor the presence of a relay.
        if activeTransportKind == .wifi,
           case .service(_, _, let domain, _)? = connectionSelectedEndpoint,
           domain == "local." || domain == "local" { sample.path = .lan }
        sample.wifi = activeTransportKind == .wifi && connection?.currentPath?.usesInterfaceType(.wifi) == true
        return health.update(at: now, sample: sample)
    }

    private func publishConnectionHealth(_ snapshot: ConnectionHealthSnapshot) {
        let generation = connectionGeneration, mode = realtimeModeClock.current, revision = healthEpoch
        if healthVerdict != snapshot.verdict {
            healthVerdict = snapshot.verdict
            recordDiagnosticLine("[HEALTH] verdict=\(snapshot.verdict.rawValue)")
        }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.connectionGenerationClock.current == generation,
                  self.realtimeModeClock.current == mode, self.healthRevision.current == revision else { return }
            self.publishedHealth = (generation, revision, snapshot)
        }
    }

    private func resetHealth(newConnection: Bool = false) {
        healthEpoch = healthRevision.advance()
        if newConnection {
            healthAt = 0
            health = ConnectionHealth()
            healthAVC = nil
            healthPendingLoss = 0
            healthUdpLoss = remoteUdpLane?.discardedPictures ?? 0
            transportTelemetry.beginHealth(generation: connectionGeneration)
        } else {
            healthPendingLoss += transportTelemetry.healthSample(seconds: 0, resetTiming: true).lost
        }
        // Timer cleanup before the first picture is not a transition.
        healthPause = !newConnection && (healthPresented || healthPause)
        healthPresented = false
        healthRtt = nil
        publishConnectionHealth(ConnectionHealthSnapshot())
    }

    private func stopTelemetryTimer() {
        resetHealth()
        videoPayloadCounter.reset()
        videoRxSampler.reset()
        let generation = connectionGeneration
        DispatchQueue.main.async { [weak self] in
            guard let self, self.connectionGeneration == generation,
                  self.committedTransportGeneration == nil else { return }
            self.hudTelemetry = TransportHudSnapshot(
                frameReceiveMs: self.hudTelemetry.frameReceiveMs,
                decodeMs: self.hudTelemetry.decodeMs)
        }

        telemetryTimer?.cancel()
        performanceFeedbackTimer?.cancel()
        performanceFeedbackTimer = nil
        telemetryTimer = nil
        adaptiveTelemetryTimer?.cancel()
        adaptiveTelemetryTimer = nil
        pendingClientPings = pendingClientPings.filter { $0.value.purpose != .telemetry }
        if !connectionHandoffInProgress { transportTelemetry.stopLogging() }
    }

    private func publishAudioDiagnosticsIfDue() {
        let generation = connectionGeneration
        guard wireAuthenticatedGeneration == generation,
              committedTransportGeneration == generation else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard audioDiagnosticGeneration != generation || now - audioDiagnosticPublishedAt >= 1 else { return }
        audioDiagnosticGeneration = generation
        audioDiagnosticPublishedAt = now
        let opus = committedRealtimeMode == RealtimeTransportMode.wifiRTP ||
            committedRealtimeMode == RealtimeTransportMode.usbSplitTLS
        let profile = activeTransportKind == .usb ? "usb" : "wifi"
        let rejects = "parse_reject=\(wifiMediaReceiver.audioParseRejects) crypto_reject=\(wifiMediaReceiver.audioCryptoRejects)"
        self.castingAudio?.publishDiagnostics(generation: generation, profile: profile,
            opus: opus, receiveRejects: rejects) { [weak self] line in
                self?.networkQueue.async { [weak self] in
                    guard let self, self.connectionGeneration == generation,
                          self.committedTransportGeneration == generation else { return }
                    self.recordDiagnosticLine(line)
                }
            }
    }

    private func phoneRecoveryDue(at now: TimeInterval) -> Bool {
        lastPhoneRecoverySend.map { now - $0 >= 0.300 } ?? true
    }

    // Feedback and UDP RequestIdr can wait behind the same busy writer.
    private func admitRemoteRecoveryWrite() -> Bool {
        guard remoteVideoDue else { return false }
        guard classicRemote else { return true }
        let now = remoteUdpNow
        guard phoneRecoveryDue(at: now) else { return false }
        lastPhoneRecoverySend = now
        transportTelemetry.recordPhoneRecoveryRequest()
        return true
    }

    private func beginPhoneRecoveryOnQueue(reason: String, started: TimeInterval) {
        guard classicRemote, wireAuthenticatedGeneration == connectionGeneration else { return }
        guard remoteVideoDue else { remoteRecoveryPending = true; return }
        let decoderGeneration = decoder.currentSessionGeneration
        if phoneRecovery?.generation != decoderGeneration {
            phoneRecovery = (decoderGeneration, started, reason)
        }
        if phoneRecoveryDue(at: remoteUdpNow) {
            sendVideoFeedback()
        }
    }

    private func phoneIDRArrivedOnQueue() {
        let now = ProcessInfo.processInfo.systemUptime
        lastPhoneIDRArrival = now
        guard let episode = phoneRecovery else { return }
        phoneRecovery = nil
        guard episode.generation == decoder.currentSessionGeneration else { return }
        let wait = Int(max(0, now - episode.started) * 1000)
        transportTelemetry.recordPhoneIDRWait(milliseconds: wait)
        let tag = capabilities.family == .phone ? "PHONE_VIDEO_RECOVERY" : "REMOTE_VIDEO_RECOVERY"
        recordDiagnosticLine("[\(tag)] reason=\(episode.reason) wait_ms=\(wait)")
    }

    private func sendVideoFeedback(reportDecodeLoss: Bool = false, udpRecovery: Bool = false) {
        guard wireAuthenticatedGeneration == connectionGeneration else { return }
        publishAudioDiagnosticsIfDue()
        #if targetEnvironment(simulator)
        testingVideoFeedbackCount += 1
        #endif
        let remote = remoteInputConnection && activeTransportKind == .wifi && targetOnQueue == nil
        let canRecover = !remote || remoteVideoDue
        let recovery = canRecover && (udpRecovery || reportDecodeLoss || (remote && remoteRecoveryPending))
        if !remote { sendClientPingIfDue() }
        let feedback = transportTelemetry.makeFeedback()
        // No later picture may repeat this loss. Ask again as soon as video is due.
        if !canRecover && (reportDecodeLoss || feedback.5 > 0) { remoteRecoveryPending = true }
        if mayReceiveRemoteFiles {
            let now = connectionControlNow()
            if remoteFilePacing.active { _ = remoteFileRate(now: now) }
            if remoteFilePacing.active, remoteFeatures.extendedCredit {
                remoteFilePacing.observeUpload(remoteFileIO?.remoteDelivery, now: now)
            }
            remoteFilePacing.feedback(now: now, presented: feedback.0,
                                      queueAge: feedback.4, drops: feedback.5,
                                      unsettled: remoteFileMediaBlocked || recovery)
            remoteFileIO?.updateRemoteRate(remoteFilePacing)
            checkRemoteFileDeadline(now: now)
        }
        let phoneRemote = classicRemote
        if phoneRecovery?.generation != decoder.currentSessionGeneration { phoneRecovery = nil }
        let now = remoteUdpNow
        let secureNeedsRoot = remoteSecureDesktop.needsKeyframe && !remoteSecureDesktop.covered
        let phoneNeedsRecovery = phoneRemote && remoteVideoDue &&
            (recovery || secureNeedsRoot || phoneRecovery != nil || remoteTimedVideoNeedsIDR)
        let phoneRequest = phoneNeedsRecovery && phoneRecoveryDue(at: now)
        if phoneNeedsRecovery && phoneRecovery == nil && !udpRecovery {
            phoneRecovery = (decoder.currentSessionGeneration, now, secureNeedsRoot ? "secureDesktop" : "decodeLoss")
        }
        let requestIDR = phoneRemote ? phoneRequest : recovery
        if remote && !requestIDR {
            sendClientPingIfDue()
            if mayReceiveRemoteFiles, remoteFileResume == nil, remoteFilePacing.needsUploadPing(now: connectionControlNow()) {
                sendClientPing(force: true, purpose: .upload)
            }
        }
        var payload = Data(count: 16)
        payload.withUnsafeMutableBytes { bytes in
            bytes.storeBytes(of: feedback.0.littleEndian, toByteOffset: 0, as: UInt32.self)
            bytes.storeBytes(of: feedback.1.littleEndian, toByteOffset: 4, as: UInt32.self)
            bytes.storeBytes(of: feedback.2.littleEndian, toByteOffset: 8, as: UInt16.self)
            let needsIDR = canRecover && (remoteTimedVideoNeedsIDR || secureNeedsRoot)
            let dropped = needsIDR ? max(feedback.3, 1) : feedback.3
            bytes.storeBytes(of: dropped.littleEndian, toByteOffset: 10, as: UInt16.self)
            bytes.storeBytes(of: feedback.4.littleEndian, toByteOffset: 12, as: UInt16.self)
            let droppedAccessUnits = TransportTelemetry.feedbackAccessUnitLoss(canRecover ? feedback.5 : 0, phoneRemote: phoneRemote,
                recovery: requestIDR)
            bytes.storeBytes(of: droppedAccessUnits.littleEndian, toByteOffset: 14, as: UInt16.self)
        }
        let stages = transportTelemetry.frameStageP95Ms()
        let feedbackFlags = transportTelemetry.feedbackValidityFlags()
        if remote && requestIDR {
            // Recovery must survive latest-wins telemetry. Only this feedback may wait for capacity.
            let packet = wirePacket(type: .videoFeedback, payload: payload, sequence: feedback.0, flags: feedbackFlags)
            let generation = connectionGeneration
            let owner = connection
            let id = remoteRecoveryID &+ 1
            if queuedRemoteRecovery == nil, controlChannelWriter.enqueue(packet, notifyDiscard: true, completion: { [weak self] error in
                guard let self, self.connectionGeneration == generation else { return }
                // A keyframe can end this episode while its request is still in flight.
                let current = self.queuedRemoteRecovery != nil && self.remoteRecoveryID == id
                if current { self.queuedRemoteRecovery = nil }
                if case .posix(.ECANCELED)? = error {
                    if current { self.remoteRecoveryPending = true }
                    return
                }
                if let error { self.handleControlSendError(error, generation: generation, connection: owner, transport: .wifi) }
            }) {
                queuedRemoteRecovery = packet
                remoteRecoveryID = id
                remoteRecoveryPending = false
                if let lane = remoteUdpLane, lane.recoveryDue { lane.recoveryEnqueued() }
            } else if queuedRemoteRecovery == nil {
                remoteRecoveryPending = true
            }
        } else {
            sendWireMessage(type: .videoFeedback, payload: payload, sequence: feedback.0, flags: feedbackFlags,
                coalesceFeedback: !phoneRequest && !(reportDecodeLoss && activeTransportKind == .usb) &&
                    !(reportDecodeLoss && !remote && focusTransport != nil))
        }
        // The legacy 8-byte stage packet remains valid for older hosts and carries
        // receive p95, which intentionally has no slot in v1 VideoFeedback.
        sendLegacyFrameStagePacket(
            frameReceiveDurationMs: stages.receive,
            decodeLatencyMs: stages.decode)
        publishHudSnapshotIfDue()
    }

    // The simulator seam supplies a deterministic clock; device timing is unchanged.
    private func performanceFeedbackTime() -> TimeInterval {
        #if targetEnvironment(simulator)
        if let testingPerformanceFeedbackNow { return testingPerformanceFeedbackNow }
        #endif
        return CACurrentMediaTime()
    }

    private func sendPerformanceFeedback() {
        guard isForegroundActive,
              wireAuthenticatedGeneration == connectionGeneration,
              committedTransportGeneration == connectionGeneration,
              let mode = committedPipelineMode.active,
              mode == desiredPipelineMode,
              let sample = transportTelemetry.freshFrameRateSample(generation: connectionGeneration, at: performanceFeedbackTime()),
              sample.sampleWindowMs <= 2500,
              committedPipelineMode.readyForFeedback(at: performanceFeedbackTime()) else { return }
        func encoded(_ fps: Double) -> UInt16 {
            UInt16(clamping: Int(min(2400, max(0, fps * 10)).rounded()))
        }
        performanceFeedbackSequence &+= 1
        let feedback = ClientPerformanceFeedback(mode: mode, flags: sample.valid ? 3 : 0,
            generation: connectionGeneration, targetFps: mode.targetFps,
            decodedFpsX10: encoded(sample.decodedFps), freshPresentedFpsX10: encoded(sample.freshPresentedFps),
            windowMs: sample.sampleWindowMs, droppedFrames: sample.droppedFrames)
        sendWireMessage(type: .clientPerformanceFeedback, payload: feedback.encode(), sequence: performanceFeedbackSequence)
        recordDiagnosticLine("[IPAD][FPS_FEEDBACK] generation=\(connectionGeneration) mode=\(mode) target_fps=\(mode.targetFps) decode_fps=\(sample.decodedFps) fresh_present_fps=\(sample.freshPresentedFps) window_ms=\(sample.sampleWindowMs)")
    }

    /// Measures a true local RTT for the CSV without comparing clocks. The
    /// Windows host echoes this exact 16-byte payload as a Pong.
    private func sendClientPingIfDue() {
        dispatchPrecondition(condition: .onQueue(networkQueue))
        #if targetEnvironment(simulator)
        testingPingAttempts += 1
        #endif
        sendClientPing(force: false, purpose: .telemetry)
    }

    @discardableResult
    private func sendClientPing(force: Bool, purpose: ClientPingPurpose, remoteFeaturesProbe: Bool = false) -> UInt64? {
        // The dedicated USB probes already measure this owner. Do not put an
        // unrelated telemetry Pong ahead of their single-use liveness proof.
        if purpose == .telemetry, activeTransportKind == .usb,
           (usbLegacyPcmFreshFenceNonce != nil || pendingUsbCandidate != nil) { return nil }
        guard let owner = activeControlConnection else { return nil }
        let now = ProcessInfo.processInfo.systemUptime
        guard force || now - lastClientPingSentAt >= 1 else { return nil }
        // Fill the 200, 400 and 600 ms feedback ticks between regular heartbeats.
        // Keep telemetry and its one-second clock independent of file probes.
        if purpose == .upload {
            pendingClientPings = pendingClientPings.filter { $0.value.purpose != .upload || now - $0.value.sentAt < 2 }
            guard now - max(lastClientPingSentAt, lastUploadPingSentAt) >= 0.19,
                  now - lastClientPingSentAt < 0.75, pendingClientPings.count < 16,
                  !pendingClientPings.values.contains(where: { $0.purpose == .upload }) else { return nil }
        }
        let optional = (purpose == .telemetry || purpose == .upload) && !remoteFeaturesProbe
        if optional && !controlChannelWriter.canEnqueueReliable { return nil }
        if purpose == .upload { lastUploadPingSentAt = now } else { lastClientPingSentAt = now }

        let nonce = nextClientPingNonce
        nextClientPingNonce &+= 1
        if pendingClientPings.count >= 16,
           let oldest = pendingClientPings.filter({ $0.value.purpose == .telemetry })
            .min(by: { $0.value.sentAt < $1.value.sentAt })?.key {
            pendingClientPings.removeValue(forKey: oldest)
        }
        pendingClientPings[nonce] = PendingClientPing(
            sentAt: now, purpose: purpose, generation: connectionGeneration,
            connectionID: ObjectIdentifier(owner))
        if purpose == .usbLegacyPcmFreshFence { usbLegacyPcmFreshFenceNonce = nonce }

        let sentNanoseconds = UInt64(max(0, now) * 1_000_000_000.0)
        var payload = Data(count: 16)
        payload.withUnsafeMutableBytes { bytes in
            bytes.storeBytes(
                of: sentNanoseconds.littleEndian,
                toByteOffset: 0,
                as: UInt64.self)
            bytes.storeBytes(
                of: nonce.littleEndian,
                toByteOffset: 8,
                as: UInt64.self)
        }
        var flags: UInt16 = 0
        if remoteFeaturesProbe {
            let clipboardProbe = targetOnQueue == nil && (wantsRemoteClipboard ||
                (remoteFeatures.offeringAVC && remoteClipboardPreference && trustedProofGeneration == connectionGeneration))
            flags = remoteFeatures.recordProbe(payload, clipboard: clipboardProbe,
                requestRealtimeVideo: remoteUdpRequested && activeTransportKind == .wifi)
        }
        let sequence = UInt32(truncatingIfNeeded: nonce)
        if optional {
            // Reserve capacity in this queue turn, before any reliable input can interleave.
            let packet = wirePacket(type: .ping, payload: payload, sequence: sequence, flags: flags)
            let generation = connectionGeneration, transport = activeTransportKind
            let sentConnection = connection
            guard controlChannelWriter.enqueue(packet, completion: { [weak self] error in
                if let error {
                    self?.handleControlSendError(error, generation: generation, connection: sentConnection, transport: transport)
                }
            }) else {
                pendingClientPings.removeValue(forKey: nonce)
                return nil
            }
        } else {
            sendWireMessage(type: .ping, payload: payload, sequence: sequence, flags: flags)
        }
        return nonce
    }

    private func cancelLegacyUsbPcmFreshFence() {
        if let nonce = usbLegacyPcmFreshFenceNonce {
            pendingClientPings.removeValue(forKey: nonce)
        }
        usbLegacyPcmFreshFenceNonce = nil
        usbLegacyPcmFreshFenceGeneration = nil
    }

    private func armLegacyUsbPcmFreshFence(generation: UInt64) {
        guard generation == connectionGeneration,
              legacyUsbPlaybackEnabledGeneration == generation,
              committedRealtimeMode == RealtimeTransportMode.legacyTLS,
              committedTransportGeneration == generation,
              wireAuthenticatedGeneration == generation,
              activeTransportKind == .usb,
              let owner = usbScdpConnection, connection === owner else { return }
        cancelLegacyUsbPcmFreshFence()
        usbLegacyPcmFreshFenceGeneration = generation
        self.castingAudio?.suspendLegacySessionForLifecycle(generation: generation)
        guard isForegroundActive else { return }
        sendClientPing(force: true, purpose: .usbLegacyPcmFreshFence)
        recordUsbLifecycleDiagnostic(
            "[USB_PCM_RESUME_FENCE] generation=\(generation) action=armed nonce=\(usbLegacyPcmFreshFenceNonce.map { String($0) } ?? "none")")
    }

    private func recordVideoPayloadReceived(_ byteCount: Int, sequence: UInt32) {
        dispatchPrecondition(condition: .onQueue(networkQueue))
        let generation = connectionGeneration
        guard committedTransportGeneration == generation,
              wireAuthenticatedGeneration == generation else { return }
        videoPayloadCounter.record(byteCount: byteCount, sequence: sequence, generation: generation)
    }
    private func publishHudSnapshotIfDue() {
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastHudSnapshotPublishedAt >= 0.5 else { return }
        lastHudSnapshotPublishedAt = now
        let stages = transportTelemetry.hudSnapshot()
        publishHudSnapshot(TransportHudSnapshot(frameReceiveMs: stages.frameReceiveMs,
            decodeMs: stages.decodeMs,
            videoRxMbps: videoRxSampler.sample(totalBytes: videoPayloadCounter.totalBytes, at: now),
            rttMs: stages.rttMs))
    }
    private func publishHudSnapshot(_ snapshot: TransportHudSnapshot) {
        dispatchPrecondition(condition: .onQueue(networkQueue))
        let generation = connectionGeneration
        let modeEpoch = realtimeModeClock.current
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            guard self.connectionGeneration == generation,
                  self.realtimeModeClock.current == modeEpoch else { return }
            self.hudTelemetry = snapshot
            self.lastFrameReceiveDurationMs = snapshot.frameReceiveMs
            self.lastDecodeLatencyMs = snapshot.decodeMs
        }
    }


    private func receivedLibraryOnWorker() throws -> ReceivedFileLibrary {
        dispatchPrecondition(condition: .onQueue(receivedFilesQueue))
        if let receivedStorage { return receivedStorage }
        let library = try ReceivedFileLibrary(directory: retainedTransferRoot)
        receivedStorage = library
        networkQueue.async { [weak self] in self?.retainedFileLibrary = library }
        return library
    }
    private func publishReceivedUI(revision: UInt64, _ update: @escaping (NetworkManager) -> Void) {
        DispatchQueue.main.async { [weak self] in
            guard let self, revision >= self.receivedUIRevision else { return }
            self.receivedUIRevision = revision; update(self)
        }
    }
    private func advanceReceivedRevisionOnQueue() {
        let revision = receivedActionClock.advance()
        pendingReceivedClearID = nil
        publishReceivedUI(revision: revision) { $0.receivedClearPrompt = nil }
        refreshReceivedFilesOnQueue()
    }
    func refreshReceivedFiles() { networkQueue.async { [weak self] in self?.refreshReceivedFilesOnQueue() } }
    private func refreshReceivedFilesOnQueue() {
        guard capabilities.allowsRemoteFiles else { return }
        if receivedRefreshInFlight { receivedRefreshRequested = true; return }
        receivedRefreshInFlight = true
        let revision = receivedActionClock.current
        receivedFilesQueue.async { [weak self] in
            guard let self else { return }
            let result = Result { try self.receivedLibraryOnWorker().snapshot() }
            self.networkQueue.async {
                self.receivedRefreshInFlight = false
                if revision == self.receivedActionClock.current {
                    self.publishReceivedUI(revision: revision) { owner in
                        switch result {
                        case .success(let data): owner.receivedFilesViewState = ReceivedFilesViewState(data)
                        case .failure:
                            owner.receivedFilesViewState.loaded = false
                            owner.receivedFilesViewState.storageWarning = "Stored files cannot be inspected safely. Try again."
                        }
                    }
                } else { self.receivedRefreshRequested = true }
                if self.receivedRefreshRequested { self.receivedRefreshRequested = false; self.refreshReceivedFilesOnQueue() }
            }
        }
    }
    private func receivedMessage(_ text: String, revision: UInt64) {
        publishReceivedUI(revision: revision) { $0.receivedClearMessage = text }
    }
    func requestClearReceivedFiles() {
        guard capabilities.allowsRemoteFiles else { return }
        networkQueue.async { [weak self] in
            guard let self, self.pendingReceivedClearID == nil else { return }
            let id = UUID(), revision = self.receivedActionClock.current, session = self.connectionGeneration
            self.pendingReceivedClearID = id
            self.receivedFilesQueue.async {
                do {
                    let library = try self.receivedLibraryOnWorker(), inventory = try library.snapshot()
                    guard !inventory.busy else { throw CocoaError(.fileLocking) }
                    guard inventory.retainedCount > 0 else {
                        self.networkQueue.async {
                            if self.pendingReceivedClearID == id { self.pendingReceivedClearID = nil }
                            self.receivedMessage("No received files are available to delete.", revision: revision)
                        }; return
                    }
                    let token = try library.confirmClear(), current = try library.snapshot()
                    guard current.fingerprint == inventory.fingerprint, current.revision == inventory.revision,
                          self.receivedActionClock.current == revision else { throw CocoaError(.fileReadUnknown) }
                    self.pendingStorageClear = (id, token, inventory.fingerprint, inventory.revision)
                    let prompt = ReceivedClearPrompt(id: id, count: token.count, bytes: token.bytes,
                                                     legacyCount: inventory.retainedCount - inventory.eligibleCount,
                                                     legacyBytes: inventory.retainedBytes - inventory.eligibleBytes)
                    self.networkQueue.async {
                        guard self.pendingReceivedClearID == id, self.receivedActionClock.current == revision,
                              self.connectionGeneration == session else { return }
                        self.publishReceivedUI(revision: revision) { $0.receivedClearMessage = nil; $0.receivedClearPrompt = prompt }
                    }
                } catch {
                    self.networkQueue.async {
                        if self.pendingReceivedClearID == id { self.pendingReceivedClearID = nil }
                        self.receivedMessage("Cannot clear while a transfer or Save to Files is active, or storage is unavailable.", revision: revision)
                    }
                }
            }
        }
    }
    func cancelClearReceivedFiles(id: UUID) {
        networkQueue.async { [weak self] in
            guard let self, self.pendingReceivedClearID == id else { return }
            self.pendingReceivedClearID = nil
            self.publishReceivedUI(revision: self.receivedActionClock.current) { $0.receivedClearPrompt = nil }
            self.receivedFilesQueue.async { if self.pendingStorageClear?.id == id { self.pendingStorageClear = nil } }
        }
    }
    func confirmClearReceivedFiles(id: UUID) {
        guard capabilities.allowsRemoteFiles else { return }
        networkQueue.async { [weak self] in
            guard let self, self.pendingReceivedClearID == id else { return }
            self.pendingReceivedClearID = nil // Consume before dispatch: double taps cannot enqueue a second delete.
            let revision = self.receivedActionClock.current, generation = self.connectionGeneration
            self.publishReceivedUI(revision: revision) { $0.receivedClearPrompt = nil }
            self.receivedFilesQueue.async {
                var result: ReceivedFileLibrary.ClearResult?, inventory: ReceivedFileLibrary.Inventory?
                var message = "Received files changed. Review and confirm again."
                do {
                    guard let pending = self.pendingStorageClear, pending.id == id else { throw CocoaError(.fileReadUnknown) }
                    self.pendingStorageClear = nil
                    let library = try self.receivedLibraryOnWorker(), current = try library.snapshot()
                    guard self.receivedActionClock.current == revision,
                          current.fingerprint == pending.fingerprint, current.revision == pending.storageRevision else { throw CocoaError(.fileReadUnknown) }
                    guard !current.busy else { throw CocoaError(.fileLocking) }
                    result = try library.clear(pending.token, expectedFingerprint: pending.fingerprint,
                                               expectedRevision: pending.storageRevision, authorize: {
                        self.receivedActionClock.current == revision && self.connectionGenerationClock.current == generation
                    })
                    inventory = try library.snapshot()
                    message = TransferPresentation.clearResult(result!, legacyCount: inventory!.retainedCount - inventory!.eligibleCount)
                } catch { /* A fresh snapshot below reports surviving bytes; no inferred reclamation. */ }
                self.networkQueue.async {
                    if self.receivedActionClock.current == revision {
                        self.receivedMessage(message, revision: revision)
                        if let data = inventory {
                            self.publishReceivedUI(revision: revision) { owner in
                                owner.receivedFilesViewState = ReceivedFilesViewState(data)
                                if (result?.deletedCount ?? 0) > 0, !owner.transferSnapshot.outgoing,
                                   owner.transferSnapshot.phase == .completed {
                                    owner.transferSnapshot.count = 0 // Preserve failure/stage/direction diagnostics.
                                    owner.transferSnapshot.received = data.files
                                    owner.transferSnapshot.retainedCount = data.retainedCount
                                    owner.transferSnapshot.retainedBytes = data.retainedBytes
                                }
                            }
                        }
                    }
                    self.advanceReceivedRevisionOnQueue()
                }
            }
        }
    }
    func requestReceivedFileExport(_ url: URL, completion: @escaping (UUID?) -> Void) {
        guard capabilities.allowsRemoteFiles else { DispatchQueue.main.async { completion(nil) }; return }
        networkQueue.async { [weak self] in
            guard let self else { DispatchQueue.main.async { completion(nil) }; return }
            self.advanceReceivedRevisionOnQueue()
            self.receivedFilesQueue.async {
                let token = try? self.receivedLibraryOnWorker().beginExport(url)
                self.networkQueue.async {
                    if token == nil { self.receivedMessage("Cannot export while a transfer is active or this file is unavailable.", revision: self.receivedActionClock.current) }
                    self.advanceReceivedRevisionOnQueue()
                    DispatchQueue.main.async { completion(token) }
                }
            }
        }
    }
    func releaseReceivedFileExport(_ token: UUID) {
        guard capabilities.allowsRemoteFiles else { return }
        networkQueue.async { [weak self] in
            guard let self else { return }
            self.receivedFilesQueue.async {
                self.receivedStorage?.endExport(token) // App-storage lease survives network teardown; foreign token is inert.
                self.networkQueue.async { self.advanceReceivedRevisionOnQueue() }
            }
        }
    }

    private struct AutoAcceptScope: Equatable {
        let generation: UInt64
        let usb: Bool
        let connectionID: ObjectIdentifier
    }
    private var autoAcceptScope: AutoAcceptScope?
    private var autoAcceptObservedScope: AutoAcceptScope?
    private let autoAcceptSessionClock = ConnectionGenerationClock()
    private var autoAcceptPolicyRevision: UInt64 = 0
    private var autoAcceptUIRevision: UInt64 = 0 // Main queue only.
    @Published private(set) var autoAcceptIncomingFiles = false
    @Published private(set) var canEnableAutoAccept = false
    private func currentAutoAcceptScopeOnQueue() -> AutoAcceptScope? {
        guard capabilities.allowsFileTransfer else { return nil }
        dispatchPrecondition(condition: .onQueue(networkQueue))
        guard let connection, wireAuthenticatedGeneration == connectionGeneration,
              committedTransportGeneration == connectionGeneration else { return nil }
        if case .authFailed = transportState { return nil }
        return AutoAcceptScope(generation: connectionGeneration, usb: activeTransportKind == .usb,
                               connectionID: ObjectIdentifier(connection))
    }
    private func publishAutoAcceptOnQueue() {
        autoAcceptPolicyRevision &+= 1
        let revision = autoAcceptPolicyRevision
        let scope = currentAutoAcceptScopeOnQueue()
        let enabled = scope != nil && autoAcceptScope == scope
        let available = scope != nil
        DispatchQueue.main.async { [weak self] in
            guard let self, revision >= self.autoAcceptUIRevision else { return }
            self.autoAcceptUIRevision = revision
            self.autoAcceptIncomingFiles = enabled; self.canEnableAutoAccept = available
        }
    }
    private func resetAutoAcceptOnQueue() {
        dispatchPrecondition(condition: .onQueue(networkQueue))
        autoAcceptScope = nil; autoAcceptObservedScope = nil
        _ = autoAcceptSessionClock.advance()
        dataTransfers?.setAutoAccept(false, localGeneration: connectionGeneration)
        publishAutoAcceptOnQueue()
    }
    private func refreshAutoAcceptPolicyOnQueue() {
        dispatchPrecondition(condition: .onQueue(networkQueue))
        let scope = currentAutoAcceptScopeOnQueue()
        let changed = scope != autoAcceptObservedScope
        if changed {
            autoAcceptObservedScope = scope; autoAcceptScope = nil
            _ = autoAcceptSessionClock.advance()
        }
        dataTransfers?.setAutoAccept(scope != nil && autoAcceptScope == scope,
                                    localGeneration: connectionGeneration)
        // Packet admission rechecks scope without publishing UI work per chunk.
        if changed { publishAutoAcceptOnQueue() }
    }
    func setAutoAcceptIncomingFiles(_ requested: Bool) {
        // Lock-backed clocks fence commands queued before retirement/handover.
        let generation = connectionGenerationClock.current
        let epoch = autoAcceptSessionClock.current
        networkQueue.async { [weak self] in
            guard let self else { return }
            let scope = self.currentAutoAcceptScopeOnQueue()
            let allowed = requested && generation == self.connectionGeneration &&
                epoch == self.autoAcceptSessionClock.current && scope != nil
            self.autoAcceptScope = allowed ? scope : nil
            self.dataTransfers?.setAutoAccept(allowed, localGeneration: self.connectionGeneration)
            self.publishAutoAcceptOnQueue()
        }
    }

    struct TransferActionScope: Equatable {
        let generation: UInt64
        let remote: Bool
        let fileEpoch: UInt64
        let slotAction: RemoteFileSlotScope.Action?
        let transferID: UUID?
        let transferGeneration: UInt64?
        let interruptionHost: Data?
    }

    @MainActor var transferActionScope: TransferActionScope {
        TransferActionScope(generation: connectionGenerationClock.current, remote: isRemoteControlSession,
                            fileEpoch: remoteFileActionClock.current, slotAction: transferSnapshot.slotAction,
                            transferID: transferSnapshot.transferID, transferGeneration: transferSnapshot.transferGeneration,
                            interruptionHost: displayedInterruptionHost)
    }

    private func ownsTransferAction(_ scope: TransferActionScope) -> Bool {
        scope.generation == connectionGeneration && scope.remote == remoteInputConnection &&
            (scope.interruptionHost == nil || scope.interruptionHost == remoteFileHostID) &&
            (fileSlot == nil || fileSlotEpoch != nil) &&
            (!scope.remote || scope.fileEpoch == remoteFileActionClock.current) &&
            wireAuthenticatedGeneration == scope.generation && committedTransportGeneration == scope.generation
    }

    func sendTransferFiles(_ urls: [URL], scope: TransferActionScope) {
        networkQueue.async { [weak self] in
            guard let self, self.ownsTransferAction(scope), self.pendingTrustedHostForget == nil, !urls.isEmpty else { return }
            if scope.remote { self.startRemoteFileActionOnQueue(.upload(urls)) }
            else if self.routeChangeSentOnQueue { self.dataTransfers?.refuseUpload() }
            else { self.dataTransfers?.sendFiles(urls) }
        }
    }
    func requestRemoteFiles(scope: TransferActionScope) {
        networkQueue.async { [weak self] in
            guard let self, scope.remote, self.ownsTransferAction(scope) else { return }
            self.startRemoteFileActionOnQueue(.download)
        }
    }
    func retryRemoteFiles(scope: TransferActionScope) {
        networkQueue.async { [weak self] in
            guard let self, scope.remote, self.ownsTransferAction(scope), self.mayStartRemoteFiles,
                  self.remoteFileAccess?.waiting == false else { return }
            self.remoteFileActivity = UUID()
            self.remoteFileUpload = true
            self.interruptionHost = self.remoteFileHostID
            self.interruption = nil
            self.remoteFileIO?.retryRemoteFiles()
            self.armRemoteFileTimer()
        }
    }
    func decideTransfer(_ accepted: Bool, consent: DataTransferManager.Consent) {
        let generation = connectionGenerationClock.current
        networkQueue.async { [weak self] in
            guard let self, self.connectionGeneration == generation,
                  self.wireAuthenticatedGeneration == generation, self.committedTransportGeneration == generation else { return }
            if self.remoteInputConnection {
                guard self.remoteFileAccess?.grant != nil, self.isForegroundActive else { return }
                if self.fileSlot != nil {
                    guard let action = consent.slotAction, self.fileSlotScope?.isAuthorized(action) == true else { return }
                }
                self.remoteFileIO?.decide(accepted, consent: consent)
            } else { self.dataTransfers?.decide(accepted, consent: consent) }
        }
    }
    func cancelTransfer(scope: TransferActionScope) {
        networkQueue.async { [weak self] in
            guard let self, self.ownsTransferAction(scope) else { return }
            if self.fileSlot != nil {
                guard let action = scope.slotAction, self.fileSlotScope?.isAuthorized(action) == true else { return }
            }
            guard let manager = scope.remote ? self.remoteFileIO : self.dataTransfers,
                  let (id, generation) = manager.activeWireOwner,
                  scope.transferID == id, scope.transferGeneration == generation else { return }
            manager.cancel(action: scope.slotAction, expectedID: id, expectedGeneration: generation)
            self.discardTransferFrames(id: id, generation: generation, remote: scope.remote)
        }
    }

    private func castFilePacketIsCurrent(_ data: Data) -> Bool {
        guard let cancelledCast, data.count >= WireProtocol.headerSize,
              data.loadLittleEndian(UInt32.self, at: 0) == WireProtocol.magic,
              let kind = TransferKind(rawValue: data[5]), kind != .cancel, kind != .ack,
              let packet = try? TransferProtocol.decode(kind, Data(data.dropFirst(WireProtocol.headerSize))) else { return true }
        if kind == .response && !packet.accepted { return true }
        // A later cancellation replaces this entry. Only the live owner may still send bytes.
        if kind == .chunk, dataTransfers?.owns(packet) != true { return false }
        return packet.id != cancelledCast.id || packet.generation != cancelledCast.generation
    }

    private func discardTransferFrames(id: UUID, generation: UInt64, remote: Bool) {
        if !remote { cancelledCast = (id, generation) }
        else if remoteFeatures.extendedCredit { cancelledUpload = (id, generation) }
        if remote, remoteFileWriteOwner?.0 == id, remoteFileWriteOwner?.1 == generation {
            settleRemoteFileWrite()
        }
        let currentGrant = remoteFileAccess?.grant
        let extended = remoteFeatures.extendedCredit
        controlChannelWriter.discardPending(where: { data in
            guard data.count >= WireProtocol.headerSize, let type = WireMessageType(rawValue: data[5]) else { return false }
            if remote {
                guard type == .remoteFilePacket || type == .remoteFileWindow,
                      let message = RemoteFileProtocol.decode(type: type, payload: Data(data.dropFirst(WireProtocol.headerSize)),
                                                              extended: extended) else { return false }
                switch message {
                case let .packet(grant, packet):
                    return grant == currentGrant && packet.id == id && packet.generation == generation
                case let .window(grant, offer, _, _, _, _):
                    return grant == currentGrant && offer == id
                default: return false
                }
            }
            return !self.castFilePacketIsCurrent(data)
        }, error: .posix(.ECANCELED))
    }

    private var remoteFileHostID: Data? {
        guard remoteInputConnection, wireAuthenticatedGeneration == connectionGeneration else { return nil }
        return remoteAudioHostID ?? verifiedHostFingerprint.map { Data($0.utf8) }
    }

    private var mayReceiveRemoteFiles: Bool {
        capabilities.allowsRemoteFiles && remoteInputConnection && wireAuthenticatedGeneration == connectionGeneration &&
            (capabilities.family == .pad || pairedControlGeneration == connectionGeneration) &&
            remoteFeatures.accepted & RemoteFeatureNegotiation.remoteFileFeature != 0
    }

    private var mayStartRemoteFiles: Bool {
        mayReceiveRemoteFiles && focusOutputAllowed &&
            (fileSlot == nil || (fileSlotEpoch != nil && focusRevision == remoteFeatures.revision)) &&
            committedTransportGeneration == connectionGeneration &&
            isForegroundActive && !remoteFileBackgrounded && pendingTrustedHostForget == nil && !captureAvailability.inputBlocked &&
            !remoteSecureDesktop.restrictsFeatures && remoteFeatures.inputReady &&
            remoteFeatures.context?.desktop == 1
    }

    private func publishRemoteFileAccessOnQueue() {
        let generation = connectionGeneration
        let status = remoteFileAccess?.status
        let waiting = remoteFileAccess?.waiting == true
        let canStart = mayStartRemoteFiles
        let host = remoteFileHostID
        let notice = interruptionHost != nil && interruptionHost == host ? interruption : nil
        DispatchQueue.main.async { [weak self] in
            guard let self, self.connectionGenerationClock.current == generation else { return }
            self.displayedInterruptionHost = notice == nil ? nil : host
            self.interruptedRemoteFiles = notice
            self.remoteFileStatus = status
            self.remoteFileWaiting = waiting
            self.remoteFileCanStart = canStart
        }
    }

    private func startRemoteFileActionOnQueue(_ selection: RemoteFileAccess.Selection) {
        guard capabilities.allowsRemoteFiles else { return }
        guard mayStartRemoteFiles, remoteFileIO?.hasActiveTransfer != true,
              remoteFileAccess?.waiting == false else { return }
        if case let .upload(urls) = selection, let access = remoteFileAccess, access.grant != nil, access.mayUpload {
            remoteFileActivity = UUID()
            remoteFileUpload = true
            remoteFileIO?.sendFiles(urls, activity: remoteFileActivity)
        } else if let request = remoteFileAccess?.start(selection) {
            remoteFileActivity = UUID()
            if case .upload = selection { remoteFileUpload = true } else { remoteFileUpload = false }
            sendRemoteFileMessage(request)
        } else {
            publishRemoteFileAccessOnQueue()
            return
        }
        armRemoteFileTimer()
        interruption = nil
        interruptionHost = remoteFileHostID
        publishRemoteFileAccessOnQueue()
    }

    private func armRemoteFileTimer() {
        guard remoteFileTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: networkQueue)
        timer.schedule(deadline: .now() + 1, repeating: 1)
        let tick = { [weak self] in
            guard let self else { return }
            self.checkRemoteFileDeadline(now: self.connectionControlNow())
        }
        #if targetEnvironment(simulator)
        remoteFileTimerTickForTesting = tick
        #endif
        timer.setEventHandler(handler: tick)
        remoteFileTimer = timer
        timer.resume()
    }

    private func remoteFileRate(now: TimeInterval) -> Double {
        let rate = remoteFilePacing.rate(now: now, unsettled: remoteFileMediaBlocked)
        if rate == 0 {
            if remoteFileResume == nil {
                remoteFileIO?.pauseRemoteUpload()
                transferSpeed = TransferSpeed()
                let generation = connectionGeneration
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.connectionGenerationClock.current == generation,
                          self.transferSnapshot.speed != nil else { return }
                    self.transferSnapshot.speed = nil
                }
            }
            remoteFileResume = UUID()
        }
        return rate
    }

    private func checkRemoteFileDeadline(now: TimeInterval) {
        if remoteFileAccess?.expire(now: now) == true {
            revokeRemoteFilesOnQueue()
            remoteFileAccess?.markTimedOut()
            publishRemoteFileAccessOnQueue()
        } else if let manager = remoteFileIO, manager.hasActiveTransfer {
            let paused = remoteFileRate(now: now) == 0
            guard !paused, let token = remoteFileResume, let (id, generation) = manager.activeWireOwner else {
                manager.checkRemoteDeadline(now: now, paused: paused)
                return
            }
            let session = connectionGeneration
            manager.checkRemoteDeadline(now: now, paused: false) { [weak self, weak manager] checkedID, checkedGeneration in
                guard checkedID == id, checkedGeneration == generation else { return }
                self?.networkQueue.async { [weak self, weak manager] in
                    guard let self, let manager, self.remoteFileIO === manager, self.connectionGeneration == session,
                          self.remoteFileResume == token, let current = manager.activeWireOwner,
                          current.0 == id, current.1 == generation,
                          self.remoteFileRate(now: self.connectionControlNow()) > 0 else { return }
                    self.remoteFileResume = nil
                    let work = self.pausedRemoteFileWrite
                    self.pausedRemoteFileWrite = nil
                    work?.perform()
                    self.controlChannelWriter.drain()
                }
            }
        } else if remoteFileAccess?.waiting != true {
            remoteFileTimer?.cancel()
            remoteFileTimer = nil
        }
    }

    private func revokeRemoteFilesOnQueue() {
        guard remoteFileAccess != nil else { return }
        _ = remoteFileActionClock.advance()
        let release = remoteFileAccess?.revoke()
        retireRemoteFileIOOnQueue()
        if let release { sendRemoteFileMessage(release) }
        publishRemoteFileAccessOnQueue()
    }

    private func backgroundRemoteFilesOnQueue() {
        remoteFileBackgrounded = true
        if remoteFileAccess?.waiting == true ||
            (remoteFileIO?.activeTransferID == nil && remoteFileIO?.transferActivities.isEmpty == false) {
            interruption = (remoteFileUpload, 0)
        }
        revokeRemoteFilesOnQueue()
    }

    private func retireRemoteFileIOOnQueue() {
        guard let manager = remoteFileIO else { return }
        fileSlotScope = nil
        remoteFileIO = nil
        transferSpeed = TransferSpeed()
        remoteFileResume = nil
        remoteFilePacing.end()
        let activity = remoteFileActivity
        let background = remoteFileBackgrounded
        manager.retire { [weak self] outgoing, published in
            guard background else { return }
            self?.networkQueue.async { [weak self] in
                guard let self, self.remoteFileActivity == activity else { return }
                self.advanceReceivedRevisionOnQueue()
                self.interruption = (outgoing, published)
                self.publishRemoteFileAccessOnQueue()
            }
        }
        settleRemoteFileWrite()
        controlChannelWriter.discardPending(where: { data in
            guard data.count >= WireProtocol.headerSize else { return false }
            return data[5] == WireMessageType.remoteFilePacket.rawValue ||
                data[5] == WireMessageType.remoteFileWindow.rawValue
        }, error: .posix(.ECANCELED))
        let generation = connectionGeneration
        DispatchQueue.main.async { [weak self] in
            guard let self, self.connectionGenerationClock.current == generation else { return }
            self.transferSnapshot = DataTransferManager.Snapshot()
        }
    }

    private func settleRemoteFileWrite() {
        let completion = remoteFileWriteCompletion
        remoteFileWriteCompletion = nil
        remoteFileWriteOwner = nil
        remoteFileWriteToken = nil
        pausedRemoteFileWrite?.cancel()
        pausedRemoteFileWrite = nil
        pendingRemoteFileWrite?.cancel()
        pendingRemoteFileWrite = nil
        completion?(false)
    }

    private func sendRemoteFileMessage(_ message: RemoteFileProtocol.Message, completion: @escaping (Bool) -> Void = { _ in }) {
        guard mayReceiveRemoteFiles, let payload = RemoteFileProtocol.encode(message, extended: remoteFeatures.extendedCredit) else { completion(false); return }
        if case let .packet(_, packet) = message, packet.kind == .cancel {
            discardTransferFrames(id: packet.id, generation: packet.generation, remote: true)
        }
        let pacedBytes: Int
        switch message {
        case let .packet(_, packet) where packet.kind == .chunk: pacedBytes = packet.bytes.count
        case .window: pacedBytes = WireProtocol.headerSize + payload.count
        default: pacedBytes = 0
        }
        guard pacedBytes > 0 else {
            sendWireMessage(type: message.type, payload: payload, sequence: 0) { completion($0 == nil) }
            return
        }
        guard mayWriteRemoteFileMessage(message, startingWrite: false) else { completion(false); return }
        if !remoteFilePacing.active {
            let upload: Bool
            if case .packet = message { upload = true } else { upload = false }
            remoteFilePacing.begin(now: connectionControlNow(), extended: remoteFeatures.extendedCredit, upload: upload)
            remoteFileIO?.updateRemoteRate(remoteFilePacing)
        }
        let generation = connectionGeneration
        let token = UUID()
        settleRemoteFileWrite()
        remoteFileWriteToken = token
        remoteFileWriteOwner = remoteFileIO?.activeWireOwner
        remoteFileWriteCompletion = completion
        sendPacedRemoteFile(message, payload: payload, bytes: pacedBytes, generation: generation,
                            token: token, started: connectionControlNow())
    }

    private func sendPacedRemoteFile(_ message: RemoteFileProtocol.Message, payload: Data, bytes: Int, generation: UInt64,
                                    token: UUID, started: TimeInterval) {
        guard remoteFileWriteToken == token, let completion = remoteFileWriteCompletion else { return }
        pendingRemoteFileWrite = nil
        guard connectionGeneration == generation, mayWriteRemoteFileMessage(message, startingWrite: false) else {
            settleRemoteFileWrite()
            return
        }
        let now = connectionControlNow()
        let mediaRate = remoteFileRate(now: now)
        let limit = remoteFileIO?.remoteDeliveryLimit(accelerated: remoteFilePacing.accelerated)
        let rate = remoteFileResume == nil ? min(mediaRate, limit?.rate ?? 40_000_000) : 0
        let delay = rate > 0 ? remoteFilePacing.delay(bytes: bytes, now: now, rate: rate,
                                                       extended: remoteFeatures.extendedCredit,
                                                       expanded: limit?.expanded == true) : 0
        if now - started >= 300 {
            checkRemoteFileDeadline(now: now)
            settleRemoteFileWrite()
        } else if rate > 0, delay == 0 {
            remoteFileWriteToken = nil
            remoteFileWriteCompletion = nil
            remoteFileWriteOwner = nil
            sendWireMessage(type: message.type, payload: payload, sequence: 0, bulk: true) { completion($0 == nil) }
        } else {
            let work = DispatchWorkItem { [weak self] in
                self?.sendPacedRemoteFile(message, payload: payload, bytes: bytes, generation: generation,
                                          token: token, started: started)
            }
            if rate > 0 {
                pendingRemoteFileWrite = work
                networkQueue.asyncAfter(deadline: .now() + delay, execute: work)
            } else {
                pausedRemoteFileWrite = work
            }
        }
    }

    private var remoteFileMediaBlocked: Bool {
        captureAvailability.inputBlocked || adaptiveMediaUnsettled || qualitySession?.pending != nil
    }

    private func remoteFilePacketIsCurrent(_ data: Data, startingWrite: Bool = false) -> Bool {
        guard data.count >= WireProtocol.headerSize,
              data.loadLittleEndian(UInt32.self, at: 0) == WireProtocol.magic,
              let type = WireMessageType(rawValue: data[5]), (100...103).contains(type.rawValue) else { return true }
        guard mayReceiveRemoteFiles,
              let message = RemoteFileProtocol.decode(type: type, payload: Data(data.dropFirst(WireProtocol.headerSize)), extended: remoteFeatures.extendedCredit) else { return false }
        return mayWriteRemoteFileMessage(message, startingWrite: startingWrite)
    }

    private func mayWriteRemoteFileMessage(_ message: RemoteFileProtocol.Message, startingWrite: Bool) -> Bool {
        guard capabilities.allowsRemoteFiles else { return false }
        switch message {
        case .control(let operation, let request, _, let grant):
            if operation == .release { return true }
            guard !remoteFileBackgrounded, remoteFileAccess?.mayWriteRequest(request) == true else { return false }
            guard operation == .requestGrant || remoteFileAccess?.grant == grant else { return false }
            if startingWrite { remoteFileAccess?.didStartRequest(request) }
            return true
        case .packet(let grant, let packet):
            guard !remoteFileBackgrounded, remoteFileAccess?.grant == grant, let manager = remoteFileIO else { return false }
            // A completion can race the IO queue's cancellation and submit another chunk.
            if packet.kind == .chunk, cancelledUpload?.id == packet.id,
               cancelledUpload?.generation == packet.generation { return false }
            // Busy and terminal packets may outlive the batch that produced them.
            return packet.kind == .cancel || packet.kind == .ack || (packet.kind == .response && !packet.accepted) || manager.owns(packet)
        case .window(let grant, let offer, let index, let consumed, let limit, let chunks):
            guard !remoteFileBackgrounded, remoteFileAccess?.grant == grant, let manager = remoteFileIO else { return false }
            let window = DataTransferManager.FileWindow(offer: offer, file: index, consumed: consumed, limit: limit, chunks: chunks)
            return manager.authorizeRemoteWindow(window, beginWrite: startingWrite)
        case .state: return false
        }
    }

    private func beginRemoteFileIOOnQueue(grant: UUID) {
        guard capabilities.allowsRemoteFiles else { return }
        retireRemoteFileIOOnQueue()
        let generation = connectionGeneration
        let identity = remoteFileAccess?.identity
        let send: (RemoteFileProtocol.Message, @escaping (Bool) -> Void) -> Void = { [weak self] message, completion in
            guard let self else { completion(false); return }
            self.networkQueue.async {
                guard self.connectionGeneration == generation, self.remoteFileAccess?.identity == identity,
                      self.remoteFileAccess?.grant == grant, !self.remoteFileBackgrounded else { completion(false); return }
                self.sendRemoteFileMessage(message, completion: completion)
            }
        }
        let manager = DataTransferManager(generation: generation, directory: retainedTransferRoot, transport: "Remote",
                                          receivedLibrary: retainedFileLibrary,
                                          onLibraryReady: { [weak self] library in
            self?.networkQueue.async { [weak self] in self?.retainedFileLibrary = library }
        }, extendedCredit: remoteFeatures.extendedCredit, remoteWindowSender: { window, completion in
            send(.window(grantId: grant, offerId: window.offer, fileIndex: window.file, consumedOffset: window.consumed,
                         maxOffset: window.limit, maxChunkIndexExclusive: window.chunks), completion)
        }) { packet, completion in
            send(.packet(grantId: grant, transfer: packet), completion)
        }
        if let fileSlot {
            let scope = RemoteFileSlotScope(slot: fileSlot, manager: manager)
            if let fileSlotEpoch { scope.promote(epoch: fileSlotEpoch) }
            fileSlotScope = scope
        }
        cancelledUpload = nil
        remoteFileIO = manager
        observeDataTransfer(manager, generation: generation, transport: "Remote", remote: true)
    }

    private func receiveRemoteFileOnQueue(_ header: WireHeader, payload: Data) {
        guard capabilities.allowsRemoteFiles else { return }
        guard mayReceiveRemoteFiles, let message = RemoteFileProtocol.decode(type: header.type, payload: payload, flags: header.flags, extended: remoteFeatures.extendedCredit) else {
            handleStreamError("Invalid remote file message."); return
        }
        switch message {
        case .state:
            let oldGrant = remoteFileAccess?.grant
            let effects = remoteFileAccess?.receive(message, allowed: !remoteFileBackgrounded && focusOutputAllowed && pendingTrustedHostForget == nil && (fileSlot == nil || fileSlotEpoch != nil)) ?? []
            if oldGrant != nil, remoteFileAccess?.grant == nil { _ = remoteFileActionClock.advance() }
            if let grant = remoteFileAccess?.grant, grant != oldGrant { beginRemoteFileIOOnQueue(grant: grant) }
            for effect in effects {
                switch effect {
                case .send(let outgoing): sendRemoteFileMessage(outgoing)
                case .upload(let urls): remoteFileIO?.sendFiles(urls, activity: remoteFileActivity)
                case .retire: retireRemoteFileIOOnQueue()
                }
            }
            publishRemoteFileAccessOnQueue()
        case let .packet(grant, packet):
            guard grant == remoteFileAccess?.grant, !remoteFileBackgrounded, let manager = remoteFileIO else { return }
            if packet.kind == .offer {
                guard remoteFileAccess?.takeIncomingOffer(grant: grant, offer: packet.id) == true else { return }
                publishRemoteFileAccessOnQueue()
            }
            let cancelling = packet.kind == .cancel && manager.owns(packet)
            let activity = remoteFileActivity
            postRemoteFileWork { manager.post(packet, activity: activity, completion: $0) }
            if cancelling { discardTransferFrames(id: packet.id, generation: packet.generation, remote: true) }
        case let .window(grant, offer, file, consumed, limit, chunks):
            guard grant == remoteFileAccess?.grant, !remoteFileBackgrounded, let manager = remoteFileIO else { return }
            let window = DataTransferManager.FileWindow(offer: offer, file: file, consumed: consumed, limit: limit, chunks: chunks)
            postRemoteFileWork { done in
                manager.postRemoteFileWindow(window, protocolError: { [weak self, weak manager] in
                    self?.networkQueue.async { [weak self, weak manager] in
                        guard let self, let manager, self.remoteFileIO === manager,
                              self.remoteFileAccess?.grant == grant else { return }
                        self.handleStreamError("Invalid file transfer direction.")
                    }
                }, completion: done)
            }
        case .control: handleStreamError("Unexpected remote file command.")
        }
    }

    private func postRemoteFileWork(_ post: (@escaping () -> Void) -> Bool) {
        let generation = connectionGeneration
        transferReceivePending += 1
        if !post({ [weak self] in
            self?.networkQueue.async { [weak self] in
                guard let self, self.connectionGeneration == generation else { return }
                self.transferReceivePending = max(0, self.transferReceivePending - 1)
                if self.transferReceiveHasCapacity { self.receiveWireChunk(generation: generation) }
            }
        }) { transferReceivePending -= 1 }
    }

    private func beginDataTransfer(generation: UInt64) {
        guard capabilities.allowsFileTransfer else { return }
        guard !remoteInputConnection, generation == connectionGeneration, dataTransfers == nil else { return }
        let manager = DataTransferManager(generation: generation, directory: retainedTransferRoot,
                                          transport: activeTransportKind == .usb ? "USB-C" : "Wi-Fi",
                                          receivedLibrary: retainedFileLibrary,
                                          onLibraryReady: { [weak self] library in
            // Authority opens on the transfer IO worker, not the latency-sensitive network queue.
            self?.networkQueue.async { [weak self] in self?.retainedFileLibrary = library }
        }) { [weak self] packet, completion in
            guard let self else { completion(false); return }
            self.networkQueue.async {
                guard generation == self.connectionGeneration, self.wireAuthenticatedGeneration == generation,
                      self.committedTransportGeneration == generation, let kind = WireMessageType(rawValue: packet.kind.rawValue),
                      let payload = try? TransferProtocol.encode(packet) else { completion(false); return }
                if packet.kind == .chunk, self.dataTransfers?.owns(packet) != true { completion(false); return }
                if packet.kind == .cancel {
                    self.discardTransferFrames(id: packet.id, generation: packet.generation, remote: false)
                }
                self.sendWireMessage(type: kind, payload: payload, sequence: 0, bulk: packet.kind != .cancel) { completion($0 == nil) }
            }
        }
        cancelledCast = nil
        dataTransfers = manager
        observeDataTransfer(manager, generation: generation, transport: activeTransportKind == .usb ? "USBC" : "WiFi", remote: false)
        refreshAutoAcceptPolicyOnQueue()
    }

    private func observeDataTransfer(_ manager: DataTransferManager, generation: UInt64, transport: String, remote: Bool) {
        manager.diagnostic = { [weak self] line in
            self?.recordDiagnosticLine(line + " transport=\(transport)")
        }
        manager.changed = { [weak self, weak manager] snapshot in
            guard let self else { return }
            self.networkQueue.async {
                guard let manager, (remote ? self.remoteFileIO : self.dataTransfers) === manager,
                      self.connectionGeneration == generation else { return }
                if remote, !TransferPresentation.active(snapshot.phase) { self.remoteFilePacing.end() }
                let event = "\(generation)|\(snapshot.phase.rawValue)|\(snapshot.published)|\(snapshot.count)|\(snapshot.outgoing)"
                if self.receivedTransferEvent != event {
                    self.receivedTransferEvent = event; self.advanceReceivedRevisionOnQueue()
                }
                let speed = self.transferSpeed.sample(snapshot, now: ProcessInfo.processInfo.systemUptime,
                                                      paused: remote && self.remoteFileResume != nil)
                DispatchQueue.main.async {
                    guard self.connectionGenerationClock.current == generation else { return }
                    var value = snapshot
                    value.speed = speed
                    self.transferSnapshot = value
                }
            }
        }
    }
    private func wirePacket(type: WireMessageType, payload: Data, sequence: UInt32, flags: UInt16) -> Data {
        var message = Data(count: WireProtocol.headerSize)
        message.withUnsafeMutableBytes { bytes in
            bytes.storeBytes(of: WireProtocol.magic.littleEndian, toByteOffset: 0, as: UInt32.self)
            bytes.storeBytes(of: WireProtocol.version, toByteOffset: 4, as: UInt8.self)
            bytes.storeBytes(of: type.rawValue, toByteOffset: 5, as: UInt8.self)
            bytes.storeBytes(of: flags.littleEndian, toByteOffset: 6, as: UInt16.self)
            bytes.storeBytes(of: UInt32(payload.count).littleEndian, toByteOffset: 8, as: UInt32.self)
            bytes.storeBytes(of: sequence.littleEndian, toByteOffset: 12, as: UInt32.self)
        }
        message.append(payload)
        return message
    }

    private func sendWireMessage(
        type: WireMessageType,
        payload: Data,
        sequence: UInt32,
        flags: UInt16 = 0,
        coalesceFeedback: Bool = true,
        movement: Bool = false,
        bulk: Bool = false,
        completion: @escaping (NWError?) -> Void = { _ in }
    ) {
        guard capabilities.allowsCasting || !type.requiresCastingClient else {
            completion(.posix(.EACCES))
            return
        }
        if remoteInputConnection && (!focusOutputAllowed || (focusTransport != nil &&
            (focusTransport != connectionGeneration || focusRevision != remoteFeatures.revision))) {
            switch type {
            case .remoteCommand, .remoteScanKey, .remotePointer, .remoteDirectTouch, .remoteCommittedText,
                 .keyboardInput, .textCommit, .pointerInput, .directTouchContact, .iPadPointerV2,
                 .remoteMonitorSelectRequest:
                return
            default: break
            }
        }
        guard payload.count <= WireProtocol.maxPayloadSize else { return }
        let sendGeneration = connectionGeneration
        let sendConnection = connection
        let sendTransport = activeTransportKind
        let sendFailure: (NWError) -> Void = { [weak self] error in
            self?.handleControlSendError(error, generation: sendGeneration, connection: sendConnection,
                                         transport: sendTransport)
        }
        let message = wirePacket(type: type, payload: payload, sequence: sequence, flags: flags)
        enqueueControlData(
            message,
            telemetry: coalesceFeedback && type == .videoFeedback && flags != CaptureTargetProtocol.recoveryFlag,
            movement: movement,
            bulk: bulk,
            sendFailure: sendFailure,
            completion: { error in
                // Queued bulk cancellation is terminal for its transfer owner,
                // not a transport send failure. Preserve the authenticated session.
                if bulk || type == .transferCancel || Self.isClipboardPacket(type.rawValue, flags: flags) || (100...103).contains(type.rawValue),
                   case .posix(.ECANCELED)? = error {
                    completion(error)
                    return
                }
                if Self.isClipboardPacket(type.rawValue, flags: flags), case .posix(.ENOBUFS)? = error {
                    completion(error)
                    return
                }
                if let error { sendFailure(error) }
                completion(error)
            })
    }

    private func handleControlSendError(
        _ error: NWError,
        generation: UInt64,
        connection sentConnection: NWConnection?,
        transport: ActiveTransportKind
    ) {
        dispatchPrecondition(condition: .onQueue(networkQueue))
        guard generation == connectionGeneration, connection === sentConnection else { return }
        if let sentConnection, handleConnectionRetirementOnQueue(connection: sentConnection, generation: generation, source: .send) {
            return
        }
        if transport == .wifi, let sentConnection,
           shouldPreserveTransientWifiControlError(error, generation: generation, connection: sentConnection) {
            recordWifiLifecycleDiagnostic(
                "generation=\(generation) event=control_send_error " +
                "action=preserve_transient")
            return
        }
        handleStreamError("Control send error: \(error)", setupFailure: .networkError(error))
    }

    private func enqueueControlData(
        _ data: Data,
        telemetry: Bool = false,
        movement: Bool = false,
        bulk: Bool = false,
        sendFailure: ((NWError) -> Void)? = nil,
        completion: @escaping (NWError?) -> Void = { _ in }
    ) {
        let generation = connectionGeneration
        let file = data.count >= WireProtocol.headerSize && data.loadLittleEndian(UInt32.self, at: 0) == WireProtocol.magic &&
            ((43...50).contains(data[5]) || (100...103).contains(data[5]))
        let fileCancel = file && (data[5] == WireMessageType.transferCancel.rawValue ||
            (data[5] == WireMessageType.remoteFilePacket.rawValue && data.count > WireProtocol.headerSize + 1 &&
             data[WireProtocol.headerSize + 1] == TransferKind.cancel.rawValue))
        let controlRevision = Self.isControlOn(data) ? secureControlRevision : nil
        networkQueue.async { [weak self] in
            guard let self, generation == self.connectionGeneration, self.adaptivePacketIsCurrent(data) else {
                if file { completion(.posix(.ECANCELED)) }
                return
            }
            if let controlRevision, controlRevision != self.secureControlRevision { completion(nil); return }
            guard self.castFilePacketIsCurrent(data), self.remoteFilePacketIsCurrent(data),
                  self.remoteClipboardPacketIsCurrent(data) else {
                completion(.posix(.ECANCELED)); return
            }
            if bulk {
                let paced = data.count >= WireProtocol.headerSize && (100...103).contains(data[5])
                let ready: (() -> Bool)? = paced ? { [weak self] in
                    guard let self, self.remoteFilePacketIsCurrent(data) else { return true }
                    return self.remoteFileRate(now: self.connectionControlNow()) > 0 && self.remoteFileResume == nil
                } : nil
                if !self.controlChannelWriter.enqueueBulk(data, ready: ready, settleFile: file,
                                                           sendFailure: sendFailure, completion: completion) {
                    completion(.posix(.ENOBUFS))
                }
            } else if telemetry {
                self.controlChannelWriter.enqueueTelemetry(data, completion: completion)
            } else if movement {
                self.controlChannelWriter.enqueueMovement(data, completion: completion)
            } else if !self.controlChannelWriter.enqueue(data, settleFile: file, fileCancel: fileCancel,
                                                          sendFailure: sendFailure, completion: completion) {
                if file { completion(.posix(.ECANCELED)) }
                if data.count >= WireProtocol.headerSize, Self.isClipboardPacket(data[5], flags: Self.wireFlags(data)) {
                    completion(.posix(.ECANCELED))
                    return
                }
                self.handleStreamError("Control queue reached its 64-message bound.")
            }
        }
    }

    // MARK: Incremental SCST Receive Loop

    private func startWireReceiveLoop(generation: UInt64) {
        dispatchPrecondition(condition: .onQueue(networkQueue))
        guard generation == connectionGeneration, connection != nil else { return }
        guard wireReceiveActiveGeneration != generation else { return }
        #if targetEnvironment(simulator)
        testingInitialReceiveStarts += 1
        #endif
        wireReceiveActiveGeneration = generation
        wireAuthenticatedGeneration = nil
        committedTransportGeneration = nil
        committedTransportAudioAvailable = false
        advertisedClientCapabilities = nil
        clearPendingTransportOffer()
        wireParser.reset(generation: generation)
        receiveWireChunk(generation: generation)
    }

    private var transferReceiveHasCapacity: Bool {
        transferReceivePending < DataTransferManager.maxPendingPackets
    }

    private func receiveWireChunk(generation: UInt64) {
        dispatchPrecondition(condition: .onQueue(networkQueue))
        guard generation == connectionGeneration,
              wireReceiveActiveGeneration == generation,
              let connection else { return }

        if let outstanding = wireReceiveOutstanding,
           outstanding.generation == generation,
           outstanding.connection == ObjectIdentifier(connection) { return }
        if let suffix = transferReceiveSuffix {
            guard suffix.generation == generation, suffix.connection === connection else {
                transferReceiveSuffix = nil
                return
            }
            guard transferReceiveHasCapacity else { return }
            transferReceiveSuffix = nil
            consumeWireReceive(suffix.data, generation: generation, connection: connection,
                               receivedAt: suffix.receivedAt, isComplete: suffix.isComplete, terminalError: suffix.terminalError)
            return
        }
        guard transferReceiveHasCapacity else { return }
        wireReceiveOutstanding = (generation, ObjectIdentifier(connection))

        let maximumLength = wireParser.suggestedReceiveLength
        let completion: (Data?, NWConnection.ContentContext?, Bool, NWError?) -> Void = { [weak self] data, _, isComplete, error in
            guard let self,
                  generation == self.connectionGeneration,
                  self.connection === connection,
                  self.wireReceiveActiveGeneration == generation else { return }
            self.wireReceiveOutstanding = nil
            // A receive completion can carry the last control frame and an error together.
            // Consume that frame before classifying the origin, including across parser backpressure.
            if let error, data?.isEmpty != false ||
                (self.connectionSwitch.pending == nil && self.wireAuthenticatedGeneration == generation) {
                self.handleWireReceiveError(
                    error, generation: generation, connection: connection)
                return
            }

            self.consumeWireReceive(data ?? Data(), generation: generation, connection: connection,
                                    receivedAt: CACurrentMediaTime(), isComplete: isComplete, terminalError: error)
        }
        #if targetEnvironment(simulator)
        if let transferReceiveForTesting {
            transferReceiveForTesting(maximumLength, completion)
            return
        }
        #endif
        connection.receive(minimumIncompleteLength: 1, maximumLength: maximumLength, completion: completion)
    }

    private func consumeWireReceive(_ data: Data, generation: UInt64, connection: NWConnection,
                                    receivedAt: TimeInterval, isComplete: Bool, terminalError: NWError?) {
        dispatchPrecondition(condition: .onQueue(networkQueue))
        guard data.count <= WireProtocol.receiveChunkSize else {
            handleStreamError("Receive buffer exceeded its bound.")
            return
        }
        let consumed = wireParser.consume(data, generation: generation, receivedAt: receivedAt,
            shouldContinue: { self.transferReceiveHasCapacity }) { event in
                self.handleWireParserEvent(event, generation: generation)
            }
        guard generation == connectionGeneration, self.connection === connection,
              wireReceiveActiveGeneration == generation else { return }
        if consumed < data.count {
            // One bounded socket buffer owns the FIFO suffix; no new read may bypass it.
            transferReceiveSuffix = TransferReceiveSuffix(data: Data(data.dropFirst(consumed)),
                receivedAt: receivedAt, generation: generation, connection: connection, isComplete: isComplete, terminalError: terminalError)
            return
        }
        if let terminalError {
            handleWireReceiveError(terminalError, generation: generation, connection: connection)
            return
        }
        if isComplete {
            if handleConnectionRetirementOnQueue(connection: connection, generation: generation, source: .eof) { return }
            handleStreamError("Server closed the stream.", setupFailure: .failure("tcp", "peer_closed"))
            return
        }
        if transferReceiveHasCapacity { receiveWireChunk(generation: generation) }
    }

    private func handleWireReceiveError(
        _ error: NWError,
        generation: UInt64,
        connection receivedConnection: NWConnection
    ) {
        dispatchPrecondition(condition: .onQueue(networkQueue))
        guard generation == connectionGeneration,
              connection === receivedConnection,
              wireReceiveActiveGeneration == generation else { return }
        if handleConnectionRetirementOnQueue(connection: receivedConnection, generation: generation, source: .receive) { return }
        if shouldPreserveTransientWifiControlError(
            error, generation: generation, connection: receivedConnection) {
            wireReceiveActiveGeneration = nil
            recordWifiLifecycleDiagnostic(
                "generation=\(generation) event=control_receive_error " +
                "action=preserve_transient_receive_stopped")
            return
        }
        handleStreamError("SCST receive error: \(error.localizedDescription)", setupFailure: .networkError(error))
    }

    private func handleWireParserEvent(_ event: WireParserEvent, generation: UInt64) {
        guard generation == connectionGeneration else { return }
        switch event {
        case .failure(.invalidHeader):
            handleStreamError("Invalid wire-protocol header.")
        case .failure(.oversizedPayload):
            handleStreamError("Wire payload exceeds the 8 MiB limit.")
        case .discardedFixedControl(let header):
            if targetOnQueue != nil { finishTarget("Invalid target response."); return }
            if usbControlTLSAwaitingProof { failSecureUsbOnQueue(); return }
            if remoteSecureDesktop.expectsIDR {
                handleStreamError("Missing secure desktop first picture."); return
            }
            if activeTransportKind == .wifi,
               [.authResult, .pairingRequired, .trustedDeviceChallenge, .pairingSuccess,
                .trustedAuthResult, .sessionResumeResult].contains(header.type) {
                handleStreamError("Malformed authentication message."); return
            }
            if activeTransportKind == .usb, wireAuthenticatedGeneration != generation, usbIdentity.pending,
               [.trustedDeviceChallenge, .trustedDeviceProof, .pairingSuccess, .sessionResumeResult].contains(header.type) {
                usbIdentity.abandon(); finishUsbIdentityOnQueue(generation: generation, identified: false)
            }
            print("[NetworkManager] Discarded malformed \(header.type) payload.")
        case .message(let message):
            handleWireMessage(message, generation: generation)
        }
    }

    private func handleWireMessage(_ message: WireMessage, generation: UInt64) {
        guard generation == connectionGeneration,
              capabilities.allowsCasting || !message.header.type.requiresCastingClient else { return }
        let header = message.header
        let payload = message.payload
        if remoteFeatures.selectedAVC {
            switch header.type {
            case .remoteUdpLane where avcLaneReady: break
            case .settingsState where remoteFeatures.selectedAVCBitrate, .settingsApplied where remoteFeatures.selectedAVCBitrate,
                 .settingsRejected where remoteFeatures.selectedAVCBitrate:
                guard !remoteSecureDesktop.restrictsFeatures else { return }
            case .audio, .settingsState, .settingsApplied, .settingsRejected, .remoteUdpLane,
                 .remoteTimedVideo, .remoteVideoStandby, .remoteSecureDesktopState,
                 .remoteSasAvailability, .remoteAudioState, .remoteAudioPacket,
                 .qualityHello, .qualityCapabilities, .qualityPolicySet, .qualityState, .qualityFeedback,
                 .qualityConfiguration, .qualityConfigurationAck:
                recordPhoneMediaRejection(message, generation: generation, reason: "negotiation")
                handleStreamError("Unexpected media or settings during video playback.")
                return
            default: break
            }
        }
        if header.type == .protocolError, header.flags == 0, remoteInputConnection,
           wireAuthenticatedGeneration == generation, payload == Data("EndedByHost".utf8) {
            finishHostEndedSession()
            return
        }
        if let session = targetOnQueue {
            guard session.generation == generation, remoteInputConnection, activeTransportKind == .wifi,
                  isForegroundActive else { finishTarget(nil); return }
            if pairedControlGeneration != generation {
                guard header.type == .trustedDeviceChallenge || header.type == .authResult || header.type == .trustedAuthResult,
                      header.type == .trustedDeviceChallenge || payload.first == 1 else {
                    finishTarget("Target selection unavailable. Check trusted pairing and access on the PC.")
                    return
                }
            } else if !targetsNegotiated {
                guard header.type == .pong || header.type == .remoteFeaturesResult else {
                    finishTarget("Target selection unavailable."); return
                }
            } else {
                guard !session.awaitingIDR || header.type == .video || header.type == .targetState ||
                      header.type == .ping || header.type == .pong else {
                    finishTarget("Missing first picture."); return
                }
                switch header.type {
                case .targetOffer, .targetState, .video, .remoteInputContext, .ping, .pong: break
                default: finishTarget("Unexpected target traffic."); return
                }
            }
        }
        if remoteSecureDesktop.expectsIDR, header.type != .video, header.type != .wakeInfo {
            recordPhoneMediaRejection(message, generation: generation, reason: "desktop")
            handleStreamError("Missing secure desktop first picture."); return
        }

        if (header.type == .captureAvailability || header.type == .captureAvailabilityHello),
           wireAuthenticatedGeneration != generation {
            recordDiagnosticLine("[CAPTURE_AVAILABILITY] ignored=unauthenticated")
            return
        }
        if activeTransportKind == .wifi,
           [.pairingRequired, .trustedDeviceChallenge, .authResult, .trustedAuthResult, .sessionResumeResult].contains(header.type) {
            let validPayload: Bool
            switch header.type {
            case .trustedDeviceChallenge: validPayload = payload.count == 112 && header.flags == 0
            case .pairingRequired, .trustedAuthResult: validPayload = !payload.isEmpty && payload[0] <= 1 && header.flags == 0
            case .sessionResumeResult: validPayload = payload.count == 17 && payload[0] <= 1 && header.flags == 0
            default: validPayload = !payload.isEmpty && payload[0] <= 1 &&
                header.flags & ~WireProtocol.realtimeNegotiationSupportedFlag == 0
            }
            // A busy PC answers the hello, the PIN or the pairing proof with a refusal.
            if validPayload, payload.first == 0, header.type == .authResult || header.type == .trustedAuthResult,
               wifiAuthentication.canReceiveAccessRefusal(confirmed: hostIdentityConfirmed,
                                                          confirmationRequired: hostIdentityConfirmationRequired),
               wireAuthenticatedGeneration != generation, classicRemote, role == .primary,
               capabilities.family == .pad, !connectionHandoffInProgress, connectionSwitch.pending == nil,
               let refusal = RemoteAccessRefusal(rawValue: String(decoding: payload.dropFirst(), as: UTF8.self)) {
                journal(.authRefusal(refusal.rawValue))
                if refusal.retry, let delay = TrustedReconnectPolicy.busyDelay(forAttempt: busyRetryCount) {
                    busyRetryDelay = delay
                    busyRetryCount += 1
                } else {
                    reconnectEnabled = false
                    reconnectAttempt = 0
                }
                handleStreamError(refusal.message, setupFailure: nil)
                return
            }
            guard hostIdentityConfirmed, !hostIdentityConfirmationRequired, validPayload,
                  wifiAuthentication.receive(header.type, accepted: payload.first == 1) else {
                if validPayload, payload.first == 0, header.type == .authResult || header.type == .trustedAuthResult {
                    journalSetupFailure(.authRefusal(String(decoding: payload.dropFirst(), as: UTF8.self)))
                } else {
                    journalSetupFailure(.failure("auth", "unexpected_stage"))
                }
                handleStreamError("Unexpected authentication stage.", setupFailure: nil); return
            }
        }
        guard wireAuthenticatedGeneration == generation else {
            if activeTransportKind == .usb {
                guard generation == connectionGeneration, wireReceiveActiveGeneration == generation,
                      let current = connection, usbScdpConnection === current else { return }
                receiveUsbIdentityOnQueue(message, generation: generation)
                return
            }
            if header.type == .pairingRequired {
                if connectionHandoffInProgress { recoverConnectionControlOnQueue(.identityUnavailable); return }
                print("[IPAD][PAIRING_REQUIRED] host=unknown")
                setState(.awaitingPIN)
                return
            }
            if header.type == .trustedDeviceChallenge {
                answerTrustedChallenge(payload, generation: generation)
                return
            }
            guard header.type == .authResult, !payload.isEmpty else {
                recordPhoneMediaRejection(message, generation: generation, reason: "generation")
                handleStreamError("Expected a framed authentication response.", setupFailure: .failure("auth", "expected_auth_result"))
                return
            }
            let accepted = payload[0] != 0
            let reason = String(data: payload.dropFirst(), encoding: .utf8) ?? ""
            if !accepted { journal(.authRefusal(reason)) }
            if !accepted, remoteInputConnection, reason == "EndedByHost" {
                finishHostEndedSession()
                return
            }
            if accepted {
                if transportState == .submittingPIN { setState(.connecting) }
                busyRetryCount = 0
                // Casting can authenticate and deliver a baseline on every failed cutover retry.
                reconnectWorkItem?.cancel()
                reconnectWorkItem = nil
                print("[IPAD][AUTO_RECONNECT_SUCCESS] generation=\(generation)")
                wireAuthenticatedGeneration = generation
                if targetOnQueue != nil {
                    guard trustedProofGeneration == generation else { finishTarget("Verify pairing on the PC."); return }
                    return
                }
                if capabilities.allowsCasting, role == .primary, hostIdentityConfirmed, verifiedHostFingerprint != nil,
                   let endpoint = connectionSelectedEndpoint, let target = WifiReconnectTargetPolicy.target(from: endpoint) {
                    WifiReconnectTargetStore.save(target, defaults: streamSettingsDefaults)
                    primaryRetryEndpoint = nil
                    streamSettingsDefaults.removeObject(forKey: Self.savedRemoteRequiresSelection)
                    streamSettingsDefaults.set(target.host, forKey: Self.lastKnownHostKey)
                }
                if !capabilities.allowsCasting, remoteInputConnection, hostIdentityConfirmed,
                   let fingerprint = verifiedHostFingerprint, let endpoint = connectionSelectedEndpoint,
                   let host = WifiReconnectTargetPolicy.target(from: endpoint)?.host {
                    streamSettingsDefaults.set(["host": host, "fingerprint": fingerprint], forKey: Self.phoneResumeKey)
                }
                committedTransportGeneration = nil
                beginRemoteFeaturesAfterAuthentication(generation: generation)
                committedTransportAudioAvailable = false
                committedRealtimeSessionID = nil
                wifiLegacyFallbackRequestGeneration = nil
                clearPendingTransportOffer()
                wifiCommitGate.reset()
                let supportsNegotiation =
                    (header.flags &
                     WireProtocol.realtimeNegotiationSupportedFlag) != 0
                if supportsNegotiation && role == .primary && capabilities.allowsCasting {
                    sendClientCapabilities(for: activeTransportKind)
                } else {
                    commitLegacyTransport(generation: generation)
                }
            } else {
                if connectionHandoffInProgress { recoverConnectionControlOnQueue(.identityUnavailable); return }
                setState(.authFailed(
                    reason: reason.isEmpty ? "Incorrect PIN. Please try again." : reason))
            }
            return
        }

        if activeTransportKind == .usb && [.clientHello, .pairingRequired, .trustedDeviceChallenge,
            .trustedDeviceProof, .pairingSuccess, .trustedAuthResult, .sessionResumeResult].contains(header.type) && usbIdentity.optedIn {
            return
        }

        // Ignore unsolicited follow-up frames from a peer whose grant arrived too late.
        if remoteFeatures.resultTimedOut {
            switch header.type {
            case .remoteInputContext, .remoteUdpLane, .remoteVideoStandby,
                 .remoteMonitorCatalogue, .remoteMonitorSelectResult, .remoteSasAvailability, .remoteSecureDesktopState,
                 .targetOffer, .targetState,
                 .remoteAudioState, .remoteAudioPacket, .remoteTimedVideo, .videoConfigV2, .videoFailureV1,
                 .remoteFileState, .remoteFilePacket, .remoteFileWindow, .clipboardState, .clipboardOffer,
                 .clipboardOfferResponse, .clipboardChunk, .clipboardEnd, .clipboardResult, .clipboardCancel:
                return
            default: break
            }
        }
        switch header.type {
        case .transferOffer, .transferResponse, .transferChunk, .transferFileEnd, .transferFileAck, .transferCancel, .transferEnd, .transferAck:
            guard !remoteInputConnection, wireAuthenticatedGeneration == generation, committedTransportGeneration == generation,
                  let kind = TransferKind(rawValue: header.type.rawValue) else { return }
            do {
                let packet = try TransferProtocol.decode(kind,payload)
                if kind == .offer, routeChangeSentOnQueue {
                    var busy = TransferPacket(kind: .response, generation: packet.generation, id: packet.id)
                    busy.reason = .busy
                    sendWireMessage(type: .transferResponse, payload: try TransferProtocol.encode(busy), sequence: 0, bulk: true)
                    return
                }
                if let manager = dataTransfers {
                    refreshAutoAcceptPolicyOnQueue()
                    let cancelling = kind == .cancel && manager.owns(packet)
                    transferReceivePending += 1
                    let post: (TransferPacket, @escaping () -> Void) -> Bool
                    #if targetEnvironment(simulator)
                    post = transferPostForTesting ?? { manager.post($0, completion: $1) }
                    #else
                    post = { manager.post($0, completion: $1) }
                    #endif
                    if !post(packet, { [weak self] in
                        guard let self else {return}
                        self.networkQueue.async {
                            guard generation == self.connectionGeneration, self.dataTransfers === manager else {return}
                            self.transferReceivePending = max(0,self.transferReceivePending-1)
                            if self.transferReceiveHasCapacity { self.receiveWireChunk(generation:generation) }
                        }
                    }) { transferReceivePending -= 1 }
                    if cancelling { discardTransferFrames(id: packet.id, generation: packet.generation, remote: false) }
                }
            }
            catch { dataTransfers?.cancel(failed: true) }
            return
        case .pairingSuccess:
            guard header.flags == 0 else { handleStreamError("Unexpected pairing flags."); return }
            if connectionHandoffInProgress { recoverConnectionControlOnQueue(.identityUnavailable); return }
            storePairingCredential(payload)
            if pairedControlGeneration == generation {
                if capabilities.family == .pad, targetOnQueue == nil, let id = remoteAudioHostID,
                   let fingerprint = verifiedHostFingerprint, trustedCredential?.fingerprint == fingerprint {
                    applyRemoteUDPPreference(remoteUDPPreferred(hostID: id), generation: generation)
                }
                publishRemoteVideoPreference()
                beginRemoteFeaturesOnQueue(generation: generation)
            }

        case .trustedAuthResult:
            guard !payload.isEmpty, payload[0] != 0 else {
                journal(.failure("auth", "trusted_auth_denied"))
                if connectionHandoffInProgress { recoverConnectionControlOnQueue(.identityUnavailable); return }
                setState(.authFailed(reason: "Trusted device authentication failed."))
                return
            }
            print("[IPAD][TRUSTED_AUTH_SUCCESS] generation=\(generation)")
            if activeTransportKind == .wifi, trustedProofGeneration == generation, let credential = trustedCredential,
               credential.fingerprint == verifiedHostFingerprint, !hostIdentityConfirmationRequired {
                if let endpoint = connectionSelectedEndpoint,
                   let target = WifiReconnectTargetPolicy.target(from: endpoint),
                   !trustedHostFingerprintStore.targets(for: credential.fingerprint).contains(target) {
                    _ = trustedHostFingerprintStore.save(credential.fingerprint, endpoint: endpoint,
                        hostID: credential.hostID, select: false)
                }
                pairedControlGeneration = generation
                publishRemoteVideoPreference()
                if targetOnQueue != nil {
                    beginRemoteFeaturesOnQueue(generation: generation)
                    return
                }
                refreshAdaptiveQualityPreferenceOnQueue()
                negotiateConnectionControlOnQueue()
                beginRemoteFeaturesOnQueue(generation: generation)
            }

        case .sessionResumeResult:
            updateResumedSession(payload)

        case .settingsState:
            receiveSettingsState(payload, outcome: .state)

        case .settingsApplied:
            receiveSettingsState(payload, outcome: .applied)

        case .settingsRejected:
            receiveSettingsState(
                payload,
                outcome: .rejected(.none))

        case .forgetDeviceResult:
            guard generation == connectionGeneration, header.flags == 0,
                  payload.count == 2, payload[0] == 1, payload[1] <= 1,
                  let pending = pendingTrustedHostForget, ownsTrustedHostSession(pending.fingerprint) else { return }
            finishPendingTrustedHostForget(generation: generation, confirmed: payload[1] == 1)

        case .displayCapabilities:
            guard let capabilities = DisplayCapabilities.decode(payload) else {
                handleStreamError("Malformed display capabilities.")
                return
            }
            if !remoteInputConnection,
               let hello = captureAvailability.hello(flags: header.flags,
                    authenticated: wireAuthenticatedGeneration == generation, generation: generation) {
                sendWireMessage(type: .captureAvailabilityHello, payload: hello, sequence: 0)
            }
            let pointerV2 = header.flags & IPadPointerV2Command.capability != 0
            DispatchQueue.main.async { [weak self] in
                guard let self, self.connectionGenerationClock.current == generation else { return }
                self.iPadPointerV2Supported = pointerV2
                self.iPadPointerV2Generation = generation
            }
            connectionAdvertisement = header.flags
            negotiateConnectionControlOnQueue()
            if let hello = mirrorControl.helloIfAdvertised(session: generation, flags: header.flags) {
                mirrorSwitchAdvertised=header.flags & 0x2000 != 0
                sendWireMessage(type: .mirrorHello, payload: hello, sequence: 0)
            }
            captureTargetAdvertisementGeneration = generation
            negotiateCaptureTargetsOnQueue()
            receiveDisplayCapabilities(capabilities)

        case .captureAvailability:
            guard !remoteInputConnection else { return }
            receiveCaptureAvailabilityOnQueue(payload, flags: header.flags, generation: generation)
            return
        case .captureAvailabilityHello:
            recordDiagnosticLine("[CAPTURE_AVAILABILITY] ignored=direction")
            return

        case .connectionState, .connectionSelectResult:
            receiveConnectionControlOnQueue(message, generation: generation)
            return
        case .connectionHello, .connectionSelectRequest:
            handleStreamError("Invalid connection control direction.")
            return

        case .displayReady:
            guard let ready = DisplayReady.decode(payload) else {
                handleStreamError("Malformed display readiness response.")
                return
            }
            receiveDisplayReady(ready)

        case .displayConfigurationFailed:
            guard let failure = DisplayConfigurationFailed.decode(payload) else {
                handleStreamError("Malformed display configuration failure.")
                return
            }
            receiveDisplayConfigurationFailure(failure)

        case .presentationActivity:
            return

        case .pipelineMode:
            guard wireAuthenticatedGeneration == generation,
                  committedTransportGeneration == generation,
                  let mode = PipelineMode.decode(payload),
                  committedPipelineMode.acknowledge(mode) else { return }
            if !remoteInputConnection { decoder.configureRefreshRate(UInt32(mode.targetFps)) }
            // The USB request already reconciled source ownership. An FPS echo
            // can arrive between retirement and the confirming catalogue.
            if (activeTransportKind != .usb || connectionHandoffInProgress) && captureTargetOwnsPresentation {
                abandonCaptureTargetPresentationOnQueue()
            }
            transportTelemetry.beginFreshFrameRate(generation: generation)
            return

        case .clientPerformanceFeedback:
            return

        case .cursorOwnership:
            guard !remoteInputConnection, generation == connectionGeneration,
                  committedTransportGeneration == generation,
                  transportState == .streaming,
                  let command = CursorOwnershipCommand.decode(payload) else { return }
            cursorOwnerOnQueue = command.state
            DispatchQueue.main.async { [weak self] in
                guard let self, self.connectionGenerationClock.current == generation else { return }
                self.cursorOwnershipState = command.state
            }
            return

        case .mirrorState:
            guard committedTransportGeneration == generation, header.flags == 0 else { return }
            do {
                let oldState = mirrorControl.currentState
                if let transition = try mirrorControl.receiveState(session: generation, data: payload) {
                    let state = transition.state
                    let resumedVirtualDisplay = oldState?.mode == .unavailable &&
                        oldState?.source == 0 && state.mode == .virtualDisplay
                    // A virtual restart can publish several Unavailable epochs before
                    // confirming VirtualDisplay. The first retirement fences old frames.
                    let preservesVirtualDecoder = !connectionHandoffInProgress &&
                        currentMirrorDecoderOwner != nil &&
                        ((oldState?.mode == .virtualDisplay && state.mode == .virtualDisplay) ||
                         (oldState?.mode == .unavailable && oldState?.source == 0 &&
                          (resumedVirtualDisplay || (state.mode == .unavailable && state.source == 0))))
                    if oldState?.epoch != state.epoch && !captureTargetOwnsPresentation && !preservesVirtualDecoder {
                        if connectionHandoffInProgress && connectionVideoStarted {
                            failConnectionControlOnQueue(.localOperation); return
                        }
                        currentMirrorCatalogue=nil;mirrorCatalogueSource=nil
                        let isVirtualDisplayRestart = !connectionHandoffInProgress &&
                            oldState?.mode == .virtualDisplay && state.mode == .unavailable && state.source == 0
                        // Fence old tickets immediately. The next virtual IDR can
                        // replace the VT format from its parameter sets without
                        // waiting behind teardown before the first submission.
                        if !isVirtualDisplayRestart { decoder.invalidate(waitForCompletion: false) }
                        beginOwnedDecoderSession(networkGeneration: generation)
                    }
                    // An IDR may arrive before the control state admits video again.
                    let firstPhysicalAnchor = oldState?.firstFrame == nil && state.firstFrame != nil
                    if !captureAvailability.inputBlocked, !captureTargetOwnsPresentation,
                       firstPhysicalAnchor || (resumedVirtualDisplay && !connectionHandoffInProgress) {
                        if committedRealtimeMode == RealtimeTransportMode.wifiRTP {
                            wifiMediaReceiver.requestImmediateRecoveryFeedback(generation: generation)
                        } else if activeTransportKind == .usb && resumedVirtualDisplay {
                            requestVideoRecoveryOnQueue()
                        } else if let recovery=mirrorControl.presentationRecoveryRequest() {
                            sendWireMessage(type:.mirrorAction,payload:recovery,sequence:0)
                        }
                    }
                    if let ack = transition.acknowledgement { sendWireMessage(type: .mirrorAction, payload: ack, sequence: 0) }
                    advanceMirrorTerminalSwitchOnQueue()
                    if captureTargets.pending == nil, let owner=currentCaptureTargetDecoderOwner, !captureTargetModeMatches(owner: owner) {
                        abandonCaptureTargetPresentationOnQueue()
                    } else { advanceCaptureTargetVideoOnQueue() }
                    advanceConnectionVideoOnQueue()
                    publishMirrorStateOnQueue()
                }
            } catch { handleStreamError("Invalid physical-source control state.") }
            return
        case .sourceCatalogue:
            guard !remoteInputConnection, committedTransportGeneration == generation, captureTargets.enabled,
                  header.flags == 0 else { return }
            do {
                let value=try CaptureTargetCatalogue.decode(payload)
                if captureTargets.receiveCatalogue(value, session: captureTargets.session,
                    preservingSuspendedPresentation: captureAvailability.inputBlocked) {
                    if let applied=captureTargets.applied, (value.epoch != applied.epoch || value.state != 1),
                       !(captureAvailability.inputBlocked && value.epoch == applied.epoch && value.currentId == applied.currentId) {
                        abandonCaptureTargetPresentationOnQueue()
                    }
                    advanceCaptureTargetVideoOnQueue()
                    publishMirrorStateOnQueue()
                }
            } catch { handleStreamError("Invalid capture source catalogue.") }
            return
        case .sourceSwitchResult:
            guard !remoteInputConnection, committedTransportGeneration == generation, captureTargets.enabled,
                  header.flags == 0 else { return }
            do {
                let value=try CaptureTargetResult.decode(payload)
                let selection=captureTargets.pending
                let wasAccepted=selection?.accepted == true
                guard captureTargets.receiveResult(value, session: captureTargets.session) else { return }
                if value.status == .accepted {
                    if !wasAccepted {
                        if sourceRollback != nil { retirePendingAdaptiveOnQueue() }
                        retireCaptureTargetDecoderOnQueue()
                        if let selection, let connection = activeControlConnection {
                            scheduleCaptureTargetTerminalWaitOnQueue(selection.request, connection: connection, accepted: true)
                        }
                    }
                } else if let applied=captureTargets.applied {
                    if captureTargets.catalogue?.epoch != applied.epoch || captureTargets.catalogue?.state != 1 {
                        abandonCaptureTargetPresentationOnQueue()
                    } else { advanceCaptureTargetVideoOnQueue();startCaptureTargetRecoveryOnQueue() }
                } else if !restoreCaptureTargetAfterRollbackOnQueue(value, selection: selection) {
                    retireCaptureTargetDecoderOnQueue()
                }
                if captureTargets.pending == nil { sourceRollback=nil }
                if captureTargets.needsCatalogueRefresh { refreshCaptureTargetsOnQueue() }
                publishMirrorStateOnQueue()
                flushDeferredSourceDisplayOnQueue()
            } catch { handleStreamError("Invalid capture source switch result.") }
            return
        case .sourceHello, .sourceSwitchRequest:
            handleStreamError("Invalid capture source control direction.")
            return
        case .mirrorCatalogue:
            guard committedTransportGeneration==generation,mirrorSwitchAdvertised,header.flags==0 else {return}
            do {
                let catalogue=try MirrorMonitorCatalogue.decode(payload)
                guard catalogue.revision>lastMirrorCatalogueRevision,
                      let source=mirrorControl.currentState,source.geometry != nil else {return}
                lastMirrorCatalogueRevision=catalogue.revision
                mirrorCatalogueReceivedAt=captureReadinessNow()
                currentMirrorCatalogue=catalogue
                mirrorCatalogueSource=(source.epoch,source.source)
                publishMirrorStateOnQueue()
            } catch {handleStreamError("Invalid physical monitor list.")}
            return
        case .mirrorAction:
            guard committedTransportGeneration==generation,header.flags==0,
                  mirrorControl.supportsTerminalSwitch else {
                handleStreamError("Invalid physical-source control direction.");return
            }
            guard mirrorTerminalSend != nil else {return}
            do {
                try mirrorControl.receiveTerminalAcknowledgement(session:generation,data:payload)
                advanceMirrorTerminalSwitchOnQueue()
            } catch {
                // An unmatched terminal response is never switch or input authority.
                mirrorControl.cancelTerminalSwitch();mirrorTerminalSend=nil
            }
            publishMirrorStateOnQueue();return
        case .mirrorHello, .mirrorInput, .mirrorSwitchRequest:
            handleStreamError("Invalid physical-source control direction.")
            return
        case .remoteDirectTouch, .iPadPointerV2, .directTouchContact, .pointerInput, .keyboardInput, .textCommit:
            return

        case .videoConfigV2, .videoFailureV1:
            guard awaitingRemoteAVCConfig, header.flags == 0 else {
                handleStreamError("Unexpected video control."); return
            }
            if header.type == .videoFailureV1 {
                guard RemoteAVCConfiguration.validFailure(payload) else {
                    handleStreamError("Invalid video failure."); return
                }
                failRemoteAVCOnQueue()
            } else {
                receiveRemoteAVCConfig(payload, generation: generation)
            }
        case .video:
            if remoteFeatures.offeringAVC {
                resumeLegacyVideoOnQueue()
                scheduleRemoteFeaturesTimeout(generation: generation)
            }
            if remoteFeatures.selectedAVC {
                guard activeVideoCodec == .h264, remoteUdpLane == nil || avcLaneReady, !remoteSecureDesktop.restrictsFeatures,
                      committedTransportGeneration == generation else {
                    recordPhoneVideo("transport", generation: generation)
                    handleStreamError("Unexpected video unit."); return
                }
                // Late TCP media must not open a restart gate in the UDP epoch.
                if remoteUdpLane?.state == .active || remoteUdpLane?.state == .fallbackPending { return }
                switch remoteAVC.admit(payload, flags: header.flags, generation: decoder.currentSessionGeneration,
                                        parked: focusParked) {
                case .reject:
                    recordPhoneVideo("invalid", generation: generation)
                    handleStreamError("Invalid video unit."); return
                case .drop:
                    recordPhoneVideo(focusParked ? "standby" : "codec", generation: generation); return
                case .decode: break
                }
            }
            if targetOnQueue != nil {
                guard targetOnQueue?.stopping == false else { return }
                let first = targetOnQueue?.awaitingIDR == true
                guard committedTransportGeneration == generation,
                      targetOnQueue?.admitPicture(sequence: header.sequence, decoder: decoder.currentSessionGeneration,
                        parameterSetIDR: first && RemoteFeatureNegotiation.isTargetIDR(payload,
                            isIDR: header.flags & WireProtocol.videoFlagIDR != 0,
                            lengthPrefixed: header.flags & WireProtocol.videoFlagLengthPrefixed != 0)) == true else {
                    finishTarget("Unexpected target picture."); return
                }
            }
            guard !remoteTimedVideoLatched else {
                recordPhoneVideo("transport", generation: generation)
                handleStreamError("Plain video arrived after timed video started.")
                return
            }
            receiveWireVideoOnQueue(message, generation: generation)

        case .videoConfiguration:
            guard !remoteFeatures.blocksLegacyMedia else {
                handleStreamError("Unexpected legacy video configuration."); return
            }
            guard committedTransportGeneration == generation,
                  let configuration = VideoConfigurationV1.decode(payload),
                  configuration.generation == generation else {
                handleStreamError("Malformed or stale video configuration.")
                return
            }
            if captureTargets.applied != nil { abandonCaptureTargetPresentationOnQueue() }
            let accepted: Bool
            let errorCode: UInt16
            if !focusParked && configuration.codec == .h264,
               configuration.parameterSets.count == 2,
               configuration.width.isMultiple(of: 2),
               configuration.height.isMultiple(of: 2) {
                remoteUdpLane?.retire(.codec)
                accepted = decoder.configureH264(
                    sps: configuration.parameterSets[0],
                    pps: configuration.parameterSets[1])
                errorCode = accepted ? 0 : 2
            } else {
                accepted = false
                errorCode = 1
            }
            if accepted {
                remoteUdpAVCGeneration = generation
                healthAVC = (configuration.bitrateBps, Double(configuration.fpsNumerator) / Double(configuration.fpsDenominator), 0)
                let replaced = activeVideoCodec != configuration.codec
                activeVideoCodec = configuration.codec
                if classicRemote {
                    if replaced { handleRemoteSettings(.encoderReplaced) }
                    handleRemoteSettings(.available(remoteSettingsAvailability))
                }
                publishRemoteVideoPreference()
                captureTargetH264ParameterSets=configuration.parameterSets
            }
            let ack = VideoConfigurationAckV1(
                generation: configuration.generation,
                accepted: accepted,
                errorCode: errorCode,
                codec: configuration.codec,
                width: accepted ? configuration.width : 0,
                height: accepted ? configuration.height : 0)
            sendWireMessage(
                type: .videoConfigurationAck,
                payload: ack.encode(),
                sequence: header.sequence)

        case .ping:
            sendWireMessage(type: .pong, payload: payload, sequence: header.sequence)

        case .pong:
            guard payload.count == 16 else { return }
            if receiveCastingClipboardPong(payload, flags: header.flags) { return }
            receiveAdaptivePongOnQueue(payload, flags: header.flags, sequence: header.sequence)
            let nonce = payload.withUnsafeBytes {
                $0.loadUnaligned(fromByteOffset: 8, as: UInt64.self).littleEndian
            }
            if remoteInputConnection, generation == connectionGeneration, wireAuthenticatedGeneration == generation,
               let clipboardProbe = remoteFeatures.consumeProbeReply(payload) {
                let pending = remoteFeatures.offeringAVC
                let avcMarkers = RemoteFeatureNegotiation.supportedFlag | RemoteFeatureNegotiation.avcUdpProbe
                if remoteFeatures.avcUdpProbed, header.flags & avcMarkers != avcMarkers {
                    recordDiagnosticLine("[REMOTE_UDP] reason=compatibility_without_capability")
                }
                let audioPreferred = remoteAudioHostID.map {
                    ClientStreamSettingsStore.loadRemoteAudio(hostID: $0, defaults: streamSettingsDefaults)
                } ?? false
                remoteAudio = RemoteAudioSession(preferred: audioPreferred)
                updateRemoteAudioSuspensionOnQueue()
                // PIN pairing confirms the host ID separately from TLS. Resolve it at request time,
                // including when PairingSuccess followed the probe but preceded this pong.
                if capabilities.family == .pad, targetOnQueue == nil, let id = remoteAudioHostID,
                   let fingerprint = verifiedHostFingerprint, trustedCredential?.fingerprint == fingerprint {
                    remoteUdpRequested = remoteUDPPreferred(hostID: id)
                }
                if let request = remoteFeatures.pong(flags: header.flags, now: connectionControlNow(),
                                                     requestRemoteFiles: capabilities.allowsRemoteFiles && targetOnQueue == nil &&
                                                         (capabilities.family == .pad || pairedControlGeneration == generation),
                                                     requestSecureDesktop: remoteSecureDesktopEnabled,
                                                     requestRemoteAudio: audioPreferred,
                                                     requestWake: pairedControlGeneration == generation,
                                                     requestClipboard: clipboardProbe && wantsRemoteClipboard,
                                                     requestRealtimeVideo: remoteUdpRequested && activeTransportKind == .wifi,
                                                     requestShutdown: pairedControlGeneration == generation) {
                    publishRemoteFeatureOptions()
                    remoteAudioRequested = audioPreferred && !pending && targetOnQueue == nil
                    publishRemoteAudioOnQueue()
                    sendWireMessage(type: .remoteFeaturesRequest, payload: request, sequence: 0)
                    scheduleRemoteFeaturesTimeout(generation: generation)
                } else if targetOnQueue != nil {
                    finishTarget("Target selection unavailable.")
                    return
                } else if pending {
                    resumeLegacyVideoOnQueue()
                } else {
                    publishRemoteVideoPreference()
                    if remoteSecureDesktopEnabled { beginAdaptiveProbeOnQueue() }
                }
            }
            if let pending = pendingClientPings[nonce],
               pending.generation == generation,
               generation == connectionGeneration,
               let owner = activeControlConnection,
               pending.connectionID == ObjectIdentifier(owner) {
                pendingClientPings.removeValue(forKey: nonce)
                if pending.purpose == .upload, !remoteFilePacing.acceptsUploadPong(sentAt: pending.sentAt) { return }
                let rttMs = max(
                    0,
                    (ProcessInfo.processInfo.systemUptime - pending.sentAt) * 1_000.0)
                if mayReceiveRemoteFiles {
                    let now = connectionControlNow()
                    if remoteFilePacing.active { _ = remoteFileRate(now: now) }
                    remoteFilePacing.pong(now: now, milliseconds: rttMs)
                    remoteFileIO?.updateRemoteRate(remoteFilePacing)
                }
                if pending.purpose == .upload { return }
                transportTelemetry.recordRtt(durationMs: rttMs)
                qualityRttSeconds = rttMs / 1000
                qualityWindow.recordRtt(us: AdaptiveMediaWindow.us(rttMs / 1000), now: CACurrentMediaTime())
                if pending.purpose == .usbCandidateLiveness,
                   let candidate = pendingUsbCandidate, ownsUsbCandidate(candidate),
                   candidate.livenessNonce == nonce {
                    cancelUsbCandidateArbitration(reason: "incumbent_liveness_pong")
                }
                if pending.purpose == .usbLegacyPcmFreshFence,
                   usbLegacyPcmFreshFenceNonce == nonce,
                   legacyUsbPlaybackEnabledGeneration == generation,
                   isForegroundActive,
                   isCurrentCommittedUsbStreamingSessionOnQueue(generation: generation),
                   committedRealtimeMode == RealtimeTransportMode.legacyTLS {
                    usbLegacyPcmFreshFenceNonce = nil
                    usbLegacyPcmFreshFenceGeneration = nil
                    self.castingAudio?.resumeLegacySessionAfterFreshFence(generation: generation)
                    recordUsbLifecycleDiagnostic(
                        "[USB_PCM_RESUME_FENCE] generation=\(generation) action=released nonce=\(nonce)")
                }
            }

        case .qualityCapabilities, .qualityState, .qualityConfiguration:
            receiveAdaptiveOnQueue(type: header.type, payload: payload, flags: header.flags, sequence: header.sequence)
        case .qualityHello, .qualityPolicySet, .qualityFeedback, .qualityConfigurationAck:
            return
        case .videoFeedback:
            return

        case .audio:
            guard committedTransportGeneration == generation, !remoteSecureDesktop.restrictsFeatures else { return }
            switch ScstAudioPolicy.classify(
                mode: committedRealtimeMode,
                flags: header.flags,
                payloadLength: payload.count
            ) {
            case .opus:
                let audioSequence = UInt16(truncatingIfNeeded: header.sequence)
                let audioTimestamp = header.sequence &* 480
                self.castingAudio?.playOpusData(
                    payload,
                    sequence: audioSequence,
                    timestamp: audioTimestamp,
                    generation: generation)
            case .legacyPCM:
                if activeTransportKind == .usb,
                   isForegroundActive,
                   usbLegacyPcmFreshFenceGeneration == generation {
                    self.castingAudio?.recordLegacyResumeFenceDrop(generation: generation)
                    return
                }
                self.castingAudio?.playPCMData(payload, generation: generation)
            case .reject:
                return
            }

        case .bitrate:
            guard committedTransportGeneration == generation else { return }
            guard payload.count == 8 else {
                handleStreamError("Malformed bitrate payload.")
                return
            }
            let adaptive = payload[0] != 0
            let target = payload.withUnsafeBytes {
                $0.loadUnaligned(fromByteOffset: 4, as: UInt32.self).littleEndian
            }
            transportTelemetry.recordBitrateMbps(Double(target))
            DispatchQueue.main.async {
                self.isAdaptiveBitrate = adaptive
                self.effectiveBitrateMbps = Double(target)
            }

        case .protocolError:
            let reason = String(data: payload, encoding: .utf8) ?? "Protocol error."
            handleStreamError(reason)

        case .authResult:
            handleStreamError("Unexpected authentication response during streaming.")

        case .transportOffer:
            guard role == .primary else { handleStreamError("Unexpected casting negotiation."); return }
            guard committedTransportGeneration != generation else { return }
            guard var offer = TransportOffer.decode(payload) else {
                handleStreamError("Malformed transport offer.")
                return
            }
            clearPendingTransportOffer(
                invalidateNegotiationTimer: pendingTransportOffer != nil)
            let modeAccepted =
                offer.mode == RealtimeTransportMode.legacyTLS ||
                (offer.mode == RealtimeTransportMode.wifiRTP &&
                 activeTransportKind == .wifi) ||
                (offer.mode == RealtimeTransportMode.usbSplitTLS && capabilities.allowsUSB &&
                 activeTransportKind == .usb)
            var accepted =
                modeAccepted &&
                advertisedClientCapabilities.map {
                    ($0.videoCodecs & offer.videoCodec) != 0 &&
                    RealtimeAudioNegotiationPolicy.isOfferCompatible(
                        mode: offer.mode,
                        audioCodec: offer.audioCodec,
                        advertisedModes: $0.modes,
                        advertisedCodecs: $0.audioCodecs)
                } ?? false
            if accepted && offer.mode == RealtimeTransportMode.wifiRTP {
                accepted = wifiMediaReceiver.configure(
                    offer: offer,
                    generation: generation)
                wifiMediaReceiver.setCaptureSuspended(captureAvailability.wireSuspended)
            }
            let status: UInt8 = accepted
                ? TransportReadyStatus.ready
                : TransportReadyStatus.rejected
            if accepted {
                pendingTransportOffer = offer
                if offer.mode == RealtimeTransportMode.wifiRTP {
                    wifiCommitGate.begin(sessionID: offer.sessionID)
                    scheduleLegacyFallback(generation: generation, timeoutMs: WifiTransportTiming.clientProbeTimeoutMs)
                }
                if offer.mode == RealtimeTransportMode.usbSplitTLS {
                    negotiationFallbackToken &+= 1
                    usbSplitCommitGate.begin(sessionID: offer.sessionID)
                    usbLaneServer.start(
                        sessionID: offer.sessionID,
                        secret: offer.usbBindingSecret,
                        connectionGeneration: generation)
                }
            } else {
                offer.zeroSecrets()
            }
            let ready = TransportReady(
                version: 1,
                mode: offer.mode,
                status: status,
                sessionID: offer.sessionID,
                audioCodec: accepted
                    ? offer.audioCodec
                    : AudioCodecCapabilities.none)
            guard let readyPayload = ready.encode() else {
                handleStreamError("Unable to encode transport readiness.")
                return
            }
            sendWireMessage(
                type: .transportReady,
                payload: readyPayload,
                sequence: header.sequence)
            if !accepted &&
                offer.mode == RealtimeTransportMode.wifiRTP {
                commitLegacyTransport(generation: generation)
            }
            if accepted &&
                offer.mode == RealtimeTransportMode.usbSplitTLS {
                scheduleUsbSplitOfferTimeout(
                    generation: generation,
                    sessionID: offer.sessionID)
            }

        case .transportCommit:
            guard role == .primary else { handleStreamError("Unexpected casting negotiation."); return }
            if committedTransportGeneration == generation {
                guard committedRealtimeMode == RealtimeTransportMode.wifiRTP,
                      wifiLegacyFallbackGeneration != generation,
                      let commit = TransportCommit.decode(payload),
                      commit.mode == RealtimeTransportMode.legacyTLS,
                      commit.audioCodec == AudioCodecCapabilities.pcm,
                      commit.sessionID == committedRealtimeSessionID else {
                    handleStreamError(
                        "Invalid committed Wi-Fi fallback transition.")
                    return
                }
                _ = fallbackCommittedWifiToLegacy(generation: generation)
                return
            }
            guard let offer = pendingTransportOffer,
                  let commit = TransportCommit.decode(payload),
                  commit.sessionID == offer.sessionID else {
                handleStreamError("Invalid transport commit.")
                return
            }
            if offer.mode == RealtimeTransportMode.usbSplitTLS {
                committedRealtimeSessionID = offer.sessionID
                let decision = usbSplitCommitGate.resolve(
                    commit,
                    videoLaneBound: usbLaneConnections[.video] != nil,
                    audioLaneBound: usbLaneConnections[.audio] != nil)
                switch decision {
                case .split:
                    if commit.audioCodec == AudioCodecCapabilities.none {
                        usbLaneConnections[.audio]?.cancel()
                        usbLaneConnections.removeValue(forKey: .audio)
                    }
                    usbLaneServer.finalize()
                    clearPendingTransportOffer(abortUsbSplit: false)
                    commitRealtimeTransport(
                        generation: generation,
                        mode: RealtimeTransportMode.usbSplitTLS,
                        audioEnabled:
                            commit.audioCodec ==
                                AudioCodecCapabilities.opus)
                case .legacyFallback:
                    usbLaneServer.abort()
                    usbLaneConnections.values.forEach { $0.cancel() }
                    usbLaneConnections.removeAll()
                    clearPendingTransportOffer(abortUsbSplit: false)
                    commitLegacyTransport(generation: generation)
                case .reject:
                    handleStreamError("Invalid transport commit.")
                }
            } else {
                committedRealtimeSessionID = offer.sessionID
                guard commit.mode == offer.mode,
                      commit.audioCodec == offer.audioCodec else {
                    if offer.mode == RealtimeTransportMode.wifiRTP,
                       commit.mode == RealtimeTransportMode.legacyTLS,
                       commit.audioCodec == AudioCodecCapabilities.pcm,
                       wifiCommitGate.commitLegacyFallback(
                            sessionID: offer.sessionID) {
                        wifiMediaReceiver.clearOffer()
                        clearPendingTransportOffer(abortWifi: false)
                        commitLegacyTransport(generation: generation)
                        return
                    }
                    handleStreamError("Invalid transport commit.")
                    return
                }
                if offer.mode == RealtimeTransportMode.wifiRTP {
                    guard wifiCommitGate.commit(
                        sessionID: offer.sessionID) else {
                        handleStreamError(
                            "Wi-Fi transport commit arrived before probe " +
                            "authentication or after its deadline.")
                        return
                    }
                    wifiMediaReceiver.activate(generation: generation)
                    clearPendingTransportOffer(abortWifi: false)
                } else {
                    clearPendingTransportOffer()
                    if offer.mode == RealtimeTransportMode.legacyTLS {
                        commitLegacyTransport(generation: generation)
                        return
                    }
                }
                commitRealtimeTransport(
                    generation: generation,
                    mode: offer.mode,
                    audioEnabled:
                        offer.audioCodec != AudioCodecCapabilities.none)
            }

        case .remoteFileState, .remoteFilePacket, .remoteFileWindow:
            receiveRemoteFileOnQueue(header, payload: payload)
        case .remoteSecureDesktopState, .remoteSasAvailability:
            receiveRemoteSecureDesktopOnQueue(header, payload: payload)
        case .remoteAudioState, .remoteAudioPacket, .remoteTimedVideo:
            receiveRemoteAudioOnQueue(message, generation: generation)
        case .remoteVideoStandby:
            guard standbyNegotiated else { handleStreamError("Unnegotiated remote feature message."); return }
            guard let reply = RemoteVideoStandbyMessage.decode(payload, flags: header.flags, request: false) else {
                handleStreamError("Malformed standby reply."); return
            }
            let previous = standby.phase
            let acknowledged = standby.resumeAcknowledged
            standby.receive(reply)
            if !acknowledged && standby.resumeAcknowledged { publishFocusStageOnQueue(.acknowledged) }
            if standby.phase != previous || acknowledged != standby.resumeAcknowledged { publishStandbyOnQueue() }
        case .remoteFileControl, .remoteAudioSet, .remoteSecureDesktopRequest:
            handleStreamError("Unnegotiated remote feature message.")
        case .clipboardState, .clipboardOffer, .clipboardOfferResponse, .clipboardChunk,
             .clipboardEnd, .clipboardResult, .clipboardCancel:
            receiveRemoteClipboard(type: header.type, flags: header.flags, payload: payload)
        case .clipboardHello, .clipboardControl, .castingClipboardHello:
            handleStreamError("Invalid remote clipboard direction.")
        case .remoteFeaturesResult:
            let pending = remoteFeatures.blocksLegacyControls
            guard remoteInputConnection, remoteFeatures.result(flags: header.flags, payload: payload,
                                                              now: connectionControlNow()) else {
                // A reply can win the queue race with the deadline timer.
                if remoteFeatures.resultTimedOut {
                    if targetOnQueue != nil { expireTarget(generation) }
                    else {
                        publishRemoteFeatureOptions()
                        resumeLegacyVideoOnQueue()
                        scheduleRemoteFeaturesTimeout(generation: generation)
                    }
                    return
                }
                handleStreamError("Invalid remote feature result."); return
            }
            if targetOnQueue != nil {
                guard targetsNegotiated else { finishTarget("Target selection unavailable."); return }
                publishRemoteInputOnQueue()
                return
            }
            if remoteFeatures.selectedAVC {
                guard pending, targetOnQueue == nil, remoteAudioHostID != nil, activeTransportKind == .wifi,
                      committedTransportGeneration == generation, committedRealtimeMode == RealtimeTransportMode.legacyTLS,
                      remoteUdpLane == nil, !remoteTimedVideoLatched, !remoteSecureDesktop.restrictsFeatures,
                      qualitySession == nil else {
                    handleStreamError("Unexpected video selection."); return
                }
                remoteAVC.deadline = ProcessInfo.processInfo.systemUptime + 9
                sendWireMessage(type: .videoPreferencesV1, payload: RemoteAVCConfiguration.preferences, sequence: 0)
                networkQueue.asyncAfter(deadline: .now() + 9) { [weak self] in
                    guard let self, self.connectionGeneration == generation, self.remoteAVC.deadline != nil else { return }
                    self.handleStreamError("Video configuration timed out.")
                }
            } else if pending {
                resumeLegacyVideoOnQueue()
                scheduleRemoteFeaturesTimeout(generation: generation)
            }
            publishRemoteVideoPreference()
            publishRemoteFeatureOptions()
            publishStandbyOnQueue()
            if focusParked { requestVideoStandbyOnQueue(park: true, generation: generation) }
            beginRemoteClipboard()
            _ = remoteSecureDesktop.begin(accepted: remoteFeatures.accepted, control: false)
            remoteAudioFeaturesReceived = true
            updateRemoteAudioSuspensionOnQueue()
            sendRemoteAudioOnQueue(remoteAudio.negotiate(granted: mayReceiveRemoteAudio))
            publishRemoteAudioOnQueue()
            publishRemoteSecureDesktopOnQueue()
            requestSecureControlIfEligibleOnQueue()
            if remoteSecureDesktopEnabled { beginAdaptiveProbeOnQueue() }
            remoteMonitors.begin(session: UUID(), acceptedFeatures: remoteFeatures.accepted)
            if mayReceiveRemoteFiles { remoteFileAccess = RemoteFileAccess() }
            remoteMonitorAdmission = nil
            publishRemoteInputOnQueue()
            requestRemoteCatalogueOnQueue()
        case .wakeInfo:
            guard remoteInputConnection, pairedControlGeneration == generation, wakeInfoGeneration != generation,
                  remoteFeatures.accepted & RemoteWakeInfo.feature != 0, header.flags == 0,
                  let pin = verifiedHostFingerprint, trustedHostCleanup[pin] == nil,
                  let credential = trustedCredentialStore.load(fingerprint: pin),
                  credential.sessionID == trustedCredential?.sessionID else { return }
            wakeInfoGeneration = generation
            RemoteWakeStore().save(payload, for: credential)
        case .wakeRequest, .wakeReply:
            return
        case .remoteInputContext:
            if targetOnQueue != nil {
                receiveTargetContext(header, payload: payload)
                return
            }
            if remoteFeatures.selectedAVC {
                guard header.flags == 0, let context = RemoteInputContextCommand.decode(payload),
                      remoteAVC.bind(context) else {
                    remoteFeatures.invalidateInput()
                    publishRemoteInputOnQueue()
                    handleStreamError("Reconnecting after Windows desktop change.")
                    return
                }
            }
            let previousVideoEpoch = remoteFeatures.videoDesktopEpoch
            let previousDesktopEpoch = remoteFeatures.context?.desktopEpoch
            guard remoteInputConnection, remoteFeatures.receiveContext(flags: header.flags, payload: payload) else {
                handleStreamError("Invalid remote input context."); return
            }
            if !remoteUdpAuthorized || previousVideoEpoch != remoteFeatures.videoDesktopEpoch {
                remoteUdpLane?.retire(.context)
            }
            if let previousDesktopEpoch, previousDesktopEpoch != remoteFeatures.context?.desktopEpoch { healthPause = true }
            if remoteTimedVideoLatched, let previousDesktopEpoch, previousDesktopEpoch != remoteFeatures.context?.desktopEpoch {
                recoverRemoteTimedVideoOnQueue()
            }
            if let context = remoteFeatures.context,
               remoteFileAccess?.desktopRequiresRevocation(context) == true {
                revokeRemoteFilesOnQueue()
            }
            let previous = remoteSecureDesktop.desktop
            let receivedContext = remoteFeatures.context
            if remoteSecureDesktop.supported, let context = remoteFeatures.context,
               let desktop = RemoteSecureDesktopProtocol.Desktop(rawValue: context.desktop) {
                secureRetries.observe(desktop)
                if automaticSecureRetry != nil, desktop != .winlogon { cancelPendingControlOnQueue() }
                let change = remoteSecureDesktop.observeDesktop(desktop, adaptiveOwner: hasAdaptiveDesktopOwner,
                                                               timedVideo: remoteTimedVideoLatched)
                if change != .unchanged {
                    fenceRemoteSecureDesktopOnQueue(change, previous: previous, context: context)
                    return
                }
                if !remoteSecureDesktop.allowsScanAndPointer { remoteFeatures.invalidateInput() }
                else if remoteSecureDesktop.hasPresentedBarrier { remoteFeatures.keyframeArrived() }
            }
            refreshRemoteUdpOnQueue()
            recordPhoneDesktop(from: previous, context: receivedContext, changed: false)
            publishRemoteInputOnQueue()
        case .remoteMonitorCatalogue:
            guard remoteInputConnection, remoteMonitors.enabled, remoteFeatures.accepted & 7 == 7,
                  header.flags == 0, let catalogue = RemoteMonitorCatalogueCommand.decode(payload) else {
                handleStreamError("Invalid remote monitor catalogue."); return
            }
            remoteMonitors.receiveCatalogue(catalogue, session: remoteMonitors.session)
            publishRemoteMonitorsOnQueue()
        case .remoteMonitorSelectResult:
            guard remoteInputConnection, remoteMonitors.enabled, remoteFeatures.accepted & 7 == 7,
                  header.flags == 0, let result = RemoteMonitorSelectResultCommand.decode(payload) else {
                handleStreamError("Invalid remote monitor selection result."); return
            }
            if remoteMonitors.receiveResult(result, session: remoteMonitors.session) {
                if remoteTimedVideoLatched, result.status == 0 { recoverRemoteTimedVideoOnQueue() }
                publishRemoteMonitorsOnQueue()
                if remoteMonitors.needsCatalogueRefresh { requestRemoteCatalogueOnQueue() }
            }
        case .remoteMonitorCatalogueRequest, .remoteMonitorSelectRequest:
            handleStreamError("Unexpected client-direction remote monitor command.")
        case .remoteFeaturesRequest, .remoteScanKey, .remotePointer, .remoteInputReset, .remoteCommittedText:
            handleStreamError("Unexpected client-direction remote input.")
        case .remoteCommandResult:
            guard remoteInputConnection, header.flags == 0,
                  let failure = RemoteHostCommand.failure(payload, features: remoteFeatures.accepted) else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.connectionGenerationClock.current == generation else { return }
                self.commandFailure = CommandFailure(generation: generation, title: failure.title, message: failure.message)
            }
        case .sessionInfo:
            return
        case .remoteUdpLane:
            receiveRemoteUdpControlOnQueue(payload, flags: header.flags, generation: generation)
        case .remoteCommand, .sessionInfoRequest:
            handleStreamError("Unexpected client-direction remote command.")
        case .targetOffer, .targetState:
            guard targetsNegotiated,
                  let packet = RemoteTargetProtocol.decode(header.type, payload, fromClient: false, flags: header.flags)
            else { handleStreamError("Unexpected target message."); return }
            receiveTarget(packet)
        case .targetHello, .targetStart, .targetCancel, .targetPresented:
            handleStreamError("Unexpected client-direction target message.")
        case .videoPreferencesV1, .videoConfigAckV2, .clientCapabilities, .transportReady, .usbLaneBind,
             .usbLaneBindResult, .videoConfigurationAck,
             .displayConfigurationRequest, .clientHello,
             .pairingRequired, .trustedDeviceChallenge,
             .trustedDeviceProof, .settingsGet, .settingsUpdate,
             .forgetDevice, .castingStop:
            handleStreamError("Unexpected client-direction negotiation message.")
        }
    }


    private var remoteUdpTimedNegotiated: Bool {
        remoteFeatures.accepted & RemoteFeatureNegotiation.realtimeTimedVideo != 0
    }

    private var remoteUdpNow: TimeInterval {
        #if targetEnvironment(simulator)
        if let time = remoteUdpTimeForTesting { return time }
        #endif
        return ProcessInfo.processInfo.systemUptime
    }

    // The PC can stop control and keep sending pictures, so a paused input context does not count.
    private var remoteVideoVisible: Bool {
        !remoteBackgrounded && !focusParked && !standby.dropsVideo && !remoteSecureDesktop.covered
    }

    // A resumed capture needs its first picture to clear the input block.
    private var remoteVideoDue: Bool { remoteVideoVisible && !captureAvailability.inputBlocked }

    private var avcLaneReady: Bool {
        remoteFeatures.selectedAVCUDP && activeVideoCodec == .h264 && remoteAVC.hasStartedTLSVideo
    }

    private var remoteUdpAuthorized: Bool {
        remoteUdpRequested && remoteInputConnection && activeTransportKind == .wifi &&
            remoteFeatures.accepted & RemoteFeatureNegotiation.realtimeVideo != 0 &&
            remoteFeatures.videoDesktopEpoch != nil &&
            !remoteSecureDesktop.restrictsFeatures && (!remoteTimedVideoLatched || remoteUdpTimedNegotiated) &&
            remoteUdpAVCGeneration != connectionGeneration &&
            (!remoteFeatures.selectedAVC || (avcLaneReady && remoteAVC.verifiedTLSRestart)) &&
            committedTransportGeneration == connectionGeneration && committedRealtimeMode == RealtimeTransportMode.legacyTLS &&
            remoteVideoDue && standby.phase == .idle
    }

    private var deferredAVCRetryAllowed: Bool {
        avcLaneReady && remoteUdpAuthorized && wireAuthenticatedGeneration == connectionGeneration &&
            targetOnQueue == nil && remoteFeatures.context != nil &&
            (capabilities.family != .pad || remoteUDPPreferred(hostID: remoteAudioHostID))
    }

    private func acceptDeferredAVCRetryOnQueue() {
        guard let deferred = deferredAVCOffer, deferred.scheduled, !deferred.queued, deferredAVCRetryAllowed,
              let reply = RemoteUdpProtocol.Control(.retryAccepted) else { return }
        // Enqueue can synchronously enter the writer. Only writer admission consumes the grant.
        deferredAVCOffer?.queued = true
        if !postRemoteUdpOnQueue(reply.encode(header: deferred.header), generation: connectionGeneration,
                                 deferredHeader: deferred.header) {
            deferredAVCOffer?.queued = false
        }
    }

    private func receiveRemoteUdpControlOnQueue(_ payload: Data, flags: UInt16, generation: UInt64) {
        guard flags == 0, generation == connectionGeneration, wireAuthenticatedGeneration == generation,
              remoteUdpRequested, remoteInputConnection, activeTransportKind == .wifi,
              remoteFeatures.accepted & RemoteFeatureNegotiation.realtimeVideo != 0 else {
            if payload.count == 128 {
                if flags != 0 { recordPhoneOffer("flags", generation: generation) }
                else if generation != connectionGeneration || wireAuthenticatedGeneration != generation {
                    recordPhoneOffer("generation", generation: generation)
                } else { recordPhoneOffer("negotiation", generation: generation) }
            }
            return
        }
        // The host schedules a retry once. Parked AVC keeps it, but parking clears
        // verifiedTLSRestart, so the grant waits for the first restart after resume.
        guard payload.count == 128 else {
            if let deferred = deferredAVCOffer,
               RemoteUdpProtocol.Control(payload, header: deferred.header)?.opcode == .retryScheduled {
                deferredAVCOffer?.scheduled = true
                acceptDeferredAVCRetryOnQueue()
                return
            }
            if let lane = remoteUdpLane {
                let pending = lane.retryPending
                // The host schedules once, also while the app is inactive or input is paused.
                // The lane accepts that schedule only after its own authorization returns.
                lane.control(payload, mayRetry: deferredAVCOffer == nil && remoteUdpAttempts.mayRetry(after: lane))
                if pending != lane.retryPending { publishRemoteVideoPreference() }
                monitorRemoteUdpOnQueue(lane, generation: generation)
            }
            return
        }
        guard var offer = RemoteUdpProtocol.Offer(payload) else {
            recordPhoneOffer("invalid", generation: generation); return
        }
        defer { offer.eraseSecrets() }
        let current = offer.contextToken != 0 && offer.contextToken == remoteFeatures.context?.token
        // A crossed offer must not replace the retiring lane or consume a retry.
        if remoteFeatures.selectedAVC && !remoteAVC.verifiedTLSRestart {
            // The public header identifies a retry. The fresh offer must pass its own token check.
            let header = offer.header
            if remoteUdpAttempts.canDefer(offer, previous: remoteUdpLane), deferredAVCOffer?.header != header {
                deferredAVCOffer = (header, false, false)
            }
            recordPhoneOffer("context", generation: generation)
            return
        }
        let path = connection?.currentPath
        var remote = path?.remoteEndpoint
        #if targetEnvironment(simulator)
        if let override = remoteUdpPeerForTesting { remote = override }
        #endif
        var peer: NWEndpoint?
        if case let .hostPort(host, _)? = remote, let port = NWEndpoint.Port(rawValue: offer.hostPort) {
            switch host {
            case .ipv4, .ipv6: peer = .hostPort(host: host, port: port)
            default: break
            }
        }
        let enabled = capabilities.family != .pad || remoteUDPPreferred(hostID: remoteAudioHostID)
        let ready = current && remoteUdpAuthorized && peer != nil
        if !ready {
            let reason: StaticString
            if remoteBackgrounded { reason = "foreground" }
            else if remoteFeatures.videoDesktopEpoch == nil { reason = "context" }
            else if remoteSecureDesktop.restrictsFeatures { reason = "desktop" }
            else if (remoteTimedVideoLatched && !remoteUdpTimedNegotiated) || remoteUdpAVCGeneration == connectionGeneration {
                reason = "negotiation"
            } else if committedTransportGeneration != connectionGeneration { reason = "generation" }
            else if committedRealtimeMode != RealtimeTransportMode.legacyTLS { reason = "transport" }
            else if !remoteUdpAuthorized { reason = "standby" }
            else { reason = current ? "route" : "context" }
            recordPhoneOffer(reason, generation: generation)
            guard capabilities.family == .pad else { return }
        }
        // The authenticated connection scopes the attempt history. Both GUIDs may
        // change on every offer. A crossed Off changes activation, never identity.
        guard remoteUdpAttempts.admit(payload, offer: offer, previous: remoteUdpLane) else {
            recordPhoneOffer("budget", generation: generation); return
        }
        deferredAVCOffer = nil
        var socket: RemoteUdpTransport?
        if ready && enabled {
            recordPhoneOffer("admitted", generation: generation)
            #if targetEnvironment(simulator)
            socket = remoteUdpSocketForTesting
            #endif
            if socket == nil { socket = RemoteUdpSocket(callbacks: networkQueue) }
        }
        let videoEpoch = remoteFeatures.videoDesktopEpoch
        let acceptedFeatures = remoteFeatures.accepted
        let authorized = { [weak self] in
            guard let self else { return false }
            return self.connectionGeneration == generation && self.wireAuthenticatedGeneration == generation &&
                self.remoteFeatures.accepted == acceptedFeatures && self.remoteFeatures.videoDesktopEpoch == videoEpoch &&
                self.remoteUdpAuthorized
        }
        let retryAuthorized: (() -> Bool)?
        if capabilities.family == .pad {
            retryAuthorized = { [weak self] in
                guard let self else { return false }
                return self.connectionGeneration == generation && self.wireAuthenticatedGeneration == generation &&
                    self.remoteFeatures.context != nil && self.remoteUdpAuthorized
            }
        } else {
            retryAuthorized = nil
        }
        let lane = RemoteUdpLane(offer: offer, peer: socket == nil ? nil : peer, transport: socket,
            requiresCaptureTime: remoteUdpTimedNegotiated, avc: avcLaneReady ? remoteAVC.configuration : nil, clock: { [weak self] in
                self?.remoteUdpNow ?? ProcessInfo.processInfo.systemUptime
            }, authorized: authorized, retryAuthorized: retryAuthorized, post: { [weak self] bytes in
                guard let self, self.connectionGeneration == generation else { return false }
                return self.postRemoteUdpOnQueue(bytes, generation: generation)
            }, deliver: { [weak self] unit in
                guard let self, self.connectionGeneration == generation,
                      self.wireAuthenticatedGeneration == generation, self.committedTransportGeneration == generation,
                      self.remoteUdpLane?.state == .active else { return }
                guard authorized() else {
                    self.remoteUdpLane?.retire(.context)
                    return
                }
                self.receiveRemoteUdpVideoOnQueue(unit, generation: generation)
            }, report: { [weak self] state, reason, counters in
                guard let self, self.connectionGeneration == generation else { return }
                self.journal(.udpLane(state, reason))
                self.recordDiagnosticLine(counters + " state=\(state.rawValue) reason=\(reason.rawValue)")
                if reason == .codec && self.remoteFeatures.selectedAVC {
                    self.handleStreamError("Invalid video unit.")
                    return
                }
                if reason != .disconnect { self.publishRemoteVideoPreference() }
                if state == .active || (state == .fallback && reason != .disconnect) {
                    self.healthPause = true
                    self.resetRemoteUdpDecoderOnQueue(reason: reason)
                }
            })
        retireHealthLane()
        remoteUdpLane = lane
        remoteUdpInterface = path?.availableInterfaces.first
        remoteUdpTimer?.cancel()
        remoteUdpTimer = nil
        // An offer can cross Off. Keep its identity and budget, never start its socket.
        if !enabled {
            lane.setPreferred(false)
        } else if !ready {
            lane.retire(.context)
        } else {
            lane.start()
        }
        monitorRemoteUdpOnQueue(lane, generation: generation)
    }

    private func tickRemoteUdpOnQueue(_ lane: RemoteUdpLane) {
        let pending = lane.retryPending
        lane.tick()
        if pending != lane.retryPending { publishRemoteVideoPreference() }
        requestRemoteUdpRecoveryIfDue(lane)
    }

    private func requestRemoteUdpRecoveryIfDue(_ lane: RemoteUdpLane) {
        guard lane.recoveryDue, queuedRemoteRecovery == nil, controlChannelWriter.canEnqueueReliable,
              remoteVideoDue else { return }
        if !phoneRecoveryDue(at: remoteUdpNow) { return }
        sendVideoFeedback(udpRecovery: true)
    }

    private func refreshRemoteUdpOnQueue() {
        if !remoteVideoDue, let queuedRemoteRecovery {
            controlChannelWriter.discardPending { $0 == queuedRemoteRecovery }
            if self.queuedRemoteRecovery == nil { remoteRecoveryPending = true }
        }
        if remoteVideoDue, remoteRecoveryPending, !remoteFeatures.selectedAVC || remoteAVC.verifiedTLSRestart {
            sendVideoFeedback()
        }
        acceptDeferredAVCRetryOnQueue()
        guard let lane = remoteUdpLane else { return }
        if !remoteVideoDue { lane.retire(.context) }
        monitorRemoteUdpOnQueue(lane, generation: connectionGeneration)
    }

    private func monitorRemoteUdpOnQueue(_ lane: RemoteUdpLane, generation: UInt64) {
        let fast = remoteVideoDue && lane.needsTimer && !lane.waitingOnlyForPreference
        let needed = fast || lane.needsControlTimer
        if remoteUdpTimer != nil, needed, fast == remoteUdpFastTimer { return }
        remoteUdpTimer?.cancel()
        remoteUdpTimer = nil
        guard needed else { return }
        remoteUdpFastTimer = fast
        let timer = DispatchSource.makeTimerSource(queue: networkQueue)
        remoteUdpTimer = timer
        var nextDiagnostic = ProcessInfo.processInfo.systemUptime + 10
        var first = fast ? DispatchTime.now() : DispatchTime.now() + 1
        #if targetEnvironment(simulator)
        if manualUdpTicksForTesting { first = .distantFuture }
        #endif
        timer.schedule(deadline: first, repeating: fast ? .milliseconds(10) : .seconds(1))
        timer.setEventHandler { [weak self, weak lane] in
            guard let self, let lane, self.connectionGeneration == generation, self.remoteUdpLane === lane else { return }
            self.tickRemoteUdpOnQueue(lane)
            self.monitorRemoteUdpOnQueue(lane, generation: generation)
            if lane.state == .active {
                let now = ProcessInfo.processInfo.systemUptime
                if now >= nextDiagnostic {
                    self.recordDiagnosticLine(lane.diagnostic)
                    nextDiagnostic = now + 10
                }
            }
        }
        timer.resume()
    }

    private func postRemoteUdpOnQueue(_ payload: Data, generation: UInt64, deferredHeader: Data? = nil) -> Bool {
        let lane = deferredHeader == nil ? remoteUdpLane : nil
        guard remoteUdpWrites < 8, wireAuthenticatedGeneration == generation,
              lane != nil || deferredHeader != nil else { return false }
        let feedback = payload[1] == RemoteUdpProtocol.Opcode.window.rawValue || payload[1] == RemoteUdpProtocol.Opcode.ready.rawValue
        guard !feedback || !remoteUdpFeedbackPending else { return false }
        let message = wirePacket(type: .remoteUdpLane, payload: payload, sequence: 0, flags: 0)
        let accepted = controlChannelWriter.enqueue(message, notifyDiscard: true) { [weak self, weak lane] error in
            guard let self, self.connectionGeneration == generation else { return }
            self.remoteUdpWrites -= 1
            if feedback { self.remoteUdpFeedbackPending = false }
            if let deferredHeader, self.deferredAVCOffer?.header == deferredHeader {
                self.deferredAVCOffer?.queued = false
            }
            if let lane, self.remoteUdpLane === lane {
                let failed = lane.preferenceFailed
                lane.writeCompleted(payload, failed: error != nil)
                if failed != lane.preferenceFailed { self.publishRemoteVideoPreference() }
                if payload[1] == RemoteUdpProtocol.Opcode.preference.rawValue, error == nil {
                    self.tickRemoteUdpOnQueue(lane)
                }
                self.monitorRemoteUdpOnQueue(lane, generation: generation)
            }
        }
        if accepted {
            remoteUdpWrites += 1
            if feedback { remoteUdpFeedbackPending = true }
        }
        return accepted
    }

    private func resetRemoteUdpDecoderOnQueue(reason: RemoteUdpLane.Reason) {
        // TCP fragments and queued presentation times belong to the previous video epoch.
        resetRemoteTimedVideoOnQueue()
        // A queued Metal completion from the previous epoch must not acknowledge a new frame.
        guard nextMirrorDecoder < UInt64.max else { handleStreamError("Decoder identity exhausted."); return }
        let previous = decoder.currentSessionGeneration
        nextMirrorDecoder += 1
        let successor = nextMirrorDecoder
        mirrorDecoderLock.lock()
        secureDecoderOwner = nil
        remoteUdpDecoderOwner = (connectionGeneration, successor)
        if connectionDecoder?.decoder == previous { connectionDecoder?.decoder = successor }
        if mirrorDecoderOwner?.decoder == previous { mirrorDecoderOwner?.decoder = successor }
        if captureTargetDecoderOwner?.decoder == previous { captureTargetDecoderOwner?.decoder = successor }
        mirrorDecoderLock.unlock()
        if focusDecoder == previous { focusDecoder = successor }
        resetConnectionVideoOnQueue()
        captureTargetVideo.reset()
        decoder.fenceCaptureContinuation(requiringAuthorization: false)
        decoder.invalidate(waitForCompletion: false)
        decoder.beginSession(generation: successor)
        // invalidate resets VT to HEVC. Keep the acknowledged AVC sets on both
        // cutover and fallback, and require presentation in the successor epoch.
        if remoteFeatures.selectedAVC {
            let laneChange = reason != .background && reason != .standby && reason != .desktop && reason != .context
            remoteFeatures.parkAVC(laneChange: laneChange)
            if remoteFeatures.replacingAVCDecoder {
                controlChannelWriter.discardPending { self.isNewRemoteV2InputPacket($0) }
            }
            publishRemoteInputOnQueue(contextChanged: false)
            guard let config = remoteAVC.configuration,
                  decoder.configureH264(sps: config.sps, pps: config.pps) else {
                failRemoteAVCOnQueue()
                return
            }
        }
    }

    private func receiveRemoteUdpVideoOnQueue(_ unit: RemoteUdpHevcReceiver.AccessUnit, generation: UInt64) {
        if remoteFeatures.selectedAVC {
            guard avcLaneReady else { return }
            switch remoteAVC.admitValidated(restart: unit.isIDR, generation: decoder.currentSessionGeneration,
                                             parked: focusParked) {
            case .reject: handleStreamError("Invalid video unit."); return
            case .drop: return
            case .decode: break
            }
        }
        remoteUdpLastSequence &+= 1
        let flags = WireProtocol.videoFlagLengthPrefixed | (unit.isIDR ? WireProtocol.videoFlagIDR : 0)
        let header = WireHeader(type: .video, flags: flags, payloadLength: unit.bytes.count, sequence: remoteUdpLastSequence)
        let message = WireMessage(header: header, payload: unit.bytes, firstByteAt: CACurrentMediaTime() - unit.latency)
        receiveSessionVideoOnQueue(message, generation: generation, timedCaptureUs: unit.captureUs)
    }

    private func receiveWireVideoOnQueue(_ message: WireMessage, generation: UInt64, timedCaptureUs: UInt64? = nil) {
        guard committedTransportGeneration == generation else { recordPhoneVideo("generation", generation: generation); return }
        if remoteInputConnection {
            if let lane = remoteUdpLane {
                if !remoteVideoVisible && lane.state == .waitingForIDR && !remoteSecureDesktop.expectsIDR {
                    recordPhoneVideo(remoteSecureDesktop.covered ? "covered" : "standby", generation: generation)
                    return
                }
                let recovering = lane.state == .waitingForIDR
                guard lane.admitTCP(message.payload, flags: message.header.flags, codec: activeVideoCodec) else {
                    recordPhoneVideo("transport", generation: generation); return
                }
                if recovering { publishRemoteVideoPreference() }
                // A TLS restart can also unblock a retry scheduled for an aborted AVC probe.
                if lane.state == .tcpLocked || (lane.state == .aborted && remoteFeatures.selectedAVC &&
                    message.header.flags & WireProtocol.videoFlagIDR != 0) {
                    monitorRemoteUdpOnQueue(lane, generation: generation)
                }
            }
            // A schedule can precede the TLS restart or encounter a full control writer.
            acceptDeferredAVCRetryOnQueue()
            remoteUdpLastSequence = message.header.sequence
        }
        receiveSessionVideoOnQueue(message, generation: generation, timedCaptureUs: timedCaptureUs)
    }

    private func receiveSessionVideoOnQueue(_ message: WireMessage, generation: UInt64, timedCaptureUs: UInt64? = nil) {
        let header = message.header, payload = message.payload
        if committedRealtimeMode == RealtimeTransportMode.wifiRTP {
            // A legacy payload cannot authorize its own transition. The
            // exact host commit must arrive first on authenticated TLS.
            recordPhoneVideo("transport", generation: generation)
            return
        }
        let isIDR = header.flags & WireProtocol.videoFlagIDR != 0
        let lengthPrefixed = header.flags & WireProtocol.videoFlagLengthPrefixed != 0
        if timedCaptureUs != nil && remoteTimedVideoNeedsIDR {
            guard isIDR, RemoteSecureDesktopState.hasIDR(payload, lengthPrefixed: lengthPrefixed) else {
                recordPhoneVideo("needsIDR", generation: generation); return
            }
            remoteTimedVideoNeedsIDR = false
        }
        if remoteSecureDesktop.desktop == .winlogon, remoteSecureDesktop.control, !remoteSecureDesktopEnabled {
            disableSecureControlOnQueue()
        }
        if standby.phase != .idle || focusParked {
            if (standby.dropsVideo || focusParked) && remoteSecureDesktop.expectsIDR {
                recordPhoneVideo("standby", generation: generation)
                // Drain an in-flight DS7 atomic pair without installing or presenting it.
                let verified = isIDR && RemoteSecureDesktopState.hasIDR(payload, lengthPrefixed: lengthPrefixed)
                let decoderGeneration = decoder.currentSessionGeneration
                switch remoteSecureDesktop.admit(sequence: header.sequence, isIDR: verified, decoder: decoderGeneration) {
                case .invalid:
                    handleStreamError("Invalid secure desktop first picture.")
                case .barrier:
                    // No drawable exists in standby. Offer a fresh pair when the slot is selected again.
                    _ = remoteSecureDesktop.expirePresentation(sequence: header.sequence, decoder: decoderGeneration)
                    publishRemoteSecureDesktopOnQueue()
                case .drop, .pass: break
                }
                return
            }
            guard !focusParked else { recordPhoneVideo("standby", generation: generation); return }
            let fresh = !standby.dropsVideo && RemoteStandbyClient.isResumePicture(payload, isIDR: isIDR,
                                                                                   lengthPrefixed: lengthPrefixed)
            guard standby.admitVideo(parameterSetIDR: fresh) else { recordPhoneVideo("standby", generation: generation); return }
            publishStandbyOnQueue()
        }
        if isIDR, remoteInputConnection {
            remoteRecoveryPending = false
            if let queuedRemoteRecovery {
                controlChannelWriter.discardPending { $0 == queuedRemoteRecovery }
                self.queuedRemoteRecovery = nil
            }
            if classicRemote { phoneIDRArrivedOnQueue() }
        }
        if isIDR, focusMediaBinding != nil, !focusSawIDR {
            focusSawIDR = true
            publishFocusStageOnQueue(.receivedIDR)
        }
        #if targetEnvironment(simulator)
        let receivedAt = connectionVideoReceivedAtForTesting ?? CACurrentMediaTime()
        #else
        let receivedAt = CACurrentMediaTime()
        #endif
        if remoteSecureDesktop.supported {
            let decoderGeneration = decoder.currentSessionGeneration
            let verifiedIDR = isIDR && (!remoteSecureDesktop.expectsIDR ||
                RemoteSecureDesktopState.hasIDR(payload, lengthPrefixed: lengthPrefixed))
            switch remoteSecureDesktop.admit(sequence: header.sequence, isIDR: verifiedIDR, decoder: decoderGeneration) {
            case .invalid:
                recordPhoneVideo("invalidIDR", generation: generation)
                handleStreamError("Invalid secure desktop first picture."); return
            case .drop:
                recordPhoneVideo(remoteSecureDesktop.covered ? "covered" : "needsIDR", generation: generation)
                return
            case .barrier:
                recordPhoneVideo("barrierIDR", generation: generation)
                let presentation = SecurePresentation(revision: remoteSecureDesktop.revision, sequence: header.sequence,
                                                      decoder: decoderGeneration, started: CACurrentMediaTime(), connection: generation)
                submitSecureIDROnQueue(presentation, idr: (payload, lengthPrefixed), receivedAt: receivedAt)
                return
            case .pass:
                if qualityProbe.phase == .idle { beginAdaptiveProbeOnQueue() }
            }
        }
        if mayReceiveRemoteFiles { remoteFilePacing.received(bytes: payload.count) }
        let qualityReceivedAt = adaptiveNow()
        if qualitySession?.usesOrderedVideo == true, qualitySession?.current != nil {
            if castingAdaptiveRoute?.usesOrderedVideo == true, captureAvailability.wireSuspended {
                recordPhoneVideo("suspended", generation: generation)
                qualityWindow.drop(3)
                return
            }
            guard admitOrderedAdaptiveVideoOnQueue(payload, sequence: header.sequence, isIDR: isIDR,
                                                  lengthPrefixed: lengthPrefixed) else {
                recordPhoneVideo("adaptive", generation: generation); return
            }
        }
        guard adaptiveIncomingOnQueue(payload, sequence: header.sequence, isIDR: isIDR,
            receivedAt: qualityReceivedAt, receiveUs: AdaptiveMediaWindow.us(receivedAt-message.firstByteAt)) else {
            recordPhoneVideo("adaptive", generation: generation); return
        }
        captureAvailability.noteFrameReceived(sequence: header.sequence)
        if consumeConnectionVideoOnQueue(payload, sequence: header.sequence,
            isIDR: header.flags & WireProtocol.videoFlagIDR != 0,
            lengthPrefixed: header.flags & WireProtocol.videoFlagLengthPrefixed != 0,
            receivedAt: receivedAt, domain: .scst) { recordPhoneVideo("handoff", generation: generation); return }
        if !captureTargetOwnsPresentation {
            guard mirrorControl.permitsVideoSequence(header.sequence) else { recordPhoneVideo("sequence", generation: generation); return }
        }
        recordPhoneVideo("admitted", generation: generation)
        if remoteInputConnection, !remoteFeatures.selectedAVC, header.flags & WireProtocol.videoFlagIDR != 0, !remoteFeatures.inputReady {
            remoteFeatures.keyframeArrived()
            publishRemoteInputOnQueue(contextChanged: false)
        }
        let receiveDurationMs = max(0, (receivedAt - message.firstByteAt) * 1_000.0)
        recordVideoPayloadReceived(payload.count, sequence: header.sequence)
        bytesReceived &+= UInt64(payload.count)
        transportTelemetry.recordPayloadReceived(
            sequence: header.sequence,
            receiveDurationMs: receiveDurationMs,
            receivedAt: receivedAt,
            payloadBytes: payload.count,
            isIDR: (header.flags & WireProtocol.videoFlagIDR) != 0,
            timedCaptureUs: timedCaptureUs,
            generation: generation,
            transportKind: activeTransportKind == .usb
                ? StreamingTransportKind.usbTypeC.rawValue
                : StreamingTransportKind.wifi.rawValue)
        if consumeCaptureTargetVideoOnQueue(payload, sequence: header.sequence,
            isIDR: header.flags & WireProtocol.videoFlagIDR != 0,
            lengthPrefixed: header.flags & WireProtocol.videoFlagLengthPrefixed != 0,
            receivedAt: receivedAt) { return }
        guard admitCaptureContinuationOnQueue(sequence: header.sequence, decoder: decoder.currentSessionGeneration,
            isIDR: header.flags & WireProtocol.videoFlagIDR != 0) else { return }
        if remoteFeatures.selectedAVC {
            if isIDR { handleRemoteSettings(.picture) }
            remoteFeatures.noteAVCSubmission(sequence: header.sequence, decoder: decoder.currentSessionGeneration,
                                             restart: isIDR)
        }
        if let timedCaptureUs {
            remoteVideoTiming.record(sequence: header.sequence, generation: decoder.currentSessionGeneration,
                                     captureUs: timedCaptureUs, receivedAt: receivedAt)
        }
        #if targetEnvironment(simulator)
        if let decode = captureTargetDecodeForTesting, remoteInputConnection || castingAdaptiveRoute?.usesOrderedVideo == true {
            decode(payload, header.sequence, decoder.currentSessionGeneration)
            return
        }
        #endif
        decoder.processInputData(
            payload,
            sequence: header.sequence,
            isIDR: (header.flags & WireProtocol.videoFlagIDR) != 0,
            isLengthPrefixed:
                (header.flags & WireProtocol.videoFlagLengthPrefixed) != 0,
            receivedAt: receivedAt,
            phoneCodec: classicRemote ? activeVideoCodec : nil)
    }

    private var activeTransportKind: ActiveTransportKind {
        committedConnectionRoute == .usb || committedConnectionRoute == .unknown && usbListenerExplicitlyStarted ? .usb : .wifi
    }

    private func isCurrentCommittedUsbStreamingSessionOnQueue(
        generation: UInt64? = nil
    ) -> Bool {
        dispatchPrecondition(condition: .onQueue(networkQueue))
        guard activeTransportKind == .usb,
              transportState == .streaming,
              let usbConnection = usbScdpConnection,
              connection === usbConnection,
              wireAuthenticatedGeneration == connectionGeneration,
              committedTransportGeneration == connectionGeneration else {
            return false
        }
        if let generation {
            return generation == connectionGeneration
        }
        return true
    }

    private func isCurrentCommittedWifiRtpStreamingSessionOnQueue(
        generation: UInt64? = nil
    ) -> Bool {
        dispatchPrecondition(condition: .onQueue(networkQueue))
        guard activeTransportKind == .wifi,
              !usbListenerExplicitlyStarted,
              connection != nil,
              transportState == .streaming,
              wireAuthenticatedGeneration == connectionGeneration,
              committedTransportGeneration == connectionGeneration,
              committedRealtimeMode == RealtimeTransportMode.wifiRTP else {
            return false
        }
        if let generation {
            return generation == connectionGeneration
        }
        return true
    }

    private func recordWifiLifecycleDiagnostic(_ details: String) {
        let line = "[IPAD][WIFI_LIFECYCLE] " + details
        print(line)
        recordDiagnosticLine(line)
    }

    private func shouldPreserveTransientWifiControlError(
        _ error: NWError,
        generation: UInt64,
        connection expectedConnection: NWConnection
    ) -> Bool {
        dispatchPrecondition(condition: .onQueue(networkQueue))
        return WifiNetworkErrorPolicy.disposition(for: error) == .transient &&
            (wifiBackgroundDisconnectWorkItem != nil ||
                wifiLifecycleTransitionGeneration == generation) &&
            connection === expectedConnection &&
            isCurrentCommittedWifiRtpStreamingSessionOnQueue(
                generation: generation)
    }

    private func isWifiConnectionReadyOnQueue(
        _ expectedConnection: NWConnection,
        generation: UInt64
    ) -> Bool {
        dispatchPrecondition(condition: .onQueue(networkQueue))
        guard connection === expectedConnection,
              generation == connectionGeneration else { return false }
        let actualReady: Bool
        if case .ready = expectedConnection.state {
            actualReady = true
        } else {
            actualReady = false
        }
        let waitingOwned = wifiWaitingOwner?.owns(
            expectedConnection, generation: generation) == true
        #if targetEnvironment(simulator)
        return WifiConnectionReadinessPolicy.isReady(
            actualReady: actualReady,
            waitingOwned: waitingOwned,
            simulatedReady: testingSimulatedWifiSession)
        #else
        return WifiConnectionReadinessPolicy.isReady(
            actualReady: actualReady,
            waitingOwned: waitingOwned)
        #endif
    }

    private func resumeCommittedWireReceiveLoopIfNeeded(
        connection expectedConnection: NWConnection,
        generation: UInt64
    ) {
        dispatchPrecondition(condition: .onQueue(networkQueue))
        guard wifiWaitingOwner?.owns(
                  expectedConnection, generation: generation) != true,
              connection === expectedConnection,
              isCurrentCommittedWifiRtpStreamingSessionOnQueue(
                generation: generation),
              wireReceiveActiveGeneration != generation else { return }
        wireReceiveActiveGeneration = generation
        #if targetEnvironment(simulator)
        if testingSimulatedWifiSession { return }
        #endif
        receiveWireChunk(generation: generation)
    }

    @discardableResult
    private func resumeCommittedWifiSessionOnQueue(
        connection expectedConnection: NWConnection,
        generation: UInt64
    ) -> Bool {
        dispatchPrecondition(condition: .onQueue(networkQueue))
        guard isForegroundActive,
              connection === expectedConnection,
              isWifiConnectionReadyOnQueue(
                  expectedConnection, generation: generation),
              isCurrentCommittedWifiRtpStreamingSessionOnQueue(
                generation: generation) else { return false }
        wifiBackgroundDisconnectWorkItem?.cancel()
        wifiBackgroundDisconnectWorkItem = nil
        resumeCommittedWireReceiveLoopIfNeeded(
            connection: expectedConnection, generation: generation)
        if wifiMediaReceiver.isPreservedSessionRecoveryPending(
            generation: generation) {
            sendClientPingIfDue()
            recordWifiLifecycleDiagnostic(
                "generation=\(generation) event=ready " +
                "action=coalesce_existing_recovery client_hello_sent=false")
            return true
        }
        let begin = "[WIFI_MEDIA_RECOVERY] generation=\(generation) " +
            "action=decoder_invalidate_begin"
        print(begin)
        recordDiagnosticLine(begin)
        decoder.invalidate(waitForCompletion: false)
        guard connection === expectedConnection,
              isCurrentCommittedWifiRtpStreamingSessionOnQueue(
                generation: generation) else {
            let stale = "[WIFI_MEDIA_RECOVERY] scheduled_generation=\(generation) " +
                "current_generation=\(connectionGeneration) action=skip_stale"
            print(stale)
            recordDiagnosticLine(stale)
            return false
        }
        beginOwnedDecoderSession(networkGeneration: generation)
        wifiMediaReceiver.reanchorForPreservedSessionRecovery(generation: generation)
        self.castingAudio?.resumeCurrentRealtimeSession(generation: generation, profile: .wifi)
        sendClientPingIfDue()
        let complete = "[WIFI_MEDIA_RECOVERY] generation=\(generation) " +
            "action=decoder_rearmed recovery_requested=true"
        print(complete)
        recordDiagnosticLine(complete)
        recordWifiLifecycleDiagnostic(
            "generation=\(generation) event=ready " +
            "action=resume_committed_same_session client_hello_sent=false")
        return true
    }

    private func consumeUsbForegroundDecoderRearmIfEligibleOnQueue()
        -> UInt64? {
        dispatchPrecondition(condition: .onQueue(networkQueue))
        guard let scheduledGeneration = pendingUsbForegroundDecoderRearmGeneration
        else { return nil }
        pendingUsbForegroundDecoderRearmGeneration = nil
        guard isCurrentCommittedUsbStreamingSessionOnQueue(
            generation: scheduledGeneration) else {
            recordUsbLifecycleDiagnostic(
                "[USB_MEDIA_RECOVERY] scheduled_generation=\(scheduledGeneration) " +
                "current_generation=\(connectionGeneration) action=skip_stale")
            return nil
        }
        return scheduledGeneration
    }

    private var activeControlConnection: NWConnection? {
        activeTransportKind == .usb ? usbScdpConnection : connection
    }

    private func sendClientCapabilities(for kind: ActiveTransportKind) {
        if case .usb = kind {
            publishClientCapabilities(
                modes: RealtimeTransportMode.legacyTLS,
                udpPort: 0)
            return
        }
        let baseModes = RealtimeTransportMode.legacyTLS
        wifiMediaReceiver.start(
            generation: connectionGeneration
        ) { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let port):
                self.publishClientCapabilities(
                    modes: baseModes | RealtimeTransportMode.wifiRTP,
                    udpPort: port)
            case .failure:
                self.publishClientCapabilities(modes: baseModes, udpPort: 0)
            }
        }
    }

    private func publishClientCapabilities(modes: UInt8, udpPort: UInt16) {
        dispatchPrecondition(condition: .onQueue(networkQueue))
        let capabilities = ClientCapabilities(
            version: 2,
            modes: modes,
            videoCodecs: VideoCodecCapabilities.hevc | VideoCodecCapabilities.h264,
            audioCodecs:
                RealtimeAudioNegotiationPolicy.advertisedCodecs(
                    modes: modes),
            preferredMTU: 1200,
            feedbackIntervalMs: 50,
            clientUDPPort: udpPort)
        advertisedClientCapabilities = capabilities
        sendWireMessage(
            type: .clientCapabilities,
            payload: capabilities.encode(),
            sequence: 0)
        scheduleLegacyFallback(generation: connectionGeneration, timeoutMs: 750)
    }

    private func receiveDisplayCapabilities(_ capabilities: DisplayCapabilities) {
        dispatchPrecondition(condition: .onQueue(networkQueue))
        activeDisplayCapabilities = capabilities
        let reconciledPreference = activeDisplayPreference.reconciled(
            with: capabilities)
        DispatchQueue.main.async { [weak self] in
            self?.displayCapabilities = capabilities
            self?.endRemoteOffer = nil
            self?.displayConfigurationFailureReason = nil
        }
        guard let orientation = observedInterfaceOrientation else { return }
        sendDesiredPipelineMode(reason: "initial_display_configuration")
        requestDisplayConfiguration(
            preference: reconciledPreference,
            interfaceOrientation: orientation)
    }

    private func sendDesiredPipelineMode(reason: String) {
        guard capabilities.allowsCasting else { return }
        dispatchPrecondition(condition: .onQueue(networkQueue))
        guard wireAuthenticatedGeneration == connectionGeneration else { return }
        if activeTransportKind == .usb && !connectionHandoffInProgress { releasePresentedSourceOnQueue() }
        if captureTargets.pending != nil || captureTargets.applied != nil { abandonCaptureTargetPresentationOnQueue() }
        committedPipelineMode.request(desiredPipelineMode)
        sendWireMessage(
            type: .pipelineMode,
            payload: desiredPipelineMode.encode(),
            sequence: 0)
        recordDiagnosticLine(
            "[IPAD][PIPELINE_MODE] mode=\(desiredPipelineMode) reason=\(reason)")
    }

    private var deferredSourceDisplay: (preference: DisplayPreference, orientation: ClientDisplayOrientation)?

    private func flushDeferredSourceDisplayOnQueue() {
        guard !captureTargets.isSwitching, let deferred = deferredSourceDisplay else { return }
        deferredSourceDisplay = nil
        requestDisplayConfiguration(preference: deferred.preference, interfaceOrientation: deferred.orientation)
    }

    private func requestDisplayConfiguration(
        preference: DisplayPreference,
        interfaceOrientation: ClientDisplayOrientation,
        endingRemoteAfter refusal: UInt32? = nil
    ) {
        guard capabilities.allowsCasting else { return }
        dispatchPrecondition(condition: .onQueue(networkQueue))
        guard wireAuthenticatedGeneration == connectionGeneration,
              let capabilities = activeDisplayCapabilities else {
            return
        }

        if captureTargets.isSwitching {
            deferredSourceDisplay = (preference, interfaceOrientation)
            return
        }

        let reconciledPreference = preference.reconciled(with: capabilities)
        latestDisplayPreference = reconciledPreference
        let proposed = reconciledPreference.makeRequest(
            interfaceOrientation: interfaceOrientation,
            requestId: 0)
        guard let request = displayRequestGate.begin(proposed, endingRemoteAfter: refusal) else { return }
        if connectionHandoffInProgress, connectionSwitch.pending != nil {
            trackConnectionDisplayRequestOnQueue(request.requestId)
        }
        releasePresentedSourceOnQueue()
        pendingDisplayPreference = reconciledPreference
        sendDisplayConfigurationRequest(request)
    }

    private func releasePresentedSourceOnQueue() {
        if captureTargets.releasePresentedSourceForDisplayChange() {
            // This source already rendered. Return video to the ordinary display
            // path and preserve the completed switch outcome.
            let state = mirrorControl.currentState
            mirrorDecoderLock.lock()
            if let owner = captureTargetDecoderOwner, let state {
                mirrorDecoderOwner = MirrorDecoderOwner(connection: owner.generation, decoder: owner.decoder,
                    epoch: state.epoch, source: state.source)
            }
            captureTargetDecoderOwner = nil
            mirrorDecoderLock.unlock()
            captureTargetVideo.reset()
            captureTargetDecodeStarted = false
            captureTargetLastVideoSequence = nil
            publishMirrorStateOnQueue()
        }
    }

    private func sendDisplayConfigurationRequest(
        _ request: DisplayConfigurationRequest, continuingChain: Bool = false
    ) {
        guard capabilities.allowsCasting else { return }
        usbRotationRecovery = nil
        if isCurrentCommittedUsbStreamingSessionOnQueue(), !connectionHandoffInProgress {
            scheduleUsbDisplayAckTimeout(request.requestId, generation: connectionGeneration)
        }
        let inheritedChain = continuingChain ? displayRotationChainID : displayRotationDiagnostic?.chainID
        finishDisplayRotationDiagnostic(outcome: "superseded")
        let changesOrientation = displayRequestGate.effective.map { $0.orientation != request.orientation } ?? false
        displayRotationChainID = inheritedChain ?? (changesOrientation ? request.requestId : nil)
        if let chainID = displayRotationChainID {
            displayRotationDiagnostic = DisplayRotationDiagnostic(
                request: request, chainID: chainID, transport: activeTransportKind,
                startedAt: CACurrentMediaTime())
            networkQueue.asyncAfter(deadline: .now() + .seconds(20)) { [weak self] in
                guard let self, self.displayRotationDiagnostic?.request.requestId == request.requestId else { return }
                self.finishDisplayRotationDiagnostic(outcome: "timeout")
            }
        }
        if activeTransportKind == .usb {
            recordUsbLifecycleDiagnostic(
                "[USB_RECONNECT_DISPLAY] generation=\(connectionGeneration) desiredOrientation=\(request.orientation)")
        }
        let flags = displayRequestGate.takeRequestFlags()
        let endingRemote = flags & DisplayConfigurationRequest.endRemoteFlag != 0
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.pendingDisplay = (endingRemote, self.displayOverlayFailure)
            self.endRemoteOffer = nil
            if !endingRemote { self.displayConfigurationFailureReason = nil }
        }
        sendWireMessage(type: .displayConfigurationRequest, payload: request.encode(),
            sequence: request.requestId, flags: flags) { [weak self] error in
                guard let self, self.displayRotationDiagnostic?.request.requestId == request.requestId else { return }
                guard error == nil else {
                    self.finishDisplayRotationDiagnostic(outcome: "send_failed")
                    return
                }
                self.displayRotationDiagnostic?.sentAt = CACurrentMediaTime()
            }
    }

    private func finishDisplayRotationDiagnostic(outcome: String) {
        guard let rotation = displayRotationDiagnostic else { return }
        displayRotationDiagnostic = nil
        func elapsed(_ time: TimeInterval?) -> String {
            guard let time else { return "-" }
            return String(Int(max(0, time - rotation.startedAt) * 1_000))
        }
        let request = rotation.request
        let line =
            "[DISPLAY_ROTATION] request=\(request.requestId) chain=\(rotation.chainID) transport=\(rotation.transport) " +
            "size=\(request.width)x\(request.height) sent_ms=\(elapsed(rotation.sentAt)) " +
            "ack_ms=\(elapsed(rotation.readyAt)) first_present_ms=\(elapsed(rotation.presentedAt)) " +
            "elapsed_ms=\(elapsed(CACurrentMediaTime())) outcome=\(outcome)"
        recordDiagnosticLine(line)
        #if targetEnvironment(simulator)
        displayRotationDiagnosticSinkForTesting?(line)
        #endif
    }

    private func finishPresentedDisplayRotationIfReady() {
        guard let rotation = displayRotationDiagnostic,
              rotation.readyAt != nil, rotation.presentedAt != nil else { return }
        finishDisplayRotationDiagnostic(outcome: "presented")
    }

    private func scheduleUsbDisplayAckTimeout(_ request: UInt32, generation: UInt64) {
        afterUsbDisplayDelay(90) { [weak self] in
            guard let self, self.isCurrentCommittedUsbStreamingSessionOnQueue(generation: generation),
                  self.displayRequestGate.pending?.requestId == request, !self.connectionHandoffInProgress else { return }
            guard self.isForegroundActive, !self.captureAvailability.wireSuspended else {
                self.scheduleUsbDisplayAckTimeout(request, generation: generation)
                return
            }
            self.recordUsbLifecycleDiagnostic("[USB_ROTATION_RECOVERY] stage=ack_timeout request=\(request)")
            self.handleStreamError("USB display configuration timed out.")
        }
    }

    private func scheduleUsbRotationRecovery(_ request: UInt32, generation: UInt64, attempt: Int) {
        afterUsbDisplayDelay(1.5) { [weak self] in
            guard let self, let watch = self.usbRotationRecovery, watch.request == request,
                  self.isCurrentCommittedUsbStreamingSessionOnQueue(generation: generation),
                  !self.connectionHandoffInProgress else { return }
            guard self.isForegroundActive, !self.captureAvailability.wireSuspended else {
                self.scheduleUsbRotationRecovery(request, generation: generation, attempt: attempt)
                return
            }
            let elapsed = Int((CACurrentMediaTime() - watch.ack) * 1000)
            let stage = attempt <= 2 ? "request_idr" : "reset"
            self.recordUsbLifecycleDiagnostic("[USB_ROTATION_RECOVERY] stage=\(stage) request=\(request) attempt=\(attempt) elapsed_ms=\(elapsed)")
            if attempt <= 2 {
                self.sendVideoFeedback(reportDecodeLoss: true)
                self.scheduleUsbRotationRecovery(request, generation: generation, attempt: attempt + 1)
            } else {
                self.usbRotationRecovery = nil
                self.handleStreamError("USB display configuration produced no fresh presentation.")
            }
        }
    }

    private func afterUsbDisplayDelay(_ seconds: TimeInterval, _ check: @escaping () -> Void) {
        #if targetEnvironment(simulator)
        if let schedule = usbRotationScheduleForTesting { schedule(seconds, check); return }
        #endif
        networkQueue.asyncAfter(deadline: .now() + seconds, execute: DispatchWorkItem(block: check))
    }

    private func armUsbRotationRecovery(_ request: UInt32, display: DisplayReady) {
        guard !connectionHandoffInProgress, isCurrentCommittedUsbStreamingSessionOnQueue() else { return }
        usbRotationRecovery = (request, display, CACurrentMediaTime())
        scheduleUsbRotationRecovery(request, generation: connectionGeneration, attempt: 1)
    }

    private func receiveDisplayReady(_ ready: DisplayReady) {
        dispatchPrecondition(condition: .onQueue(networkQueue))
        guard displayRequestGate.pending?.requestId == ready.requestId else {
            return
        }
        let nextRequest = displayRequestGate.accept(ready)
        guard displayRequestGate.effective?.requestId == ready.requestId else { return }
        // A source rollback/reattachment can still own its first IDR when Ready arrives.
        if (activeTransportKind != .usb || connectionHandoffInProgress) && captureTargetOwnsPresentation {
            abandonCaptureTargetPresentationOnQueue()
        }
        if displayRotationDiagnostic?.request.requestId == ready.requestId {
            displayRotationDiagnostic?.readyAt = CACurrentMediaTime()
            finishPresentedDisplayRotationIfReady()
        }
        if let nextRequest,
           let latestPreference = latestDisplayPreference {
            if connectionHandoffInProgress {
                trackConnectionDisplayRequestOnQueue(nextRequest.requestId)
            }
            pendingDisplayPreference = latestPreference
            sendDisplayConfigurationRequest(nextRequest, continuingChain: true)
            return
        }
        armUsbRotationRecovery(ready.requestId, display: ready)
        guard let appliedPreference = pendingDisplayPreference else {
            return
        }
        if connectionHandoffInProgress, connectionDisplayRequest == ready.requestId {
            connectionDisplayReady = true
            connectionReadyDisplay = ready
            recordDiagnosticLine("[CONNECTION_CONTROL] event=display_ready request=\(ready.requestId)")
            advanceConnectionVideoOnQueue()
        }
        pendingDisplayPreference = nil
        latestDisplayPreference = nil
        activeDisplayPreference = appliedPreference
        DisplayPreferenceStore.save(appliedPreference)
        DispatchQueue.main.async { [weak self] in
            self?.displayPreference = appliedPreference
            self?.effectiveDisplayState = ready
            self?.pendingDisplay = nil
            self?.endRemoteOffer = nil
            self?.displayConfigurationFailureReason = nil
        }
    }

    private func receiveDisplayConfigurationFailure(
        _ failure: DisplayConfigurationFailed
    ) {
        dispatchPrecondition(condition: .onQueue(networkQueue))
        guard displayRequestGate.pending?.requestId == failure.requestId else {
            return
        }
        if displayRotationDiagnostic?.request.requestId == failure.requestId {
            finishDisplayRotationDiagnostic(outcome: "rejected")
        }
        let nextRequest = displayRequestGate.reject(failure, capabilities: connectionAdvertisement)
        let offer = displayRequestGate.endRemoteOffer
        if let nextRequest,
           let latestPreference = latestDisplayPreference {
            if connectionHandoffInProgress {
                trackConnectionDisplayRequestOnQueue(nextRequest.requestId)
            }
            pendingDisplayPreference = latestPreference
            sendDisplayConfigurationRequest(nextRequest, continuingChain: true)
            return
        }
        guard displayRequestGate.pending == nil else { return }
        if let restored = displayRequestGate.effective {
            armUsbRotationRecovery(failure.requestId, display: restored)
            latestDisplayPreference = nil
        }
        // Retain the failed startup preference for an explicit Retry until the session resets.
        pendingDisplayPreference = nil
        DispatchQueue.main.async { [weak self] in
            self?.pendingDisplay = nil
            self?.endRemoteOffer = offer
            self?.displayConfigurationFailureReason = failure.reason
        }
    }

    private func resetDisplaySession() {
        dispatchPrecondition(condition: .onQueue(networkQueue))
        committedPipelineMode.reset()
        decoder.configureRefreshRate(remoteInputConnection ? 120 : UInt32(PipelineMode.office.targetFps))
        finishDisplayRotationDiagnostic(outcome: "session_ended")
        usbRotationRecovery = nil
        displayRotationChainID = nil
        orientationDebounceWorkItem?.cancel()
        orientationDebounceWorkItem = nil
        deferredSourceDisplay = nil
        activeDisplayCapabilities = nil
        pendingDisplayPreference = nil
        latestDisplayPreference = nil
        displayRequestGate.reset()
        DispatchQueue.main.async { [weak self] in
            self?.displayCapabilities = nil
            self?.effectiveDisplayState = nil
            self?.pendingDisplay = nil
            self?.endRemoteOffer = nil
            self?.displayConfigurationFailureReason = nil
        }
    }

    private func commitLegacyTransport(generation: UInt64) {
        wifiCommitGate.abort()
        wifiMediaReceiver.cancel()
        commitRealtimeTransport(
            generation: generation,
            mode: RealtimeTransportMode.legacyTLS)
    }

    private func commitRealtimeTransport(generation: UInt64, mode: UInt8) {
        commitRealtimeTransport(
            generation: generation,
            mode: mode,
            audioEnabled: true)
    }

    private func commitRealtimeTransport(
        generation: UInt64,
        mode: UInt8,
        audioEnabled: Bool
    ) {
        guard generation == connectionGeneration,
              wireAuthenticatedGeneration == generation,
              committedTransportGeneration != generation else { return }
        committedTransportGeneration = generation
        journal(.connected)
        beginPhoneReceiveDiagnostics(generation: generation)
        committedRealtimeMode = mode
        if !adaptiveQualityTransport { reconnectAttempt = 0 }
        refreshAdaptiveQualityPreferenceOnQueue()
        beginDataTransfer(generation: generation)
        committedTransportAudioAvailable = audioEnabled
        wifiLegacyFallbackGeneration = nil
        wifiLegacyFallbackRequestGeneration = nil
        beginOwnedDecoderSession(networkGeneration: generation)
        reconcileRealtimeAudioPlayback(
            generation: generation,
            mode: mode,
            audioEnabled: audioEnabled)
        setState(.streaming)
        startVideoReceiveLoop(generation: generation)
        negotiateCaptureTargetsOnQueue()
        requestCurrentSettingsIfNeeded(generation: generation)
        beginAdaptiveProbeOnQueue()
        refreshClipboardOnQueue()
        if connectionSwitch.pending?.rollingBack == true { advanceConnectionVideoOnQueue() }
        if activeTransportKind == .usb {
            recordUsbLifecycleDiagnostic(
                "[USB_RECOVERY_CANDIDATE] attempt=\(generation) generation=\(generation) state=committed")
            recordUsbLifecycleDiagnostic("[USB_SESSION_COMMIT] generation=\(generation)")
            challengeUsbCandidateIfCommitted()
        }
    }

    private func clearPendingTransportOffer(
        abortUsbSplit: Bool = true,
        abortWifi: Bool = true,
        invalidateNegotiationTimer: Bool = true
    ) {
        if invalidateNegotiationTimer {
            negotiationFallbackToken &+= 1
        }
        if abortUsbSplit,
           let offer = pendingTransportOffer,
           offer.mode == RealtimeTransportMode.usbSplitTLS {
            _ = usbSplitCommitGate.abort(sessionID: offer.sessionID)
            usbLaneServer.abort()
            usbLaneConnections.values.forEach { $0.cancel() }
            usbLaneConnections.removeAll()
        }
        if abortWifi,
           let offer = pendingTransportOffer,
           offer.mode == RealtimeTransportMode.wifiRTP {
            wifiCommitGate.abort()
            wifiMediaReceiver.clearOffer()
        }
        pendingTransportOffer?.zeroSecrets()
        pendingTransportOffer = nil
    }

    private func scheduleUsbSplitOfferTimeout(
        generation: UInt64,
        sessionID: SessionID
    ) {
        negotiationFallbackToken &+= 1
        let token = negotiationFallbackToken
        networkQueue.asyncAfter(
            deadline: .now() + .seconds(5)
        ) { [weak self] in
            guard let self,
                  generation == self.connectionGeneration,
                  self.wireAuthenticatedGeneration == generation,
                  self.committedTransportGeneration != generation,
                  self.negotiationFallbackToken == token,
                  self.usbSplitCommitGate.abort(
                    sessionID: sessionID) else { return }
            self.usbLaneServer.abort()
            self.usbLaneConnections.values.forEach { $0.cancel() }
            self.usbLaneConnections.removeAll()
            self.clearPendingTransportOffer(abortUsbSplit: false)
            self.commitLegacyTransport(generation: generation)
        }
    }

    private func scheduleLegacyFallback(generation: UInt64, timeoutMs: Int) {
        negotiationFallbackToken &+= 1
        let token = negotiationFallbackToken
        networkQueue.asyncAfter(
            deadline: .now() + .milliseconds(timeoutMs)
        ) { [weak self] in
            guard let self,
                  generation == self.connectionGeneration,
                  self.wireAuthenticatedGeneration == generation,
                  self.committedTransportGeneration != generation,
                  self.negotiationFallbackToken == token,
                  self.wifiCommitGate.legacyFallbackAllowed else { return }
            self.clearPendingTransportOffer()
            self.commitLegacyTransport(generation: generation)
        }
    }

    private func handleWifiProbeAuthenticated(
        generation: UInt64,
        sessionID: SessionID
    ) {
        dispatchPrecondition(condition: .onQueue(networkQueue))
        guard generation == connectionGeneration,
              wireAuthenticatedGeneration == generation,
              committedTransportGeneration != generation,
              let offer = pendingTransportOffer,
              offer.mode == RealtimeTransportMode.wifiRTP,
              offer.sessionID == sessionID,
              let deadlineToken =
                wifiCommitGate.acceptProbe(sessionID: sessionID) else { return }

        // The authenticated UDP path is authoritative. The initial legacy
        // fallback must never race a host that is about to commit Wi-Fi.
        negotiationFallbackToken &+= 1
        networkQueue.asyncAfter(
            deadline: .now() + .milliseconds(
                WifiTransportTiming.clientPostProbeCommitTimeoutMs)
        ) { [weak self] in
            guard let self,
                  generation == self.connectionGeneration,
                  self.wireAuthenticatedGeneration == generation,
                  self.committedTransportGeneration != generation,
                  self.wifiCommitGate.timeout(
                    sessionID: sessionID,
                    token: deadlineToken) else { return }
            let fallback = TransportReady(
                version: 1,
                mode: RealtimeTransportMode.legacyTLS,
                status: TransportReadyStatus.ready,
                sessionID: sessionID,
                audioCodec: AudioCodecCapabilities.pcm)
            guard let payload = fallback.encode(),
                  let fallbackToken = self.wifiCommitGate.fallbackToken
            else {
                self.handleStreamError(
                    "Unable to request Wi-Fi legacy fallback.")
                return
            }
            self.sendWireMessage(
                type: .transportReady,
                payload: payload,
                sequence: 0)
            self.networkQueue.asyncAfter(
                deadline: .now() + .milliseconds(
                    WifiTransportTiming.clientFallbackCommitTimeoutMs)
            ) { [weak self] in
                guard let self,
                      generation == self.connectionGeneration,
                      self.wireAuthenticatedGeneration == generation,
                      self.committedTransportGeneration != generation,
                      self.wifiCommitGate.fallbackTimeout(
                        sessionID: sessionID,
                        token: fallbackToken) else { return }
                self.handleStreamError(
                    "Wi-Fi legacy fallback commit timed out.")
            }
        }
    }

    private func handleWifiCommittedFailure(
        generation: UInt64,
        error: Error
    ) {
        dispatchPrecondition(condition: .onQueue(networkQueue))
        guard WifiCommittedFailurePolicy.shouldTearDown(
            failureGeneration: generation,
            connectionGeneration: connectionGeneration,
            committedGeneration: committedTransportGeneration) else { return }
        guard committedRealtimeMode == RealtimeTransportMode.wifiRTP,
              wifiLegacyFallbackRequestGeneration != generation,
              let sessionID = committedRealtimeSessionID,
              connection != nil else {
            if wifiLegacyFallbackRequestGeneration == generation {
                return
            }
            handleStreamError(
                "Wi-Fi media transport failed: \(error.localizedDescription)")
            return
        }
        wifiLegacyFallbackRequestGeneration = generation
        wifiMediaReceiver.clearOffer()
        self.castingAudio?.reset()
        let ready = TransportReady(
            version: 1,
            mode: RealtimeTransportMode.legacyTLS,
            status: TransportReadyStatus.ready,
            sessionID: sessionID,
            audioCodec: AudioCodecCapabilities.pcm)
        guard let payload = ready.encode() else {
            handleStreamError("Unable to encode Wi-Fi fallback request.")
            return
        }
        sendWireMessage(
            type: .transportReady,
            payload: payload,
            sequence: 0)
        networkQueue.asyncAfter(
            deadline: .now() + .milliseconds(
                WifiTransportTiming.clientFallbackCommitTimeoutMs)
        ) { [weak self] in
            guard let self,
                  generation == self.connectionGeneration,
                  self.wifiLegacyFallbackRequestGeneration == generation,
                  self.committedRealtimeMode ==
                    RealtimeTransportMode.wifiRTP else { return }
            self.handleStreamError(
                "Wi-Fi fallback commit timed out after media failure.")
        }
    }

    @discardableResult
    func fallbackCommittedWifiToLegacy(
        generation: UInt64
    ) -> Bool {
        dispatchPrecondition(condition: .onQueue(networkQueue))
        guard generation == connectionGeneration,
              wireAuthenticatedGeneration == generation,
              committedTransportGeneration == generation,
              committedRealtimeMode == RealtimeTransportMode.wifiRTP,
              wifiLegacyFallbackGeneration != generation,
              let expectedConnection = connection else {
            return false
        }
        wifiLegacyFallbackGeneration = generation
        wifiLegacyFallbackRequestGeneration = nil
        mirrorControl.retireTransportPresentation()
        mirrorTerminalSend=nil
        publishMirrorStateOnQueue()
        committedRealtimeMode = RealtimeTransportMode.legacyTLS
        refreshClipboardOnQueue()
        committedTransportAudioAvailable = true
        wifiMediaReceiver.clearOffer()
        decoder.fenceCaptureContinuation()
        decoder.invalidate(waitForCompletion: usbListener == nil)
        resetAdaptiveMediaOnQueue(preserveHostPreference: true)
        pendingClientPings = pendingClientPings.filter { $0.value.purpose != .telemetry }
        guard connection === expectedConnection,
              generation == connectionGeneration,
              wireAuthenticatedGeneration == generation,
              committedTransportGeneration == generation,
              committedRealtimeMode == RealtimeTransportMode.legacyTLS,
              wifiLegacyFallbackGeneration == generation else { return false }
        beginOwnedDecoderSession(networkGeneration: generation)
        videoPayloadCounter.begin(generation: generation)
        videoRxSampler.reset()
        lastHudSnapshotPublishedAt = 0
        transportTelemetry.beginRuntimeSession()
        if committedPipelineMode.active != nil { transportTelemetry.beginFreshFrameRate(generation: generation) }
        startLegacyTelemetryTimers()
        self.castingAudio?.reset()
        reconcileRealtimeAudioPlayback(
            generation: generation, mode: RealtimeTransportMode.legacyTLS,
            audioEnabled: clientSettingsState.effective.audioEnabled)
        if qualityHostID != nil {
            settingsReconciliationGate.reset()
            settingsSyncPolicy.reset()
            requestCurrentSettingsIfNeeded(generation: generation)
        }
        return true
    }

    // Removed: inactive four-byte video framing and recursive Data
    // accumulation. The SCST loop above is the sole receive path.

    // MARK: - Private: Stream Error Helper

    private func recordRemoteDisconnect(_ code: String) {
        if connection != nil || remoteInputConnection { journal(.disconnect(code)) }
        if remoteInputConnection { recordDiagnosticLine("[REMOTE] disconnect reason=\(code)") }
    }

    private func handleStreamError(_ reason: String, setupFailure: ConnectionJournal.Event? = .failure("tcp", "setup_protocol_error")) {
        dispatchPrecondition(condition: .onQueue(networkQueue))
        if let setupFailure { journalSetupFailure(setupFailure) }
        if targetOnQueue != nil {
            finishTarget("Target selection unavailable. Check access and the connection.")
            return
        }
        if usbControlTLSAwaitingProof { failSecureUsbOnQueue(); return }
        if connectionHandoffInProgress || connectionSwitch.pending != nil {
            if recoverConnectionControlOnQueue(.connectionLost) { return }
            recordRemoteDisconnect(RemoteSecureDesktopProtocol.disconnectCode(reason))
            if connection != nil { teardownCurrentSession() }
            setState(.disconnected(reason: "Connection lost"))
            return
        }
        if usbListenerExplicitlyStarted {
            guard let current = usbScdpConnection else { return }
            teardownUsbSession(
                connection: current, generation: connectionGeneration,
                reason: reason)
            return
        }
        recordRemoteDisconnect(RemoteSecureDesktopProtocol.disconnectCode(reason))
        teardownCurrentSession()
        print("[NetworkManager] ⚠️ \(reason)")
        setState(.disconnected(reason: reason))
        scheduleAutoReconnect()
    }

    private func teardownUsbSession(
        connection: NWConnection,
        generation: UInt64,
        reason: String
    ) {
        dispatchPrecondition(condition: .onQueue(networkQueue))
        guard usbListenerExplicitlyStarted,
              generation == connectionGeneration,
              usbScdpConnection === connection,
              self.connection === connection else { return }
        if handleConnectionRetirementOnQueue(connection: connection, generation: generation, source: .socket) { return }
        let listenerStillReady: Bool
        if let listener = usbListener, case .ready = listener.state {
            listenerStillReady = true
        } else {
            listenerStillReady = false
        }
        recordUsbLifecycleDiagnostic(
            "[USB_SESSION_LOST] generation=\(generation) connectionId=\(ObjectIdentifier(connection)) listenerStillReady=\(listenerStillReady) reason=\(reason)")
        recordUsbLifecycleDiagnostic(
            "[USB_RECOVERY_CANDIDATE] attempt=\(generation) generation=\(generation) state=failed")
        let replacement: PendingUsbCandidate?
        if let pending = pendingUsbCandidate, ownsUsbCandidate(pending) {
            replacement = takeUsbCandidate()
        } else {
            replacement = nil
        }
        recordRemoteDisconnect(RemoteSecureDesktopProtocol.disconnectCode(reason))
        teardownCurrentSession()
        recordUsbLifecycleDiagnostic(
            "[USB_LISTENER_REUSE] oldGeneration=\(generation) acceptingNext=\(listenerStillReady)")
        recordUsbLifecycleDiagnostic(
            "[USB_RECOVERY_CANDIDATE] attempt=\(generation) generation=\(generation) state=retired")
        setState(.listening)
        if let replacement, usbListenerExplicitlyStarted,
           listenerGeneration == replacement.listenerGeneration, usbListener != nil {
            recordUsbLifecycleDiagnostic("[USB_CANDIDATE_ARBITRATION] arbitration=\(replacement.id) action=promote_candidate reason=\(reason)")
            installUsbCandidate(replacement.candidate)
        } else {
            replacement?.candidate.cancel()
        }
    }

    private func finishHostEndedSession() {
        if role == .primary { RecentWifiResumeStore.clear(defaults: streamSettingsDefaults) }
        reconnectAttempt = 0
        publishAutoReconnectAttempt(0)
        reconnectEnabled = false
        reconnectWorkItem?.cancel()
        reconnectWorkItem = nil
        if targetOnQueue != nil { clearTargetOnQueue(nil) }
        recordRemoteDisconnect("host_ended")
        teardownCurrentSession()
        setState(.disconnected(reason: ConnectScreenStatus.hostEndedMessage))
    }

    private func teardownCurrentSession() {
        if targetOnQueue != nil { clearTargetOnQueue("Target selection unavailable. Check the connection and try again.") }
        wifiAuthentication = WifiAuthenticationState()
        dispatchPrecondition(condition: .onQueue(networkQueue))
        resetUsbControlTLSOnQueue()
        usbIdentityDeadline?.cancel(); usbIdentityDeadline = nil
        finishPendingTrustedHostForget(generation: connectionGeneration, confirmed: false, closeSession: false)
        // Reset only at retirement. A later unresolved cutover must still
        // preserve the current retry delay.
        if activeTransportKind == .wifi, !remoteInputConnection, committedTransportGeneration == connectionGeneration,
           !adaptiveMediaUnsettled, reconnectAttempt == 0 || manualReconnectHealthy {
            triedWifiReconnectTargets.removeAll()
            fullCastingCycle = false
        }
        if manualReconnectHealthy, !adaptiveMediaUnsettled { reconnectAttempt = 0 }
        pairedControlGeneration = nil; trustedProofGeneration = nil; connectionAdvertisement = 0
        if !connectionHandoffInProgress { resetConnectionControlOnQueue(preserveFailure: connectionSwitch.offersReconnect) }
        resetRemoteInputOnQueue()
        remoteInputConnection = false
        cancelUsbCandidateArbitration(reason: "session_teardown")
        cancelLegacyUsbPcmFreshFence()
        legacyUsbPlaybackEnabledGeneration = nil
        pendingClientPings.removeAll(keepingCapacity: true)
        wifiBackgroundDisconnectWorkItem?.cancel()
        wifiBackgroundDisconnectWorkItem = nil
        wifiLifecycleTransitionGeneration = nil
        wifiWaitingOwner = nil
        pendingUsbForegroundDecoderRearmGeneration = nil
        connectionTimeoutWorkItem?.cancel()
        connectionTimeoutWorkItem = nil
        let failedGeneration = advanceConnectionGeneration()
        publishStandbyOnQueue()
        resetAutoAcceptOnQueue()
        advanceReceivedRevisionOnQueue()
        resetPointerSessionOnQueue()
        wireReceiveActiveGeneration = nil
        wireReceiveOutstanding = nil
        transferReceiveSuffix = nil
        wireAuthenticatedGeneration = nil
        committedTransportGeneration = nil
        committedRealtimeMode = nil
        committedTransportAudioAvailable = false
        committedRealtimeSessionID = nil
        wifiLegacyFallbackGeneration = nil
        wifiLegacyFallbackRequestGeneration = nil
        advertisedClientCapabilities = nil
        resetDisplaySession()
        clearPendingTransportOffer()
        wireParser.reset(generation: failedGeneration)
        dataTransfers?.retire(); dataTransfers = nil; transferReceivePending = 0
        // A Wi-Fi incumbent can retire while the USB handoff listener already accepts on this queue.
        decoder.invalidate(waitForCompletion: activeTransportKind != .usb && usbListener == nil)
        self.castingAudio?.reset()
        connection?.cancel()
        connection = nil
        // The socket is retired; late completion IDs must not gate its successor.
        controlChannelWriter.abandonConnection()
        usbScdpConnection = nil
        usbLaneServer.abort()
        usbLaneConnections.values.forEach { $0.cancel() }
        usbLaneConnections.removeAll()
        wifiMediaReceiver.cancel()
        stopTelemetryTimer()
    }

    private func reconcileRealtimeAudioPlayback(
        generation: UInt64,
        mode: UInt8,
        audioEnabled: Bool
    ) {
        guard generation == connectionGeneration,
              committedTransportGeneration == generation,
              committedRealtimeMode == mode else { return }
        let playbackEnabled = audioEnabled && clientSettingsState.desired.audioEnabled &&
            committedTransportAudioAvailable
        if activeTransportKind == .usb, mode == RealtimeTransportMode.legacyTLS {
            if !playbackEnabled {
                cancelLegacyUsbPcmFreshFence()
                legacyUsbPlaybackEnabledGeneration = nil
            } else if legacyUsbPlaybackEnabledGeneration != generation {
                legacyUsbPlaybackEnabledGeneration = generation
                self.castingAudio?.beginLegacySession(generation: generation)
                armLegacyUsbPcmFreshFence(generation: generation)
            }
        }
        if mode == RealtimeTransportMode.legacyTLS, playbackEnabled,
           activeTransportKind != .usb {
            self.castingAudio?.beginLegacySession(generation: generation)
        }
        guard RealtimeAudioTimerPolicy.shouldRun(
            mode: mode,
            audioEnabled: playbackEnabled) else {
            if !playbackEnabled {
                #if targetEnvironment(simulator)
                if let realtimeAudioPlaybackForTesting {
                    realtimeAudioPlaybackForTesting(false)
                    return
                }
                #endif
                self.castingAudio?.reset()
            }
            return
        }
        #if targetEnvironment(simulator)
        if let realtimeAudioPlaybackForTesting {
            realtimeAudioPlaybackForTesting(true)
            return
        }
        #endif
        self.castingAudio?.beginRealtimeSession(
            generation: generation,
            profile: mode == RealtimeTransportMode.wifiRTP ? .wifi : .usb)
    }

    // MARK: - Private: Thread-Safe State Transition

    private func recordUsbLifecycleDiagnostic(_ line: String) {
        let uptime = ProcessInfo.processInfo.systemUptime
        let timed = "\(line) uptime=\(uptime) uptime_ms=\(Int64(uptime * 1000))"
        // The listener also exists between telemetry files; keep these sparse
        // events visible in the device console throughout that interval.
        print(timed)
        recordDiagnosticLine(timed)
    }

    private func recordAppAudioLifecycleDiagnostic(event: String, phase: String, foregroundBefore: Bool) {
        recordUsbLifecycleDiagnostic("[APP_AUDIO_LIFECYCLE] event=\(event) phase=\(phase) isForegroundActive_before=\(foregroundBefore ? 1 : 0) isForegroundActive_after=\(isForegroundActive ? 1 : 0) connectionGeneration=\(connectionGeneration) committedTransportGeneration=\(committedTransportGeneration.map { String($0) } ?? "none") wireAuthenticatedGeneration=\(wireAuthenticatedGeneration.map { String($0) } ?? "none") activeTransportKind=\(activeTransportKind == .usb ? "usb" : "wifi") committedRealtimeMode=\(committedRealtimeMode.map { String($0) } ?? "none") legacyUsbPlaybackEnabledGeneration=\(legacyUsbPlaybackEnabledGeneration.map { String($0) } ?? "none") usbLegacyPcmFreshFenceGeneration=\(usbLegacyPcmFreshFenceGeneration.map { String($0) } ?? "none") usbLegacyPcmFreshFenceNonce_present=\(usbLegacyPcmFreshFenceNonce != nil ? 1 : 0) \(AudioManager.audioSessionDiagnosticFields)")
    }

    #if targetEnvironment(simulator)
    func commitCastingClipboardRouteForTesting(usb: Bool, tls: Bool, listenerStarted: Bool = false)
        -> (connection: NWConnection, generation: UInt64) {
        let owner = simulateCommittedWifiSessionForTesting(mode: RealtimeTransportMode.legacyTLS)
        networkQueue.sync {
            controlChannelWriter.abandonConnection()
            controlChannelWriter.begin(generation: owner.generation)
            wireParser.reset(generation: owner.generation)
            committedConnectionRoute = usb ? .usb : .wifi
            if usb && listenerStarted { usbListenerExplicitlyStarted = true }
            usbScdpConnection = usb ? owner.connection : nil
            pairedControlGeneration = owner.generation
            castingClipboardTLSForTesting = tls
            refreshClipboardOnQueue()
        }
        return owner
    }

    var slotStandbyPhaseForTesting: RemoteStandbyPhase {
        networkQueue.sync { standby.phase }
    }

    func beginSlotProbeForTesting() -> (connection: NWConnection, generation: UInt64) {
        let owner = simulateCommittedWifiSessionForTesting(mode: RealtimeTransportMode.legacyTLS, remote: true)
        networkQueue.sync {
            controlChannelWriter.begin(generation: owner.generation)
            wireParser.reset(generation: owner.generation)
            beginRemoteFeaturesOnQueue(generation: owner.generation)
            receiveWireChunk(generation: owner.generation)
        }
        return owner
    }

    var focusAudioFencedForTesting: Bool {
        networkQueue.sync {
            mayReceiveRemoteAudio && remoteAudio.preferred && remoteAudio.phase == .streaming &&
                remoteAudio.suspended && remoteAudio.activeEpoch == 0 && !focusOutputAllowed
        }
    }

    func beginRemoteClipboardForTesting(remoteFiles: Bool = false, standbyEnabled: Bool = false, audioEnabled: Bool = false) -> (connection: NWConnection, generation: UInt64) {
        let owner = simulateCommittedWifiSessionForTesting(mode: RealtimeTransportMode.legacyTLS, remote: true)
        networkQueue.sync {
            controlChannelWriter.begin(generation: owner.generation)
            wireParser.reset(generation: owner.generation)
            pairedControlGeneration = owner.generation
            trustedCredential = TrustedHostCredential(fingerprint: "", hostID: Data(count: 16), deviceID: Data(),
                                                       secret: Data(), sessionID: Data())
            let now = ProcessInfo.processInfo.systemUptime
            _ = remoteFeatures.begin(now: now)
            if audioEnabled { remoteAudio = RemoteAudioSession(preferred: true) }
            _ = remoteFeatures.pong(flags: Clipboard.marker, now: now, requestRemoteFiles: remoteFiles,
                                    requestRemoteAudio: audioEnabled, requestClipboard: true)
            let fileFeatures = remoteFiles ? RemoteFeatureNegotiation.remoteFileFeature : 0
            let standbyFeature = standbyEnabled ? RemoteFeatureNegotiation.remoteVideoStandby : 0
            let audioFeature = audioEnabled ? RemoteFeatureNegotiation.remoteAudioFeature : 0
            let payload = RemoteFeaturesMessage(features: Clipboard.features | 3 | fileFeatures | standbyFeature | audioFeature).encode()
            handleWireMessage(WireMessage(header: WireHeader(type: .remoteFeaturesResult, flags: 0,
                payloadLength: payload.count, sequence: 0), payload: payload, firstByteAt: 0), generation: owner.generation)
        }
        let context = RemoteInputContextCommand(state: 1, desktop: 1, token: 1, desktopEpoch: 1,
                                                left: 0, top: 0, width: 1, height: 1)
        receiveRemoteMonitorContextForTesting(context, keyframe: true)
        return owner
    }

    var hasReservedRemoteFileWriteForTesting: Bool {
        networkQueue.sync { remoteFilePacing.reserved }
    }

    func setRemoteFilePacingForTesting(healthy: Bool) {
        networkQueue.sync {
            remoteFilePacing = RemoteFileMediaPacing()
            if healthy {
                let now = connectionControlNow()
                remoteFilePacing.feedback(now: now - 1.25, presented: 0, queueAge: 0, drops: 0)
                remoteFilePacing.begin(now: now, extended: remoteFeatures.extendedCredit)
                remoteFilePacing.pong(now: now, milliseconds: 20)
                remoteFilePacing.received(bytes: 1_000_000)
                remoteFilePacing.feedback(now: now, presented: 1, queueAge: 0, drops: 0)
                checkRemoteFileDeadline(now: now)
            } else {
                remoteFileResume = UUID()
            }
            controlChannelWriter.drain()
        }
    }

    func receiveClipboardWireForTesting(_ bytes: Data, generation: UInt64, connection owner: NWConnection) {
        networkQueue.sync {
            guard generation == connectionGeneration, activeControlConnection === owner,
                  wireAuthenticatedGeneration == generation, committedTransportGeneration == generation else { return }
            wireParser.consume(bytes, generation: generation) { [weak self] event in
                self?.handleWireParserEvent(event, generation: generation)
            }
        }
    }

    // Captures the real pending-switch completion without wall-clock sleeps in XCTest.
    var mirrorSwitchDeadlineForTesting: ((TimeInterval, @escaping () -> Void) -> Void)?
    var captureTargetDecoderForTesting: UInt64? { currentCaptureTargetDecoderOwner?.decoder }
    func receiveCaptureTargetWireForTesting(type: WireMessageType, payload: Data, flags: UInt16 = 0,
                                            sequence: UInt32 = 0, generation: UInt64, connection owner: NWConnection) {
        networkQueue.sync {
            guard generation == connectionGeneration, activeControlConnection === owner,
                  wireAuthenticatedGeneration == generation, committedTransportGeneration == generation else { return }
            handleWireMessage(WireMessage(header: WireHeader(type: type, flags: flags,
                payloadLength: payload.count, sequence: sequence), payload: payload, firstByteAt: CACurrentMediaTime()),
                generation: generation)
        }
    }
    func receiveCaptureTargetVideoForTesting(_ data: Data, sequence: UInt32, isIDR: Bool,
                                             generation: UInt64, connection owner: NWConnection) {
        networkQueue.sync {
            guard generation == connectionGeneration, activeControlConnection === owner,
                  wireAuthenticatedGeneration == generation, committedTransportGeneration == generation,
                  committedRealtimeMode == RealtimeTransportMode.wifiRTP else { return }
            let receivedAt = CACurrentMediaTime()
            guard adaptiveIncomingOnQueue(data, sequence: sequence, isIDR: isIDR,
                                          receivedAt: receivedAt, receiveUs: nil) else { return }
            captureAvailability.noteFrameReceived(sequence: sequence)
            _=consumeCaptureTargetVideoOnQueue(data, sequence: sequence, isIDR: isIDR,
                                               lengthPrefixed: true, receivedAt: receivedAt)
        }
    }
    func receiveRemoteMonitorContextForTesting(_ context: RemoteInputContextCommand, keyframe: Bool) {
        networkQueue.sync {
            guard let payload = context.encode() else { return }
            handleWireMessage(WireMessage(header: WireHeader(type: .remoteInputContext, flags: 0,
                payloadLength: payload.count, sequence: 0), payload: payload, firstByteAt: 0), generation: connectionGeneration)
            if keyframe { remoteFeatures.keyframeArrived(); publishRemoteInputOnQueue(contextChanged: false) }
        }
    }
    func bypassRemoteMonitorAdmissionForTesting(target: UInt64, catalogue: RemoteMonitorCatalogueCommand) {
        networkQueue.async {
            guard let request = self.remoteMonitors.select(targetId: target, catalogue: catalogue,
                session: self.remoteMonitors.session, inputReady: true, controlEnabled: true), let payload = request.encode() else { return }
            self.sendWireMessage(type: .remoteMonitorSelectRequest, payload: payload, sequence: 0)
        }
    }
    var remoteAudioOutputForTesting: ((UInt64, @escaping () -> Void) -> Void)?
    func setRemoteAudioClockForTesting(_ clock: RemoteAudioClock) {
        remoteAudioPlayback.setClockForTesting(clock)
    }

    func trackpadRequestForTesting(afterReset: Bool) -> Data? {
        networkQueue.sync {
            if afterReset { resetRemoteInputOnQueue() }
            var probe = remoteFeatures
            guard probe.begin(now: 0) else { return nil }
            return probe.pong(flags: RemoteFeatureNegotiation.supportedFlag, now: 0)
        }
    }
    var phoneRxDiagnosticForTesting: ((String) -> Void)?
    func expireSecureControlForTesting() {
        networkQueue.sync { expireSecureControlOnQueue() }
    }

    func expireSecurePresentationForTesting(_ attempt: SecurePresentation? = nil) {
        networkQueue.sync {
            if let pending = attempt ?? securePresentation { expireSecurePresentationOnQueue(pending) }
        }
    }
    func telemetryGenerationForTesting(_ decoder: UInt64) -> UInt64 { telemetryGeneration(forDecoder: decoder) }
    var phoneDesktopForTesting: RemoteSecureDesktopState { networkQueue.sync { remoteSecureDesktop } }
    func expirePhoneRxForTesting(generation: UInt64) {
        networkQueue.sync { summarizePhoneReceive(generation: generation) }
    }

    var remoteInputReadyForTesting: Bool { networkQueue.sync { remoteFeatures.inputReady } }
    var acceptedRemoteFeaturesForTesting: UInt64 { networkQueue.sync { remoteFeatures.accepted } }

    func expireRemoteFeaturesForTesting(generation: UInt64) {
        networkQueue.sync {
            let now = connectionControlNowForTesting?() ?? remoteFeatures.nextPongDeadline ?? connectionControlNow()
            expireRemoteFeaturesOnQueue(generation: generation, now: now)
        }
    }

    func beginRemoteMonitorForTesting(acceptedFeatures: UInt64?, requestRemoteFiles: Bool = false, requestUDP: Bool = false,
                                      requestRemoteAudio: Bool = false, offerAVC: Bool = false,
                                      requestSecureDesktop: Bool = false, requestClipboard: Bool = false) {
        networkQueue.sync {
            remoteInputConnection = true
            resetRemoteInputOnQueue()
            let now = connectionControlNow()
            _ = remoteFeatures.begin(now: now, offerAVC: offerAVC)
            remoteUdpRequested = requestUDP && remoteUDPPreferred(hostID: remoteAudioHostID)
            if requestRemoteAudio || (offerAVC && remoteAudioHostID == nil) {
                pairedControlGeneration = connectionGeneration
                trustedCredential = TrustedHostCredential(fingerprint: "", hostID: Data(count: 16), deviceID: Data(),
                                                          secret: Data(), sessionID: Data())
            }
            let probe = Data(count: 16)
            let flags = remoteFeatures.recordProbe(probe, clipboard: requestClipboard, requestRealtimeVideo: remoteUdpRequested)
            _ = remoteFeatures.consumeProbeReply(probe)
            _ = remoteFeatures.pong(flags: flags, now: now,
                                    requestRemoteFiles: requestRemoteFiles, requestSecureDesktop: requestSecureDesktop,
                                    requestRemoteAudio: requestRemoteAudio, requestClipboard: requestClipboard,
                                    requestRealtimeVideo: remoteUdpRequested,
                                    requestShutdown: RemoteFeatureNegotiation.supportsShutdown(acceptedFeatures ?? 0))
            guard let acceptedFeatures else {
                wireParser.reset(generation: connectionGeneration)
                return
            }
            let payload = RemoteFeaturesMessage(features: acceptedFeatures).encode()
            handleWireMessage(WireMessage(header: WireHeader(type: .remoteFeaturesResult, flags: 0,
                payloadLength: payload.count, sequence: 0), payload: payload, firstByteAt: 0), generation: connectionGeneration)
        }
    }
    var remoteFileTimerTickForTesting: (() -> Void)?
    var remoteFileManagerForTesting: DataTransferManager? { networkQueue.sync { remoteFileIO } }

    func sendRemoteFileForTesting(_ message: RemoteFileProtocol.Message, completion: @escaping (Bool) -> Void) {
        networkQueue.sync { sendRemoteFileMessage(message, completion: completion) }
    }
    func beginMirrorControlForTesting(generation:UInt64, monitorSelection:Bool=false, terminal:Bool=false) {
        mirrorControl.beginSession(generation)
        _=mirrorControl.helloIfAdvertised(session:generation,flags:terminal ? 0x7000:(monitorSelection ? 0x6000:0x4000))
        mirrorSwitchAdvertised=monitorSelection
    }
    var mirrorDecoderGenerationForTesting:UInt64? {currentMirrorDecoderOwner?.decoder}
    func receiveMirrorWireForTesting(type:WireMessageType,payload:Data,generation:UInt64,connection owner:NWConnection) {
        networkQueue.sync {
            guard generation==connectionGeneration,connection===owner,wireAuthenticatedGeneration==generation else {return}
            handleWireMessage(WireMessage(header:WireHeader(type:type,flags:0,payloadLength:payload.count,sequence:0),
                payload:payload,firstByteAt:ProcessInfo.processInfo.systemUptime),generation:generation)
        }
    }
    func transferObserverForTesting() -> (DataTransferManager, (DataTransferManager.Snapshot) -> Void) {
        networkQueue.sync {
            beginDataTransfer(generation: connectionGeneration)
            return (dataTransfers!, dataTransfers!.changed!)
        }
    }
    var receivedRevisionForTesting: UInt64 { receivedActionClock.current }
    // Deterministic admission/receive boundary only; absent from device builds.
    var transferReceiveForTesting: ((Int, @escaping (Data?, NWConnection.ContentContext?, Bool, NWError?) -> Void) -> Void)?
    var transferPostForTesting: ((TransferPacket, @escaping () -> Void) -> Bool)?
    func startTransferReceiveForTesting(manager: DataTransferManager?, authenticated: Bool = true) {
        networkQueue.sync {
            dataTransfers = manager
            transferReceivePending = 0
            transferReceiveSuffix = nil
            wireReceiveOutstanding = nil
            wireParser.reset(generation: connectionGeneration)
            wireAuthenticatedGeneration = authenticated ? connectionGeneration : nil
            receiveWireChunk(generation: connectionGeneration)
        }
    }
    // Simulator-only authorization fixture. Uses the real session/manager boundary.
    func configureTransferAuthorizationForTesting(manager: DataTransferManager?, authenticated: Bool,
                                                   committed: Bool, usb: Bool = false) {
        networkQueue.sync {
            dataTransfers = manager
            usbListenerExplicitlyStarted = usb
            wireAuthenticatedGeneration = authenticated ? connectionGeneration : nil
            committedTransportGeneration = committed ? connectionGeneration : nil
            refreshAutoAcceptPolicyOnQueue()
        }
    }
    var transferPendingForTesting: Int { networkQueue.sync { transferReceivePending } }
    func enqueueControlForHoldTesting(_ rawType: UInt8, flags: UInt16 = 0) {
        networkQueue.sync {
            var bytes = wirePacket(type: .ping, payload: Data(count: 16), sequence: 0, flags: flags)
            bytes[5] = rawType
            _ = controlChannelWriter.enqueue(bytes)
        }
    }

    func discardPreferenceForTesting() {
        networkQueue.sync {
            controlChannelWriter.discardPending {
                $0.count == WireProtocol.headerSize + 48 && $0[5] == WireMessageType.remoteUdpLane.rawValue &&
                    $0[WireProtocol.headerSize + 1] == RemoteUdpProtocol.Opcode.preference.rawValue
            }
        }
    }

    func captureBlockedForTesting(_ blocked: Bool) {
        networkQueue.sync {
            let generation = connectionGeneration
            if blocked {
                _ = captureAvailability.hello(flags: CaptureAvailabilityProtocol.advertisementFlag,
                                               authenticated: true, generation: generation)
            }
            let command = CaptureAvailabilityCommand(state: blocked ? 1 : 0, reason: blocked ? 2 : 0,
                                                     sequence: blocked ? 1 : 2)
            receiveCaptureAvailabilityOnQueue(command.encode(), flags: 0, generation: generation)
            if !blocked {
                let current = decoder.currentSessionGeneration
                captureContinuationForTesting(sequence: 1, decoder: current, isIDR: true)
                observeCaptureContinuationOnQueue(sequence: 1, decoder: current, decoded: true, presented: true)
            }
        }
    }

    func recoveryFeedbackForTesting(reportDecodeLoss: Bool = true) {
        networkQueue.sync { sendVideoFeedback(reportDecodeLoss: reportDecodeLoss) }
    }

    func optionalPingTookLastSlotForTesting() -> Bool {
        networkQueue.sync {
            lastClientPingSentAt = -.greatestFiniteMagnitude
            sendClientPingIfDue()
            return !controlChannelWriter.canEnqueueReliable
        }
    }

    var writerIdleForTesting: Bool { networkQueue.sync { controlChannelWriter.isIdle } }
    var fastUdpTimerForTesting: Bool { networkQueue.sync { remoteUdpTimer != nil && remoteUdpFastTimer } }

    func fillRecoveryWriterForTesting(count: Int) -> Bool {
        networkQueue.sync {
            let packet = wirePacket(type: .ping, payload: Data(count: 16), sequence: 0, flags: 0)
            for _ in 0..<count where controlChannelWriter.canEnqueueReliable {
                _ = controlChannelWriter.enqueue(packet)
            }
            return !controlChannelWriter.canEnqueueReliable
        }
    }

    func tickRemoteUDPForTesting(at time: TimeInterval) {
        networkQueue.sync {
            remoteUdpTimeForTesting = time
            if let lane = remoteUdpLane {
                tickRemoteUdpOnQueue(lane)
                monitorRemoteUdpOnQueue(lane, generation: connectionGeneration)
            }
        }
    }

    func beginTransferWriterForTesting() {
        networkQueue.sync { controlChannelWriter.begin(generation: connectionGeneration) }
    }
    func requestCurrentSettingsForTesting(generation: UInt64) {
        networkQueue.sync { requestCurrentSettingsIfNeeded(generation: generation) }
    }
    func sendDesiredSettingsForTesting() -> DesiredSettingsSendResult {
        networkQueue.sync { sendDesiredSettingsIfPossible(reason: "test_explicit_change") }
    }
    func queueBulkForTesting(_ frame: Data, completion: @escaping (NWError?) -> Void) -> Bool {
        networkQueue.sync { controlChannelWriter.enqueueBulk(frame, completion: completion) }
    }

    func enqueueTransferWireForTesting(bulk: Bool, completion: @escaping (NWError?) -> Void) {
        networkQueue.async {
            self.sendWireMessage(type: bulk ? .transferEnd : .ping, payload: Data(count: bulk ? 25 : 16), sequence: 0, bulk: bulk, completion: completion)
        }
    }

    var realtimeAudioPlaybackForTesting: ((Bool) -> Void)?
    var controlSendForAudioTesting: ((Data, @escaping (NWError?) -> Void) -> Void)?

    func sendTelemetryPingForTesting() -> UInt64? {
        networkQueue.sync { sendClientPing(force: true, purpose: .telemetry) }
    }

    func isLegacyPcmFreshFencePingForTesting(_ data: Data) -> Bool {
        dispatchPrecondition(condition: .onQueue(networkQueue))
        guard data.count == WireProtocol.headerSize + 16,
              data[5] == WireMessageType.ping.rawValue else { return false }
        let nonce = data.withUnsafeBytes {
            $0.loadUnaligned(fromByteOffset: WireProtocol.headerSize + 8, as: UInt64.self).littleEndian
        }
        return usbLegacyPcmFreshFenceNonce == nonce
    }

    func receiveUsbWireForTesting(type: WireMessageType, payload: Data,
                                  generation: UInt64, connection owner: NWConnection) {
        networkQueue.sync {
            guard generation == connectionGeneration, connection === owner,
                  usbScdpConnection === owner else { return }
            handleWireMessage(WireMessage(header: WireHeader(type: type, flags: 0,
                payloadLength: payload.count, sequence: 0), payload: payload,
                firstByteAt: ProcessInfo.processInfo.systemUptime), generation: generation)
        }
    }

    var usbCandidateArbitrationForTesting: (id: UInt64, candidate: NWConnection, generation: UInt64, nonce: UInt64?, deadline: TimeInterval)? {
        networkQueue.sync {
            pendingUsbCandidate.map { ($0.id, $0.candidate, $0.incumbentGeneration, $0.livenessNonce, $0.deadline) }
        }
    }

    func expireUsbCandidateForTesting(id: UInt64) {
        networkQueue.sync { expireUsbCandidate(id: id) }
    }

    private var testingPerformanceFeedbackNow: TimeInterval?
    func seedPerformanceWindowForTesting(mode: PipelineMode = .office, at now: TimeInterval) {
        networkQueue.sync {
            testingPerformanceFeedbackNow = now
            desiredPipelineMode = mode
            committedPipelineMode.request(mode)
            _ = committedPipelineMode.acknowledge(mode, at: now - 3)
            transportTelemetry.beginFreshFrameRate(generation: connectionGeneration, at: now - 1.1)
        }
    }
    func advancePerformanceFeedbackClockForTesting(to now: TimeInterval) {
        networkQueue.sync { testingPerformanceFeedbackNow = now }
    }
    func sendPerformanceFeedbackForTesting() -> UInt32 {
        networkQueue.sync { sendPerformanceFeedback(); return performanceFeedbackSequence }
    }
    func performanceSampleForTesting(at now: TimeInterval) -> ClientFreshFrameRateSample? {
        networkQueue.sync {
            transportTelemetry.freshFrameRateSample(generation: connectionGeneration, at: now)
        }
    }

    func installUsbLaneForParserTesting(_ lane: UsbLaneKind, connection: NWConnection) {
        networkQueue.sync {
            usbLaneConnections[lane]?.cancel()
            usbLaneConnections[lane] = connection
            connection.start(queue: networkQueue)
            startUsbLaneReceiveLoop(connection, lane: lane, generation: connectionGeneration)
        }
    }

    func installUsbAudioLaneForTesting() -> NWConnection {
        networkQueue.sync {
            let lane = NWConnection(host: "127.0.0.1", port: 27015, using: .tcp)
            usbLaneConnections[.audio]?.cancel()
            usbLaneConnections[.audio] = lane
            return lane
        }
    }

    func failUsbAudioLaneForTesting(_ connection: NWConnection, generation: UInt64, reason: String) {
        networkQueue.sync { retireUsbAudioLane(connection, generation: generation, reason: reason) }
    }

    func commitAudioTransportForTesting(mode: UInt8, audioAvailable: Bool) {
        networkQueue.sync {
            wireAuthenticatedGeneration = connectionGeneration
            commitRealtimeTransport(
                generation: connectionGeneration, mode: mode,
                audioEnabled: audioAvailable)
        }
    }

    func reconcileAudioForTesting(generation: UInt64, mode: UInt8, audioEnabled: Bool) {
        networkQueue.sync {
            reconcileRealtimeAudioPlayback(
                generation: generation, mode: mode, audioEnabled: audioEnabled)
        }
    }

    var telemetryForFocusTesting: TransportTelemetry { transportTelemetry }
    var clipboardSceneActiveForTesting: Bool { remoteClipboardAuthority.sceneActive }

    var clientDebugLoggingEnabledForTesting: Bool {
        networkQueue.sync { clientDebugLoggingEnabled }
    }

    // Read-only ownership snapshot for real Network.framework regression tests.
    struct USBSessionSnapshot {
        let listener: NWListener?
        let listenerIntent: Bool
        let connection: NWConnection?
        let generation: UInt64
        let authenticatedGeneration: UInt64?
        let committedGeneration: UInt64?
        let pendingDisplay: DisplayConfigurationRequest?
        let orientation: ClientDisplayOrientation?
    }

    var networkQueueForTesting: DispatchQueue { networkQueue }
    var networkQueueKeyForTesting: DispatchSpecificKey<Bool> { networkQueueKey }
    var decoderForTesting: DecoderManager { decoder }
    var wifiMediaReceiverForTesting: WifiMediaReceiver { wifiMediaReceiver }

    func wifiSessionSnapshotForTesting() -> (
        connection: NWConnection?, generation: UInt64,
        committedGeneration: UInt64?
    ) {
        networkQueue.sync {
            (connection, connectionGeneration, committedTransportGeneration)
        }
    }

    func wifiLifecycleSnapshotForTesting() -> (
        connection: NWConnection?, generation: UInt64,
        authenticatedGeneration: UInt64?, committedGeneration: UInt64?,
        realtimeMode: UInt8?, waitingGeneration: UInt64?,
        inactiveTransitionGeneration: UInt64?,
        graceActive: Bool, receiveActiveGeneration: UInt64?,
        initialReceiveStarts: Int, writerBegins: Int,
        clientHelloCount: Int, pingAttempts: Int
    ) {
        networkQueue.sync {
            (connection, connectionGeneration, wireAuthenticatedGeneration,
             committedTransportGeneration, committedRealtimeMode,
             wifiWaitingOwner?.generation, wifiLifecycleTransitionGeneration,
             wifiBackgroundDisconnectWorkItem != nil,
             wireReceiveActiveGeneration, testingInitialReceiveStarts,
             testingWriterBegins, testingClientHelloCount, testingPingAttempts)
        }
    }

    func simulateWifiControlSendErrorForTesting(
        _ error: NWError = .posix(.ENETDOWN),
        generation: UInt64, connection expectedConnection: NWConnection
    ) {
        networkQueue.sync {
            handleControlSendError(
                error, generation: generation,
                connection: expectedConnection, transport: .wifi)
        }
    }

    func simulateWifiControlReceiveErrorForTesting(
        _ error: NWError = .posix(.ENETDOWN),
        generation: UInt64, connection expectedConnection: NWConnection
    ) {
        networkQueue.sync {
            handleWireReceiveError(
                error, generation: generation,
                connection: expectedConnection)
        }
    }

    func setWifiWaitingOwnerForTesting(
        generation: UInt64, connection expectedConnection: NWConnection
    ) {
        networkQueue.sync {
            wifiWaitingOwner = WifiWaitingOwner(
                generation: generation,
                connectionID: ObjectIdentifier(expectedConnection))
        }
    }

    func isWifiConnectionReadyForTesting(
        connection expectedConnection: NWConnection,
        generation: UInt64
    ) -> Bool {
        networkQueue.sync {
            isWifiConnectionReadyOnQueue(
                expectedConnection, generation: generation)
        }
    }

    func expireWifiBackgroundGraceForTesting() {
        networkQueue.sync {
            wifiBackgroundDisconnectWorkItem?.perform()
        }
    }

    func useAutomaticOrientationForTesting() {
        networkQueue.sync { activeDisplayPreference = .defaultValue }
    }

    func runOrientationDebounceForTesting() {
        networkQueue.sync {
            orientationDebounceWorkItem?.perform()
            orientationDebounceWorkItem?.cancel()
            orientationDebounceWorkItem = nil
        }
    }

    func simulateCommittedWifiSessionForTesting(
        mode: UInt8 = RealtimeTransportMode.wifiRTP,
        remote: Bool = false
    ) -> (connection: NWConnection, generation: UInt64) {
        networkQueue.sync {
            let peer = NWConnection(host: "127.0.0.1", port: 27015, using: .tcp)
            let generation = advanceConnectionGeneration()
            resetAutoAcceptOnQueue()
            advanceReceivedRevisionOnQueue()
            resetPointerSessionOnQueue()
            // Match production Wi-Fi setup: each connection has its own settings revisions and retry budget.
            clientSettingsState.resetHostGeneration()
            settingsReconciliationGate.reset()
            settingsSyncPolicy.reset()
            connection?.cancel()
            wifiBackgroundDisconnectWorkItem?.cancel()
            wifiBackgroundDisconnectWorkItem = nil
            wifiLifecycleTransitionGeneration = nil
            wifiWaitingOwner = nil
            connection = peer
            setupStateHandler(for: peer)
            testingSimulatedWifiSession = true
            wireReceiveActiveGeneration = generation
            wireAuthenticatedGeneration = generation
            committedTransportGeneration = generation
            committedRealtimeMode = mode
            committedTransportAudioAvailable = true
            lastClientPingSentAt = .greatestFiniteMagnitude
            // Match connect(to:): session role is selected locally, not by feature-result packets.
            remoteInputConnection = remote
            beginPhoneReceiveDiagnostics(generation: generation)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.connectionGenerationClock.current == generation else { return }
                self.isRemoteControlSession = remote
            }
            beginOwnedDecoderSession(networkGeneration: generation)
            setState(.streaming)
            return (peer, generation)
        }
    }

    func stopForTesting() {
        networkQueue.sync { self.stopOnQueue() }
    }

    var reconnectAttemptForTesting: Int {
        get { networkQueue.sync { reconnectAttempt } }
        set { networkQueue.sync { reconnectAttempt = newValue } }
    }

    func healthForTesting(at now: TimeInterval) -> ConnectionHealthSnapshot {
        networkQueue.sync {
            let snapshot = sampleConnectionHealth(at: now)
            publishConnectionHealth(snapshot)
            return snapshot
        }
    }

    func publishHudSnapshotForTesting(_ snapshot: TransportHudSnapshot) {
        networkQueue.sync { publishHudSnapshot(snapshot) }
    }

    func setCommittedRealtimeModeForTesting(_ mode: UInt8?) {
        networkQueue.sync { committedRealtimeMode = mode }
    }

    func enqueueControlForTesting(
        completion: @escaping (NWError?) -> Void
    ) {
        networkQueue.async {
            self.controlChannelWriter.begin(generation: self.connectionGeneration)
            _ = self.controlChannelWriter.enqueue(
                Data([0x01]),
                completion: completion)
        }
    }

    func usbSessionSnapshot() -> USBSessionSnapshot {
        let block = {
            USBSessionSnapshot(
                listener: self.usbListener,
                listenerIntent: self.usbListenerExplicitlyStarted,
                connection: self.usbScdpConnection,
                generation: self.connectionGeneration,
                authenticatedGeneration: self.wireAuthenticatedGeneration,
                committedGeneration: self.committedTransportGeneration,
                pendingDisplay: self.displayRequestGate.pending,
                orientation: self.observedInterfaceOrientation)
        }
        if DispatchQueue.getSpecific(key: networkQueueKey) != nil {
            return block()
        } else {
            return networkQueue.sync(execute: block)
        }
    }

    func simulateSessionAuthenticatedAndCommitted(mode: UInt8 = RealtimeTransportMode.legacyTLS) {
        let block = {
            self.wireAuthenticatedGeneration = self.connectionGeneration
            self.commitRealtimeTransport(generation: self.connectionGeneration, mode: mode)
        }
        if DispatchQueue.getSpecific(key: networkQueueKey) != nil {
            block()
        } else {
            networkQueue.sync(execute: block)
        }
    }
    #endif

    private func setState(_ newState: ConnectionState) {
        dispatchPrecondition(condition: .onQueue(networkQueue))
        if newState != .submittingPIN {
            pinResponseDeadline?.cancel()
            pinResponseDeadline = nil
        }
        transportState = newState
        if case .authFailed = newState { resetAutoAcceptOnQueue() }
        if newState == .streaming {
            triedWifiReconnectTargets.removeAll()
            fullCastingCycle = false
            publishAutoReconnectAttempt(0)
        }
        let endedTransport = focusTransport ?? connectionGeneration
        DispatchQueue.main.async {
            switch newState {
            case .disconnected: self.focusConnectionEnded?(endedTransport, .transport)
            case .authFailed: self.focusConnectionEnded?(endedTransport, .refused)
            default: break
            }
            self.connectionState = newState
        }
    }

    // MARK: - Published Telemetry

    /// Last-frame header-and-payload receive duration in milliseconds, not RTT.
    /// Updated on main thread — safe for SwiftUI binding via StreamManager.
    @Published public var lastFrameReceiveDurationMs: Double = 0.0

    /// Last-frame VideoToolbox decode latency in milliseconds.
    /// Set by DecoderManager; read by the 2Hz telemetry timer.
    @Published public var lastDecodeLatencyMs: Double = 0.0

    /// The sole SwiftUI-facing transport telemetry publication (2 Hz maximum).
    @Published public private(set) var hudTelemetry = TransportHudSnapshot(
        frameReceiveMs: 0,
        decodeMs: 0)

    private var captureTargetOwnsPresentation: Bool {
        captureTargets.enabled && (captureTargets.pending != nil || captureTargets.applied != nil || captureTargets.inputBlocked)
    }
    private var screenSwitchInProgressOnQueue: Bool { captureTargets.isSwitching || mirrorSwitchPending }
    private var currentCaptureTargetDecoderOwner: CaptureTargetDecoderOwner? {
        mirrorDecoderLock.lock();defer { mirrorDecoderLock.unlock() };return captureTargetDecoderOwner
    }
    public func legacyInputIsCurrent(revision: UInt64) -> Bool {
        mirrorControl.legacyRegistrationIsCurrent(revision: revision)
    }
    var legacyVirtualInputSuspended: Bool { mirrorControl.isLegacyVirtualInputSuspended }

    @MainActor public func requestCaptureTarget(_ id: UInt64, catalogue: CaptureTargetCatalogue) {
        let generation=connectionGenerationClock.current
        guard networkQueue.sync(execute: { connectionSwitch.pending == nil && displayRequestGate.pending == nil }) else { return }
        // Retire held input on the caller before any queue admission or early
        // rejection. Releasing a key/button must not depend on catalogue age.
        captureTargetRetireInput?()
        let admitted: (CaptureTargetRequest, UUID, NWConnection)? = networkQueue.sync {
            guard !remoteInputConnection, generation == connectionGeneration,
                  wireAuthenticatedGeneration == generation, committedTransportGeneration == generation,
                  connectionSwitch.pending == nil, displayRequestGate.pending == nil,
                  let connection=activeControlConnection else {
                recordDiagnosticLine("[CAPTURE_TARGET] event=local_rejection reason=connection_unavailable"); return nil
            }
            // Only the host knows when this catalogue was issued. Send the
            // exact selected authority once; a Stale result refreshes it.
            let session=captureTargets.session
            guard let request=captureTargets.select(id, catalogue: catalogue, session: session) else {
                recordDiagnosticLine("[CAPTURE_TARGET] event=local_rejection reason=selection_unavailable"); return nil
            }
            usbRotationRecovery = nil
            retirePendingAdaptiveOnQueue()
            cancelCaptureTargetRecoveryOnQueue()
            healthPause = true
            captureTargetMirrorRevisionAtTap=mirrorControl.currentState?.revision ?? 0
            return (request, session, connection)
        }
        guard let (request, session, connection)=admitted else { return }
        // Drain the retired callbacks' queued encodes before blocking their old tickets.
        networkQueue.sync { mirrorControl.setCaptureTargetInputBlocked(true, session: generation) }
        networkQueue.async { [weak self] in
            guard let self, self.captureTargets.session == session,
                  self.captureTargets.pending?.request == request, self.connectionGeneration == generation,
                  self.activeControlConnection === connection, let payload=try? request.encode() else { return }
            self.sendWireMessage(type: .sourceSwitchRequest, payload: payload, sequence: 0)
            self.publishMirrorStateOnQueue()
            self.scheduleCaptureTargetTerminalWaitOnQueue(request, connection: connection, accepted: false)
        }
    }
    private func scheduleCaptureTargetTerminalWaitOnQueue(_ request: CaptureTargetRequest, connection: NWConnection,
                                                         accepted: Bool) {
        let session = captureTargets.session
        scheduleCaptureTargetCallback(CaptureTargetProtocol.terminalWait) { [weak self, weak connection] in
            guard let self, let connection, self.activeControlConnection === connection,
                  self.captureTargets.pending?.accepted == accepted,
                  self.captureTargets.expire(transaction: request.transaction, session: session) else { return }
            self.retireCaptureTargetDecoderOnQueue()
            self.refreshCaptureTargetsOnQueue();self.publishMirrorStateOnQueue()
            self.flushDeferredSourceDisplayOnQueue()
        }
    }
    private func negotiateCaptureTargetsOnQueue() {
        guard capabilities.allowsCasting else { return }
        let generation = connectionGeneration
        guard !remoteInputConnection, wireAuthenticatedGeneration == generation,
              committedTransportGeneration == generation, captureTargetAdvertisementGeneration == generation,
              let hello = captureTargets.advertise(flags: connectionAdvertisement, generation: generation) else { return }
        mirrorControl.enableTypedSources(session: generation)
        sendWireMessage(type: .sourceHello, payload: hello, sequence: 0)
        scheduleCaptureTargetListWaitOnQueue()
        publishMirrorStateOnQueue()
    }

    private func refreshCaptureTargetsOnQueue() {
        guard wireAuthenticatedGeneration == connectionGeneration, committedTransportGeneration == connectionGeneration,
              let payload=captureTargets.refresh(session: captureTargets.session) else { return }
        sendWireMessage(type: .sourceHello, payload: payload, sequence: 0)
        scheduleCaptureTargetListWaitOnQueue()
    }
    private func scheduleCaptureTargetListWaitOnQueue() {
        let session=captureTargets.session
        scheduleCaptureTargetCallback(5) { [weak self] in
            guard let self, self.captureTargets.session == session else { return }
            self.captureTargets.markListUnavailable(session: session);self.publishMirrorStateOnQueue()
        }
    }
    private func scheduleCaptureTargetCallback(_ seconds: TimeInterval, recovery: Bool = false,
                                               completion: @escaping () -> Void) {
        let deadline = captureReadinessNow() + seconds
        scheduleCaptureProgressCallback(seconds, deadline: deadline, recovery: recovery, completion: completion)
    }
    private func scheduleCaptureProgressCallback(_ seconds: TimeInterval, deadline: TimeInterval,
                                                 recovery: Bool, recheck: Bool = false,
                                                 completion: @escaping () -> Void) {
        let generation = connectionGeneration
        let recoveryToken = captureTargetRecoveryToken
        let checked = { [weak self] in
            guard let self, self.connectionGeneration == generation else { return }
            if recovery && self.captureTargetRecoveryToken != recoveryToken { return }
            let remaining = deadline - self.captureReadinessNow()
            if self.captureAvailability.negotiated && (self.captureAvailability.inputBlocked || remaining > 0) {
                self.scheduleCaptureProgressCallback(max(0.05, min(1, remaining)), deadline: deadline,
                    recovery: recovery, recheck: true, completion: completion)
                return
            }
            completion()
        }
        #if targetEnvironment(simulator)
        if let schedule=captureTargetScheduleForTesting { schedule(seconds, checked);return }
        #endif
        let work=DispatchWorkItem(block: checked)
        if recovery && !recheck { captureTargetRecoveryWork.append(work) }
        networkQueue.asyncAfter(deadline: .now()+seconds, execute: work)
    }
    private func cancelCaptureTargetRecoveryOnQueue() {
        captureTargetRecoveryToken=nil
        captureTargetRecoveryWork.forEach { $0.cancel() };captureTargetRecoveryWork.removeAll()
    }
    private func retireCaptureTargetDecoderOnQueue() {
        cancelCaptureTargetRecoveryOnQueue();captureTargetVideo.reset()
        captureTargetDecodeStarted=false;captureTargetLastVideoSequence=nil
        mirrorDecoderLock.lock();captureTargetDecoderOwner=nil;mirrorDecoderOwner=nil;mirrorDecoderLock.unlock()
        decoder.invalidate(waitForCompletion: false)
        guard nextMirrorDecoder != UInt64.max else { handleStreamError("Source decoder identity exhausted.");return }
        nextMirrorDecoder+=1
        decoder.beginSession(generation: nextMirrorDecoder)
    }
    private func abandonCaptureTargetPresentationOnQueue() {
        guard captureTargets.enabled else { return }
        captureTargets.abandonPresentation(session: captureTargets.session, allowSameSourceReattach: captureAvailability.negotiated)
        mirrorControl.setCaptureTargetInputBlocked(true)
        retireCaptureTargetDecoderOnQueue()
        refreshCaptureTargetsOnQueue();publishMirrorStateOnQueue()
        flushDeferredSourceDisplayOnQueue()
    }
    private func captureTargetModeIsReady(_ applied: CaptureTargetResult) -> Bool {
        guard let state=mirrorControl.currentState, state.revision > captureTargetMirrorRevisionAtTap else { return false }
        if applied.kind == .extend { return state.mode == .virtualDisplay }
        return state.epoch == applied.epoch && state.source == applied.source && state.geometry != nil &&
            state.firstFrame != nil && (state.mode == .viewOnly || state.mode == .awaitingPresentation || state.mode == .active)
    }
    private func captureTargetModeMatches(owner: CaptureTargetDecoderOwner) -> Bool {
        guard captureTargets.session == owner.session, let applied=captureTargets.applied,
              applied.transaction == owner.transaction, applied.owner == owner.owner,
              applied.epoch == owner.epoch, applied.source == owner.source,
              captureTargetModeIsReady(applied) else { return false }
        // Virtual MirrorState has a separate identity; remember it to detect later supersession.
        return owner.kind != .extend || mirrorControl.currentState?.epoch == owner.mirrorEpoch
    }
    private func advanceCaptureTargetVideoOnQueue() {
        guard let applied=captureTargets.applied, captureTargetModeIsReady(applied),
              let state=mirrorControl.currentState, let kind=applied.kind else { return }
        if currentCaptureTargetDecoderOwner == nil {
            guard nextMirrorDecoder != UInt64.max else { handleStreamError("Source decoder identity exhausted.");return }
            nextMirrorDecoder+=1
            let owner=CaptureTargetDecoderOwner(session: captureTargets.session, generation: connectionGeneration,
                transaction: applied.transaction, owner: applied.owner, epoch: applied.epoch, source: applied.source,
                decoder: nextMirrorDecoder, kind: kind, mirrorEpoch: state.epoch)
            mirrorDecoderLock.lock();captureTargetDecoderOwner=owner;mirrorDecoderOwner=nil;mirrorDecoderLock.unlock()
            decoder.invalidate(waitForCompletion: false)
            decoder.beginSession(generation: owner.decoder)
            if activeVideoCodec == .h264 {
                guard let sets=captureTargetH264ParameterSets, sets.count == 2,
                      decoder.configureH264(sps: sets[0], pps: sets[1]) else {
                    abandonCaptureTargetPresentationOnQueue();return
                }
            }
        }
        guard !captureTargetDecodeStarted else { return }
        let frames=captureTargetVideo.take(firstFrame: applied.firstFrame)
        guard !frames.isEmpty else { return }
        captureTargetDecodeStarted=true
        for frame in frames { decodeCaptureTargetFrameOnQueue(frame) }
    }
    private func decodeCaptureTargetFrameOnQueue(_ frame: CaptureTargetVideoBuffer.Frame) {
        guard let applied=captureTargets.applied, let owner=currentCaptureTargetDecoderOwner,
              captureTargetModeMatches(owner: owner),
              MirrorControlCodec.sequenceAtOrAfter(frame.sequence, applied.firstFrame) else { return }
        if let last=captureTargetLastVideoSequence, !MirrorControlCodec.sequenceAtOrAfter(frame.sequence, last &+ 1) { return }
        guard admitCaptureContinuationOnQueue(sequence: frame.sequence, decoder: owner.decoder, isIDR: frame.isIDR) else { return }
        captureTargetLastVideoSequence=frame.sequence
        submitCaptureTargetFrameOnQueue(frame, generation: owner.decoder)
    }
    private func submitCaptureTargetFrameOnQueue(_ frame: CaptureTargetVideoBuffer.Frame, generation: UInt64) {
        #if targetEnvironment(simulator)
        if let decode=captureTargetDecodeForTesting { decode(frame.data, frame.sequence, generation);return }
        #endif
        submitVideoOnQueue(frame.data, sequence: frame.sequence, isIDR: frame.isIDR,
                           lengthPrefixed: frame.lengthPrefixed, receivedAt: frame.receivedAt)
    }
    /// Both the TLS parser and authenticated RTP access-unit owner pass through this same gate.
    private func consumeCaptureTargetVideoOnQueue(_ data: Data, sequence: UInt32, isIDR: Bool,
                                                  lengthPrefixed: Bool, receivedAt: TimeInterval) -> Bool {
        guard captureTargetOwnsPresentation else { return false }
        let frame=CaptureTargetVideoBuffer.Frame(data: data, sequence: sequence, isIDR: isIDR,
                                                lengthPrefixed: lengthPrefixed, receivedAt: receivedAt)
        if let pending=captureTargets.pending {
            if pending.accepted { captureTargetVideo.append(frame) }
            else if let rollback=sourceRollback, rollback.request == pending.request,
                    rollback.decoder == decoder.currentSessionGeneration,
                    rollback.identity == (qualitySession?.pending ?? qualitySession?.current)?.identity {
                if let last=captureTargetLastVideoSequence, !MirrorControlCodec.sequenceAtOrAfter(sequence, last &+ 1) { return true }
                if admitCaptureContinuationOnQueue(sequence: sequence, decoder: rollback.decoder, isIDR: isIDR) {
                    captureTargetLastVideoSequence=sequence
                    submitCaptureTargetFrameOnQueue(frame, generation: rollback.decoder)
                }
            }
            return true
        }
        if captureTargets.awaitingReattachIDR {
            guard captureTargets.anchorReattachedSource(sequence: sequence, isIDR: isIDR) else { return true }
        }
        guard let applied=captureTargets.applied,
              MirrorControlCodec.sequenceAtOrAfter(sequence, applied.firstFrame) else { return true }
        if captureTargetDecodeStarted { decodeCaptureTargetFrameOnQueue(frame) }
        else { captureTargetVideo.append(frame);advanceCaptureTargetVideoOnQueue() }
        return true
    }
    private func restoreCaptureTargetAfterRollbackOnQueue(_ result: CaptureTargetResult, selection: CaptureTargetState.Pending?) -> Bool {
        guard let selection, !selection.accepted, let rollback=sourceRollback, rollback.request == selection.request,
              qualitySession?.applied?.identity == rollback.identity, rollback.decoder == decoder.currentSessionGeneration,
              let state=mirrorControl.currentState, state.revision > 0, let kind=result.kind else { return false }
        if kind == .extend {
            guard state.mode == .virtualDisplay else { return false }
        } else {
            guard state.epoch == result.epoch, state.source == result.source, state.geometry != nil,
                  state.firstFrame != nil, state.mode == .viewOnly || state.mode == .awaitingPresentation || state.mode == .active else { return false }
        }
        guard captureTargets.restoreRollbackPresentation(result, previous: selection.previousCatalogue,
                                                         firstFrame: rollback.firstFrame) else { return false }
        // The host confirmed the same source after the rollback presented. Keep that decoder
        // and its dependency chain for the next inter frame while the normal input fences hold.
        captureTargetMirrorRevisionAtTap=state.revision-1
        let owner=CaptureTargetDecoderOwner(session: captureTargets.session, generation: connectionGeneration,
            transaction: result.transaction, owner: result.owner, epoch: result.epoch, source: result.source,
            decoder: rollback.decoder, kind: kind, mirrorEpoch: state.epoch)
        mirrorDecoderLock.lock();captureTargetDecoderOwner=owner;mirrorDecoderOwner=nil;mirrorDecoderLock.unlock()
        captureTargetDecodeStarted=true
        return true
    }
    private func sendCaptureTargetRecoveryOnQueue(_ applied: CaptureTargetResult) {
        guard !captureAvailability.wireSuspended, captureTargets.applied == applied, wireAuthenticatedGeneration == connectionGeneration,
              committedTransportGeneration == connectionGeneration, let payload=try? applied.recoveryPayload() else { return }
        sendWireMessage(type: .videoFeedback, payload: payload, sequence: 0, flags: CaptureTargetProtocol.recoveryFlag)
    }
    private func startCaptureTargetRecoveryOnQueue() {
        guard !captureAvailability.wireSuspended, let applied=captureTargets.applied else { return }
        cancelCaptureTargetRecoveryOnQueue()
        let token=UUID(), session=captureTargets.session
        captureTargetRecoveryToken=token
        if !captureTargetDecodeStarted { sendCaptureTargetRecoveryOnQueue(applied) }
        for second in 1...5 {
            scheduleCaptureTargetCallback(TimeInterval(second), recovery: true) { [weak self] in
                guard let self, self.captureTargetRecoveryToken == token, self.captureTargets.session == session,
                      let current = self.captureTargets.applied, current.transaction == applied.transaction,
                      self.captureTargets.inputBlocked, !self.captureAvailability.inputBlocked else { return }
                if second == 5 { self.abandonCaptureTargetPresentationOnQueue() }
                else { self.sendCaptureTargetRecoveryOnQueue(current) }
            }
        }
    }
    private func recoverCaptureTargetDecodeRootOnQueue() {
        guard !captureAvailability.wireSuspended, captureTargets.applied != nil else { return }
        // Keep an existing attempt's deadline. A decoder failure never extends its five-second budget.
        if captureTargetRecoveryToken != nil {
            captureTargetDecodeStarted=false;captureTargetLastVideoSequence=nil;captureTargetVideo.reset()
            if let applied=captureTargets.applied { sendCaptureTargetRecoveryOnQueue(applied) }
            return
        }
        captureTargets.requireFreshPresentation(session: captureTargets.session)
        mirrorControl.setCaptureTargetInputBlocked(true)
        retireCaptureTargetDecoderOnQueue();advanceCaptureTargetVideoOnQueue()
        startCaptureTargetRecoveryOnQueue();publishMirrorStateOnQueue()
    }
    private func captureTargetPacketIsCurrent(_ data: Data) -> Bool {
        guard data.count >= 16, data[0] == 0x53, data[1] == 0x43 else { return true }
        if data[5] == WireMessageType.sourceSwitchRequest.rawValue {
            guard data.count == 56, let request=captureTargets.pending?.request else { return false }
            return data.loadLittleEndian(UInt64.self, at: 24) == request.transaction &&
                data.loadLittleEndian(UInt64.self, at: 32) == request.owner
        }
        if data[5] == WireMessageType.videoFeedback.rawValue,
           data.loadLittleEndian(UInt16.self, at: 6) == CaptureTargetProtocol.recoveryFlag {
            guard data.count == 40, let applied=captureTargets.applied else { return false }
            return data.loadLittleEndian(UInt64.self, at: 16) == applied.owner &&
                data.loadLittleEndian(UInt64.self, at: 24) == applied.epoch &&
                data.loadLittleEndian(UInt64.self, at: 32) == applied.source
        }
        return true
    }

    private var currentMirrorDecoderOwner: MirrorDecoderOwner? {
        mirrorDecoderLock.lock(); defer { mirrorDecoderLock.unlock() }; return mirrorDecoderOwner
    }

    private func telemetryGeneration(forDecoder generation: UInt64) -> UInt64 {
        mirrorDecoderLock.lock()
        defer { mirrorDecoderLock.unlock() }
        if let owner = secureDecoderOwner, owner.decoder == generation { return owner.network }
        if let owner = remoteUdpDecoderOwner, owner.decoder == generation { return owner.network }
        if let owner = focusDecoderOwner, owner.decoder == generation { return owner.network }
        if let owner = connectionDecoder, owner.decoder == generation { return owner.network }
        if let owner = captureTargetDecoderOwner, owner.decoder == generation { return owner.generation }
        if let owner = mirrorDecoderOwner, owner.decoder == generation { return owner.connection }
        return generation
    }

    // MARK: - Connection control (casting only, CC-01 through CC-21)
    private func connectionPairingMatches(_ credential: TrustedHostCredential?) -> Bool {
        guard let credential, let original = connectionSelectedCredential else { return false }
        return credential.fingerprint == original.fingerprint && credential.hostID == original.hostID &&
            credential.deviceID == original.deviceID && credential.secret == original.secret
    }
    private func selectedUsbCredentialOnQueue() -> TrustedHostCredential? {
        dispatchPrecondition(condition: .onQueue(networkQueue))
        #if targetEnvironment(simulator)
        if let load = usbIdentityCredentialLoadForTesting { return load() }
        #endif
        let fingerprint = connectionSelectedCredential?.fingerprint ?? trustedHostFingerprintStore.load()
        guard let fingerprint, trustedHostCleanup[fingerprint] == nil else { return nil }
        return trustedCredentialStore.load(fingerprint: fingerprint)
    }

    private var usbControlTLSAwaitingProof: Bool {
        usbControlTLSUpgrade?.advertisedAt != nil && wireAuthenticatedGeneration != connectionGeneration
    }

    private func requiresUsbControlTLS(_ credential: TrustedHostCredential?) -> Bool {
        guard let credential else { return false }
        return credential.usbControlTLSSeen == true || usbTLSAdvertisedHosts.contains(credential.fingerprint)
    }

    private func prepareUsbControlTLSOnQueue(_ candidate: NWConnection) {
        resetUsbControlTLSOnQueue()
        guard let port = usbListener?.port, let credential = selectedUsbCredentialOnQueue(),
              !connectionHandoffInProgress || connectionPairingMatches(credential) else { return }
        let generation = connectionGeneration
        usbControlTLSUpgrade = USBControlTLSUpgrade(listenerPort: port, peer: candidate.endpoint,
             credential: credential, queue: networkQueue, loadIdentity: { [weak self] in
                 #if targetEnvironment(simulator)
                 if let identity = self?.usbServerTLSIdentityForTesting { return identity }
                 #endif
                 return USBServerTLSIdentity()
             }) { [weak self, weak candidate] advertisedAt in
                guard let self, let candidate, self.connection === candidate,
                      self.connectionGeneration == generation else { return }
                self.networkQueue.asyncAfter(deadline: advertisedAt + USBControlTLSUpgrade.budget) { [weak self, weak candidate] in
                    guard let self, let candidate, self.connection === candidate,
                          self.connectionGeneration == generation, self.usbControlTLSAwaitingProof,
                          self.wireReceiveActiveGeneration != generation else { return }
                    self.failSecureUsbOnQueue(.deadlineExceeded)
                }
                if self.selectedUsbCredentialOnQueue() != credential { self.failSecureUsbOnQueue(.identityUnavailable) }
            }
    }

    private func resetUsbControlTLSOnQueue() {
        usbControlTLSUpgrade?.removeRegistration()
        usbControlTLSUpgrade = nil
    }

    private func beginUsbControlTLSProofOnQueue(_ owner: NWConnection, generation: UInt64) {
        guard usbIdentity.phase == .initial else { return }
        let proofDeadline = DispatchTime.now() + USBControlTLSUpgrade.budget
        guard let upgrade = usbControlTLSUpgrade, let advertisedAt = upgrade.advertisedAt,
              DispatchTime.now() < advertisedAt + USBControlTLSUpgrade.budget,
              upgrade.peerVerified,
              let metadata = owner.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata,
              selectedUsbCredentialOnQueue() == upgrade.credential else { failSecureUsbOnQueue(.identityUnavailable); return }
        let version = sec_protocol_metadata_get_negotiated_tls_protocol_version(metadata.securityProtocolMetadata)
        guard version == .TLSv12 || version == .TLSv13 else { failSecureUsbOnQueue(); return }
        if connectionHandoffInProgress { logSwitch(.tlsOK, route: .usb) }
        // A completed handshake authenticates the pinned peer that made this offer.
        usbTLSAdvertisedHosts.insert(upgrade.credential.fingerprint)
        let now = connectionControlNow()
        guard usbIdentity.offer(flags: USBSessionIdentityProof.offerFlag, credential: upgrade.credential,
                                now: now, tlsLeafHash: upgrade.leafHash) == USBSessionIdentityProof.optInFlag,
              let hello = usbIdentity.clientHello(name: "iPad", now: now) else { failSecureUsbOnQueue(); return }
        usbReadinessPongWrittenGeneration = generation
        let deadline = DispatchWorkItem { [weak self] in
            guard let self, self.connectionGeneration == generation, self.usbControlTLSAwaitingProof else { return }
            self.failSecureUsbOnQueue(.deadlineExceeded)
        }
        usbIdentityDeadline = deadline
        networkQueue.asyncAfter(deadline: proofDeadline, execute: deadline)
        if connectionHandoffInProgress { logSwitch(.authSent, route: .usb) }
        sendWireMessage(type: .clientHello, payload: hello, sequence: 0)
    }

    private func failSecureUsbOnQueue(_ reason: ConnectionReason = .proofFailed) {
        journalSetupFailure(reason == .deadlineExceeded ? .failure("setup_timeout", "usb_proof_deadline") : .failure("auth", "usb_proof_failed"))
        if connectionHandoffInProgress {
            if let old = connection, handleConnectionRetirementOnQueue(connection: old, generation: connectionGeneration) { return }
            logSwitch(.tlsFailed, route: .usb, reason: reason)
            if recoverConnectionControlOnQueue(.identityUnavailable) { return }
        } else {
            teardownCurrentSession()
        }
        setState(.disconnected(reason: "Secure USB connection failed - reconnect or re-pair"))
    }

    private func receiveUsbIdentityOnQueue(_ message: WireMessage, generation: UInt64) {
        dispatchPrecondition(condition: .onQueue(networkQueue))
        let header = message.header
        let receivedAt = connectionControlNow()
        usbIdentity.tick(now: receivedAt)
        if header.type == .ping, !usbControlTLSAwaitingProof {
            let selected = selectedUsbCredentialOnQueue()
            guard message.payload.count == 16 else {
                handleStreamError("Expected a 16-byte SCDP Ping before USB session commit."); return
            }
            if header.flags & USBControlTLSUpgrade.flag != 0 {
                failSecureUsbOnQueue()
                return
            }
            if requiresUsbControlTLS(selected) { failSecureUsbOnQueue(); return }
            var credential = header.flags & USBSessionIdentityProof.offerFlag != 0 ? selected : nil
            if connectionHandoffInProgress && !connectionPairingMatches(credential) { credential = nil }
            let flags = usbIdentity.offer(flags: header.flags, credential: credential, now: receivedAt)
            if flags == USBSessionIdentityProof.optInFlag {
                // Start at receipt, including credential lookup and Pong write time.
                let deadline = DispatchWorkItem { [weak self] in
                    guard let self, generation == self.connectionGeneration,
                          self.wireAuthenticatedGeneration == nil else { return }
                    let pongPending = self.usbReadinessPongWrittenGeneration != generation
                    guard pongPending || self.usbIdentity.pending else { return }
                    let remaining = self.usbIdentity.remainingBudget(now: self.connectionControlNow())
                    if remaining > 0, let deadline = self.usbIdentityDeadline {
                        // Recheck the injected monotonic clock; an early timer
                        // cannot shorten the original receipt-based budget.
                        self.networkQueue.asyncAfter(deadline: .now() + remaining, execute: deadline)
                        return
                    }
                    self.journal(.failure("setup_timeout", "usb_identity_deadline"))
                    self.usbIdentity.abandon()
                    if pongPending { self.handleStreamError("USB readiness Pong write timed out.", setupFailure: nil) }
                    else { self.finishUsbIdentityOnQueue(generation: generation, identified: false) }
                }
                usbIdentityDeadline = deadline
                networkQueue.asyncAfter(deadline: .now() + max(0, receivedAt + 5 - connectionControlNow()), execute: deadline)
            }
            sendWireMessage(type: .pong, payload: message.payload, sequence: header.sequence, flags: flags) { [weak self] error in
                guard let self, generation == self.connectionGeneration,
                      self.wireAuthenticatedGeneration == nil else { return }
                guard error == nil else {
                    self.usbIdentity.abandon()
                    self.handleStreamError("USB readiness Pong write failed.", setupFailure: error.map(ConnectionJournal.Event.networkError)); return
                }
                self.usbReadinessPongWrittenGeneration = generation
                if flags == USBSessionIdentityProof.optInFlag {
                    guard self.usbIdentity.remainingBudget(now: self.connectionControlNow()) > 0,
                          let hello = self.usbIdentity.clientHello(name: "iPad", now: self.connectionControlNow()) else {
                        self.finishUsbIdentityOnQueue(generation: generation, identified: false); return
                    }
                    if self.connectionHandoffInProgress { self.logSwitch(.authSent, route: .usb) }
                    self.sendWireMessage(type: .clientHello, payload: hello, sequence: 0)
                } else if !self.usbIdentity.pending {
                    self.finishUsbIdentityOnQueue(generation: generation, identified: false)
                }
            }
            return
        }
        guard usbIdentity.optedIn else {
            handleStreamError("Expected a 16-byte SCDP Ping before USB session commit."); return
        }
        if header.type == .trustedDeviceChallenge {
            guard let proof = usbIdentity.answer(message.payload, flags: header.flags, now: connectionControlNow()) else {
                finishUsbIdentityOnQueue(generation: generation, identified: false); return
            }
            sendWireMessage(type: .trustedDeviceProof, payload: proof, sequence: 0)
            return
        }
        if header.type == .trustedAuthResult {
            let live = selectedUsbCredentialOnQueue()
            if !usbControlTLSAwaitingProof && requiresUsbControlTLS(live) { failSecureUsbOnQueue(); return }
            let identified = usbIdentity.result(message.payload, flags: header.flags, currentCredential: live, now: connectionControlNow())
            if identified, var credential = live {
                if usbControlTLSAwaitingProof, credential.usbControlTLSSeen != true {
                    credential.usbControlTLSSeen = true
                    guard trustedCredentialStore.save(credential) else { failSecureUsbOnQueue(); return }
                }
                trustedCredential = credential
            }
            finishUsbIdentityOnQueue(generation: generation, identified: identified)
            return
        }
        if usbIdentity.pending {
            usbIdentity.abandon()
            finishUsbIdentityOnQueue(generation: generation, identified: false)
            return
        }
        handleStreamError("Expected a 16-byte SCDP Ping before USB session commit.")
    }
    private func finishUsbIdentityOnQueue(generation: UInt64, identified: Bool) {
        dispatchPrecondition(condition: .onQueue(networkQueue))
        guard generation == connectionGeneration, wireAuthenticatedGeneration == nil,
              wireReceiveActiveGeneration == generation,
              usbReadinessPongWrittenGeneration == generation,
              let current = connection, current === usbScdpConnection else { return }
        usbIdentityDeadline?.cancel(); usbIdentityDeadline = nil
        if !identified { usbIdentity.abandon() }
        guard identified else {
            journalSetupFailure(.failure("auth", "usb_identity_unverified"))
            if usbControlTLSAwaitingProof { failSecureUsbOnQueue(); return }
            if connectionHandoffInProgress { recoverConnectionControlOnQueue(.identityUnavailable); return }
            teardownCurrentSession()
            setState(.disconnected(reason: "USB host identity could not be verified. Pair over Wi-Fi first or update the PC host."))
            return
        }
        wireAuthenticatedGeneration = generation
        resetUsbControlTLSOnQueue()
        pairedControlGeneration = identified ? generation : nil
        commitLegacyTransport(generation: generation)
        print("[IPAD][USB_SCDP_READY] generation=\(generation)")
        recordUsbLifecycleDiagnostic("[USB_SCDP_READY] generation=\(generation)")
        if usbIdentity.optedIn { recordDiagnosticLine("[USB_IDENTITY] event=finished identified=\(identified ? 1 : 0)") }
        negotiateConnectionControlOnQueue()
    }
    private func connectionControlNow() -> TimeInterval {
        #if targetEnvironment(simulator)
        if let clock = connectionControlNowForTesting { return clock() }
        #endif
        return ProcessInfo.processInfo.systemUptime
    }
    private func captureReadinessNow() -> TimeInterval {
        captureReadinessClock.now(at: connectionControlNow())
    }
    private static func isAdaptiveControlPacket(_ data: Data) -> Bool {
        guard data.count >= WireProtocol.headerSize,
              data.loadLittleEndian(UInt32.self, at: 0) == WireProtocol.magic else { return false }
        return (93...99).contains(data[5]) ||
            (data[5] == WireMessageType.ping.rawValue &&
             data.loadLittleEndian(UInt16.self, at: 6) == AdaptiveMediaProtocol.probeFlag)
    }

    private func adaptivePacketIsCurrent(_ data: Data) -> Bool {
        guard Self.isAdaptiveControlPacket(data) else { return true }
        guard adaptiveQualityTransport, !connectionHandoffInProgress,
              wireAuthenticatedGeneration == connectionGeneration, committedTransportGeneration == connectionGeneration,
              let connection = activeControlConnection, qualityConnectionID == ObjectIdentifier(connection) else { return false }
        if data[5] == WireMessageType.ping.rawValue {
            return qualityProbe.matchesRequest(Data(data.dropFirst(WireProtocol.headerSize)),
                                               sequence: data.loadLittleEndian(UInt32.self, at: 12))
        }
        // Hello has the nonce first; all other outbound DS2 messages put
        // Owner immediately after the common eight-byte prefix.
        let ownerOffset = data[5] == WireMessageType.qualityHello.rawValue ? 40 : 24
        guard qualityProbe.phase == .enabled, data.count >= ownerOffset + 8,
              let session = qualitySession, session.castingRoute == castingAdaptiveRoute else { return false }
        return data.loadLittleEndian(UInt64.self, at: ownerOffset) == session.owner
    }

    private func connectionControlPacketIsCurrent(_ data: Data) -> Bool {
        if data.count == TouchWireProtocol.packetSize { return !connectionSwitch.inputBlocked }
        guard data.count >= 16 else { return true }
        guard adaptivePacketIsCurrent(data) else { return false }
        if connectionSwitch.inputBlocked && [UInt8(37), 38, 40, 41, 53, 64, 65, 67, 82, 83].contains(data[5]) {
            // Ownership was checked when the terminal was encoded. New input may
            // never leak out of the reliable queue after route admission closes.
            return !CaptureAvailabilityProtocol.isNewInputPacket(data) && !isNewRemoteV2InputPacket(data)
        }
        guard (76...79).contains(data[5]) else { return true }
        guard connectionSwitch.enabled, pairedControlGeneration == connectionGeneration else { return false }
        let payload = Data(data.dropFirst(16))
        if data[5] == 78 {
            guard let request = connectionSwitch.pending?.request else { return false }
            return (try? request.encode()) == payload
        }
        guard data[5] == 76, let hello = try? ConnectionHello.decode(payload) else { return false }
        if hello.kind == .optIn { return true }
        guard let proof = connectionProof, let pending = connectionSwitch.pending,
              hello.transaction == pending.request.transaction, hello.owner == pending.request.owner,
              hello.revision == pending.request.revision, hello.token == proof.token else { return false }
        return hello.kind == .resumeProof && pending.accepted && hello.target == pending.request.target &&
            hello.proof == proof.resumeHello().proof
    }
    public func refreshConnectionStatus() {
        networkQueue.async { [weak self] in
            guard let self, self.connectionSwitch.pending == nil,
                  let payload = self.connectionSwitch.refresh() else { return }
            self.sendWireMessage(type: .connectionHello, payload: payload, sequence: 0)
        }
    }
    public func reconnectConnectionOverWifi() {
        reconnectConnectionOverWifi(confirm: nil)
    }

    func reconnectConnectionOverWifi(confirm: ConfirmReconnect?) {
        let generation = connectionGenerationClock.current
        networkQueue.async { [weak self] in
            guard let self, self.connectionGeneration == generation else { return }
            self.invalidateReconnectQuestion()
            self.reconnectConnectionOverWifi(generation: generation, confirmed: [], confirm: confirm)
        }
    }

    private func reconnectConnectionOverWifi(generation: UInt64, confirmed: Set<UUID>, confirm: ConfirmReconnect?) {
        guard capabilities.allowsCasting, connectionGeneration == generation, connectionSwitch.offersReconnect,
              let endpoint = connectionSelectedEndpoint ?? loadWifiReconnectEndpoint(),
              WifiReconnectTargetPolicy.isCasting(endpoint: endpoint) else { return }
        if needsTransferConfirmation(generation: generation, confirmed: confirmed, confirm: confirm, retry: { network, active in
            network.reconnectConnectionOverWifi(generation: generation, confirmed: active, confirm: confirm)
        }) { return }
        resetConnectionControlOnQueue()
        if connection != nil { journal(.disconnect("manual_reconnect")) }
        teardownCurrentSession()
        usbListenerExplicitlyStarted = false
        usbListener?.cancel(); usbListener = nil
        setState(.disconnected(reason: ""))
        beginDialOnQueue(endpoint, intent: nil)
    }
    private func logSwitch(_ event: ConnectionSwitchDiagnostic, route: ConnectionRoute, reason: ConnectionReason = .none,
                           source: ConnectionSwitchDiagnostic.Source? = nil) {
        guard let start = switchDiagnosticStart else { return }
        let elapsed = Int(max(0, connectionControlNow() - start) * 1000)
        recordDiagnosticLine(ConnectionSwitchDiagnostic.line(event, route: route, reason: reason,
            attempt: wifiRollbackAttempt, elapsedMs: elapsed, source: source))
    }
    private func publishConnectionControlOnQueue() {
        dispatchPrecondition(condition: .onQueue(networkQueue))
        if connectionLastInputFence != connectionSwitch.inputBlocked {
            connectionLastInputFence = connectionSwitch.inputBlocked
            recordDiagnosticLine("[CONNECTION_CONTROL] event=input_fence blocked=\(connectionLastInputFence ? 1 : 0)")
        }
        mirrorControl.setConnectionInputBlocked(connectionSwitch.inputBlocked)
        refreshClipboardOnQueue()
        let value = connectionSwitch
        if value.pending?.accepted != true || value.pending?.rollingBack == true { switchPictureTarget = nil }
        let heldRoute = switchPictureTarget
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            // Publication order follows networkQueue; no secret context is copied to UI.
            if self.retainedSwitchRoute != heldRoute { self.retainedSwitchRoute = heldRoute }
            self.connectionSwitchState = value
        }
    }
    private func eraseConnectionProofOnQueue() {
        connectionProof?.erase(); connectionProof = nil
    }
    private func handleConnectionSwitchUSBCandidateOnQueue(_ candidate: NWConnection) -> Bool {
        guard capabilities.allowsUSB else { candidate.cancel(); return true }
        guard let pending = connectionSwitch.pending else { return false }
        if pending.protectedUSB && !pending.accepted && !pending.rollingBack {
            if pending.probeAnswered { holdConnectionSwitchUSBCandidateOnQueue(candidate) }
            else { startUSBHandoffProbeOnQueue(candidate) }
            return true
        }
        guard connectionHandoffInProgress else { return false }
        if pending.accepted && pending.request.target == .wifi && !pending.rollingBack {
            // Separate socket callbacks can deliver the host's restored USB dial before Wi-Fi loss.
            holdConnectionSwitchUSBCandidateOnQueue(candidate)
        } else if pending.rollbackRoute == .usb || pending.accepted && pending.request.target == .usb && !pending.rollingBack {
            if connectionExpectedRetirement, let old = connection {
                _ = handleConnectionRetirementOnQueue(connection: old, generation: connectionGeneration, source: .usbCandidate)
            }
            if connection == nil && !connectionExpectedRetirement,
               let current = connectionSwitch.pending, current.request == pending.request,
               current.rollbackRoute == pending.rollbackRoute {
                installUsbCandidate(candidate, preserveContinuation: true)
            } else { cancelSwitchCandidate(candidate, source: .candidateBusy) }
        } else { cancelSwitchCandidate(candidate, source: .rollbackRoute) }
        return true
    }
    private func cancelSwitchCandidate(_ candidate: NWConnection, source: ConnectionSwitchDiagnostic.Source) {
        logSwitch(.cancelled, route: .usb, reason: connectionSwitch.issue ?? .localOperation, source: source)
        candidate.cancel()
    }
    private func holdConnectionSwitchUSBCandidateOnQueue(_ candidate: NWConnection) {
        guard connectionUSBCandidate == nil else { cancelSwitchCandidate(candidate, source: .duplicateCandidate); return }
        connectionUSBCandidate = candidate
        #if targetEnvironment(simulator)
        connectionUSBCandidateHeldForTesting?()
        #endif
    }
    private func promoteConnectionSwitchUSBCandidateOnQueue() {
        guard let candidate = connectionUSBCandidate else { return }
        connectionUSBCandidate = nil
        if !handleConnectionSwitchUSBCandidateOnQueue(candidate) { cancelSwitchCandidate(candidate, source: .promotion) }
    }
    private func discardConnectionSwitchUSBCandidateOnQueue(source: ConnectionSwitchDiagnostic.Source = .cleanup) {
        guard let candidate = connectionUSBCandidate else { return }
        connectionUSBCandidate = nil
        cancelSwitchCandidate(candidate, source: source)
    }
    private func retireUSBListenerDuringWifiAttemptOnQueue() -> Bool {
        guard let pending = connectionSwitch.pending, pending.accepted, pending.request.target == .wifi,
              !pending.rollingBack else { return false }
        discardConnectionSwitchUSBCandidateOnQueue(source: .listener)
        closeUSBListenerOnQueue()
        return true
    }
    private func closeUSBListenerOnQueue() {
        guard let listener = usbListener else { return }
        listener.stateUpdateHandler = nil; listener.newConnectionHandler = nil
        listener.cancel(); usbListener = nil; listenerGeneration &+= 1
    }
    private func startUSBHandoffProbeOnQueue(_ probe: NWConnection) {
        guard role == .primary else { probe.cancel(); return }
        guard let pending = connectionSwitch.pending, pending.sent,
              pending.originGeneration == connectionGeneration,
              !connectionUSBProbeAttempted else { probe.cancel(); return }
        connectionUSBProbeAttempted = true
        connectionUSBProbe = probe
        connectionUSBProbeDeadline = connectionControlNow() + ConnectionControlProtocol.usbProbeWait
        probe.stateUpdateHandler = { [weak self, weak probe] state in
            guard let self, let probe, self.connectionUSBProbe === probe else { return }
            switch state {
            case .failed, .cancelled:
                self.logSwitch(.probeFailed, route: .usb, reason: .connectionLost)
                self.closeUSBHandoffProbeOnQueue()
            default: break
            }
        }
        probe.start(queue: networkQueue)
        let length = ConnectionControlProtocol.usbProbeLength
        probe.receive(minimumIncompleteLength: length, maximumLength: length + 1) { [weak self, weak probe] data, _, _, error in
            guard let self, let probe, self.connectionUSBProbe === probe else { return }
            guard error == nil, let data, data.count == length else {
                self.logSwitch(.probeFailed, route: .usb, reason: error == nil ? .proofFailed : .connectionLost)
                self.closeUSBHandoffProbeOnQueue(); return
            }
            // Prepare and the probe arrive on different sockets. Either callback can arrive first.
            self.connectionUSBProbeFrame = data
            self.answerUSBHandoffProbeOnQueue()
        }
        networkQueue.asyncAfter(deadline: .now() + ConnectionControlProtocol.usbProbeWait) { [weak self, weak probe] in
            guard let self, let probe, self.connectionUSBProbe === probe else { return }
            self.logSwitch(.probeFailed, route: .usb, reason: .peerTimeout)
            self.closeUSBHandoffProbeOnQueue()
        }
    }
    private func answerUSBHandoffProbeOnQueue() {
        let now = connectionControlNow()
        guard let probe = connectionUSBProbe, let frame = connectionUSBProbeFrame,
              let deadline = connectionUSBProbeDeadline, let proof = connectionProof else { return }
        guard !expireConnectionControlOnQueue(now: now), now < deadline,
              let pong = proof.usbProbeReply(to: frame),
              connectionSwitch.markUSBProbeAnswered(generation: connectionGeneration, now: now) else {
            logSwitch(.probeFailed, route: .usb, reason: now >= deadline ? .peerTimeout : .proofFailed)
            closeUSBHandoffProbeOnQueue(); return
        }
        connectionUSBProbeFrame = nil
        logSwitch(.probeVerified, route: .usb)
        probe.send(content: pong, completion: .contentProcessed { [weak self, weak probe] _ in
            guard let self, let probe, self.connectionUSBProbe === probe else { return }
            self.closeUSBHandoffProbeOnQueue()
        })
    }
    private func closeUSBHandoffProbeOnQueue() {
        connectionUSBProbe?.stateUpdateHandler = nil
        connectionUSBProbe?.cancel(); connectionUSBProbe = nil
        connectionUSBProbeFrame = nil; connectionUSBProbeDeadline = nil
    }
    private func closeRoutePreparationOnQueue() {
        cancelCastingPreflightOnQueue()
        closeUSBHandoffProbeOnQueue(); connectionUSBProbeAttempted = false
        discardConnectionSwitchUSBCandidateOnQueue()
        connectionListenerCompletion = nil; connectionListenerPreparationAt = nil
        if !usbListenerExplicitlyStarted && activeTransportKind == .wifi { closeUSBListenerOnQueue() }
    }
    private func resetConnectionControlOnQueue(preserveFailure: Bool = false) {
        dispatchPrecondition(condition: .onQueue(networkQueue))
        connectionOperation = UUID(); connectionStatusTimer?.cancel(); connectionStatusTimer = nil
        connectionRollbackRetry?.cancel(); connectionRollbackRetry = nil
        closeRoutePreparationOnQueue(); eraseConnectionProofOnQueue()
        connectionHandoffInProgress = false; connectionExpectedRetirement = false
        pairedControlGeneration = nil; trustedProofGeneration = nil; connectionAdvertisement = 0
        connectionSelectedCredential = nil
        usbIdentity = USBSessionIdentityProof(); usbReadinessPongWrittenGeneration = nil
        usbIdentityDeadline?.cancel(); usbIdentityDeadline = nil
        resetConnectionPresentationOnQueue()
        switchDiagnosticStart = nil
        if !preserveFailure { connectionSwitch.begin(generation: connectionGeneration) }
        publishConnectionControlOnQueue()
    }
    private func startConnectionStatusTimerOnQueue() {
        guard connectionStatusTimer == nil else { return }
        let operation = connectionOperation
        let timer = DispatchSource.makeTimerSource(queue: networkQueue)
        timer.schedule(deadline: .now() + 0.25, repeating: 0.25)
        timer.setEventHandler { [weak self] in
            guard let self, self.connectionOperation == operation else { return }
            self.connectionStatusTickOnQueue()
        }
        connectionStatusTimer = timer; timer.resume()
    }
    private func expireConnectionControlOnQueue(now: TimeInterval) -> Bool {
        if connectionSwitch.shouldTryRollbackAfterTimeout(now: now),
           connectionSwitch.beginRollback(reason: .deadlineExceeded, now: now) {
            startConnectionRollbackOnQueue()
            return true
        }
        let hadPending = connectionSwitch.pending != nil
        connectionSwitch.tick(now: now)
        guard hadPending, connectionSwitch.pending == nil else { return false }
        if connectionSwitch.offersReconnect {
            failConnectionControlOnQueue(.deadlineExceeded, retainMessage: true)
            return true
        }
        if connectionHandoffInProgress && !connectionSwitch.inputBlocked {
            finishConnectionControlOnQueue()
            publishConnectionControlOnQueue()
        }
        return false
    }
    private func connectionStatusTickOnQueue() {
        dispatchPrecondition(condition: .onQueue(networkQueue))
        let now = connectionControlNow()
        if expireConnectionControlOnQueue(now: now) { return }
        if let start = connectionListenerPreparationAt,
           now < start || now - start >= ConnectionControlProtocol.listenerWait {
            rejectConnectionPreflightOnQueue(.peerTimeout); return
        }
        publishConnectionControlOnQueue()
    }
    private func negotiateConnectionControlOnQueue() {
        guard role == .primary else { return }
        guard capabilities.allowsCasting else { return }
        guard !remoteInputConnection, wireAuthenticatedGeneration == connectionGeneration,
              pairedControlGeneration == connectionGeneration else { return }
        defer { refreshClipboardOnQueue() }
        if connectionSwitch.generation != connectionGeneration {
            if connectionHandoffInProgress {
                guard connectionAdvertisement & ConnectionControlProtocol.advertisementFlag != 0 else { return }
                guard let original = connectionSelectedCredential, connectionPairingMatches(trustedCredential) else {
                    recoverConnectionControlOnQueue(.identityUnavailable); return
                }
                if let route = connectionSwitch.pending?.rollbackRoute {
                    guard committedConnectionRoute == route,
                          route != .wifi || verifiedHostFingerprint == original.fingerprint &&
                            connectionAdvertisement & ConnectionControlProtocol.protectedHandoffFlag != 0,
                          connectionSwitch.bindRollback(generation: connectionGeneration, route: route,
                              authenticated: true, now: connectionControlNow()) else {
                        failConnectionControlOnQueue(.identityUnavailable); return
                    }
                    // Ordinary paired authentication and OptIn establish the restored route.
                    logSwitch(.rollbackAuthenticated, route: route)
                } else {
                    guard let proof = connectionProof,
                      connectionSwitch.bindReplacement(generation: connectionGeneration, route: committedConnectionRoute,
                          authenticated: true, now: connectionControlNow()) else {
                        recoverConnectionControlOnQueue(.identityUnavailable); return
                    }
                    let optIn = connectionSwitch.advertise(flags: connectionAdvertisement, authenticated: true, generation: connectionGeneration)
                    guard let payload = try? proof.resumeHello().encode() else { recoverConnectionControlOnQueue(.proofFailed); return }
                    sendWireMessage(type: .connectionHello, payload: payload, sequence: 0)
                    if committedConnectionRoute == .wifi, connectionAdvertisement & ConnectionControlProtocol.protectedHandoffFlag != 0,
                       let optIn {
                        sendWireMessage(type: .connectionHello, payload: optIn, sequence: 0)
                    }
                    logSwitch(.resumeSent, route: proof.target)
                    publishConnectionControlOnQueue(); return
                }
            } else { connectionSwitch.begin(generation: connectionGeneration) }
        }
        if let payload = connectionSwitch.advertise(flags: connectionAdvertisement, authenticated: true, generation: connectionGeneration) {
            sendWireMessage(type: .connectionHello, payload: payload, sequence: 0)
            startConnectionStatusTimerOnQueue()
            recordDiagnosticLine("[CONNECTION_CONTROL] event=opt_in")
        }
        publishConnectionControlOnQueue()
    }
    @MainActor public func requestConnectionRoute(_ route: ConnectionRoute, askPC: Bool = false,
                                                 retirePanelInput: (() -> Void)? = nil) {
        requestConnectionRoute(route, askPC: askPC, confirm: nil, retirePanelInput: retirePanelInput)
    }

    @MainActor func requestConnectionRoute(_ route: ConnectionRoute, askPC: Bool = false,
                                           confirm: ConfirmReconnect?, retirePanelInput: (() -> Void)?) {
        guard role == .primary, capabilities.allowsCasting else { return }
        let generation = connectionGenerationClock.current
        checkConnectionRoute(route, askPC: askPC, generation: generation, confirmed: [],
                             confirm: confirm, retirePanelInput: retirePanelInput)
    }

    @MainActor private func checkConnectionRoute(_ route: ConnectionRoute, askPC: Bool, generation: UInt64,
                                                confirmed: Set<UUID>, confirm: ConfirmReconnect?,
                                                retirePanelInput: (() -> Void)?, ticket: UInt64? = nil) {
        guard networkQueue.sync(execute: {
            if let ticket {
                guard reconnectQuestionClock.current == ticket else { return false }
            } else { invalidateReconnectQuestion() }
            guard connectionGeneration == generation, !screenSwitchInProgressOnQueue,
                  connectionSwitch.pending == nil else { return false }
            return !needsTransferConfirmation(generation: generation, confirmed: confirmed, confirm: confirm) { network, active in
                let revision = network.reconnectQuestionClock.current
                DispatchQueue.main.async {
                    network.checkConnectionRoute(route, askPC: askPC, generation: generation, confirmed: active,
                        confirm: confirm, retirePanelInput: retirePanelInput, ticket: revision)
                }
            }
        }) else { return }
        // Existing UI cancellation releases contacts/keys before the serialized request fence.
        retirePanelInput?()
        captureTargetRetireInput?()
        networkQueue.async { [weak self] in
            guard let self, self.connectionGeneration == generation, !self.remoteInputConnection,
                  !self.screenSwitchInProgressOnQueue,
                  self.pairedControlGeneration == self.connectionGeneration else { return }
            if self.connectionSwitch.needsRefresh {
                if let payload = self.connectionSwitch.refresh() { self.sendWireMessage(type: .connectionHello, payload: payload, sequence: 0) }
                return
            }
            guard let request = self.connectionSwitch.select(route, askPC: askPC, now: self.connectionControlNow()),
                  let payload = try? request.encode() else { self.publishConnectionControlOnQueue(); return }
            self.routeApprovedTransfers = confirmed
            let verifiesWifi = route == .wifi && self.activeTransportKind == .usb
            if !verifiesWifi { self.retirePendingAdaptiveOnQueue() }
            self.switchDiagnosticStart = self.connectionControlNow()
            self.wifiRollbackAttempt = 0
            self.connectionSwitch.deferRequestSend()
            self.connectionSelectedCredential = self.trustedCredential
            self.resetPointerSessionOnQueue()
            self.publishConnectionControlOnQueue()
            self.startConnectionStatusTimerOnQueue()
            let operation = self.connectionOperation
            let send = { [weak self] in
                guard let self, self.connectionOperation == operation, self.connectionGeneration == generation,
                      self.connectionSwitch.pending?.request == request else { return }
                // The host cannot withdraw a sent request. Recheck after either asynchronous preflight.
                guard !self.keepRouteForTransferOnQueue() else { return }
                guard self.connectionSwitch.markRequestSent(transaction: request.transaction, now: self.connectionControlNow()) else {
                    self.rejectConnectionPreflightOnQueue(.staleRevision); return
                }
                if verifiesWifi { self.retirePendingAdaptiveOnQueue() }
                self.sendWireMessage(type: .connectionSelectRequest, payload: payload, sequence: 0)
                self.publishConnectionControlOnQueue()
                self.logSwitch(.request, route: route)
            }
            #if targetEnvironment(simulator)
            if let gate = self.routePreflightForTesting { gate(send); return }
            #endif
            if route == .usb && self.activeTransportKind == .wifi { self.ensureRouteUsbListenerOnQueue(ready: send) }
            else if verifiesWifi {
                guard let fingerprint = self.connectionSelectedCredential?.fingerprint else {
                    self.rejectConnectionPreflightOnQueue(.identityUnavailable); return
                }
                let saved = [self.connectionSelectedEndpoint, self.loadWifiReconnectEndpoint()].compactMap { $0 }
                let routes = self.castingReconnectEndpoints(saved: saved, fingerprint: fingerprint)
                self.probeCastingRoutesOnQueue(routes[...], fingerprint: fingerprint,
                    deadline: ProcessInfo.processInfo.systemUptime + 5, ready: send)
            } else { send() }
        }
    }

    private func cancelCastingPreflightOnQueue() {
        castingPreflight?.stateUpdateHandler = nil
        castingPreflight?.cancel()
        castingPreflight = nil
    }

    private func probeCastingRoutesOnQueue(_ routes: ArraySlice<NWEndpoint>, fingerprint: String,
                                           deadline: TimeInterval, identityMismatch: Bool = false, ready: @escaping () -> Void) {
        let remaining = deadline - ProcessInfo.processInfo.systemUptime
        guard remaining > 0, let endpoint = routes.first else {
            rejectConnectionPreflightOnQueue(identityMismatch ? .wrongDevice : .listenerClosed); return
        }
        var mismatch = identityMismatch
        let tls = NWProtocolTLS.Options()
        sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv12)
        sec_protocol_options_set_verify_block(tls.securityProtocolOptions, { _, trust, complete in
            let trustRef = sec_trust_copy_ref(trust).takeRetainedValue()
            guard let leaf = SecTrustGetCertificateAtIndex(trustRef, 0) else { complete(false); return }
            let matches = Self.certificateFingerprint(leaf) == fingerprint
            if !matches { mismatch = true }
            complete(matches)
        }, networkQueue)
        let probe = makeWifiConnection(to: endpoint, using: NWParameters(tls: tls, tcp: NWProtocolTCP.Options()))
        castingPreflight = probe
        let transaction = connectionSwitch.pending?.request.transaction
        let finish: (Bool) -> Void = { [weak self, weak probe] verified in
            guard let self, let probe, self.castingPreflight === probe else { return }
            self.cancelCastingPreflightOnQueue()
            guard let pending = self.connectionSwitch.pending, !pending.sent,
                  pending.request.transaction == transaction, pending.originGeneration == self.connectionGeneration else { return }
            if verified, self.trustedHostCleanup[fingerprint] == nil {
                self.connectionSelectedEndpoint = endpoint
                ready()
            } else {
                self.probeCastingRoutesOnQueue(routes.dropFirst(), fingerprint: fingerprint, deadline: deadline,
                                               identityMismatch: mismatch, ready: ready)
            }
        }
        probe.stateUpdateHandler = { state in
            switch state {
            case .ready: finish(true)
            case .waiting, .failed, .cancelled: finish(false)
            default: break
            }
        }
        networkQueue.asyncAfter(deadline: .now() + min(2, remaining / Double(routes.count))) { finish(false) }
        probe.start(queue: networkQueue)
    }

    private func receiveConnectionControlOnQueue(_ message: WireMessage, generation: UInt64) {
        guard !remoteInputConnection, connectionSwitch.enabled, pairedControlGeneration == generation,
              generation == connectionGeneration, message.header.flags == 0 else {
            handleStreamError("Unnegotiated connection control message."); return
        }
        let now = connectionControlNow()
        if expireConnectionControlOnQueue(now: now) { return }
        do {
            if message.header.type == .connectionState {
                let value = try ConnectionControlState.decode(message.payload)
                if value.phase == .snapshot {
                    if connectionSwitch.receive(value, generation: generation, now: now) {
                        recordDiagnosticLine("[CONNECTION_CONTROL] event=state revision=\(value.revision) route=\(value.current.rawValue)")
                        if connectionSwitch.pending?.rollingBack == true { advanceConnectionVideoOnQueue() }
                    }
                } else {
                    guard connectionSwitch.preparing(value, generation: generation, now: now) else { return }
                    guard connectionProof == nil else { return } // never refresh an active proof/deadline
                    let target: ConnectionRoute = value.phase == .prepareUSB ? .usb : .wifi
                    connectionProof = ConnectionProofContext(target: target, transaction: value.transaction, owner: value.owner,
                        revision: value.revision, token: value.token, challenge: value.challenge, secret: value.secret)
                    if target == .usb { answerUSBHandoffProbeOnQueue() }
                    else if connectionSelectedEndpoint == nil { rejectConnectionPreflightOnQueue(.listenerClosed) }
                }
            } else {
                let value = try ConnectionSelectResult.decode(message.payload)
                let wasRollingBack = connectionSwitch.pending?.rollingBack == true
                guard connectionSwitch.receive(value, generation: generation, now: now) else { return }
                recordDiagnosticLine("[CONNECTION_CONTROL] event=result status=\(value.status.rawValue) reason=\(value.reason.rawValue)")
                switch value.status {
                case .accepted:
                    guard let proof = connectionProof, proof.token == value.token,
                          proof.target == value.target else {
                        failConnectionControlOnQueue(.proofFailed); return
                    }
                    closeUSBHandoffProbeOnQueue()
                    connectionHandoffInProgress = true; connectionExpectedRetirement = true
                    decoder.fenceCaptureContinuation()
                    resetAdaptiveMediaOnQueue(preserveHostPreference: true)
                    reconnectWorkItem?.cancel(); reconnectWorkItem = nil
                    cancelUsbCandidateArbitration(reason: "connection_change_accepted")
                    // Fence the drawable now. Retirement owns decoder cleanup.
                    mirrorControl.beginSession(0, preservingUserStop: true)
                    mirrorControl.setConnectionInputBlocked(true)
                    switchPictureTarget = value.target
                    logSwitch(.accepted, route: value.target)
                    publishConnectionControlOnQueue()
                    if value.target == .usb { promoteConnectionSwitchUSBCandidateOnQueue() }
                case .completed:
                    connectionCompleted = value; advanceConnectionVideoOnQueue()
                case .failed:
                    if wasRollingBack && !connectionSwitch.inputBlocked {
                        finishConnectionControlOnQueue()
                    } else if connectionSwitch.pending?.rollingBack == true {
                        if !wasRollingBack { startConnectionRollbackOnQueue() }
                    } else {
                        failConnectionControlOnQueue(value.reason, retainMessage: true)
                    }
                case .alreadyActive, .denied, .permissionRequired, .unavailable, .busy:
                    logSwitch(value.status == .alreadyActive ? .alreadyActive : .declined, route: value.target, reason: value.reason)
                    closeRoutePreparationOnQueue(); eraseConnectionProofOnQueue()
                    connectionSelectedCredential = nil
                }
            }
            publishConnectionControlOnQueue()
        } catch { handleStreamError("Malformed connection control message.") }
    }
    private func ensureRouteUsbListenerOnQueue(ready: @escaping () -> Void) {
        guard role == .primary else { return }
        guard capabilities.allowsUSB else { rejectAdmission(.usbTransport); return }
        dispatchPrecondition(condition: .onQueue(networkQueue))
        if let listener = usbListener, case .ready = listener.state { ready(); return }
        guard connectionListenerCompletion == nil, activeTransportKind == .wifi else { return }
        connectionListenerCompletion = ready
        connectionListenerPreparationAt = connectionControlNow()
        if usbListener == nil {
            let port: UInt16
            #if targetEnvironment(simulator)
            port = connectionListenerPortForTesting ?? 42042
            #else
            port = 42042
            #endif
            createOrdinaryUsbListenerOnQueue(port: port)
        }
    }
    // The PC may end the old connection once it has the request, so no transfer starts until the change ends.
    private var routeChangeSentOnQueue: Bool { connectionSwitch.pending?.sent == true }

    private func keepRouteForTransferOnQueue() -> Bool {
        guard let pending = connectionSwitch.pending, !pending.sent,
              pending.originGeneration == connectionGeneration,
              !transferActivities.isSubset(of: routeApprovedTransfers) else { return false }
        connectionSwitch.keepCurrentTransfer()
        connectionSelectedCredential = nil
        closeRoutePreparationOnQueue()
        eraseConnectionProofOnQueue()
        publishConnectionControlOnQueue()
        beginAdaptiveProbeOnQueue()
        return true
    }

    private func rejectConnectionPreflightOnQueue(_ reason: ConnectionReason) {
        // This path never touches incumbent connection/parser/decoder/generation or manual USB intent.
        guard let pending = connectionSwitch.pending else {
            closeRoutePreparationOnQueue(); eraseConnectionProofOnQueue(); return
        }
        if pending.accepted { failConnectionControlOnQueue(reason); return }
        // A local preflight error cannot withdraw an already sent 78. Retain
        // proof and input ownership until the host answers or the state expires.
        guard !pending.sent else { return }
        guard pending.originGeneration == connectionGeneration, let incumbent = connection,
              wireAuthenticatedGeneration == connectionGeneration,
              committedTransportGeneration == connectionGeneration, transportState == .streaming else {
            failConnectionControlOnQueue(.connectionLost); return
        }
        let alive: Bool
        if activeTransportKind == .wifi { alive = isWifiConnectionReadyOnQueue(incumbent, generation: connectionGeneration) }
        else if case .ready = incumbent.state { alive = true }
        else { alive = false }
        guard alive else { failConnectionControlOnQueue(.connectionLost); return }
        recordDiagnosticLine("[CONNECTION_CONTROL] event=preflight_failed reason=\(reason.rawValue)")
        closeRoutePreparationOnQueue(); eraseConnectionProofOnQueue()
        connectionSwitch.preflightFailed(reason: reason)
        connectionSelectedCredential = nil
        publishConnectionControlOnQueue()
    }
    private func handleConnectionRetirementOnQueue(connection old: NWConnection, generation: UInt64,
                                                   source: ConnectionSwitchDiagnostic.Source = .stream) -> Bool {
        guard connectionHandoffInProgress, connectionExpectedRetirement,
              let pending = connectionSwitch.pending, pending.accepted,
              pending.originGeneration == generation, connection === old else { return false }
        connectionExpectedRetirement = false
        logSwitch(.retirement, route: committedConnectionRoute, source: source)
        // Retain the ordinary listener and bounded transaction through expected retirement.
        old.stateUpdateHandler = nil
        journal(.disconnect("handoff"))
        teardownCurrentSession()
        pairedControlGeneration = nil; connectionAdvertisement = 0
        resetConnectionPresentationOnQueue()
        if pending.request.target == .usb {
            guard let listener = usbListener, case .ready = listener.state else {
                recoverConnectionControlOnQueue(.listenerClosed); return true
            }
            committedConnectionRoute = .usb; reconnectEnabled = false
            connectionSwitch.waitingForPeer()
            setState(.listening)
        } else {
            guard let endpoint = connectionSelectedEndpoint, WifiReconnectTargetPolicy.isCasting(endpoint: endpoint),
                  let fingerprint = connectionSelectedCredential?.fingerprint else {
                failConnectionControlOnQueue(.identityUnavailable); return true
            }
            // Keep USB listening until Wi-Fi actually presents.
            usbListenerExplicitlyStarted = true
            committedConnectionRoute = .wifi
            connectionSwitch.waitingForPeer()
            setState(.disconnected(reason: ""))
            connectOnQueue(to: endpoint, expectedFingerprint: fingerprint)
        }
        publishConnectionControlOnQueue(); return true
    }
    @discardableResult private func recoverConnectionControlOnQueue(_ reason: ConnectionReason) -> Bool {
        // Waiting and media errors can precede the terminal socket callback.
        if reason == .connectionLost, let old = connection,
           handleConnectionRetirementOnQueue(connection: old, generation: connectionGeneration) { return true }
        logSwitch(.recover, route: committedConnectionRoute, reason: reason)
        if reason == .connectionLost, connectionSwitch.pending?.rollbackRoute == .usb,
           committedConnectionRoute == .usb, usbListener != nil, connection != nil {
            // An interrupted restore dial spends the existing rollback budget.
            // Retire its authority so the next dial must authenticate afresh.
            connectionSwitch.resetRollbackAttempt()
            journal(.disconnect("connection_lost"))
            teardownCurrentSession()
            resetConnectionPresentationOnQueue()
            setState(.listening)
            publishConnectionControlOnQueue()
            return true
        }
        if connectionSwitch.pending?.rollbackRoute == .wifi && reason == .connectionLost {
            connectionSwitch.resetRollbackAttempt()
        } else if !connectionSwitch.beginRollback(reason: reason, now: connectionControlNow()) {
            failConnectionControlOnQueue(reason)
            return false
        }
        startConnectionRollbackOnQueue()
        return true
    }
    private func startConnectionRollbackOnQueue() {
        if let route = connectionSwitch.pending?.rollbackRoute {
            logSwitch(.rollbackStart, route: route, reason: connectionSwitch.issue ?? .connectionLost)
        }
        if connectionSwitch.pending?.rollbackRoute == .usb {
            connectionHandoffInProgress = true; connectionExpectedRetirement = false
            reconnectEnabled = false
            reconnectWorkItem?.cancel(); reconnectWorkItem = nil
            eraseConnectionProofOnQueue()
            if connection != nil { journal(.disconnect("rollback")) }
            if connection != nil { teardownCurrentSession() }
            resetConnectionPresentationOnQueue()
            usbListenerExplicitlyStarted = true
            committedConnectionRoute = .usb
            setState(.listening)
            if usbListener == nil {
                #if targetEnvironment(simulator)
                let port = connectionListenerPortForTesting ?? 42042
                #else
                let port: UInt16 = 42042
                #endif
                createOrdinaryUsbListenerOnQueue(port: port)
            }
            promoteConnectionSwitchUSBCandidateOnQueue()
            publishConnectionControlOnQueue()
        } else { startWifiRollbackAttemptOnQueue() }
    }
    private func startWifiRollbackAttemptOnQueue() {
        guard let endpoint = connectionSelectedEndpoint, connectionSelectedCredential != nil else {
            failConnectionControlOnQueue(.identityUnavailable); return
        }
        connectionHandoffInProgress = true; connectionExpectedRetirement = false
        reconnectEnabled = false
        reconnectWorkItem?.cancel(); reconnectWorkItem = nil
        eraseConnectionProofOnQueue(); closeRoutePreparationOnQueue()
        usbListenerExplicitlyStarted = false
        closeUSBListenerOnQueue()
        if connection != nil { journal(.disconnect("rollback")) }
        if connection != nil { teardownCurrentSession() }
        resetConnectionPresentationOnQueue()
        setState(.disconnected(reason: "Reconnecting over Wi-Fi."))
        guard !expireConnectionControlOnQueue(now: connectionControlNow()) else { return }
        publishConnectionControlOnQueue()
        connectionRollbackRetry?.cancel()
        let operation = connectionOperation
        let retry = DispatchWorkItem { [weak self] in
            guard let self, self.connectionOperation == operation,
                  self.connectionSwitch.pending?.rollingBack == true, self.connection == nil,
                  !self.expireConnectionControlOnQueue(now: self.connectionControlNow()) else { return }
            self.connectionRollbackRetry = nil
            self.wifiRollbackAttempt += 1
            self.logSwitch(.wifiRollback, route: .wifi, reason: self.connectionSwitch.issue ?? .connectionLost)
            self.connectOnQueue(to: endpoint)
        }
        connectionRollbackRetry = retry
        networkQueue.asyncAfter(deadline: .now() + 1, execute: retry)
    }
    private func resetConnectionPresentationOnQueue() {
        resetConnectionVideoOnQueue()
        connectionCompleted = nil
        connectionDisplayRequest = nil; connectionDisplayReady = false; connectionReadyDisplay = nil
        mirrorDecoderLock.lock(); connectionDecoder = nil; mirrorDecoderLock.unlock()
    }
    private func resetConnectionVideoOnQueue() {
        connectionVideo.reset(); connectionVideoStarted = false
        connectionVideoInFlight = nil; connectionVideoPresentationRoot = nil
        connectionVideoHasPresentedRoot = false; connectionVideoNeedsIDR = false
    }
    private func trackConnectionDisplayRequestOnQueue(_ request: UInt32) {
        if connectionSwitch.pending?.rollingBack == true, connectionDisplayRequest != request {
            connectionSwitch.invalidateRollbackDisplay()
            resetConnectionPresentationOnQueue()
        }
        connectionDisplayRequest = request; connectionDisplayReady = false
    }
    private func failConnectionControlOnQueue(_ reason: ConnectionReason, retainMessage: Bool = false) {
        logSwitch(.failed, route: committedConnectionRoute, reason: reason)
        let retireReplacement = connectionHandoffInProgress
        connectionOperation = UUID()
        connectionRollbackRetry?.cancel(); connectionRollbackRetry = nil
        if !retainMessage { connectionSwitch.cancel(reason: reason) }
        closeRoutePreparationOnQueue(); eraseConnectionProofOnQueue()
        connectionSelectedCredential = nil; connectionHandoffInProgress = false; connectionExpectedRetirement = false
        reconnectWorkItem?.cancel(); reconnectWorkItem = nil; reconnectEnabled = false
        resetConnectionPresentationOnQueue()
        connectionStatusTimer?.cancel(); connectionStatusTimer = nil
        if retireReplacement {
            // No automatic bounce or unproven replacement remains after Accepted.
            usbListenerExplicitlyStarted = false
            closeUSBListenerOnQueue()
            if connection != nil { journal(.disconnect("handoff_failed")) }
            if connection != nil { teardownCurrentSession() } else { transportTelemetry.stopLogging() }
            setState(.disconnected(reason: "Connection change failed"))
        }
        switchDiagnosticStart = nil
        publishConnectionControlOnQueue()
    }
    private func finishConnectionControlOnQueue() {
        eraseConnectionProofOnQueue(); connectionSelectedCredential = nil
        connectionHandoffInProgress = false; connectionExpectedRetirement = false
        if committedConnectionRoute == .wifi {
            usbListenerExplicitlyStarted = false
            reconnectEnabled = true
        } else if committedConnectionRoute == .usb {
            usbListenerExplicitlyStarted = true
        }
        closeRoutePreparationOnQueue()
        connectionCompleted = nil
        mirrorControl.setConnectionInputBlocked(false)
        logSwitch(connectionSwitch.phase == .declined ? .restored : .presented,
                  route: committedConnectionRoute, reason: connectionSwitch.issue ?? .none)
        switchDiagnosticStart = nil
        beginAdaptiveProbeOnQueue()
    }
    private func submitVideoOnQueue(
        _ data: Data, sequence: UInt32, isIDR: Bool, lengthPrefixed: Bool, receivedAt: TimeInterval
    ) {
        if isIDR, committedRealtimeMode == RealtimeTransportMode.wifiRTP {
            wifiMediaReceiver.decoderDidSubmit(sequence: sequence, generation: connectionGeneration,
                decoderGeneration: decoder.currentSessionGeneration)
        }
        decoder.processInputData(data, sequence: sequence, isIDR: isIDR,
                                 isLengthPrefixed: lengthPrefixed, receivedAt: receivedAt,
                                 phoneCodec: classicRemote ? activeVideoCodec : nil)
    }

    private func consumeConnectionVideoOnQueue(_ data: Data, sequence: UInt32, isIDR: Bool,
        lengthPrefixed: Bool, receivedAt: TimeInterval, domain: ConnectionFrameDomain) -> Bool {
        if connectionHandoffInProgress {
            guard let pending = connectionSwitch.pending else { return false }
            // Old-route frames cannot acquire replacement ownership.
            guard pending.originGeneration != connectionGeneration else { return true }
        } else {
            guard connectionVideoDraining, let owner = currentConnectionDecoder,
                  owner.network == connectionGeneration, owner.domain == domain else { return false }
        }
        guard !captureAvailability.wireSuspended else { return true }
        let frame = CaptureTargetVideoBuffer.Frame(data: data, sequence: sequence, isIDR: isIDR,
            lengthPrefixed: lengthPrefixed, receivedAt: receivedAt)
        if connectionVideoStarted {
            guard isIDR || !connectionVideoNeedsIDR || !connectionVideo.frames.isEmpty else { return true }
            if connectionVideo.append(frame, continuesDecodeChain: !connectionVideoNeedsIDR) {
                drainConnectionVideoOnQueue()
            } else {
                recoverConnectionVideoChainOnQueue(after: sequence)
            }
        } else { connectionVideo.append(frame); advanceConnectionVideoOnQueue() }
        return true
    }

    private var connectionVideoDraining: Bool {
        connectionVideoInFlight != nil || connectionVideoNeedsIDR || !connectionVideo.frames.isEmpty
    }

    private func drainConnectionVideoOnQueue() {
        // Only the root may enter the renderer before its first presentation.
        // Afterward, each decode completion admits at most one buffered unit.
        guard connectionVideoInFlight == nil, connectionVideoPresentationRoot == nil,
              let owner = currentConnectionDecoder, owner.network == connectionGeneration,
              let frame = connectionVideo.popFirst() else { return }
        guard admitCaptureContinuationOnQueue(sequence: frame.sequence, decoder: owner.decoder, isIDR: frame.isIDR) else {
            recoverConnectionVideoChainOnQueue(after: frame.sequence)
            return
        }
        if frame.isIDR {
            connectionVideoNeedsIDR = false
            if !connectionVideoHasPresentedRoot {
                connectionVideoPresentationRoot = frame.sequence
                connectionSwitch.observeIDR(sequence: frame.sequence, domain: owner.domain,
                    decoder: owner.decoder, generation: owner.network)
            }
        }
        connectionVideoInFlight = frame.sequence
        submitVideoOnQueue(frame.data, sequence: frame.sequence, isIDR: frame.isIDR,
                           lengthPrefixed: frame.lengthPrefixed, receivedAt: frame.receivedAt)
    }

    private func connectionVideoDroppedOnQueue(sequence: UInt32, decoder generation: UInt64) {
        guard connectionVideoStarted, connectionHandoffInProgress || connectionVideoDraining,
              let owner = currentConnectionDecoder, owner.decoder == generation,
              owner.network == connectionGeneration else { return }
        if connectionVideoInFlight == sequence { connectionVideoInFlight = nil }
        if connectionVideoPresentationRoot == sequence {
            connectionVideoPresentationRoot = nil
            connectionSwitch.invalidateDecodeRoot(generation: owner.network)
            publishConnectionControlOnQueue()
        }
        recoverConnectionVideoChainOnQueue(after: sequence)
    }

    private func recoverConnectionVideoChainOnQueue(after sequence: UInt32) {
        if let next = connectionVideo.frames.first, next.isIDR, next.sequence != sequence,
           MirrorControlCodec.sequenceAtOrAfter(next.sequence, sequence) {
            drainConnectionVideoOnQueue()
            return
        }
        connectionVideo.reset()
        guard !connectionVideoNeedsIDR else { return }
        connectionVideoNeedsIDR = true
        guard !captureAvailability.inputBlocked else { return }
        requestVideoRecoveryOnQueue()
    }

    private func requestVideoRecoveryOnQueue() {
        if !remoteInputConnection { transportTelemetry.recordRecoveryNeeded(generation: connectionGeneration) }
        if committedRealtimeMode == RealtimeTransportMode.wifiRTP {
            wifiMediaReceiver.requestImmediateRecoveryFeedback(generation: connectionGeneration)
        } else if let recovery = mirrorControl.presentationRecoveryRequest() {
            sendWireMessage(type: .mirrorAction, payload: recovery, sequence: 0)
        } else {
            sendVideoFeedback(reportDecodeLoss: true)
        }
    }
    private var currentConnectionDecoder: (network: UInt64, decoder: UInt64, domain: ConnectionFrameDomain)? {
        mirrorDecoderLock.lock(); defer { mirrorDecoderLock.unlock() }; return connectionDecoder
    }
    private func advanceConnectionVideoOnQueue() {
        guard let pending = connectionSwitch.pending, (pending.rollingBack || connectionCompleted != nil),
              connectionSwitch.generation == connectionGeneration, connectionDisplayReady,
              let request = connectionDisplayRequest, !connectionVideoStarted,
              committedTransportGeneration == connectionGeneration else { return }
        let now = connectionControlNow()
        guard !expireConnectionControlOnQueue(now: now) else { return }
        let domain: ConnectionFrameDomain = committedRealtimeMode == RealtimeTransportMode.wifiRTP ? .rtp : .scst
        if let state = mirrorControl.currentState, state.mode != .virtualDisplay {
            guard let geometry = state.geometry, state.firstFrame != nil,
                  let ready = connectionReadyDisplay,
                  geometry.frameWidth == Int(ready.width), geometry.frameHeight == Int(ready.height) else { return }
        } else if mirrorControl.currentState == nil && connectionAdvertisement & 0x4000 != 0 { return }
        let firstFrame: UInt32
        if pending.rollingBack {
            guard connectionSwitch.hasRollbackSnapshot else { return }
            connectionSwitch.noteRollbackReady(now: now)
            guard let sequence = connectionVideo.frames.first?.sequence else { return }
            firstFrame = sequence
        } else {
            guard let completed = connectionCompleted, completed.frameDomain == domain else { return }
            firstFrame = completed.firstFrame
        }
        guard connectionVideo.hasRoot(firstFrame: firstFrame) else { connectionVideo.reset(); return }
        guard nextMirrorDecoder != UInt64.max else { failConnectionControlOnQueue(.startFailed); return }
        nextMirrorDecoder += 1
        let owner = (network: connectionGeneration, decoder: nextMirrorDecoder, domain: domain)
        mirrorDecoderLock.lock(); connectionDecoder = owner; mirrorDecoderOwner = nil; captureTargetDecoderOwner = nil; mirrorDecoderLock.unlock()
        decoder.invalidate(waitForCompletion: false); decoder.beginSession(generation: owner.decoder)
        if activeVideoCodec == .h264 {
            guard let sets = captureTargetH264ParameterSets, sets.count == 2,
                  decoder.configureH264(sps: sets[0], pps: sets[1]) else { failConnectionControlOnQueue(.startFailed); return }
        }
        connectionSwitch.expectDisplay(request: request, decoder: owner.decoder, generation: connectionGeneration)
        connectionSwitch.displayReady(request: request, generation: connectionGeneration, now: now)
        connectionVideoStarted = true
        drainConnectionVideoOnQueue()
        publishConnectionControlOnQueue()
    }
    #if targetEnvironment(simulator)
    var reconnectRouteForTesting: ((NWEndpoint, String?) -> Void)?

    func retrySavedRouteForTesting() {
        networkQueue.sync { connectSavedWifiOnQueue() }
    }

    func installTrustedHostStoresForTesting(credentials: any TrustedHostCredentialBacking,
                                          pins: any TrustedHostCredentialBacking) {
        networkQueue.sync {
            trustedCredentialStore = TrustedHostCredentialStore(backing: credentials)
            trustedHostFingerprintStore = TrustedHostFingerprintStore(backing: pins)
        }
    }

    func setPairedHostForTesting(endpoint: NWEndpoint, credential: TrustedHostCredential) {
        networkQueue.sync {
            connectionSelectedEndpoint = endpoint
            verifiedHostFingerprint = credential.fingerprint
            trustedCredential = credential
            pairedControlGeneration = connectionGeneration
        }
    }

    var connectionUSBCandidateHeldForTesting: (() -> Void)?
    func stageConnectionPresentationForTesting(state: ConnectionSwitchState, request: UInt32, receivedAt: TimeInterval) {
        networkQueue.sync {
            connectionSwitch = state
            connectionHandoffInProgress = true
            switchPictureTarget = state.pending?.request.target
            connectionDisplayRequest = request
            connectionDisplayReady = true
            pairedControlGeneration = connectionGeneration
            connectionVideoReceivedAtForTesting = receivedAt
        }
    }

    func setConnectionIdentityForTesting(verified: Bool, hostID: Data? = nil) {
        networkQueue.sync {
            pairedControlGeneration = verified ? connectionGeneration : nil
            if let hostID {
                trustedCredential = TrustedHostCredential(fingerprint: "", hostID: hostID, deviceID: Data(),
                                                          secret: Data(), sessionID: Data())
            }
        }
    }
    private var castingFixturePort: NWEndpoint.Port?
    func seedRouteEndpointForTesting(host: NWEndpoint.Host = .ipv4(.loopback), port: NWEndpoint.Port = 27015) {
        networkQueue.sync {
            castingFixturePort = port
            connectionSelectedEndpoint = .hostPort(host: host, port: 27015)
        }
    }
    func connectionIncumbentIsCurrentForTesting(_ peer: NWConnection) -> Bool {
        networkQueue.sync { connection === peer && activeTransportKind == .wifi && !usbListenerExplicitlyStarted }
    }
    func configureUsbIdentityForTesting() {
        networkQueue.sync {
            committedConnectionRoute = .usb; usbListenerExplicitlyStarted = true
            usbScdpConnection = connection; pairedControlGeneration = nil
            usbIdentity = USBSessionIdentityProof(); usbReadinessPongWrittenGeneration = nil; connectionAdvertisement = 0
            wireAuthenticatedGeneration = nil; committedTransportGeneration = nil
        }
    }
    func configureAuthenticationForTesting(confirmed: Bool, fingerprint: String, endpoint: NWEndpoint,
                                           credentials: any TrustedHostCredentialBacking,
                                           pins: any TrustedHostCredentialBacking, target: Bool = false) {
        networkQueue.sync {
            trustedCredentialStore = TrustedHostCredentialStore(backing: credentials)
            trustedHostFingerprintStore = TrustedHostFingerprintStore(backing: pins)
            if target {
                wireParser.reset(generation: connectionGeneration)
                beginTargetOnQueue(endpoint: endpoint)
            }
            connectionSelectedEndpoint = endpoint
            if remoteInputConnection && !target { remoteUdpRequested = remoteUDPPreferred(hostID: nil) }
            wireAuthenticatedGeneration = nil; committedTransportGeneration = nil
            verifiedHostFingerprint = fingerprint; verifiedHostIdentityCode = "fixture"
            hostIdentityConfirmed = confirmed; hostIdentityConfirmationRequired = !confirmed
            wifiAuthentication.begin(confirmed: confirmed)
            setState(confirmed ? .connecting : .awaitingHostIdentity)
            if confirmed { sendTrustedClientHello(generation: connectionGeneration) }
        }
    }
    func expireTargetForTesting(_ generation: UInt64) { networkQueue.sync { expireTarget(generation) } }
    func receiveTargetWireForTesting(type: WireMessageType, payload: Data, generation: UInt64) {
        networkQueue.sync {
            let bytes = wirePacket(type: type, payload: payload, sequence: 0, flags: 0)
            wireParser.consume(bytes, generation: generation) { [weak self] event in
                self?.handleWireParserEvent(event, generation: generation)
            }
        }
    }
    var authenticationDeviceIDForTesting: Data { trustedDeviceID }
    func setConnectionCredentialForTesting(_ credential: TrustedHostCredential) {
        networkQueue.sync { trustedCredential = credential }
    }
    func receiveIdentityWireForTesting(type: WireMessageType, payload: Data, flags: UInt16 = 0, sequence: UInt32 = 0) {
        networkQueue.sync {
            handleWireMessage(WireMessage(header: WireHeader(type: type, flags: flags, payloadLength: payload.count,
                sequence: sequence), payload: payload, firstByteAt: 0), generation: connectionGeneration)
        }
    }
    func reportRouteStreamLossForTesting() {
        networkQueue.sync { handleStreamError("Connection change transport waiting.") }
    }
    func retireConnectionRouteForTesting() {
        networkQueue.sync {
            if let old = connection { _ = handleConnectionRetirementOnQueue(connection: old, generation: connectionGeneration) }
        }
    }
    var usbIdentityBoundForTesting: Bool { networkQueue.sync { pairedControlGeneration == connectionGeneration } }
    func rearmUSBListenerForTesting() {
        networkQueue.async { self.createOrdinaryUsbListenerOnQueue(port: 42042) }
    }
    var preparedUSBListenerPortForTesting: NWEndpoint.Port? { networkQueue.sync { usbListener?.port } }
    var connectionProofPresentForTesting: Bool { networkQueue.sync { connectionProof != nil } }
    func captureContinuationForTesting(sequence: UInt32, decoder: UInt64, isIDR: Bool) {
        dispatchPrecondition(condition: .onQueue(networkQueue))
        captureAvailability.noteFrameReceived(sequence: sequence)
        _ = admitCaptureContinuationOnQueue(sequence: sequence, decoder: decoder, isIDR: isIDR)
    }
    func connectionStatusTickForTesting() { networkQueue.sync { connectionStatusTickOnQueue() } }
    #endif
    private func beginOwnedDecoderSession(networkGeneration generation: UInt64) {
        if !connectionHandoffInProgress {
            resetConnectionVideoOnQueue()
            mirrorDecoderLock.lock(); connectionDecoder = nil; mirrorDecoderLock.unlock()
        }
        if captureTargetOwnsPresentation { abandonCaptureTargetPresentationOnQueue() }
        guard let state = mirrorControl.currentState else {
            if wifiLegacyFallbackGeneration == generation {
                // RTP and SCST frame numbers can collide on the same socket.
                // The successor must have a distinct render/decode identity.
                guard nextMirrorDecoder != UInt64.max else { handleStreamError("Route decoder identity exhausted."); return }
                nextMirrorDecoder += 1
                mirrorDecoderLock.lock()
                connectionDecoder = (generation, nextMirrorDecoder, .scst)
                mirrorDecoderOwner = nil
                mirrorDecoderLock.unlock()
                decoder.beginSession(generation: nextMirrorDecoder)
            } else {
                decoder.beginSession(generation: generation)
            }
            return
        }
        guard generation & 0x8000_0000_0000_0000 == 0, nextMirrorDecoder != UInt64.max else {
            handleStreamError("Physical-source decoder identity exhausted."); return
        }
        nextMirrorDecoder += 1
        let owner = MirrorDecoderOwner(connection: generation, decoder: nextMirrorDecoder, epoch: state.epoch, source: state.source)
        mirrorDecoderLock.lock(); mirrorDecoderOwner = owner; mirrorDecoderLock.unlock()
        decoder.beginSession(generation: owner.decoder)
    }
    private func receiveCaptureAvailabilityOnQueue(_ payload: Data, flags: UInt16, generation: UInt64) {
        defer { refreshRemoteUdpOnQueue() }
        let wasWireSuspended = captureAvailability.wireSuspended
        switch captureAvailability.receive(payload, flags: flags, generation: generation) {
        case .ignored(let reason):
            recordDiagnosticLine("[CAPTURE_AVAILABILITY] ignored=\(reason)")
            return
        case .suspended(let retireInput):
            manualReconnectPresentation = nil
            captureReadinessClock.setSuspended(captureAvailability.inputBlocked, at: connectionControlNow())
            mirrorControl.setCaptureSuspended(captureAvailability.inputBlocked)
            wifiMediaReceiver.setCaptureSuspended(true)
            controlChannelWriter.discardPending(where: CaptureAvailabilityProtocol.isNewInputPacket)
            if !wasWireSuspended || retireInput {
                captureTargetVideo.reset(); connectionVideo.reset()
                if connectionVideoStarted {
                    connectionVideoInFlight = nil
                    connectionVideoNeedsIDR = true
                    if connectionVideoPresentationRoot != nil {
                        connectionVideoPresentationRoot = nil
                        connectionSwitch.invalidateDecodeRoot(generation: connectionGeneration)
                        publishConnectionControlOnQueue()
                    }
                }
                qualityBaselineIDRs.removeAll(keepingCapacity: true)
                decoder.fenceCaptureContinuation()
            }
            if retireInput {
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.connectionGenerationClock.current == generation else { return }
                    self.captureTargetRetireInput?()
                }
            }
        case .updated:
            // Input waits for the first picture. If that picture is lost, recovery must still work.
            wifiMediaReceiver.setCaptureSuspended(false)
            // RTP can lose that picture before the decoder sees it, with no earlier frame to show the gap.
            if wasWireSuspended, committedRealtimeMode == RealtimeTransportMode.wifiRTP {
                wifiMediaReceiver.requestImmediateRecoveryFeedback(generation: connectionGeneration)
            }
        }
        if remoteClipboardLease.nonce != nil { tickRemoteClipboard() }
        publishMirrorStateOnQueue()
    }
    private func admitCaptureContinuationOnQueue(sequence: UInt32, decoder: UInt64, isIDR: Bool) -> Bool {
        if let value = qualitySession?.pending ?? qualitySession?.current {
            let floor = qualitySession?.frameFloor ?? value.firstFrame
            guard let frame = qualitySession?.frameIdentity(sequence), frame >= floor else { return false }
            self.decoder.authorizeAdaptiveFrame(sequence:sequence)
        }
        let admitted = captureAvailability.admitFrame(sequence: sequence, decoder: decoder, isIDR: isIDR, generation: connectionGeneration)
        if admitted, captureAvailability.mayPresent(sequence: sequence, decoder: decoder) {
            self.decoder.authorizeCaptureOutput(sequence: sequence, generation: decoder)
            if isIDR, !qualityBaselinePresented, castingAdaptiveRoute != nil {
                if qualityBaselineDecoder != decoder || qualityBaselineIDRs.count >= 64 {
                    qualityBaselineIDRs.removeAll(keepingCapacity: true)
                }
                qualityBaselineDecoder = decoder
                qualityBaselineIDRs.insert(sequence)
            }
        }
        return admitted
    }
    private func observeCaptureContinuationOnQueue(sequence: UInt32, decoder: UInt64, decoded: Bool, presented: Bool) {
        guard wireAuthenticatedGeneration == connectionGeneration,
              self.decoder.currentSessionGeneration == decoder,
              captureAvailability.observeFrame(sequence: sequence, decoder: decoder, decoded: decoded,
                presented: presented, generation: connectionGeneration) else { return }
        refreshRemoteUdpOnQueue()
        mirrorControl.setCaptureSuspended(false)
        captureReadinessClock.setSuspended(false, at: connectionControlNow())
        wifiMediaReceiver.setCaptureSuspended(false)
        publishMirrorStateOnQueue()
    }
    private func publishMirrorStateOnQueue() {
        if !remoteInputConnection { refreshClipboardOnQueue() }
        let generation = connectionGenerationClock.current
        let state = mirrorControl.currentState
        let revision = mirrorControl.gestureRevision
        let catalogue:MirrorMonitorCatalogue?
        if let state,mirrorCatalogueSource?.epoch==state.epoch,
           mirrorCatalogueSource?.source==state.source,mirrorControl.hasPresentedCurrentSource {
            catalogue=currentMirrorCatalogue
            if catalogue != nil {mirrorSwitchPending=false;mirrorSwitchAttempt=nil;mirrorSwitchDeadlineToken=nil}
        } else {catalogue=nil}
        let pending=mirrorSwitchPending
        let picker=mirrorControl.supportsScreenPicker
        let sources=captureTargets
        if sources.catalogue?.allowed == true || catalogue?.allowed == true {
            screenSwitchPermissionRequest = nil
            screenSwitchPermissionTimedOut = false
        }
        let permissionPending = screenSwitchPermissionRequest != nil
        let permissionNotice = screenSwitchPermissionTimedOut ? "No answer from the PC" : nil
        let notice=captureAvailability.notice, inputBlocked=captureAvailability.inputBlocked
        DispatchQueue.main.async { [weak self] in
            guard let self, self.connectionGenerationClock.current == generation else { return }
            self.mirrorControlState = state; self.mirrorInputRevision = revision
            self.mirrorMonitorCatalogue=catalogue;self.mirrorMonitorSwitchPending=pending
            self.mirrorScreenPickerSupported=picker
            self.captureTargetState=sources
            self.screenSwitchPermissionPending = permissionPending
            self.screenSwitchPermissionNotice = permissionNotice
            self.captureAvailabilityNotice=notice;self.captureInputBlocked=inputBlocked
        }
    }
    /// Screen picker opened: ask the Host for a fresh list (the stored one goes stale after 30 s).
    public func refreshMirrorScreens() {
        let generation=connectionGenerationClock.current
        networkQueue.async { [weak self] in
            guard let self, generation == self.connectionGeneration else { return }
            if self.captureTargets.enabled { self.refreshCaptureTargetsOnQueue() }
            else { self.sendScreenPickerAction { $0.screenListRequest() } }
        }
    }
    /// Ask the attended Host to allow monitor switching. The Host shows a notice; nothing is granted here.
    public func requestMirrorSwitchPermission() {
        let generation=connectionGenerationClock.current
        networkQueue.async { [weak self] in
            guard let self, generation == self.connectionGeneration,
                  self.wireAuthenticatedGeneration == generation, self.activeControlConnection != nil,
                  self.connectionSwitch.pending == nil, !self.screenSwitchInProgressOnQueue,
                  self.screenSwitchPermissionRequest == nil else { return }
            let action=self.captureTargets.enabled
                ? self.mirrorControl.typedSwitchPermissionRequest(negotiated: true)
                : self.mirrorControl.switchPermissionRequest()
            guard let action else { return }
            let request = UUID()
            self.screenSwitchPermissionRequest = request
            self.screenSwitchPermissionTimedOut = false
            self.sendWireMessage(type: .mirrorAction, payload: action, sequence: 0)
            self.publishMirrorStateOnQueue()
            let expire = { [weak self] in
                guard let self, generation == self.connectionGeneration,
                      self.screenSwitchPermissionRequest == request else { return }
                self.screenSwitchPermissionRequest = nil
                self.screenSwitchPermissionTimedOut = true
                self.publishMirrorStateOnQueue()
            }
            // Current hosts publish grants in the catalogue. A prompt that closes
            // without a grant has no distinct screen-permission wire receipt.
            #if targetEnvironment(simulator)
            if let schedule = self.captureTargetScheduleForTesting { schedule(30, expire); return }
            #endif
            self.networkQueue.asyncAfter(deadline: .now() + .seconds(30), execute: DispatchWorkItem(block: expire))
        }
    }
    private func sendScreenPickerAction(_ make: @escaping (MirrorClientControl) -> Data?) {
        let generation = connectionGenerationClock.current
        networkQueue.async { [weak self] in
            guard let self, generation == self.connectionGeneration,
                  self.wireAuthenticatedGeneration == generation,
                  let action = make(self.mirrorControl) else { return }
            self.sendWireMessage(type: .mirrorAction, payload: action, sequence: 0)
        }
    }
    public var mirrorTicketAtRegistration: MirrorInputTicket? { mirrorControl.captureTicket() }
    public var permitsLegacyVirtualInput: Bool { mirrorControl.allowsLegacyVirtualInput }
    /// Settings over the stream pauses local input only; the Host keeps its attended grant.
    public func setMirrorInputSettingsPresented(_ open: Bool) {
        let generation = connectionGenerationClock.current
        mirrorControl.setSettingsPresented(open)
        networkQueue.async { [weak self] in
            guard let self, generation == self.connectionGeneration else { return }
            self.publishMirrorStateOnQueue()
        }
    }
    /// Explicit Release control: revokes the Host grant.
    @MainActor public func releaseMirrorControl() {
        captureTargetRetireInput?()
        let generation = connectionGenerationClock.current
        networkQueue.async { [weak self] in
            guard let self, generation == self.connectionGeneration else { return }
            let action = self.mirrorControl.suspendInput()
            self.mirrorTerminalSend=nil
            if let action, self.wireAuthenticatedGeneration == generation {
                self.sendWireMessage(type: .mirrorAction, payload: action, sequence: 0)
            }
            self.publishMirrorStateOnQueue()
        }
    }
    public func requestMirrorControl() {
        let generation = connectionGenerationClock.current
        networkQueue.async { [weak self] in
            guard let self, generation == self.connectionGeneration,
                  let action = self.mirrorControl.requestControl() else { return }
            self.sendWireMessage(type: .mirrorAction, payload: action, sequence: 0)
        }
    }
    @MainActor public func requestMirrorMonitor(_ id:UInt64, catalogue:MirrorMonitorCatalogue) {
        guard networkQueue.sync(execute: { connectionSwitch.pending == nil }) else { return }
        captureTargetRetireInput?()
        let generation=connectionGenerationClock.current
        networkQueue.async { [weak self] in
            guard let self,generation==self.connectionGeneration,
                  self.wireAuthenticatedGeneration==generation,self.committedTransportGeneration==generation,
                  self.connectionSwitch.pending == nil,
                  !self.mirrorSwitchPending,let connection=self.activeControlConnection,
                  self.currentMirrorCatalogue==catalogue,
                  self.mirrorControl.hasPresentedCurrentSource,
                  self.captureReadinessNow()-self.mirrorCatalogueReceivedAt<30,
                  let payload=try? catalogue.switchRequest(id) else {return}
            // A consumed catalogue cannot submit another switch while its transaction is pending.
            self.retirePendingAdaptiveOnQueue()
            self.currentMirrorCatalogue=nil
            self.healthPause = true
            self.mirrorCatalogueSource=nil;self.mirrorSwitchPending=true
            let attempt=UUID()
            self.mirrorSwitchAttempt=attempt
            if self.mirrorControl.supportsTerminalSwitch {
                guard self.nextMirrorTerminalNonce != UInt64.max else {
                    self.mirrorControl.cancelTerminalSwitch();self.mirrorSwitchPending=false
                    self.mirrorSwitchAttempt=nil;self.publishMirrorStateOnQueue();return
                }
                self.nextMirrorTerminalNonce+=1
                let nonce=self.nextMirrorTerminalNonce
                guard let retirement=self.mirrorControl.beginTerminalSwitch(nonce:nonce) else {
                    self.mirrorSwitchPending=false;self.mirrorSwitchAttempt=nil
                    self.publishMirrorStateOnQueue();return
                }
                self.mirrorTerminalSend=MirrorTerminalSend(attempt:attempt,nonce:nonce,generation:generation,
                    connection:connection,payload:payload,catalogueReceivedAt:self.mirrorCatalogueReceivedAt)
                self.sendWireMessage(type:.mirrorAction,payload:retirement,sequence:0) { [weak self] error in
                    guard let self,var pending=self.mirrorTerminalSend,pending.attempt==attempt,
                          self.connectionGeneration==generation,self.activeControlConnection === connection else {return}
                    guard error == nil else {
                        self.mirrorControl.cancelTerminalSwitch();self.mirrorTerminalSend=nil;return
                    }
                    pending.written=true;self.mirrorTerminalSend=pending
                    self.advanceMirrorTerminalSwitchOnQueue()
                }
            } else {
                if let retirement=self.mirrorControl.suspendInput(stopLegacyInput: false) {
                    self.sendWireMessage(type:.mirrorAction,payload:retirement,sequence:0)
                }
                self.sendWireMessage(type:.mirrorSwitchRequest,payload:payload,sequence:0)
            }
            self.publishMirrorStateOnQueue()
            self.scheduleMirrorSwitchDeadlineOnQueue(attempt:attempt,generation:generation,connection:connection)
        }
    }
    private func scheduleMirrorSwitchDeadlineOnQueue(attempt:UUID,generation:UInt64,connection:NWConnection,
                                                    expiresAt: TimeInterval? = nil) {
            let initial = expiresAt == nil
            let expiresAt = expiresAt ?? captureReadinessNow() + 5
            let delay: TimeInterval = initial ? 5 : max(0.05, min(5, expiresAt - captureReadinessNow()))
            let deadlineToken=UUID();mirrorSwitchDeadlineToken=deadlineToken
            let completion: () -> Void = { [weak self, weak connection] in
                guard let self,let connection,self.mirrorSwitchAttempt==attempt,
                      self.mirrorSwitchDeadlineToken==deadlineToken,
                      self.connectionGeneration==generation,self.wireAuthenticatedGeneration==generation,
                      self.committedTransportGeneration==generation,
                      self.activeControlConnection === connection else {return}
                if self.captureAvailability.negotiated &&
                    (self.captureAvailability.inputBlocked || self.captureReadinessNow() < expiresAt) {
                    self.scheduleMirrorSwitchDeadlineOnQueue(attempt: attempt, generation: generation,
                        connection: connection, expiresAt: expiresAt)
                    return
                }
                // No response means unknown, never a selected monitor or renewed input grant.
                self.mirrorSwitchAttempt=nil;self.mirrorSwitchPending=false
                self.mirrorSwitchDeadlineToken=nil
                if self.mirrorControl.supportsTerminalSwitch {self.mirrorControl.cancelTerminalSwitch()}
                self.mirrorTerminalSend=nil
                self.currentMirrorCatalogue=nil;self.mirrorCatalogueSource=nil
                self.publishMirrorStateOnQueue()
            }
            #if targetEnvironment(simulator)
            if let schedule=mirrorSwitchDeadlineForTesting {schedule(delay,completion);return}
            #endif
            networkQueue.asyncAfter(deadline:.now()+delay,execute:completion)
    }
    private func advanceMirrorTerminalSwitchOnQueue() {
        dispatchPrecondition(condition:.onQueue(networkQueue))
        guard let pending=mirrorTerminalSend,pending.written,
              mirrorSwitchAttempt==pending.attempt,mirrorSwitchPending,
              connectionGeneration==pending.generation,wireAuthenticatedGeneration==pending.generation,
              committedTransportGeneration==pending.generation,
              activeControlConnection === pending.connection else {return}
        guard captureReadinessNow()-pending.catalogueReceivedAt<30 else {
            mirrorControl.cancelTerminalSwitch();mirrorTerminalSend=nil;return
        }
        guard mirrorControl.takeTerminalSwitch(nonce:pending.nonce) else {return}
        mirrorTerminalSend=nil
        sendWireMessage(type:.mirrorSwitchRequest,payload:pending.payload,sequence:0)
        // Terminal retirement and the D03-P response are distinct bounded phases.
        scheduleMirrorSwitchDeadlineOnQueue(attempt:pending.attempt,generation:pending.generation,connection:pending.connection)
    }
    public func setMirrorInputForeground(_ active: Bool) {
        let generation = connectionGenerationClock.current
        let action = mirrorControl.setForeground(active)
        networkQueue.async { [weak self] in
            guard let self, generation == self.connectionGeneration else { return }
            if !active {self.mirrorTerminalSend=nil}
            if let action, self.wireAuthenticatedGeneration == generation {
                self.sendWireMessage(type: .mirrorAction, payload: action, sequence: 0)
            }
            self.publishMirrorStateOnQueue()
        }
    }
    public func sendMirrorInput(ticket: MirrorInputTicket, kind: MirrorInputKind, payload: Data) {
        guard capabilities.family == .pad, IPadTrackpadPolicy.permitsMirror(kind, payload: payload) else { return }
        networkQueue.async { [weak self] in
            guard let self, ticket.session == self.connectionGeneration,
                  self.wireAuthenticatedGeneration == ticket.session,
                  self.committedTransportGeneration == ticket.session,
                  self.transportState == .streaming,
                  (kind != .iPadPointerV2 || self.connectionAdvertisement & IPadPointerV2Command.capability != 0),
                  let envelope = try? self.mirrorControl.encodeInput(ticket: ticket, kind: kind, payload: payload) else { return }
            // Existing bounded reliable lane. No UDP/raw fallback, no terminal coalescing.
            self.sendWireMessage(type: .mirrorInput, payload: envelope, sequence: 0, movement: false)
        }
    }
    public static func mirrorPencilPayload(type: TouchEventType, x: UInt16, y: UInt16, pressure: UInt8) -> Data {
        var bytes = [UInt8](repeating: 0, count: 8)
        bytes[0] = 0x49; bytes[1] = 0x54; bytes[2] = type.rawValue; bytes[3] = pressure
        bytes[4] = UInt8(truncatingIfNeeded: x); bytes[5] = UInt8(truncatingIfNeeded: x >> 8)
        bytes[6] = UInt8(truncatingIfNeeded: y); bytes[7] = UInt8(truncatingIfNeeded: y >> 8)
        return Data(bytes)
    }

    // Secure frames require a positive device presentation time. The simulator
    // completion proxy is confined to ordinary frames in Renderer.
    func recordCapturePresentation(sequence: UInt32, generation: UInt64, sourceSize: CGSize? = nil,
                                   focus: FocusBinding? = nil, surface: FocusSurfaceLifetime? = nil) {
        let presentedAt = CACurrentMediaTime()
        networkQueue.async { [weak self] in
            guard let self else { return }
            let pending = self.securePresentation
            guard self.focusMediaBinding == focus else {
                if let pending { self.recordDiagnosticLine(pending.diagnostic(.wrongFocus)) }
                return
            }
            guard self.decoder.currentSessionGeneration == generation else {
                if let pending { self.recordDiagnosticLine(pending.diagnostic(.wrongGeneration)) }
                return
            }
            if self.remoteFeatures.selectedAVC, self.isForegroundActive, !self.focusParked,
               !self.remoteSecureDesktop.restrictsFeatures,
               let config = self.remoteAVC.configuration, let sourceSize,
               sourceSize == CGSize(width: CGFloat(config.width), height: CGFloat(config.height)),
               self.remoteFeatures.presentAVC(sequence: sequence, decoder: generation) {
                if !self.remoteAVC.presented {
                    self.remoteAVC.recordPresentation()
                    let transport = self.remoteUdpLane?.state == .active ? "udp" : "tls"
                    self.recordDiagnosticLine("[REMOTE_VIDEO] codec=h264 encoder=software_mft transport=\(transport)")
                    self.publishRemoteVideoPreference()
                }
                self.publishRemoteInputOnQueue(contextChanged: false)
            }
            if let watch = self.usbRotationRecovery, presentedAt >= watch.ack,
               let sourceSize, sourceSize.matchesPresentation(width: watch.display.width, height: watch.display.height) {
                self.usbRotationRecovery = nil
                let elapsed = Int((presentedAt - watch.ack) * 1000)
                self.recordUsbLifecycleDiagnostic("[USB_ROTATION_RECOVERY] stage=presented request=\(watch.request) elapsed_ms=\(elapsed)")
            }
            if let rotation = self.displayRotationDiagnostic, rotation.presentedAt == nil,
               presentedAt >= rotation.startedAt,
               let sourceSize, sourceSize.matchesPresentation(width: rotation.request.width, height: rotation.request.height) {
                self.displayRotationDiagnostic?.presentedAt = presentedAt
                self.finishPresentedDisplayRotationIfReady()
            }
            if let pending, self.remoteSecureDesktop.covered {
                guard self.permitsSecurePresentation else {
                    self.disableSecureControlOnQueue()
                    return
                }
                guard pending.revision == self.remoteSecureDesktop.revision,
                      pending.decoder == generation, pending.sequence == sequence else {
                    self.recordDiagnosticLine(pending.diagnostic(.wrongSequence))
                    return
                }
                guard self.secureControlSurfaceSelected else {
                    self.recordDiagnosticLine(pending.diagnostic(.inactiveSurface))
                    return
                }
                guard presentedAt < pending.started + SecurePresentation.timeout else {
                    self.expireSecurePresentationOnQueue(pending)
                    return
                }
                // Build the exact request on a copy. Commit the state transition
                // only if this same presentation survives writer admission.
                var remoteSecureDesktop = self.remoteSecureDesktop
                guard let ack = remoteSecureDesktop.presented(sequence: sequence, decoder: generation),
                      let surface, self.beginSecureAcknowledgmentOnQueue(pending, surface: surface) else { return }
                self.recordDiagnosticLine(pending.diagnostic(.ackQueued))
                // Keep the UI and decoder fenced until the writer rechecks consent.
                self.sendRemoteSecureDesktopOnQueue(ack)
            }
            self.observeCaptureContinuationOnQueue(sequence: sequence, decoder: generation, decoded: false, presented: true)
            if !self.qualityBaselinePresented, self.qualityBaselineDecoder == generation,
               self.qualityBaselineIDRs.contains(sequence), !self.captureAvailability.inputBlocked {
                self.qualityBaselinePresented = true
                self.qualityBaselineIDRs.removeAll(keepingCapacity: true)
                self.beginAdaptiveProbeOnQueue()
            }
            self.adaptivePresentedOnQueue(sequence: sequence, decoder: generation)
        }
    }

    private func retirePendingAdaptiveOnQueue() {
        sourceRollback = nil
        guard qualitySession?.pending != nil else { return }
        qualitySession?.retirePendingConfiguration()
        updateAdaptiveFeedbackEpochOnQueue()
        decoder.clearAdaptiveMedia()
        if let applied=qualitySession?.applied { _ = decoder.prepareAdaptiveMedia(applied) }
    }
    private var castingAdaptiveRoute: AdaptiveCastingRoute? {
        guard !remoteInputConnection, let mode = committedRealtimeMode else { return nil }
        switch (activeTransportKind, mode) {
        case (.wifi, RealtimeTransportMode.wifiRTP): return .wifiRTP
        case (.wifi, RealtimeTransportMode.legacyTLS): return .wifiTLS
        case (.usb, RealtimeTransportMode.legacyTLS): return .usbTLS
        default: return nil
        }
    }
    private var adaptiveQualityTransport: Bool {
        if remoteInputConnection {
            return !remoteFeatures.blocksLegacyControls && activeTransportKind == .wifi && committedRealtimeMode == RealtimeTransportMode.legacyTLS
        }
        return castingAdaptiveRoute != nil
    }
    private var adaptiveMediaUnsettled: Bool {
        qualitySession?.mediaRecoveryActive == true || qualitySession?.current?.status == 2
    }
    private var remoteQualityNegotiated: Bool {
        qualitySession?.remote == true && qualitySession?.current != nil
    }
    private var usesManualQualityFallback: Bool {
        qualityAutoOptIn || qualityProbe.phase == .backoff ||
            (castingAdaptiveRoute?.usesOrderedVideo == true && qualityProbe.phase == .legacy && qualityHostID != nil)
    }
    private var awaitingCastingSettingsIdentity: Bool {
        !remoteInputConnection && activeTransportKind == .wifi &&
            wireAuthenticatedGeneration == connectionGeneration &&
            (wifiAuthentication.stage == .paired || wifiAuthentication.stage == .trusted)
    }
    private func loadCastingStreamSettingsOnQueue(hostID: Data?, remote: Bool = false) {
        let desired = ClientStreamSettingsStore.load(hostID: hostID, remote: remote,
            phone: capabilities.family == .phone, defaults: streamSettingsDefaults)
        clientSettingsState.setDesired(desired)
        let generation = connectionGeneration
        DispatchQueue.main.async { [weak self] in
            guard let self, self.connectionGenerationClock.current == generation else { return }
            self.desiredBitrateMbps = desired.bitrateMbps
        }
    }
    private func refreshAdaptiveQualityPreferenceOnQueue() {
        guard wireAuthenticatedGeneration == connectionGeneration,
              committedTransportGeneration == connectionGeneration,
              pairedControlGeneration == connectionGeneration, let hostID = trustedCredential?.hostID else {
            publishAdaptiveStateOnQueue()
            return
        }
        if qualityHostID != hostID {
            qualityHostID = hostID
            if remoteInputConnection, remoteSettings.editedThisConnection {
                ClientStreamSettingsStore.save(clientSettingsState.desired, hostID: hostID, remote: true,
                                                bitrateEdited: true, defaults: streamSettingsDefaults)
            } else {
                loadCastingStreamSettingsOnQueue(hostID: hostID, remote: remoteInputConnection)
            }
            qualityAutoOptIn = ClientStreamSettingsStore.loadAutoQuality(hostID: hostID, remote: remoteInputConnection,
                                                                       defaults: streamSettingsDefaults)
            qualityPolicyDirty = qualityAutoOptIn
            if remoteInputConnection {
                let explicit = ClientStreamSettingsStore.hasExplicitRemoteBitrate(
                    hostID: hostID, phone: capabilities.family == .phone, defaults: streamSettingsDefaults)
                handleRemoteSettings(.saved(clientSettingsState.desired.bitrateMbps, explicit: explicit))
                sendAdaptivePolicyOnQueue(auto: qualityAutoOptIn)
                publishAdaptiveStateOnQueue()
                return
            }
            // The first v1 read may have been requested before pairing finished.
            // Reconcile again with the authenticated host's settings, including
            // on Wi-Fi RTP when the host does not support DS2.
            if settingsSyncPolicy.lastSettingsGetGeneration == connectionGeneration {
                settingsReconciliationGate.reset()
                settingsSyncPolicy.reset()
                requestCurrentSettingsIfNeeded(generation: connectionGeneration)
            }
            sendAdaptivePolicyOnQueue(auto: qualityAutoOptIn)
        }
        publishAdaptiveStateOnQueue()
    }
    private func resetAdaptiveMediaOnQueue(preserveHostPreference: Bool = false) {
        qualityProbeDeadline?.cancel(); qualityProbeDeadline = nil
        qualityFeedbackTimer?.cancel(); qualityFeedbackTimer = nil
        qualityProbe = AdaptiveMediaProbe()
        qualityBaselinePresented = false; qualityBaselineDecoder = nil
        qualityBaselineIDRs.removeAll(keepingCapacity: true)
        qualitySession = nil; qualityConnectionID = nil; sourceRollback = nil
        castingPolicyRequest = nil
        retriedStalePolicy = false
        controlChannelWriter.discardPending(where: Self.isAdaptiveControlPacket)
        qualityFeedbackIdentity = nil
        manualReconnectPresentation = nil
        manualReconnectHealthy = false
        if !preserveHostPreference {
            if qualityHostID != nil { loadCastingStreamSettingsOnQueue(hostID: nil) }
            qualityHostID = nil; qualityAutoOptIn = false
            handleRemoteSettings(.reset)
        }
        qualityWindow = AdaptiveMediaWindow(started:adaptiveNow()); qualityPolicyDirty = false
        qualityRttSeconds = 0; qualityOwnsPolicy = false; decoder.clearAdaptiveMedia()
        publishAdaptiveStateOnQueue()
    }
    private func publishAdaptiveStateOnQueue() {
        let generation = connectionGeneration
        let available = adaptiveQualityTransport && qualityHostID != nil && qualitySession?.supportsAuto == true
        let backingOff = qualityProbe.phase == .backoff
        let reason: String
        if backingOff {
            reason = "Auto temporarily unavailable after a failed quality switch"
        } else if remoteFeatures.selectedAVC {
            reason = "Auto quality requires HEVC."
        } else if !adaptiveQualityTransport {
            reason = remoteInputConnection ? "Auto quality requires a remote TLS connection." : "Auto quality requires a streaming connection."
        } else if castingAdaptiveRoute != nil, qualityProbe.phase == .idle || qualityProbe.phase == .waiting ||
                    (qualityProbe.phase == .enabled && qualitySession?.current == nil) {
            reason = "Checking Auto quality for this connection."
        } else if qualitySession?.supportsAuto != true {
            reason = remoteInputConnection ? "Auto quality is unavailable on this remote PC." : "Auto quality is unavailable on this connection."
        } else {
            reason = "Pair this PC to save its quality choice."
        }
        let applied = qualitySession?.applied, saved = qualityAutoOptIn, remote = remoteInputConnection
        let manualFallback = usesManualQualityFallback
        DispatchQueue.main.async { [weak self] in
            guard let self, self.connectionGenerationClock.current == generation else { return }
            self.adaptiveQualityAvailable = available; self.autoQualityEnabled = available && saved
            self.adaptiveQualityBackoffActive = backingOff
            self.legacyAutomaticBitrateUnavailable = manualFallback
            self.savedAutoQualityEnabled = saved; self.adaptiveQualityUnavailableReason = reason
            self.effectiveQualitySummary = applied?.displaySummary(remote: remote)
            self.adaptiveDesktopSize = applied?.desktopSize
        }
    }
    private func beginAdaptiveProbeOnQueue() {
        guard !remoteFeatures.blocksLegacyControls else { return }
        if remoteInputConnection {
            guard remoteSecureDesktop.canProbeAdaptive,
                  !remoteSecureDesktopEnabled || remoteFeatures.negotiationSettled else { return }
        }
        guard adaptiveQualityTransport, !connectionHandoffInProgress, !captureAvailability.inputBlocked,
              remoteInputConnection || qualityBaselinePresented, wireAuthenticatedGeneration == connectionGeneration,
              committedTransportGeneration == connectionGeneration, let connection = activeControlConnection else { return }
        var ping=Data(count:16)
        ping.storeLittleEndian(UInt64.random(in:1...UInt64.max),at:0)
        ping.storeLittleEndian(UInt64.random(in:1...UInt64.max),at:8)
        guard qualityProbe.begin(ping, now: adaptiveNow(), castingRoute: castingAdaptiveRoute) else { return }
        qualityConnectionID=ObjectIdentifier(connection)
        let route = castingAdaptiveRoute
        sendWireMessage(type: .ping, payload: ping, sequence: castingAdaptiveRoute?.rawValue ?? 0, flags: AdaptiveMediaProtocol.probeFlag)
        let generation=connectionGeneration, identity=qualityConnectionID
        let work=DispatchWorkItem { [weak self] in
            guard let self, self.connectionGeneration == generation, self.qualityConnectionID == identity,
                  self.castingAdaptiveRoute == route,
                  self.qualityProbe.matchesRequest(ping, sequence: route?.rawValue ?? 0) else { return }
            self.qualityProbe.tick(now:self.adaptiveNow())
            if self.qualityProbe.phase == .legacy {
                self.adaptiveProbeDeclinedOnQueue()
            }
        }
        qualityProbeDeadline=work; networkQueue.asyncAfter(deadline:.now()+2,execute:work)
    }
    private func startAdaptiveFeedbackTimerOnQueue() {
        #if targetEnvironment(simulator)
        if adaptiveMediaClockForTesting != nil { return }
        #endif
        guard qualityFeedbackTimer == nil else { return }
        let generation = connectionGeneration, owner = qualitySession?.owner
        let timer = DispatchSource.makeTimerSource(queue: networkQueue)
        let interval = AdaptiveMediaWindow.feedbackPollInterval
        timer.schedule(deadline: .now() + interval, repeating: interval)
        timer.setEventHandler { [weak self] in
            guard let self, self.connectionGeneration == generation, self.qualitySession?.owner == owner else { return }
            self.sendAdaptiveFeedbackOnQueue()
        }
        qualityFeedbackTimer = timer
        timer.resume()
    }
    private func adaptiveProbeDeclinedOnQueue() {
        qualityProbeDeadline?.cancel(); qualityProbeDeadline = nil
        if qualityProbe.phase == .legacy { reconnectAttempt = 0 }
        if remoteInputConnection {
            handleRemoteSettings(.policyChanged)
        } else if usesManualQualityFallback, !qualityAutoOptIn, clientSettingsState.desired.adaptiveBitrateEnabled {
            // A pre-probe SettingsState may already have reconciled legacy AutoBitrate.
            settingsReconciliationGate.reset()
            settingsSyncPolicy.reset()
            requestCurrentSettingsIfNeeded(generation: connectionGeneration)
        }
        publishAdaptiveStateOnQueue()
    }
    private func receiveAdaptivePongOnQueue(_ payload: Data, flags: UInt16, sequence: UInt32) {
        guard !remoteSecureDesktop.restrictsFeatures else { return }
        guard adaptiveQualityTransport, let connection=activeControlConnection,
              qualityConnectionID == ObjectIdentifier(connection),
              !connectionHandoffInProgress, wireAuthenticatedGeneration == connectionGeneration,
              committedTransportGeneration == connectionGeneration,
              qualityProbe.phase == .waiting else { return }
        let now = adaptiveNow(), started = qualityProbe.began
        _ = qualityProbe.accept(payload, flags: flags, sequence: sequence, now: now)
        let phase = qualityProbe.phase
        guard phase != .waiting else { return }
        qualityProbeDeadline?.cancel(); qualityProbeDeadline = nil
        switch phase {
        case .legacy, .backoff:
            adaptiveProbeDeclinedOnQueue()
        case .enabled:
            if now > started {
                qualityRttSeconds = now - started
                qualityWindow.recordRtt(us: AdaptiveMediaWindow.us(now - started), now: now)
            }
            let owner = UInt64.random(in: 1...UInt64.max), nonce = UInt64.random(in: 1...UInt64.max)
            qualitySession = AdaptiveMediaSession(owner: owner, nonce: nonce, remote: remoteInputConnection,
                                                  castingRoute: castingAdaptiveRoute ?? .wifiRTP)
            qualityPolicyDirty = qualityAutoOptIn
            sendAdaptiveOnQueue(AdaptiveMediaProtocol.hello(owner: owner, nonce: nonce))
            if qualitySession?.usesOrderedVideo == true {
                let generation = connectionGeneration
                let work = DispatchWorkItem { [weak self] in
                    guard let self, self.connectionGeneration == generation,
                          self.qualitySession?.owner == owner, self.qualitySession?.current == nil else { return }
                    self.qualitySession = nil
                    self.qualityProbe.retire()
                    self.qualityFeedbackTimer?.cancel(); self.qualityFeedbackTimer = nil
                    self.adaptiveProbeDeclinedOnQueue()
                }
                qualityProbeDeadline = work
                networkQueue.asyncAfter(deadline: .now() + 8, execute: work)
            }
        case .waiting, .idle: break
        }
    }
    private func sendAdaptiveOnQueue(_ packet: AdaptiveMediaPacket) {
        guard adaptiveQualityTransport, !connectionHandoffInProgress, qualityProbe.phase == .enabled,
              wireAuthenticatedGeneration == connectionGeneration, committedTransportGeneration == connectionGeneration,
              let connection=activeControlConnection, qualityConnectionID == ObjectIdentifier(connection),
              let type=WireMessageType(rawValue:packet.type) else { return }
        sendWireMessage(type:type,payload:packet.encoded,sequence:0)
    }
    private func receiveAdaptiveOnQueue(type: WireMessageType, payload: Data, flags: UInt16, sequence: UInt32) {
        guard adaptiveQualityTransport, !connectionHandoffInProgress, qualityProbe.phase == .enabled,
              wireAuthenticatedGeneration == connectionGeneration, committedTransportGeneration == connectionGeneration,
              let connection=activeControlConnection, qualityConnectionID == ObjectIdentifier(connection),
              let packet=AdaptiveMediaProtocol.decode(type:type.rawValue,data:payload,flags:flags) else { return }
        if type == .qualityCapabilities {
            guard qualitySession?.acceptCapabilities(packet) == true else { return }
            startAdaptiveFeedbackTimerOnQueue()
            publishAdaptiveStateOnQueue(); return
        }
        guard let value=packet.effective else { return }
        if type == .qualityConfiguration {
            // Source/route selection owns decoder lifetime. A pure media change
            // must not reset those transactions or retire their input tickets.
            let selection=captureTargets.pending
            guard !connectionHandoffInProgress, !mirrorSwitchPending, selection?.accepted != true,
                  qualitySession?.configure(value, restoringSource: selection != nil, controlSequence: sequence) == true else { return }
            resetRemoteTimedVideoOnQueue()
            updateAdaptiveFeedbackEpochOnQueue()
            // Fence queued output synchronously and retain the held drawable.
            // Ordered transports install the new geometry at the reserved IDR.
            if qualitySession?.usesOrderedVideo == true {
                // Reject queued old output now, but switch the texture/decoder
                // contract only when the reserved SCST IDR actually arrives.
                decoder.fenceCaptureContinuation()
            } else {
                guard decoder.prepareAdaptiveMedia(value) else {
                    failAdaptiveConfigurationOnQueue(reason: 10); return
                }
            }
            if let selection {
                sourceRollback=(selection.request,value.identity,UInt32(truncatingIfNeeded:value.firstFrame),decoder.currentSessionGeneration)
                captureTargetLastVideoSequence=nil
            }
            sendAdaptiveOnQueue(AdaptiveMediaProtocol.ack(value,status:0))
            let identity=value.identity
            scheduleCaptureTargetCallback(max(3,6*qualityRttSeconds)) { [weak self] in
                guard let self, self.qualitySession?.pending?.identity == identity,
                      self.qualitySession?.firstPresented != true else { return }
                self.failAdaptiveConfigurationOnQueue(reason: 12)
            }
        } else {
            let previous=qualitySession?.current
            let pending = qualitySession?.pending
            guard qualitySession?.receiveState(value) == true else { return }
            if let castingPolicyRequest, value.request == castingPolicyRequest.id, value.status <= 1 {
                self.castingPolicyRequest = nil
                if value.status == 1 { qualitySession?.permitRemoteAutoRequestAgain() }
                // StalePolicy after a lost answer supplies the revision for one retry.
                retriedStalePolicy = value.status == 1 && value.reason == 8 && value.policy > castingPolicyRequest.revision &&
                    !qualityPolicyDirty && !retriedStalePolicy
                if retriedStalePolicy { qualityPolicyDirty = true }
            }
            // receiveState admits a matching pending epoch only after Presented.
            // Reason 7 is rollback (ApplyRejected), which cannot clear retries.
            if value.status == 0, let pending, pending.reason != 7, pending.identity == value.identity {
                reconnectAttempt = 0
            }
            updateAdaptiveFeedbackEpochOnQueue()
            if value.status == 0, previous?.identity != value.identity, previous == nil || previous?.identity.source != value.identity.source {
                let unconfirmed = previous != nil && !remoteInputConnection &&
                    (qualityPolicyDirty || castingPolicyRequest != nil)
                castingPolicyRequest = nil
                retriedStalePolicy = false
                // A baseline after reconnect/new source may already be scaled.
                // It has no ACK barrier; install its source/crop mapping too.
                if previous == nil { decoder.updateAdaptiveMedia(value) }
                else { _ = decoder.prepareAdaptiveMedia(value) }
                qualityPolicyDirty = qualityAutoOptIn || unconfirmed
            } else if value.status == 0 || remoteInputConnection && pending?.identity == value.identity {
                decoder.updateAdaptiveMedia(value)
            }
            if qualitySession?.usesOrderedVideo == true {
                qualityProbeDeadline?.cancel(); qualityProbeDeadline = nil
                if remoteInputConnection { handleRemoteSettings(.policyChanged) }
            }
            publishAdaptiveStateOnQueue()
            if value.status == 0 || value.status == 1 { sendAdaptivePolicyOnQueue(auto:qualityAutoOptIn) }
        }
    }
    private func updateAdaptiveFeedbackEpochOnQueue() {
        let identity = (qualitySession?.pending ?? qualitySession?.current)?.identity
        guard qualityFeedbackIdentity != identity else { return }
        qualityFeedbackIdentity = identity
        manualReconnectPresentation = nil
        qualityWindow.restart(started: adaptiveNow())
    }
    private func failAdaptiveConfigurationOnQueue(reason: UInt8) {
        guard let ack = qualitySession?.failed(reason: reason) else { return }
        updateAdaptiveFeedbackEpochOnQueue()
        sendAdaptiveOnQueue(ack)
    }
    public func setAutoQualityEnabled(_ enabled: Bool) {
        let generation = connectionGenerationClock.current
        networkQueue.async { [weak self] in
            guard let self, self.connectionGeneration == generation, self.adaptiveQualityTransport,
                  self.qualitySession?.supportsAuto == true, let hostID = self.qualityHostID else { return }
            guard enabled != self.qualityAutoOptIn else { return }
            ClientStreamSettingsStore.saveAutoQuality(enabled, hostID: hostID, remote: self.remoteInputConnection,
                                                      defaults: self.streamSettingsDefaults)
            self.qualityAutoOptIn = enabled
            if self.remoteInputConnection {
                self.qualitySession?.permitRemoteAutoRequestAgain()
                self.handleRemoteSettings(enabled ? .auto : .edit(self.clientSettingsState.desired.bitrateMbps))
            }
            self.qualityPolicyDirty=true; self.publishAdaptiveStateOnQueue()
            self.sendAdaptivePolicyOnQueue(auto:enabled)
        }
    }
    private func sendAdaptivePolicyOnQueue(auto: Bool) {
        // Release the policy latch only after any media cutover or rollback is complete.
        if qualityPolicyDirty, castingPolicyRequest?.expired == true, qualitySession?.mediaRecoveryActive == false {
            castingPolicyRequest = nil
            retriedStalePolicy = false
            qualitySession?.retirePendingConfiguration()
            qualitySession?.permitRemoteAutoRequestAgain()
        }
        guard adaptiveQualityTransport, qualityPolicyDirty, !captureAvailability.inputBlocked,
              !remoteInputConnection || (auto && remoteSettings.canSendAuto) else { return }
        guard let packet=qualitySession?.makePolicy(auto:auto,
                manualBps:UInt32(clientSettingsState.desired.bitrateMbps*1_000_000),game:desiredPipelineMode == .game) else {
            // With no policy or media barrier, a repeated manual signature is already settled.
            if !remoteInputConnection, !auto, castingPolicyRequest == nil,
               qualitySession?.current != nil, qualitySession?.mediaRecoveryActive == false {
                qualityPolicyDirty = false
            }
            return
        }
        qualityPolicyDirty=false; qualityOwnsPolicy=true; sendAdaptiveOnQueue(packet)
        guard !remoteInputConnection else { return }
        let request = packet.u32(32), owner = packet.identity.owner
        castingPolicyRequest = (request, packet.u32(36), false)
        // Allow the PC's eight-second deadline. Only a newer dirty choice may proceed.
        scheduleConnectionWork(after: 10, execute: DispatchWorkItem { [weak self] in
            guard let self, self.qualitySession?.owner == owner, self.castingPolicyRequest?.id == request else { return }
            self.castingPolicyRequest?.expired = true
            self.sendAdaptivePolicyOnQueue(auto: self.qualityAutoOptIn)
        })
    }
    private func adaptiveFrameOnQueue(_ sequence: UInt32, requireReceived: Bool = true) -> UInt64? {
        guard qualitySession?.pending != nil || qualitySession?.current != nil,
              let floor=qualitySession?.frameFloor,
              let frame=qualitySession?.frameIdentity(sequence), frame >= floor else { return nil }
        if requireReceived, castingAdaptiveRoute?.usesOrderedVideo == true, !qualityWindow.hasReceived(frame: frame) { return nil }
        return frame
    }
    private func admitOrderedAdaptiveVideoOnQueue(_ data: Data, sequence: UInt32, isIDR: Bool,
                                                  lengthPrefixed: Bool) -> Bool {
        let hasParameterSets: Bool
        if qualitySession?.orderedVideoNeedsParameterSets == true, isIDR,
           let ranges = lengthPrefixed ? LengthPrefixedNALScanner.ranges(in: data) :
               (remoteInputConnection ? nil : AnnexBNALScanner.ranges(in: data)) {
            var kinds = Set<UInt8>()
            for range in ranges where range.count >= 2 { kinds.insert((data[range.lowerBound] >> 1) & 0x3f) }
            hasParameterSets = kinds.contains(32) && kinds.contains(33) && kinds.contains(34) &&
                (kinds.contains(19) || kinds.contains(20))
        } else {
            hasParameterSets = false
        }
        let admission = remoteInputConnection
            ? qualitySession?.admitRemote(sequence: sequence, isIDR: isIDR, hasParameterSets: hasParameterSets)
            : qualitySession?.admitCastingTLS(sequence: sequence, isIDR: isIDR, hasParameterSets: hasParameterSets)
        switch admission {
        case .regular?: return true
        case .cutover(let value)?:
            // The ordered decoder queue cleans up VT before decoding this IDR.
            // Keep the presentation owner and held drawable across media epochs.
            decoder.invalidate(waitForCompletion: false)
            guard decoder.prepareAdaptiveMedia(value) else {
                failAdaptiveConfigurationOnQueue(reason: 10)
                return false
            }
            return true
        case .missingFirstFrame?:
            failAdaptiveConfigurationOnQueue(reason: 7)
            return false
        case .discard?, nil:
            qualityWindow.drop(3)
            return false
        }
    }
    private func adaptiveIncomingOnQueue(_ data: Data, sequence: UInt32, isIDR: Bool,
                                        receivedAt: TimeInterval, receiveUs: UInt32?) -> Bool {
        guard qualitySession?.pending != nil || qualitySession?.current != nil else { return true }
        guard !captureAvailability.wireSuspended, qualitySession?.admit(sequence:sequence,isIDR:isIDR) == true else {
            qualityWindow.drop(captureAvailability.wireSuspended ? 3 : 2); return false
        }
        guard let frame=adaptiveFrameOnQueue(sequence, requireReceived: false) else { return false }
        qualityWindow.received(frame:frame,bytes:data.count,now:receivedAt,receiveUs:receiveUs)
        return true
    }
    private func adaptiveDecodeCompletedOnQueue(sequence: UInt32, decoder: UInt64, succeeded: Bool) {
        guard !succeeded, self.decoder.currentSessionGeneration == decoder,
              let frame=adaptiveFrameOnQueue(sequence) else { return }
        qualityWindow.drop(1)
        if frame == qualitySession?.pending?.firstFrame { failAdaptiveConfigurationOnQueue(reason: 4) }
    }
    private func adaptivePresentedOnQueue(sequence: UInt32, decoder: UInt64) {
        guard self.decoder.currentSessionGeneration == decoder, let frame=adaptiveFrameOnQueue(sequence) else { return }
        let now = adaptiveNow()
        qualityWindow.presented(frame:frame,now:now)
        recordManualReconnectPresentation(frame: frame, decoder: decoder, now: now)
        if let ack=qualitySession?.presented(sequence:sequence) { sendAdaptiveOnQueue(ack) }
        // A toggle made during suspension is applied only after fresh pixels.
        sendAdaptivePolicyOnQueue(auto:qualityAutoOptIn)
    }
    private func recordManualReconnectPresentation(frame: UInt64, decoder: UInt64, now: TimeInterval) {
        guard !manualReconnectHealthy, reconnectAttempt > 0 else { return }
        guard transportState == .streaming, isForegroundActive, !captureAvailability.inputBlocked,
              !adaptiveMediaUnsettled, let applied = qualitySession?.applied, applied.mode == 0 else {
            manualReconnectPresentation = nil
            return
        }
        var started = now
        if let last = manualReconnectPresentation, last.identity == applied.identity, last.decoder == decoder {
            guard frame > last.frame else { return }
            if now - last.at <= 1 { started = last.started }
        }
        manualReconnectPresentation = (applied.identity, decoder, frame, started, now)
        if now - started >= 5 { manualReconnectHealthy = true }
    }
    private func sendAdaptiveFeedbackOnQueue() {
        guard adaptiveQualityTransport, let identity = qualityFeedbackIdentity else { return }
        if remoteInputConnection {
            guard qualitySession?.pending == nil, qualitySession?.applied?.mode == 2,
                  !remoteSettings.updating else { return }
        }
        var activity: UInt8 = isForegroundActive ? 1 : 0
        if isForegroundActive && decoder.adaptivePresentationActive && !captureAvailability.inputBlocked { activity |= 2 }
        if captureAvailability.inputBlocked || captureTargetRecoveryToken != nil ||
            decoder.adaptiveDecodeRecoveryActive ||
            qualitySession?.mediaRecoveryActive == true ||
            (castingAdaptiveRoute == .wifiRTP && wifiMediaReceiver.isRecovering(generation: connectionGeneration)) {
            activity |= 4
        }
        if let feedback = qualityWindow.sample(identity: identity, now: adaptiveNow(), activity: activity) {
            sendAdaptiveOnQueue(feedback)
        }
    }
    #if targetEnvironment(simulator)
    func setAdaptiveHostForTesting(_ hostID: Data, usb: Bool = false) {
        networkQueue.sync {
            committedConnectionRoute = usb ? .usb : .wifi
            usbScdpConnection = usb ? connection : nil
            trustedCredential = TrustedHostCredential(fingerprint: "fixture", hostID: hostID,
                deviceID: Data(), secret: Data(), sessionID: Data())
            pairedControlGeneration = connectionGeneration
            refreshAdaptiveQualityPreferenceOnQueue()
        }
    }
    func beginAdaptiveMediaForTesting(baselinePresented: Bool = false) {
        networkQueue.sync {
            if baselinePresented { qualityBaselinePresented = true }
            beginAdaptiveProbeOnQueue()
        }
    }
    func receiveRemoteQualityFrameForTesting(_ bytes: Data, generation: UInt64, connection: NWConnection) {
        networkQueue.sync {
            guard remoteInputConnection, generation == connectionGeneration,
                  activeControlConnection === connection, wireAuthenticatedGeneration == generation else { return }
            let parser = WireStreamParser(generation: generation)
            parser.consume(bytes, generation: generation) { handleWireParserEvent($0, generation: generation) }
        }
    }
    func admitAdaptiveFrameForTesting(_ sequence: UInt32, isIDR: Bool, bytes: Int = 1, receiveUs: UInt32 = 100) -> Bool {
        networkQueue.sync {
            adaptiveIncomingOnQueue(Data(count: bytes), sequence: sequence, isIDR: isIDR,
                                    receivedAt: adaptiveNow(), receiveUs: receiveUs)
        }
    }
    func sendAdaptiveFeedbackForTesting() { networkQueue.sync { sendAdaptiveFeedbackOnQueue() } }
    #endif

    /// Records completion of the Metal command buffer as a distinct presentation stage.
    public func recordRenderCompletion(sequence: UInt32, generation: UInt64) {
        mirrorDecoderLock.lock()
        let routeDecoder = connectionDecoder
        let udpOwner = remoteUdpDecoderOwner
        let focusOwner = focusDecoderOwner
        let secureOwner = secureDecoderOwner
        let typed = captureTargetDecoderOwner
        let captured = mirrorDecoderOwner
        mirrorDecoderLock.unlock()
        if let secureOwner, secureOwner.decoder == generation,
           generation == decoder.currentSessionGeneration, secureOwner.network == connectionGenerationClock.current {
            transportTelemetry.recordRenderCompletion(sequence: sequence, generation: secureOwner.network)
            return
        }
        if let routeDecoder, routeDecoder.decoder == generation {
            networkQueue.async { [weak self] in
                guard let self, self.connectionGeneration == routeDecoder.network,
                      self.currentConnectionDecoder?.decoder == generation else { return }
                self.transportTelemetry.recordRenderCompletion(sequence: sequence, generation: routeDecoder.network)
                let now = self.connectionControlNow()
                if self.expireConnectionControlOnQueue(now: now) { return }
                let presentedRoot = self.connectionVideoPresentationRoot == sequence
                if !self.connectionHandoffInProgress || self.connectionVideoHasPresentedRoot || presentedRoot {
                    self.connectionSwitch.rendered(sequence: sequence, domain: routeDecoder.domain,
                        decoder: generation, generation: routeDecoder.network, now: now)
                }
                if presentedRoot {
                    self.connectionVideoPresentationRoot = nil
                    self.connectionVideoHasPresentedRoot = true
                    self.switchPictureTarget = nil
                }
                if self.connectionHandoffInProgress && !self.connectionSwitch.inputBlocked {
                    self.finishConnectionControlOnQueue()
                }
                if presentedRoot { self.drainConnectionVideoOnQueue() }
                if let ack = self.mirrorControl.observeRendered(session: routeDecoder.network, sequence: sequence) {
                    self.sendWireMessage(type: .mirrorAction, payload: ack, sequence: 0)
                }
                self.publishConnectionControlOnQueue()
                self.publishMirrorStateOnQueue()
            }
            return
        }
        if let typed, typed.decoder == generation {
            networkQueue.async { [weak self] in
                guard let self, self.currentCaptureTargetDecoderOwner == typed,
                      self.captureTargets.session == typed.session, self.connectionGeneration == typed.generation,
                      self.captureTargetDecodeStarted, self.captureTargetModeMatches(owner: typed),
                      let applied=self.captureTargets.applied,
                      MirrorControlCodec.sequenceAtOrAfter(sequence, applied.firstFrame) else { return }
                self.transportTelemetry.recordRenderCompletion(sequence: sequence, generation: typed.generation)
                if self.captureTargets.observeRendered(sequence: sequence, session: typed.session) {
                    self.cancelCaptureTargetRecoveryOnQueue()
                    self.mirrorControl.setCaptureTargetInputBlocked(false)
                }
                if typed.kind == .physical,
                   let ack=self.mirrorControl.observeRendered(session: typed.generation, sequence: sequence) {
                    self.sendWireMessage(type: .mirrorAction, payload: ack, sequence: 0)
                }
                self.publishMirrorStateOnQueue()
                self.flushDeferredSourceDisplayOnQueue()
            }
            return
        }
        if let captured, captured.decoder == generation {
            transportTelemetry.recordRenderCompletion(sequence: sequence, generation: captured.connection)
            networkQueue.async { [weak self] in
                guard let self, captured.connection == self.connectionGeneration,
                      self.currentMirrorDecoderOwner == captured,
                      self.mirrorControl.currentState?.epoch == captured.epoch,
                      self.mirrorControl.currentState?.source == captured.source else { return }
                if let ack=self.mirrorControl.observeRendered(session: captured.connection, sequence: sequence) {
                    self.sendWireMessage(type: .mirrorAction, payload: ack, sequence: 0)
                    self.publishMirrorStateOnQueue()
                }
            }
        } else if let udpOwner, udpOwner.decoder == generation, generation == decoder.currentSessionGeneration {
            transportTelemetry.recordRenderCompletion(sequence: sequence, generation: udpOwner.network)
        } else if let focusOwner, focusOwner.decoder == generation, generation == decoder.currentSessionGeneration,
                  focusOwner.network == connectionGenerationClock.current {
            transportTelemetry.recordRenderCompletion(sequence: sequence, generation: focusOwner.network)
        } else if udpOwner == nil, routeDecoder == nil, typed == nil, captured == nil, generation == connectionGenerationClock.current {
            transportTelemetry.recordRenderCompletion(sequence: sequence, generation: generation)
        }
    }

    public func recordDrawableCommitted(
        sequence: UInt32,
        generation: UInt64
    ) {
        guard decoder.currentSessionGeneration == generation else { return }
        transportTelemetry.recordDrawableCommitted(
            sequence: sequence,
            generation: telemetryGeneration(forDecoder: generation))
    }

    public func recordRenderDrop(sequence: UInt32, generation: UInt64) {
        networkQueue.async { [weak self] in
            guard let self, self.decoder.currentSessionGeneration == generation else { return }
            if self.connectionVideoPresentationRoot == sequence {
                self.connectionVideoDroppedOnQueue(sequence: sequence, decoder: generation)
            }
            guard self.adaptiveFrameOnQueue(sequence) != nil else { return }
            self.qualityWindow.drop(2)
            if self.qualitySession?.pending?.firstFrame == self.adaptiveFrameOnQueue(sequence) {
                self.failAdaptiveConfigurationOnQueue(reason: 4)
            }
        }
        transportTelemetry.recordRenderDrop(
            sequence: sequence,
            generation: telemetryGeneration(forDecoder: generation))
    }

    func recordPhonePointerEvent() {
        transportTelemetry.recordPhonePointer(sent: false)
    }

    func recordDiagnosticLine(_ line: String) {
        let cadence = line.hasPrefix("[IPAD][RENDER_CADENCE]")
        transportTelemetry.recordDiagnosticLine(cadence ? line + transportTelemetry.phoneCadenceSuffix(phone: capabilities.family == .phone) : line)
    }

}

// MARK: - Private Extensions

private extension CGSize {
    func matchesPresentation(width expectedWidth: UInt32, height expectedHeight: UInt32) -> Bool {
        guard width > 0, height > 0,
              (width > height) == (expectedWidth > expectedHeight) else { return false }
        let source = width * CGFloat(expectedHeight)
        let target = height * CGFloat(expectedWidth)
        // Allow pixel alignment when the encoder scales the desktop.
        return abs(source - target) <= target * 0.02
    }
}

/// Clamps a `Float` to [lo, hi] inclusive.
/// Used by `sendTouchEventNormalized` to guard against out-of-range gesture values.
private extension Float {
    func clamped(_ lo: Float, _ hi: Float) -> Float {
        Swift.min(Swift.max(self, lo), hi)
    }
}
enum WifiConnectionReadinessPolicy {
    static func isReady(
        actualReady: Bool,
        waitingOwned: Bool,
        simulatedReady: Bool = false
    ) -> Bool {
        if actualReady { return true }
        if waitingOwned { return false }
        return simulatedReady
    }
}

enum KeyboardInputDeliveryPolicy {
    static func maySend(action: KeyboardInputAction, inputSuppressed: Bool) -> Bool {
        !inputSuppressed || action == .keyUp
    }
}

enum PointerInputDeliveryPolicy {
    static func maySend(action: PointerInputAction, inputSuppressed: Bool) -> Bool {
        !inputSuppressed || action == .leftUp
    }
}

enum DirectTouchDeliveryPolicy {
    static func maySend(phase: DirectTouchPhase, inputSuppressed: Bool) -> Bool {
        !inputSuppressed || phase == .up || phase == .cancel
    }
}


// One main-thread owner for the remote session's bar, hardware and pointer input.
struct RemoteSessionInputConfiguration: Equatable {
    let remote: Bool
    let connected: Bool
    let active: Bool
    let generation: UInt64
    let features: UInt64
    let context: RemoteInputContextCommand?
    var ready: Bool
    let revision: UInt64
    var monitorSelectionWhilePaused = false
    // Closing local UI restores admission. Its controls may have armed a new drag.
    // Changes to transport or host authority still retire the originating scope.
    func requiresRetirement(comparedTo old: Self) -> Bool {
        !active || remote != old.remote || connected != old.connected || generation != old.generation ||
            features != old.features || context != old.context || ready != old.ready || revision != old.revision
    }

}

@MainActor final class RemoteSessionInputState: ObservableObject {
    @Published var keyboard = RemoteKeyboardState(token: 0)
    @Published private(set) var mouseMode: RemoteMouseMode = .trackpad
    @Published private(set) var configuration: RemoteSessionInputConfiguration?
    @Published private(set) var waitingForContext = false
    var sendKey: (RemoteScanKeyCommand, UInt64) -> Void = { _, _ in }
    var sendPointer: (RemotePointerCommand, UInt64) -> Void = { _, _ in }
    var sendReset: (RemoteInputResetCommand, UInt64) -> Void = { _, _ in }
    private weak var boundNetwork: NetworkManager?
    private func publishMonitorControl() {
        boundNetwork?.updateRemoteMonitorControl(configuration: configuration,
            enabled: monitorSelectionEnabled, available: monitorControlAvailable)
    }
    private var blockedToken: UInt64?
    private var hardwareUsages: Set<Int> = []
    private var suppressedUsages: Set<Int> = []
    private var videoRect = CGRect.zero
    private var mouse = RemoteMouseInput(context: nil, videoRect: .zero, generation: 0, mode: .trackpad, inputReady: false)

    var usesScanKeyboard: Bool { configuration?.remote == true && (configuration!.features & 1) != 0 }
    var usesEnhancedPointer: Bool { configuration?.remote == true && (configuration!.features & 2) != 0 }
    var generation: UInt64 { configuration?.generation ?? 0 }
    var token: UInt64 { configuration?.context?.token ?? 0 }
    var revision: UInt64 { configuration?.revision ?? 0 }
    private var contextReady: Bool {
        guard let c = configuration, c.remote, c.connected, c.ready,
              let context = c.context, context.state == 1, context.token != 0,
              [1, 2, 3].contains(context.desktop),
              context.width > 0, context.height > 0 else { return false }
        return !waitingForContext
    }
    private var enabled: Bool { configuration?.active == true && contextReady }
    var keyboardEnabled: Bool { usesScanKeyboard && enabled }
    var pointerEnabled: Bool { usesEnhancedPointer && enabled }
    var monitorSelectionEnabled: Bool { monitorControlAvailable && contextReady }
    /// Permission survives a missing capture source; normal input still uses the existing ready/context gate.
    var monitorControlAvailable: Bool {
        guard let c = configuration else { return false }
        return c.remote && c.connected && (c.active || c.monitorSelectionWhilePaused) && c.features & 7 == 7
    }

    func bind(_ network: NetworkManager) {
        let ticket = network.focusInputTicket
        boundNetwork = network
        network.decoderInput = self
        publishMonitorControl()
        sendKey = { [weak network] key, generation in
            guard let network, network.acceptsFocusInput(ticket, terminal: key.action == 1) else { return }
            network.sendRemoteScanKey(key, expectedGeneration: generation)
        }
        sendPointer = { [weak network] pointer, generation in
            guard let network, network.acceptsFocusInput(ticket, terminal: pointer.kind == 2 && pointer.a == 1) else { return }
            network.sendRemotePointer(pointer, expectedGeneration: generation)
        }
        sendReset = { [weak network] reset, generation in
            guard let network, network.acceptsFocusInput(ticket, terminal: true) else { return }
            network.sendRemoteInputReset(reset, expectedGeneration: generation)
        }
    }

    private var waitingForDecoder = false

    fileprivate func decoderReady(_ ready: Bool, network: NetworkManager) {
        guard boundNetwork === network, var value = configuration, value.connected, value.remote,
              value.generation == network.remoteKeyboardGeneration, value.context == network.remoteInputContext,
              value.features == network.remoteInputFeatures, value.revision == network.remoteInputRevision,
              (ready ? waitingForDecoder : value.ready) else { return }
        value.ready = ready
        configure(value, decoderChange: true)
    }

    func configure(_ value: RemoteSessionInputConfiguration, decoderChange: Bool = false) {
        guard configuration != value else { return }
        defer { publishMonitorControl() }
        let old = configuration
        let changedConnection = old?.generation != value.generation || old?.remote != value.remote
        let retired = changedConnection || old?.revision != value.revision || old?.context != value.context
            || old?.features != value.features || !value.connected || !value.ready
        // A local pause can arrive together with a UI revision. Retire while
        // the old token/context still owns the keys and every pointer device.
        if !changedConnection && old?.context == value.context && old?.features == value.features
            && value.connected && (!value.active || !value.ready) {
            suspend(reason: 0, preserveMonitorContext: decoderChange || (value.monitorSelectionWhilePaused && value.ready))
        }
        waitingForDecoder = decoderChange && !value.ready && !waitingForContext && (enabled || monitorSelectionEnabled)
        if retired {
            suppressedUsages.formUnion(hardwareUsages)
            hardwareUsages.removeAll()
            keyboard = RemoteKeyboardState(token: 0)
            mouse = RemoteMouseInput(context: nil, videoRect: videoRect,
                generation: value.generation, mode: mouseMode, inputReady: false)
        }
        if changedConnection {
            blockedToken = nil
            mouseMode = .trackpad
            mouse = RemoteMouseInput(context: nil, videoRect: videoRect,
                generation: value.generation, mode: .trackpad, inputReady: false)
        }
        configuration = value
        waitingForContext = blockedToken != nil && (value.context == nil || value.context?.token == 0 || blockedToken == value.context?.token)
        if !waitingForContext { blockedToken = nil }
        if keyboardEnabled && keyboard.token != token { keyboard = RemoteKeyboardState(token: token) }
        _ = mouse.configure(context: value.context, videoRect: videoRect,
            generation: value.generation, inputReady: pointerEnabled)
    }

    func setVideoRect(_ rect: CGRect) {
        guard rect != videoRect else { return }
        videoRect = rect
        let commands = mouse.configure(context: configuration?.context, videoRect: rect,
            generation: generation, inputReady: pointerEnabled)
        commands.forEach { sendPointer($0, generation) }
    }

    @discardableResult func hardware(usage: Int, phase: RemoteHardwareKeyboard.Phase) -> Bool {
        if suppressedUsages.contains(usage) {
            if phase != .began { suppressedUsages.remove(usage) }
            return true
        }
        guard keyboardEnabled else { return false }
        if phase != .began && !hardwareUsages.contains(usage) { return false }
        var copy = keyboard
        var commands: [RemoteScanKeyCommand] = []
        let handled = RemoteHardwareKeyboard.handle(usage: usage, phase: phase,
            state: &copy, send: { commands.append($0) })
        keyboard = copy
        if handled {
            if phase == .began { hardwareUsages.insert(usage) } else { hardwareUsages.remove(usage) }
        }
        commands.forEach { emitKey($0, generation: generation) }
        return handled
    }

    func emitKey(_ key: RemoteScanKeyCommand, generation: UInt64) {
        guard keyboardEnabled, self.generation == generation, key.token == token else { return }
        sendKey(key, generation)
    }

    func acceptsText(token: UInt64?, generation: UInt64) -> Bool {
        guard self.generation == generation, let c = configuration,
              c.remote, c.connected, c.active else { return false }
        return usesScanKeyboard ? keyboardEnabled && token == self.token : true
    }

    func softwareKey(_ key: KeyboardInputCommand) {
        let usage: Int
        switch key.virtualKey {
        case 0x08: usage = 0x2a
        case 0x09: usage = 0x2b
        case 0x0d: usage = 0x28
        case 0x1b: usage = 0x29
        default: return
        }
        guard keyboardEnabled else { return }
        // A software control key is a bar owner, never a physical-key owner.
        guard let physical = RemoteHardwareKeyboard.key(forUsage: usage) else { return }
        let commands = key.action == .keyDown ? keyboard.barKeyDown(physical) : keyboard.barKeyUp(physical)
        commands.forEach { emitKey($0, generation: generation) }
    }

    func pointer(token: UInt64, generation: UInt64,
                 _ operation: (inout RemoteMouseInput) -> [RemotePointerCommand]) {
        guard pointerEnabled, self.token == token, self.generation == generation else { return }
        operation(&mouse).filter { $0.kind != 0 || allowsAbsoluteMouse }.forEach { sendPointer($0, generation) }
    }

    func middleClick() {
        let t = token, g = generation
        pointer(token: t, generation: g) { $0.middleClick(token: t, generation: g) }
    }

    private var allowsAbsoluteMouse: Bool {
        boundNetwork?.capabilities.family != .phone && configuration?.context?.desktop == 1 &&
            ((configuration?.features ?? 0) & 8) != 0
    }

    func changeMouseMode(_ mode: RemoteMouseMode) {
        guard pointerEnabled, mode != mouseMode, mode == .trackpad || allowsAbsoluteMouse else { return }
        suspend(reason: 3)
        mouseMode = mode
        mouse = RemoteMouseInput(context: nil, videoRect: videoRect,
            generation: generation, mode: mode, inputReady: false)
    }

    func suspend(reason: UInt8, preserveMonitorContext: Bool = false) {
        if reason == 1 || reason == 2 {
            boundNetwork?.endRemoteFileControl(generation: generation, background: reason == 2)
        }
        guard enabled || monitorSelectionEnabled || waitingForDecoder, usesScanKeyboard || usesEnhancedPointer else { return }
        waitingForDecoder = false
        defer { publishMonitorControl() }
        let t = token, g = generation
        let keys = keyboard.reset()
        let buttons = mouse.reset(token: t, generation: g)
        // Ordinary keys and all buttons precede modifier releases.
        for key in keys where !RemotePhysicalKey(scan: key.scan, flags: key.flags).isModifier {
            sendKey(key, g)
        }
        buttons.forEach { sendPointer($0, g) }
        for key in keys where RemotePhysicalKey(scan: key.scan, flags: key.flags).isModifier {
            sendKey(key, g)
        }
        suppressedUsages.formUnion(hardwareUsages)
        hardwareUsages.removeAll()
        keyboard = RemoteKeyboardState(token: 0)
        guard !preserveMonitorContext else { return }
        blockedToken = t
        waitingForContext = true
        _ = mouse.configure(context: configuration?.context, videoRect: videoRect,
            generation: g, inputReady: false)
        sendReset(RemoteInputResetCommand(reason: reason, token: t), g)
    }
}

extension ClientDeviceCapabilities {
    var remoteInputFeatureMask: UInt64 { family == .pad ? 0x1f : 0x17 }
}

private extension WireMessageType {
    var requiresCastingClient: Bool {
        switch self {
        case .castingStop, .clientCapabilities, .transportOffer, .transportReady, .transportCommit, .usbLaneBind, .usbLaneBindResult,
             .displayCapabilities, .displayConfigurationRequest, .displayReady, .displayConfigurationFailed, .pipelineMode,
             .mirrorHello, .mirrorState, .mirrorInput, .mirrorAction, .mirrorCatalogue, .mirrorSwitchRequest,
             .sourceHello, .sourceCatalogue, .sourceSwitchRequest, .sourceSwitchResult,
             .connectionHello, .connectionState, .connectionSelectRequest, .connectionSelectResult,
             .captureAvailabilityHello, .captureAvailability, .directTouchContact, .remoteDirectTouch, .iPadPointerV2:
            return true
        default:
            return false
        }
    }
}
