import Testing
import Foundation
import SwiftData

@MainActor
@Suite(.serialized)
struct PromptBuilderTests {
    let container: ModelContainer = Persistence.makeContainer(inMemory: true)
    var ctx: ModelContext { container.mainContext }

    @Test func buildsFewShotFromConfirmedHistory() throws {
        let dining = SpendingCategory(name: "Dining"); ctx.insert(dining)
        let t = Transaction(descriptionText: "Lunch (Bistro)", amount: -10)
        ctx.insert(t); t.category = dining; t.status = .confirmed
        try ctx.save()

        let prompt = PromptBuilder.build(context: ctx)
        #expect(!prompt.instructions.isEmpty)
        #expect(prompt.instructions.localizedCaseInsensitiveContains("existing"))   // prefers existing
        #expect(prompt.examples.contains { $0.category == "Dining" })
    }
}
