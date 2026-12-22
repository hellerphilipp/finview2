// The ONLY file that imports FoundationModels.
import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif

@available(macOS 26, *)
struct FoundationModelsClassifier: TransactionClassifier {

    /// Guided-generation shape. Encoded as a struct with a string `decision`
    /// field + plain fields (safer than enums-with-associated-values across the
    /// current @Generable surface). Mapped to ClassificationDecision below.
    @Generable
    struct FMChoice {
        @Guide(description: "One of: existing, new, unsure")
        var decision: String
        @Guide(description: "When decision=existing: the exact id of the chosen category from the list, else empty")
        var existingCategoryID: String
        @Guide(description: "When decision=new: a short Title Case category name, else empty")
        var newCategoryName: String
        @Guide(description: "When decision=new: id of an existing top-level category to nest under, else empty")
        var newCategoryParentID: String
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
        let validIDs = Set(categories.map(\.id))
        let topLevelIDs = Set(categories.filter(\.isTopLevel).map(\.id))
        let catList = categories.map { "\($0.id)\t\($0.path)" }.joined(separator: "\n")
        let examples = prompt.examples.map { "\($0.text) => \($0.category)" }.joined(separator: "\n")

        var results: [ClassificationResult] = []
        // One session; classify items one at a time to keep the schema small and
        // the output per-item (chunking/cancellation live here).
        let session = LanguageModelSession(instructions: prompt.instructions)
        for item in items {
            try Task.checkCancellation()
            let promptText = """
            Categories (id<TAB>path):
            \(catList)

            Examples:
            \(examples)

            Transaction: \(item.description)
            Amount: \(item.amount) \(item.currency)
            Respond with your decision.
            """
            do {
                let choice = try await session.respond(to: promptText, generating: FMChoice.self).content
                results.append(map(choice, item: item, validIDs: validIDs, topLevelIDs: topLevelIDs))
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
                     validIDs: Set<String>, topLevelIDs: Set<String>) -> ClassificationResult {
        let conf = max(0, min(1, c.confidence))
        switch c.decision.lowercased() {
        case "existing" where validIDs.contains(c.existingCategoryID):
            return .init(itemID: item.itemID, decision: .existing(categoryID: c.existingCategoryID), confidence: conf, rationale: nil)
        case "new" where !c.newCategoryName.trimmingCharacters(in: .whitespaces).isEmpty:
            let parent = topLevelIDs.contains(c.newCategoryParentID) ? c.newCategoryParentID : nil
            return .init(itemID: item.itemID,
                         decision: .newCategory(.init(name: c.newCategoryName, kind: "spending", parentID: parent)),
                         confidence: conf, rationale: nil)
        default:
            return .init(itemID: item.itemID, decision: .unsure, confidence: conf, rationale: nil)
        }
    }
}
