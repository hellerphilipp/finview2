import Foundation
import SwiftData

/// Runs the classification pipeline and persists proposals. Applying proposals
/// is a separate, user-driven step (see the Accept/Create/Reject actions).
@MainActor
enum ClassificationService {

    struct ProposeOutcome: Equatable {
        var deterministic = 0
        var model = 0
        var newCategories = 0
        var unsure = 0
    }

    /// The user's current categories as neutral options for the classifier.
    static func categoryOptions(in context: ModelContext) -> [CategoryOption] {
        let cats = (try? context.fetch(FetchDescriptor<SpendingCategory>())) ?? []
        return cats.map {
            CategoryOption(id: $0.id.uuidString, name: $0.name, path: $0.displayPath,
                           kind: $0.kindRaw, isTopLevel: $0.parent == nil)
        }
    }

    /// Stage 1–3b: resolve deterministically, send unknowns to the classifier,
    /// apply guardrails, and persist proposals. Commits nothing to `category`.
    @discardableResult
    static func propose(for transactions: [Transaction],
                        using classifier: TransactionClassifier,
                        in context: ModelContext) async throws -> ProposeOutcome {
        var outcome = ProposeOutcome()
        let merchants = (try? context.fetch(FetchDescriptor<Merchant>())) ?? []
        let options = categoryOptions(in: context)
        let allCategories = (try? context.fetch(FetchDescriptor<SpendingCategory>())) ?? []
        let byID = Dictionary(uniqueKeysWithValues: allCategories.map { ($0.id.uuidString, $0) })

        // --- Stage 1: deterministic resolve ---
        var unresolved: [Transaction] = []
        for tx in transactions where tx.category == nil {
            if let hit = AutoTagger.suggest(for: tx.descriptionText, merchants: merchants) {
                stageExisting(tx, category: hit, confidence: 1.0, source: .deterministic)
                outcome.deterministic += 1
            } else {
                unresolved.append(tx)
            }
        }
        guard !unresolved.isEmpty else { try context.save(); return outcome }

        // --- Stage 2: dedupe by merchant key ---
        var groups: [String: [Transaction]] = [:]
        for tx in unresolved {
            groups[AutoTagger.merchantKey(from: tx.descriptionText), default: []].append(tx)
        }
        let items = groups.map { key, txs -> ClassificationItem in
            let sample = txs[0]
            let currency = sample.originalCurrency.isEmpty
                ? (sample.account?.currencyCode ?? "") : sample.originalCurrency
            return ClassificationItem(itemID: key, merchantKey: key,
                                      description: sample.descriptionText,
                                      amount: sample.amount, currency: currency)
        }

        // --- Stage 3: classify ---
        let prompt = PromptBuilder.build(context: context)
        let results = try await classifier.classify(items, into: options, prompt: prompt)
        let resultByKey = Dictionary(uniqueKeysWithValues: results.map { ($0.itemID, $0) })

        // --- Stage 3b: apply guardrails + persist ---
        var newProposals: [(itemID: String, proposal: NewCategoryProposal, confidence: Double)] = []

        for (key, txs) in groups {
            guard let result = resultByKey[key] else { outcome.unsure += txs.count; continue }
            switch result.decision {
            case .existing(let id):
                if let cat = byID[id] {
                    for tx in txs { stageExisting(tx, category: cat, confidence: result.confidence, source: .model) }
                    outcome.model += txs.count
                } else {
                    outcome.unsure += txs.count   // invalid id → unsure
                }
            case .newCategory(let proposal):
                // Snap near-duplicates to an existing category rather than sprawl.
                if let snap = NewCategoryGuards.snapToExisting(name: proposal.name, existing: options),
                   let cat = byID[snap.id] {
                    for tx in txs { stageExisting(tx, category: cat, confidence: result.confidence, source: .model) }
                    outcome.model += txs.count
                } else {
                    newProposals.append((itemID: key, proposal: proposal, confidence: result.confidence))
                }
            case .unsure:
                outcome.unsure += txs.count
            }
        }

        // Materialize one ProposedCategory per cluster of like proposals.
        for cluster in NewCategoryGuards.cluster(newProposals) {
            let parent = cluster.proposal.parentID.flatMap { byID[$0] }
            let proposed = ProposedCategory(
                name: cluster.proposal.name,
                kind: CategoryKind(rawValue: cluster.proposal.kind) ?? .spending,
                proposedParent: (parent?.parent == nil) ? parent : nil,   // one level deep only
                confidence: cluster.confidence)
            context.insert(proposed)
            for key in cluster.itemIDs {
                for tx in groups[key] ?? [] {
                    tx.proposedCategory = nil
                    tx.proposedNewCategory = proposed
                    tx.proposalSource = .newCategory
                    tx.proposalConfidence = cluster.confidence
                }
            }
            outcome.newCategories += 1
        }

        try context.save()
        return outcome
    }

    private static func stageExisting(_ tx: Transaction, category: SpendingCategory,
                                      confidence: Double, source: ProposalSource) {
        tx.proposedCategory = category
        tx.proposalConfidence = confidence
        tx.proposalSource = source
        tx.proposedNewCategory = nil
    }
}
