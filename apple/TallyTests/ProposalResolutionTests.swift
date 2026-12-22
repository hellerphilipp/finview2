import Testing
import Foundation
import SwiftData

@MainActor
@Suite(.serialized)
struct ProposalResolutionTests {
    let container: ModelContainer = Persistence.makeContainer(inMemory: true)
    var ctx: ModelContext { container.mainContext }

    @Test func acceptAppliesProposalAndLearns() throws {
        let dining = SpendingCategory(name: "Dining"); ctx.insert(dining)
        let t = Transaction(descriptionText: "Lunch (Bistro)", amount: -10); ctx.insert(t)
        t.proposedCategory = dining; t.proposalSource = .model; t.proposalConfidence = 0.8
        try ctx.save()

        ClassificationService.acceptProposal(for: t, in: ctx)

        #expect(t.category?.name == "Dining")
        #expect(t.proposalSource == .none)
        #expect(t.proposedCategory == nil)
        // learning loop fed Merchant memory
        let merchants = try ctx.fetch(FetchDescriptor<Merchant>())
        #expect(merchants.contains { $0.canonicalName == "Bistro" })
    }

    @Test func createCategoryMaterializesAppliesAndClears() throws {
        let parent = SpendingCategory(name: "Food & Drink"); ctx.insert(parent)
        let proposed = ProposedCategory(name: "Coffee", kind: .spending, proposedParent: parent, confidence: 0.7)
        let a = Transaction(descriptionText: "A (Blue Bottle)", amount: -4); ctx.insert(a)
        ctx.insert(proposed); a.proposedNewCategory = proposed; a.proposalSource = .newCategory
        try ctx.save()

        let created = ClassificationService.createCategory(from: proposed, in: ctx)

        #expect(created.name == "Coffee")
        #expect(created.parent?.name == "Food & Drink")
        #expect(a.category?.name == "Coffee")
        #expect(a.proposalSource == .none)
        #expect(try ctx.fetch(FetchDescriptor<ProposedCategory>()).isEmpty)   // consumed
    }

    @Test func rejectDropsTransactionsToUnsure() throws {
        let proposed = ProposedCategory(name: "Pets", kind: .spending, confidence: 0.5)
        let a = Transaction(descriptionText: "A (Petco)", amount: -4); ctx.insert(a)
        ctx.insert(proposed); a.proposedNewCategory = proposed; a.proposalSource = .newCategory
        try ctx.save()

        ClassificationService.rejectProposedCategory(proposed, in: ctx)

        #expect(a.category == nil)
        #expect(a.proposalSource == .none)
        #expect(a.proposedNewCategory == nil)
        #expect(try ctx.fetch(FetchDescriptor<ProposedCategory>()).isEmpty)
    }
}
