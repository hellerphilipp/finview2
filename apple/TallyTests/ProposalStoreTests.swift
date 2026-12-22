import Testing
import Foundation
import SwiftData

@MainActor
@Suite(.serialized)
struct ProposalStoreTests {
    let container: ModelContainer = Persistence.makeContainer(inMemory: true)
    var ctx: ModelContext { container.mainContext }

    @Test func persistsExistingCategoryProposal() throws {
        let cat = SpendingCategory(name: "Groceries")
        let tx = Transaction(descriptionText: "COOP (COOP Store)", amount: -10)
        ctx.insert(cat); ctx.insert(tx)
        tx.proposedCategory = cat
        tx.proposalConfidence = 0.9
        tx.proposalSourceRaw = ProposalSource.model.rawValue
        try ctx.save()

        let fetched = try ctx.fetch(FetchDescriptor<Transaction>())
        #expect(fetched.first?.proposedCategory?.name == "Groceries")
        #expect(fetched.first?.proposalSource == .model)
    }

    @Test func persistsAggregatedNewCategoryProposal() throws {
        let proposed = ProposedCategory(name: "Coffee", kind: .spending, confidence: 0.7)
        let a = Transaction(descriptionText: "A (Blue Bottle)", amount: -4)
        let b = Transaction(descriptionText: "B (Blue Bottle)", amount: -5)
        ctx.insert(proposed); ctx.insert(a); ctx.insert(b)
        a.proposedNewCategory = proposed
        b.proposedNewCategory = proposed
        a.proposalSourceRaw = ProposalSource.newCategory.rawValue
        b.proposalSourceRaw = ProposalSource.newCategory.rawValue
        try ctx.save()

        let proposals = try ctx.fetch(FetchDescriptor<ProposedCategory>())
        #expect(proposals.count == 1)
        #expect(proposals.first?.transactions?.count == 2)
    }
}
