import Foundation

/// Why the on-device model is or isn't usable, in terms the UI can act on.
enum ModelStatus: Equatable {
    case available
    case needsAppleIntelligence   // eligible, but Apple Intelligence is turned off
    case modelNotReady            // enabled, model still downloading/preparing
    case notEligible              // hardware can't run it
    case unsupportedOS            // older than macOS 26

    /// A short, actionable line for the UI, or nil when the model is available.
    var message: String? {
        switch self {
        case .available: return nil
        case .needsAppleIntelligence:
            return "Turn on Apple Intelligence in System Settings to auto-categorize with the on-device model. Until then, only known merchants are matched."
        case .modelNotReady:
            return "The on-device model is still downloading. Auto-categorization will use it once it's ready; for now, only known merchants are matched."
        case .notEligible:
            return "This Mac can't run the on-device model, so only known merchants are matched."
        case .unsupportedOS:
            return "On-device categorization needs macOS 26 or later. Only known merchants are matched."
        }
    }
}

enum ClassifierFactory {
    /// The current on-device model status.
    static var status: ModelStatus {
        if #available(macOS 26, *) { return FoundationModelsClassifier.status }
        return .unsupportedOS
    }

    /// Whether an on-device model is usable right now.
    static var isModelAvailable: Bool { status == .available }

    /// The best available classifier: Foundation Models when ready, else the
    /// deterministic-only fallback.
    @MainActor
    static func makeDefault() -> TransactionClassifier {
        if #available(macOS 26, *), FoundationModelsClassifier.isAvailable {
            return FoundationModelsClassifier()
        }
        return DeterministicOnlyClassifier()
    }
}
