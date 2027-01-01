import Foundation

enum ClientPreferenceKeys {
    static let castingFrameRate = "ScreenCasting.client.castingFrameRate.v1"
    static let gameModeEnabled = "ScreenCasting.client.gameModeEnabled.v1"
}

enum CastingFrameRate: String {
    case automatic, fps60, fps120

    static func load(defaults: UserDefaults = .standard) -> Self {
        if let saved = defaults.string(forKey: ClientPreferenceKeys.castingFrameRate) {
            return Self(rawValue: saved) ?? .automatic
        }
        guard let legacy = defaults.object(forKey: ClientPreferenceKeys.gameModeEnabled) as? Bool else {
            return .automatic
        }
        return legacy ? .fps120 : .fps60
    }

    func forPanel(supports120: Bool) -> Self {
        self == .fps120 && !supports120 ? .fps60 : self
    }
}

/// Automatic looks at the link of each new dial and keeps that rate. A new rate restarts the picture, so a
/// screen change or a move between cable and Wi-Fi never changes it. Only the user's own choice does.
struct CastingRateDecision {
    private(set) var choice: CastingFrameRate
    private var supports120 = false
    private var automatic = PipelineMode.office

    init(choice: CastingFrameRate) { self.choice = choice }

    var mode: PipelineMode {
        switch choice.forPanel(supports120: supports120) {
        case .automatic: automatic
        case .fps60: .office
        case .fps120: .game
        }
    }

    mutating func dial(casting: Bool, local: Bool, supports120: Bool) {
        self.supports120 = supports120
        automatic = casting && local && supports120 ? .game : .office
    }

    mutating func choose(_ choice: CastingFrameRate) { self.choice = choice }
}
