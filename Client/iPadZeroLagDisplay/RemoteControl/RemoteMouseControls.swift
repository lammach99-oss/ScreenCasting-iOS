import SwiftUI

@MainActor struct RemoteMouseControls: View {
    @EnvironmentObject private var inputSession: IPadInputSession

    var body: some View {
        Text(inputSession.unavailableReason ?? "Trackpad moves the PC pointer. Tap to click.")
            .foregroundStyle(Color(uiColor: SessionInk.text))
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("session.touch.trackpad")
    }
}

/// The existing extras slot now shares the same pointer actions in every session.
@MainActor struct RemoteMouseExtras: View {
    @EnvironmentObject private var inputSession: IPadInputSession
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        SessionActionLayout(accessibility: typeSize.isAccessibilitySize) {
            clickButton("Click", button: .left)
            clickButton("Right click", button: .right)
            clickButton("Middle click", button: .middle)
            Button {
                if inputSession.dragState != .idle { inputSession.releaseDrag() }
                else if inputSession.canPoint { inputSession.beginDrag() }
            } label: {
                SessionInputControlLabel(title: inputSession.dragState == .idle ? "Drag" : "Release drag")
            }
            .buttonStyle(.plain)
            .disabled(!inputSession.canPoint && inputSession.dragState == .idle)
            .accessibilityLabel(inputSession.dragState == .idle ? "Drag" : "Release drag")
            .accessibilityValue(dragValue)
            .accessibilityHint("Trackpad holds the left mouse button.")
            .accessibilityIdentifier("session.input.drag")
            Button { inputSession.releaseAll() } label: {
                SessionInputControlLabel(title: "Release all")
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Release all")
            .accessibilityHint("Releases held mouse buttons, keys and modifiers")
            .accessibilityIdentifier("session.input.release-all")
        }
    }

    private var dragValue: String {
        switch inputSession.dragState {
        case .idle: return "Off"
        case .armed: return "Armed. Tap to begin dragging."
        case .latched: return "Dragging"
        }
    }

    private func clickButton(_ title: String, button: IPadPointerButton) -> some View {
        Button {
            guard inputSession.canPoint else { return }
            inputSession.click(button)
        } label: { SessionInputControlLabel(title: title) }
        .buttonStyle(.plain)
        .disabled(!inputSession.canPoint).opacity(inputSession.canPoint ? 1 : 0.45)
        .accessibilityLabel(title)
        .accessibilityHint("At the current PC pointer")
    }
}
