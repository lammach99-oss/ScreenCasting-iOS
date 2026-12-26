import SwiftUI
import UIKit

extension IPhoneDirectSession.Phase {
    var announcement: String? {
        switch self {
        case .idle: return nil
        case .connecting, .betweenAttempts: return "Connecting to iPhone…"
        case .preparing: return "Preparing iPhone…"
        case .startingVideo, .streaming: return "Starting video…"
        case .closing: return "Disconnecting…"
        }
    }
}

@MainActor struct IPhoneDirectProgress: View {
    @ObservedObject var session: IPhoneDirectSession

    var body: some View {
        GeometryReader { proxy in
            ScrollView {
                VStack(spacing: 16) {
                    ProgressView().accessibilityHidden(true)
                    Text(session.phase.announcement ?? "")
                        .font(.headline)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                    if session.phase == .preparing {
                        Text("Apple signs the developer image, then it’s loaded on your iPhone. This can take a minute.")
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Button { session.disconnect() } label: {
                        Text("Cancel").frame(minWidth: 44, minHeight: 44)
                    }
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.capsule)
                    .disabled(!session.phase.canCancel)
                }
                .padding(24)
                .frame(maxWidth: .infinity, minHeight: proxy.size.height)
            }
        }
        .background(Color(uiColor: SessionInk.canvas).ignoresSafeArea())
        .foregroundStyle(Color(uiColor: SessionInk.text))
        .tint(Color(uiColor: SessionInk.text))
        .environment(\.colorScheme, .dark)
    }
}

@MainActor struct IPhoneDirectStream: View {
    @ObservedObject var session: IPhoneDirectSession
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ScaledMetric(relativeTo: .body) private var railWidth: CGFloat = 190

    var body: some View {
        GeometryReader { proxy in
            let rail = proxy.size.width > proxy.size.height && proxy.size.width >= 600
            let layout = rail ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
            layout {
                picture
                Color(uiColor: SessionInk.hairline)
                    .frame(width: rail ? 0.5 : nil, height: rail ? nil : 0.5)
                    .ignoresSafeArea(edges: rail ? .vertical : .horizontal)
                    .accessibilityHidden(true)
                if rail {
                    VStack(spacing: 8) {
                        ScrollView {
                            controls(rail: true)
                        }
                        exitControls(rail: true)
                    }
                    .padding(12)
                    .frame(width: min(railWidth, 280, proxy.size.width * 0.35))
                    .background(Color(uiColor: SessionInk.surface))
                } else {
                    HStack(spacing: 8) {
                        ScrollView(.horizontal, showsIndicators: true) {
                            controls(rail: false)
                        }
                        .fixedSize(horizontal: false, vertical: true)
                        exitControls(rail: false, maxWidth: proxy.size.width * 0.60)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .fixedSize(horizontal: false, vertical: true)
                    .background(Color(uiColor: SessionInk.surface))
                }
            }
        }
        .foregroundStyle(Color(uiColor: SessionInk.text))
        .background(Color.black.ignoresSafeArea())
        .environment(\.colorScheme, .dark)
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
    }

    private var picture: some View {
        ZStack {
            IPhoneSurface(display: session.display)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipped()
                .opacity(scenePhase == .active ? 1 : 0)
                .transaction { $0.animation = nil }
                .allowsHitTesting(scenePhase == .active && session.hasPicture)
                .accessibilityHidden(!session.hasPicture || scenePhase != .active)
            if scenePhase != .active {
                Color.black.transition(.identity)
            } else if !session.hasPicture {
                VStack(spacing: 8) {
                    ProgressView().accessibilityHidden(true)
                    Text("Starting video…").multilineTextAlignment(.center)
                }
                .padding()
            }
        }
    }

    private func controls(rail: Bool) -> some View {
        let layout = rail ? AnyLayout(VStackLayout(spacing: 8)) : AnyLayout(HStackLayout(spacing: 8))
        return layout {
            control("Home", "house", rail: rail) { session.press(.home) }
            control("Lock", "lock", rail: rail) { session.press(.lock) }
            control("Volume down", "speaker.minus", rail: rail) { session.press(.volumeDown) }
            control("Volume up", "speaker.plus", rail: rail) { session.press(.volumeUp) }
            control("Rotate", "rotate.right", rail: rail, spoken: "Rotate picture") {
                session.display.rotate(reduceMotion: reduceMotion)
            }
        }
    }

    @ViewBuilder private func exitControls(rail: Bool, maxWidth: CGFloat? = nil) -> some View {
        Color(uiColor: SessionInk.hairline)
            .frame(maxWidth: rail ? .infinity : 1)
            .frame(height: rail ? 1 : 44)
            .accessibilityHidden(true)
        control("Disconnect", "xmark.circle", rail: rail, danger: true) { session.disconnect() }
            .frame(maxWidth: typeSize.isAccessibilitySize ? maxWidth : nil, alignment: .trailing)
            .layoutPriority(1)
    }

    private func control(_ title: String, _ symbol: String, rail: Bool, danger: Bool = false,
                         spoken: String? = nil, action: @escaping () -> Void) -> some View {
        let shape = rail || typeSize.isAccessibilitySize
            ? AnyShape(RoundedRectangle(cornerRadius: 16, style: .continuous)) : AnyShape(Capsule())
        return Button(action: action) {
            Group {
                if typeSize.isAccessibilitySize { Text(title) }
                else { Label(title, systemImage: symbol) }
            }
            .font(.body)
            .multilineTextAlignment(.center)
            .lineLimit(danger ? 1 : nil)
            .minimumScaleFactor(danger ? 0.45 : 1)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .frame(minWidth: 44, maxWidth: rail ? .infinity : nil, minHeight: 44)
            .foregroundStyle(Color(uiColor: danger ? SessionInk.onDanger : SessionInk.text))
            .background(Color(uiColor: danger ? SessionInk.dangerFill : SessionInk.raised), in: shape)
            .overlay(shape.stroke(Color(uiColor: SessionInk.hairline), lineWidth: 0.5))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(spoken ?? title))
    }
}
