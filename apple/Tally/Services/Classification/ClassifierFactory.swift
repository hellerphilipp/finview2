import Foundation

enum ClassifierFactory {
    /// Whether an on-device model is usable right now.
    static var isModelAvailable: Bool {
        if #available(macOS 26, *) { return FoundationModelsClassifier.isAvailable }
        return false
    }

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
