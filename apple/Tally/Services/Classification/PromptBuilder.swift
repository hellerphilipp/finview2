import Foundation
import SwiftData

/// Builds the classifier prompt as data: standing instructions plus few-shot
/// examples drawn from the user's own recently-confirmed (merchant → category)
/// pairs, so the model is grounded in this user's taxonomy and habits.
enum PromptBuilder {
    static let maxExamples = 12

    @MainActor
    static func build(context: ModelContext) -> PromptTemplate {
        let instructions = """
        You categorize personal bank transactions. Choose the single best \
        category for each item from the provided list of EXISTING categories. \
        Strongly prefer an existing category. Only propose creating a NEW \
        category when no existing one is a reasonable fit; when you do, suggest \
        an existing top-level category as its parent if it belongs under one. \
        If you cannot decide confidently, answer "unsure". Base the decision on \
        the merchant and description; never invent transactions.
        """
        // Draw examples from any transaction the user has categorized (an
        // assigned category is a human signal), not only confirmed ones — so the
        // model leans on your history even before you mark rows confirmed.
        var descriptor = FetchDescriptor<Transaction>(
            sortBy: [SortDescriptor(\.date, order: .reverse)])
        descriptor.fetchLimit = 300
        let recent = (try? context.fetch(descriptor)) ?? []
        var seen = Set<String>()
        var examples: [PromptExample] = []
        for tx in recent {
            guard let cat = tx.category else { continue }
            let key = AutoTagger.merchantKey(from: tx.descriptionText)
            guard seen.insert(key).inserted else { continue }
            examples.append(PromptExample(text: tx.descriptionText, category: cat.displayPath))
            if examples.count >= maxExamples { break }
        }
        return PromptTemplate(instructions: instructions, examples: examples)
    }
}
