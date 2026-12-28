import SwiftUI
import UIKit

extension IPhoneDirectSession.Phase {
    var announcement: String? {
        switch self {
        case .idle: return nil
        case .connecting, .betweenAttempts: return "Connecting to your iPhone…"
        case .preparing: return "Setting up your iPhone. Keep it unlocked."
        case .startingVideo, .streaming: return "Starting video…"
        case .closing: return "Disconnecting…"
        }
    }

    var progressTitle: String {
        switch self {
        case .idle: return ""
        case .connecting, .betweenAttempts: return "Connecting to your iPhone…"
        case .preparing: return "Setting up your iPhone…"
        case .startingVideo, .streaming: return "Starting video…"
        case .closing: return "Disconnecting…"
        }
    }

    var progressDetail: String? {
        guard self == .preparing else { return nil }
        return "This happens once after your iPhone restarts and takes a few seconds. Keep your iPhone unlocked and this iPad online."
    }

    var showsStream: Bool {
        self == .startingVideo || self == .streaming
    }

    var allowsInput: Bool {
        self == .streaming
    }

    func showsTouchReadyNote(hasPicture: Bool) -> Bool {
        self == .startingVideo && hasPicture
    }
}

enum IPhoneDirectStreamCopy {
    static let cancelTitle = "Cancel"
    static let startingVideo = "Starting video…"
    static let gettingTouchReady = "Getting touch ready"
    static let sessionHidden = "Session hidden"
}

@MainActor struct IPhoneDirectProgress: View {
    let title: String
    let detail: String?
    let canCancel: Bool
    let onCancel: () -> Void
    @Environment(\.horizontalSizeClass) private var sizeClass

    init(title: String, detail: String?, canCancel: Bool, onCancel: @escaping () -> Void) {
        self.title = title
        self.detail = detail
        self.canCancel = canCancel
        self.onCancel = onCancel
    }

    init(session: IPhoneDirectSession) {
        self.init(
            title: session.phase.progressTitle,
            detail: session.phase.progressDetail,
            canCancel: session.phase.canCancel,
            onCancel: { session.disconnect() }
        )
    }

    var body: some View {
        GeometryReader { proxy in
            ScrollView {
                VStack(spacing: 16) {
                    ProgressView()
                        .accessibilityHidden(true)
                    Text(title)
                        .font(.headline)
                        .foregroundStyle(.primary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                    if let detail {
                        Text(detail)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Button(action: onCancel) {
                        Text(IPhoneDirectStreamCopy.cancelTitle)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.horizontal, 8)
                            .frame(minWidth: 44, minHeight: 44)
                    }
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.capsule)
                    .disabled(!canCancel)
                }
                .frame(maxWidth: IPhoneDirectStyle.compactCardMaxWidth)
                .padding(.horizontal, IPhoneDirectStyle.horizontalPadding(compact: sizeClass == .compact))
                .padding(.vertical, 24)
                .frame(maxWidth: .infinity, minHeight: proxy.size.height)
            }
        }
        .background(Color(uiColor: .systemGroupedBackground).ignoresSafeArea())
    }
}

@MainActor struct IPhoneDirectStream: View {
    @ObservedObject var session: IPhoneDirectSession
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { proxy in
            let rail = proxy.size.width > proxy.size.height && proxy.size.width >= 600
            let layout = rail ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
            layout {
                IPhoneDirectStreamPicture(session: session, scenePhase: scenePhase)
                Color(uiColor: SessionInk.hairline)
                    .frame(width: rail ? 0.5 : nil, height: rail ? nil : 0.5)
                    .ignoresSafeArea(edges: rail ? .vertical : .horizontal)
                    .accessibilityHidden(true)
                IPhoneDirectStreamBar(
                    session: session,
                    rail: rail,
                    containerWidth: proxy.size.width,
                    reduceMotion: reduceMotion
                )
            }
        }
        .foregroundStyle(Color(uiColor: SessionInk.text))
        .background(Color.black.ignoresSafeArea())
        .environment(\.colorScheme, .dark)
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
    }
}

@MainActor private struct IPhoneDirectStreamPicture: View {
    @ObservedObject var session: IPhoneDirectSession
    let scenePhase: ScenePhase

    var body: some View {
        ZStack {
            IPhoneSurface(display: session.display)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipped()
                .opacity(scenePhase == .active ? 1 : 0)
                .transaction { $0.animation = nil }
                .allowsHitTesting(scenePhase == .active && session.hasPicture && session.phase.allowsInput)
                .accessibilityHidden(!session.hasPicture || scenePhase != .active)
            if scenePhase != .active {
                Color.black
                    .transition(.identity)
                    .accessibilityLabel(IPhoneDirectStreamCopy.sessionHidden)
            } else if !session.hasPicture {
                VStack(spacing: 8) {
                    ProgressView().accessibilityHidden(true)
                    Text(IPhoneDirectStreamCopy.startingVideo)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding()
                .accessibilityElement(children: .combine)
            }
        }
        .overlay(alignment: .top) {
            if scenePhase == .active && session.phase.showsTouchReadyNote(hasPicture: session.hasPicture) {
                touchReadyNote
            }
        }
    }

    private var touchReadyNote: some View {
        HStack(spacing: 6) {
            ProgressView()
                .controlSize(.mini)
                .tint(Color(uiColor: SessionInk.text))
                .accessibilityHidden(true)
            Text(IPhoneDirectStreamCopy.gettingTouchReady)
                .font(.footnote.weight(.medium))
                .foregroundStyle(Color(uiColor: SessionInk.text))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Color(uiColor: SessionInk.surface).opacity(0.92), in: Capsule())
        .overlay(Capsule().stroke(Color(uiColor: SessionInk.hairline), lineWidth: 1))
        .padding(.top, 12)
        .padding(.horizontal, 16)
        .allowsHitTesting(false)
        .accessibilityElement(children: .combine)
    }
}

@MainActor private struct IPhoneDirectStreamBar: View {
    @ObservedObject var session: IPhoneDirectSession
    let rail: Bool
    let containerWidth: CGFloat
    let reduceMotion: Bool
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .body) private var railWidth: CGFloat = 190

    var body: some View {
        if rail {
            VStack(spacing: 8) {
                ScrollView { controls(rail: true) }
                Color(uiColor: SessionInk.hairline)
                    .frame(maxWidth: .infinity)
                    .frame(height: 1)
                    .accessibilityHidden(true)
                disconnectButton(fullWidth: true)
            }
            .padding(12)
            .frame(width: min(railWidth, 280, containerWidth * 0.35))
            .background(Color(uiColor: SessionInk.surface))
        } else if typeSize.isAccessibilitySize {
            VStack(spacing: 8) {
                ScrollView(.horizontal, showsIndicators: true) { controls(rail: false) }
                    .fixedSize(horizontal: false, vertical: true)
                disconnectButton(fullWidth: true)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .fixedSize(horizontal: false, vertical: true)
            .background(Color(uiColor: SessionInk.surface))
        } else {
            HStack(spacing: 8) {
                ScrollView(.horizontal, showsIndicators: true) { controls(rail: false) }
                    .fixedSize(horizontal: false, vertical: true)
                Color(uiColor: SessionInk.hairline)
                    .frame(width: 1, height: 44)
                    .accessibilityHidden(true)
                disconnectButton(fullWidth: false)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .fixedSize(horizontal: false, vertical: true)
            .background(Color(uiColor: SessionInk.surface))
        }
    }

    private func controls(rail: Bool) -> some View {
        let inputEnabled = session.phase.allowsInput
        let layout = rail ? AnyLayout(VStackLayout(spacing: 8)) : AnyLayout(HStackLayout(spacing: 8))
        return layout {
            IPhoneDirectControlButton(title: "Home", symbol: "house", fullWidth: rail,
                                      singleLine: !rail, enabled: inputEnabled) { session.press(.home) }
            IPhoneDirectControlButton(title: "Lock", symbol: "lock", fullWidth: rail,
                                      singleLine: !rail, enabled: inputEnabled) { session.press(.lock) }
            IPhoneDirectControlButton(title: "Volume down", symbol: "speaker.minus", fullWidth: rail,
                                      singleLine: !rail, enabled: inputEnabled) { session.press(.volumeDown) }
            IPhoneDirectControlButton(title: "Volume up", symbol: "speaker.plus", fullWidth: rail,
                                      singleLine: !rail, enabled: inputEnabled) { session.press(.volumeUp) }
            IPhoneDirectControlButton(title: "Rotate", symbol: "rotate.right", fullWidth: rail,
                                      singleLine: !rail, spoken: "Rotate picture") {
                session.display.rotate(reduceMotion: reduceMotion)
            }
        }
    }

    private func disconnectButton(fullWidth: Bool) -> some View {
        IPhoneDirectControlButton(
            title: "Disconnect",
            symbol: "xmark.circle",
            fullWidth: fullWidth,
            singleLine: false,
            danger: true
        ) {
            session.disconnect()
        }
        .layoutPriority(1)
    }
}

@MainActor private struct IPhoneDirectControlButton: View {
    let title: String
    let symbol: String
    let fullWidth: Bool
    let singleLine: Bool
    var danger = false
    var enabled = true
    var spoken: String? = nil
    let action: () -> Void
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let shape = fullWidth || typeSize.isAccessibilitySize
            ? AnyShape(RoundedRectangle(cornerRadius: 16, style: .continuous)) : AnyShape(Capsule())
        let lineLimit: Int? = singleLine ? 1 : nil
        Button(action: action) {
            Group {
                if typeSize.isAccessibilitySize { Text(title) }
                else { Label(title, systemImage: symbol) }
            }
            .font(.body)
            .multilineTextAlignment(.center)
            .lineLimit(lineLimit)
            .fixedSize(horizontal: singleLine, vertical: true)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .frame(minWidth: 44, maxWidth: fullWidth ? .infinity : nil, minHeight: 44)
            .foregroundStyle(Color(uiColor: danger ? SessionInk.onDanger : SessionInk.text))
            .background(Color(uiColor: danger ? SessionInk.dangerFill : SessionInk.raised), in: shape)
            .overlay(shape.stroke(Color(uiColor: SessionInk.hairline), lineWidth: 0.5))
            .opacity(enabled ? 1 : 0.45)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .accessibilityLabel(Text(spoken ?? title))
    }
}
