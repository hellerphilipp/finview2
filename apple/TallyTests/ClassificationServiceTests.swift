import Testing
import Foundation
import SwiftData

/// Deterministic fake standing in for an on-device model.
struct StubClassifier: TransactionClassifier {
    /// Maps merchantKey -> decision the "model" should return.
    let decisions: [String: ClassificationDecision]
    func classify(_ items: [ClassificationItem],
                  into categories: [CategoryOption],
                  prompt: PromptTemplate) async throws -> [ClassificationResult] {
        items.map { item in
            ClassificationResult(itemID: item.itemID,
                                 decision: decisions[item.merchantKey] ?? .unsure,
                                 confidence: 0.8, rationale: nil)
        }
    }
}

@MainActor
@Suite(.serialized)
struct ClassificationServiceTests {
    let container: ModelContainer = Persistence.makeContainer(inMemory: true)
    var ctx: ModelContext { container.mainContext }

    private func tx(_ desc: String) -> Transaction {
        let t = Transaction(descriptionText: desc, rawDescription: desc, amount: -10)
        ctx.insert(t); return t
    }

    @Test func deterministicMatchResolvesWithoutModel() async throws {
        let groceries = SpendingCategory(name: "Groceries"); ctx.insert(groceries)
        AutoTagger.learn(description: "COOP (COOP Store)", category: groceries, in: ctx)
        let t = tx("COOP Basel (COOP Store)")
        try ctx.save()

        // Model would say unsure for everything; deterministic should win first.
        let outcome = try await ClassificationService.propose(
            for: [t], using: StubClassifier(decisions: [:]), in: ctx)

        #expect(outcome.deterministic == 1)
        #expect(t.proposedCategory?.name == "Groceries")
        #expect(t.proposalSource == .deterministic)
        #expect(t.category == nil)   // staged, not applied
    }

    @Test func unknownMerchantGetsModelExistingProposal() async throws {
        let dining = SpendingCategory(name: "Dining"); ctx.insert(dining)
        let t = tx("Lunch (New Bistro)")
        try ctx.save()

        let stub = StubClassifier(decisions: ["New Bistro": .existing(categoryID: dining.id.uuidString)])
        let outcome = try await ClassificationService.propose(for: [t], using: stub, in: ctx)

        #expect(outcome.model == 1)
        #expect(t.proposedCategory?.name == "Dining")
        #expect(t.proposalSource == .model)
    }

    @Test func dedupesByMerchantAndFansOut() async throws {
        let dining = SpendingCategory(name: "Dining"); ctx.insert(dining)
        let a = tx("Mon (New Bistro)"); let b = tx("Tue (New Bistro)")
        try ctx.save()

        let stub = StubClassifier(decisions: ["New Bistro": .existing(categoryID: dining.id.uuidString)])
        _ = try await ClassificationService.propose(for: [a, b], using: stub, in: ctx)

        #expect(a.proposedCategory?.name == "Dining")
        #expect(b.proposedCategory?.name == "Dining")
    }

    @Test func newCategoryProposalsClusterIntoOneProposedCategory() async throws {
        let a = tx("A (Blue Bottle)"); let b = tx("B (Stumptown)")
        try ctx.save()
        let stub = StubClassifier(decisions: [
            "Blue Bottle": .newCategory(.init(name: "Coffee", kind: "spending", parentID: nil)),
            "Stumptown": .newCategory(.init(name: "coffee", kind: "spending", parentID: nil)),
        ])
        let outcome = try await ClassificationService.propose(for: [a, b], using: stub, in: ctx)

        #expect(outcome.newCategories == 1)
        let proposals = try ctx.fetch(FetchDescriptor<ProposedCategory>())
        #expect(proposals.count == 1)
        #expect(proposals.first?.transactions?.count == 2)
        #expect(a.proposalSource == .newCategory)
    }

    @Test func nearDuplicateNewCategorySnapsToExisting() async throws {
        let coffee = SpendingCategory(name: "Coffee"); ctx.insert(coffee)
        let t = tx("X (Tiny Cafe)")
        try ctx.save()
        let stub = StubClassifier(decisions: [
            "Tiny Cafe": .newCategory(.init(name: "coffee", kind: "spending", parentID: nil)),
        ])
        _ = try await ClassificationService.propose(for: [t], using: stub, in: ctx)

        #expect(t.proposedCategory?.name == "Coffee")   // snapped to existing
        #expect(t.proposalSource == .model)
        #expect(try ctx.fetch(FetchDescriptor<ProposedCategory>()).isEmpty)
    }
}
