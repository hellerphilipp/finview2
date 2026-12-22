import Testing
import Foundation

@Suite struct ClassifierTypesTests {

    @Test func decisionEquatability() {
        #expect(ClassificationDecision.existing(categoryID: "a") == .existing(categoryID: "a"))
        #expect(ClassificationDecision.existing(categoryID: "a") != .unsure)
        let p = NewCategoryProposal(name: "Coffee", kind: "spending", parentID: nil)
        #expect(ClassificationDecision.newCategory(p) == .newCategory(p))
    }

    @Test func deterministicOnlyReturnsUnsureForEveryItem() async throws {
        let items = [
            ClassificationItem(itemID: "m1", merchantKey: "m1", description: "d", amount: -5, currency: "CHF"),
            ClassificationItem(itemID: "m2", merchantKey: "m2", description: "e", amount: -9, currency: "CHF"),
        ]
        let results = try await DeterministicOnlyClassifier()
            .classify(items, into: [], prompt: PromptTemplate(instructions: "", examples: []))
        #expect(results.count == 2)
        #expect(results.allSatisfy { $0.decision == .unsure })
        #expect(results.map(\.itemID).sorted() == ["m1", "m2"])
    }
}
