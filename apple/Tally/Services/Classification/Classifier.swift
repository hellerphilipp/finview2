import Foundation

/// One unit of classification work. `itemID` correlates results back; it is the
/// merchant key, since classification is effectively per-merchant.
struct ClassificationItem: Sendable, Equatable {
    let itemID: String
    let merchantKey: String
    let description: String
    let amount: Decimal
    let currency: String
}

/// A category the model may choose from (or propose a child of).
struct CategoryOption: Sendable, Equatable, Codable {
    let id: String            // SpendingCategory.id.uuidString
    let name: String
    let path: String          // displayPath, e.g. "Food & Drink › Coffee"
    let kind: String          // CategoryKind.rawValue
    let isTopLevel: Bool       // only top-level categories are valid parents
}

/// A model-proposed new category. `parentID` references an existing *top-level*
/// CategoryOption.id, or nil for a new top-level category.
struct NewCategoryProposal: Sendable, Equatable {
    let name: String
    let kind: String          // CategoryKind.rawValue
    let parentID: String?
}

enum ClassificationDecision: Sendable, Equatable {
    case existing(categoryID: String)
    case newCategory(NewCategoryProposal)
    case unsure
}

struct ClassificationResult: Sendable, Equatable {
    let itemID: String
    let decision: ClassificationDecision
    let confidence: Double
    let rationale: String?
}

struct PromptExample: Sendable, Equatable {
    let text: String
    let category: String
}

struct PromptTemplate: Sendable, Equatable {
    var instructions: String
    var examples: [PromptExample]
}

/// Engine-agnostic classification seam. No implementation of this protocol may
/// leak engine types to callers.
protocol TransactionClassifier: Sendable {
    func classify(_ items: [ClassificationItem],
                  into categories: [CategoryOption],
                  prompt: PromptTemplate) async throws -> [ClassificationResult]
}

/// Fallback used when no on-device model is available. Deterministic resolution
/// has already run upstream, so unknowns simply come back `.unsure`.
struct DeterministicOnlyClassifier: TransactionClassifier {
    func classify(_ items: [ClassificationItem],
                  into categories: [CategoryOption],
                  prompt: PromptTemplate) async throws -> [ClassificationResult] {
        items.map { ClassificationResult(itemID: $0.itemID, decision: .unsure, confidence: 0, rationale: nil) }
    }
}
