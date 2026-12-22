// The ONLY file that imports FoundationModels.
import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif

@available(macOS 26, *)
struct FoundationModelsClassifier: TransactionClassifier {

    /// Guided-generation shape. Encoded as a struct with a string `decision`
    /// field + plain fields (safer than enums-with-associated-values across the
    /// current @Generable surface). Categories are referred to by short codes
    /// (C0, C1, …) rather than UUIDs, so the model never has to echo a long id
    /// exactly and each prompt stays small. Mapped to ClassificationDecision below.
    @Generable
    struct FMChoice {
        @Guide(description: "One of: existing, new, unsure")
        var decision: String
        @Guide(description: "When decision=existing: the code (like C3) of the chosen category, else empty")
        var existingCategoryCode: String
        @Guide(description: "When decision=new: a short Title Case category name, else empty")
        var newCategoryName: String
        @Guide(description: "When decision=new: the code of an existing top-level category to nest under, else empty")
        var newCategoryParentCode: String
        @Guide(description: "Confidence from 0.0 to 1.0")
        var confidence: Double
    }

    static var isAvailable: Bool { status == .available }

    static var status: ModelStatus {
        switch SystemLanguageModel.default.availability {
        case .available: return .available
        case .unavailable(let reason):
            switch reason {
            case .appleIntelligenceNotEnabled: return .needsAppleIntelligence
            case .modelNotReady: return .modelNotReady
            case .deviceNotEligible: return .notEligible
            @unknown default: return .notEligible
            }
        }
    }

    func classify(_ items: [ClassificationItem],
                  into categories: [CategoryOption],
                  prompt: PromptTemplate) async throws -> [ClassificationResult] {
        // Short codes (C0, C1, …) stand in for UUIDs in the prompt and output.
        let codeToID = Dictionary(uniqueKeysWithValues: categories.enumerated().map { ("C\($0.offset)", $0.element.id) })
        let topLevelCodes = Set(categories.enumerated().filter { $0.element.isTopLevel }.map { "C\($0.offset)" })
        let catList = categories.enumerated()
            .map { "C\($0.offset)\t\($0.element.path)" }.joined(separator: "\n")
        let examples = prompt.examples.map { "\($0.text) => \($0.category)" }.joined(separator: "\n")

        var results: [ClassificationResult] = []
        for item in items {
            try Task.checkCancellation()
            // A FRESH session per item: classification is stateless, so reusing
            // one session would accumulate transcript and blow the 4096-token
            // context window after a handful of calls (every later call throws).
            let session = LanguageModelSession(instructions: prompt.instructions)
            let promptText = """
            Categories (code<TAB>path):
            \(catList)

            Examples:
            \(examples)

            Transaction: \(item.description)
            Amount: \(item.amount) \(item.currency)
            Respond with your decision, referring to categories by code.
            """
            do {
                let choice = try await session.respond(to: promptText, generating: FMChoice.self).content
                results.append(map(choice, item: item, codeToID: codeToID, topLevelCodes: topLevelCodes))
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // Any model error for one item degrades to unsure, never fatal.
                results.append(ClassificationResult(itemID: item.itemID, decision: .unsure, confidence: 0, rationale: nil))
            }
        }
        return results
    }

    private func map(_ c: FMChoice, item: ClassificationItem,
                     codeToID: [String: String], topLevelCodes: Set<String>) -> ClassificationResult {
        let conf = max(0, min(1, c.confidence))
        switch c.decision.lowercased() {
        case "existing":
            if let id = codeToID[c.existingCategoryCode.trimmingCharacters(in: .whitespaces)] {
                return .init(itemID: item.itemID, decision: .existing(categoryID: id), confidence: conf, rationale: nil)
            }
            return .init(itemID: item.itemID, decision: .unsure, confidence: conf, rationale: nil)
        case "new" where !c.newCategoryName.trimmingCharacters(in: .whitespaces).isEmpty:
            let parentCode = c.newCategoryParentCode.trimmingCharacters(in: .whitespaces)
            let parentID = topLevelCodes.contains(parentCode) ? codeToID[parentCode] : nil
            return .init(itemID: item.itemID,
                         decision: .newCategory(.init(name: c.newCategoryName, kind: "spending", parentID: parentID)),
                         confidence: conf, rationale: nil)
        default:
            return .init(itemID: item.itemID, decision: .unsure, confidence: conf, rationale: nil)
        }
    }
}
