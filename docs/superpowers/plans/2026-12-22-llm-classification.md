# Local-LLM Transaction Classification Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Auto-propose a spending category for every imported transaction (deterministic-first, on-device LLM for the gaps), let the model suggest brand-new categories when none fit, and let the user approve/override in bulk — committing nothing without a human yes.

**Architecture:** A task-level `TransactionClassifier` protocol with plain `Sendable` value types crossing it. Apple Foundation Models sits behind it (the only file importing `FoundationModels`), gated by availability; a `DeterministicOnlyClassifier` is the fallback. A `@MainActor` `ClassificationService` runs the pipeline (deterministic resolve → dedupe by merchant → LLM propose → guardrails → persist proposals) and the resolution actions (accept/create/reject + learning). Proposals persist on `Transaction` (existing-category) and in a new `ProposedCategory` model (aggregated new-category proposals). The existing Transactions review UI is extended, not replaced.

**Tech Stack:** Swift 6, SwiftUI, SwiftData, Apple Foundation Models framework (`@Generable` guided generation), Swift Testing, XcodeGen.

**Spec:** `docs/superpowers/specs/2026-12-22-local-llm-classification-design.md`

## Global Constraints

- **Deployment floor stays macOS 15.0.** All Foundation Models use is behind `if #available(macOS 26, *)` + a runtime `SystemLanguageModel` availability check; unavailable → `DeterministicOnlyClassifier`. The app is fully functional with AI off.
- **`import FoundationModels` appears in exactly one file:** `Tally/Services/Classification/FoundationModelsClassifier.swift`.
- **Pure logic lives in `Tally/Services/Classification/`** (compiled by both the app and the non-hosted `TallyTests` target, which already sources `Tally/Services`). SwiftData models live in `Tally/Models`.
- **Run `cd apple && xcodegen generate` after adding or deleting any source file** (the project uses a static file list).
- **Use `SpendingCategory`, never `Category`** (ObjC runtime collision).
- **Model `id: UUID`**; `CategoryOption.id` is `SpendingCategory.id.uuidString`. `Table`/`Set` selection is `Set<UUID>`.
- **Money is `Decimal`.** Value types crossing the classifier protocol are `Sendable`; `ClassificationService` is `@MainActor` (touches `ModelContext`), awaiting the classifier which may run off-main.
- **Build:** `cd apple && xcodebuild -project Tally.xcodeproj -scheme Tally -destination 'platform=macOS' -derivedDataPath build build | xcbeautify`
- **Test:** same with `test` instead of the final `build`, piped through `xcbeautify`. Read Swift Testing results with `xcrun xcresulttool get test-results summary --path build/Logs/Test/*.xcresult`.
- **Commit after each task.** Branch is `feature/llm-classification`. Commit message footer: `Co-Authored-By: Claude Opus 4.8 <noreply@anthropic.com>`.
- **Docs:** per project convention, update `docs/` in the same change (Task 9).

---

### Task 1: Neutral types, protocol, deterministic fallback

**Files:**
- Create: `apple/Tally/Services/Classification/Classifier.swift`
- Test: `apple/TallyTests/ClassifierTypesTests.swift`

**Interfaces:**
- Produces: `ClassificationItem`, `CategoryOption`, `NewCategoryProposal`, `ClassificationDecision`, `ClassificationResult`, `PromptExample`, `PromptTemplate` (all `Sendable`); `protocol TransactionClassifier: Sendable { func classify(_:into:prompt:) async throws -> [ClassificationResult] }`; `struct DeterministicOnlyClassifier: TransactionClassifier`.

- [ ] **Step 1: Write the failing test**

```swift
// apple/TallyTests/ClassifierTypesTests.swift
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
```

- [ ] **Step 2: Run test to verify it fails**

Run: `cd apple && xcodegen generate && xcodebuild -project Tally.xcodeproj -scheme Tally -destination 'platform=macOS' -derivedDataPath build test | xcbeautify`
Expected: FAIL — `ClassificationDecision` / `DeterministicOnlyClassifier` undefined.

- [ ] **Step 3: Write minimal implementation**

```swift
// apple/Tally/Services/Classification/Classifier.swift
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
```

- [ ] **Step 4: Run test to verify it passes**

Run: `cd apple && xcodebuild -project Tally.xcodeproj -scheme Tally -destination 'platform=macOS' -derivedDataPath build test | xcbeautify` then `xcrun xcresulttool get test-results summary --path build/Logs/Test/*.xcresult`
Expected: PASS (ClassifierTypesTests green).

- [ ] **Step 5: Commit**

```bash
git add apple/Tally/Services/Classification/Classifier.swift apple/TallyTests/ClassifierTypesTests.swift apple/Tally.xcodeproj
git commit -m "feat(classify): add classifier protocol + neutral value types

Co-Authored-By: Claude Opus 4.8 <noreply@anthropic.com>"
```

---

### Task 2: SwiftData proposal storage

**Files:**
- Modify: `apple/Tally/Models/Models.swift` (add fields to `Transaction`; add `ProposedCategory` model)
- Modify: `apple/Tally/Models/Persistence.swift:6-14` (register `ProposedCategory`)
- Test: `apple/TallyTests/ProposalStoreTests.swift`

**Interfaces:**
- Consumes: existing `Transaction`, `SpendingCategory`, `CategoryKind`, `Persistence.makeContainer`.
- Produces: `Transaction.proposedCategory: SpendingCategory?`, `Transaction.proposalConfidence: Double`, `Transaction.proposalSourceRaw: String`, `Transaction.proposedNewCategory: ProposedCategory?`, `Transaction.proposalSource: ProposalSource` (computed), `enum ProposalSource: String`; `ProposedCategory` `@Model` with `name`, `kindRaw`, `kind`, `proposedParent`, `confidence`, `createdAt`, `transactions`.

- [ ] **Step 1: Write the failing test**

```swift
// apple/TallyTests/ProposalStoreTests.swift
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
```

- [ ] **Step 2: Run test to verify it fails**

Run: `cd apple && xcodegen generate && xcodebuild -project Tally.xcodeproj -scheme Tally -destination 'platform=macOS' -derivedDataPath build test | xcbeautify`
Expected: FAIL — `proposedCategory` / `ProposedCategory` / `ProposalSource` undefined.

- [ ] **Step 3: Write minimal implementation**

In `apple/Tally/Models/Models.swift`, add near the other enums:

```swift
/// Where a staged category proposal came from.
enum ProposalSource: String, Codable, Sendable {
    case none = ""
    case deterministic      // AutoTagger / Merchant memory
    case model              // on-device LLM
    case newCategory        // LLM proposed creating a new category
}
```

In the `Transaction` `@Model`, add these stored properties (after `isOpeningBalance`) — all optional/defaulted so SwiftData lightweight migration is automatic:

```swift
    // MARK: Staged classification proposal (not applied until the user accepts)
    /// Proposed existing category (set when proposalSource is deterministic/model).
    @Relationship(deleteRule: .nullify) var proposedCategory: SpendingCategory?
    var proposalConfidence: Double = 0
    var proposalSourceRaw: String = ProposalSource.none.rawValue
    /// Aggregated new-category proposal (set when proposalSource is newCategory).
    var proposedNewCategory: ProposedCategory?
```

And add this computed accessor inside `Transaction` (near `status`/`linkKind`):

```swift
    var proposalSource: ProposalSource {
        get { ProposalSource(rawValue: proposalSourceRaw) ?? .none }
        set { proposalSourceRaw = newValue.rawValue }
    }
    /// True while a proposal is staged and the transaction is still uncategorized.
    var hasStagedProposal: Bool { proposalSource != .none && category == nil }
```

Add the new model after `Merchant` in the same file:

```swift
// MARK: - ProposedCategory (a model-suggested new category, pending the user's OK)

@Model
final class ProposedCategory {
    var id: UUID = UUID()
    var name: String = ""
    var kindRaw: String = CategoryKind.spending.rawValue
    var proposedParent: SpendingCategory?
    var confidence: Double = 0
    var createdAt: Date = Date.now

    @Relationship(deleteRule: .nullify, inverse: \Transaction.proposedNewCategory)
    var transactions: [Transaction]?

    init(name: String = "", kind: CategoryKind = .spending,
         proposedParent: SpendingCategory? = nil, confidence: Double = 0) {
        self.name = name
        self.kindRaw = kind.rawValue
        self.proposedParent = proposedParent
        self.confidence = confidence
        self.createdAt = .now
    }

    var kind: CategoryKind {
        get { CategoryKind(rawValue: kindRaw) ?? .spending }
        set { kindRaw = newValue.rawValue }
    }

    /// "under Food & Drink" or "top-level", for the review UI.
    var placementLabel: String {
        proposedParent.map { "under \($0.name)" } ?? "new top-level category"
    }
}
```

In `apple/Tally/Models/Persistence.swift`, add `ProposedCategory.self` to the `schema` array:

```swift
    static let schema = Schema([
        Account.self,
        Transaction.self,
        SpendingCategory.self,
        Merchant.self,
        Tag.self,
        ImportProfile.self,
        ImportBatch.self,
        ProposedCategory.self,
    ])
```

- [ ] **Step 4: Run test to verify it passes**

Run: `cd apple && xcodebuild -project Tally.xcodeproj -scheme Tally -destination 'platform=macOS' -derivedDataPath build test | xcbeautify` then read the xcresult summary.
Expected: PASS (ProposalStoreTests green; existing suites still green).

- [ ] **Step 5: Commit**

```bash
git add apple/Tally/Models/Models.swift apple/Tally/Models/Persistence.swift apple/TallyTests/ProposalStoreTests.swift apple/Tally.xcodeproj
git commit -m "feat(classify): persist staged category proposals

Co-Authored-By: Claude Opus 4.8 <noreply@anthropic.com>"
```

---

### Task 3: New-category guardrails (pure)

**Files:**
- Create: `apple/Tally/Services/Classification/NewCategoryGuards.swift`
- Test: `apple/TallyTests/NewCategoryGuardsTests.swift`

**Interfaces:**
- Consumes: `NewCategoryProposal`, `CategoryOption` (Task 1).
- Produces: `enum NewCategoryGuards` with `static func normalize(_:) -> String`, `static func snapToExisting(name:existing:) -> CategoryOption?`, `static func cluster(_:) -> [ClusteredNewCategory]`; `struct ClusteredNewCategory { var proposal: NewCategoryProposal; var itemIDs: [String]; var confidence: Double }`.

- [ ] **Step 1: Write the failing test**

```swift
// apple/TallyTests/NewCategoryGuardsTests.swift
import Testing

@Suite struct NewCategoryGuardsTests {
    private func opt(_ name: String, _ path: String) -> CategoryOption {
        CategoryOption(id: name, name: name, path: path, kind: "spending", isTopLevel: true)
    }

    @Test func normalizeLowersTrimsAndCollapses() {
        #expect(NewCategoryGuards.normalize("  Coffee   Shops ") == "coffee shops")
    }

    @Test func snapsNearDuplicateToExisting() {
        let existing = [opt("Coffee Shops", "Coffee Shops"), opt("Transport", "Transport")]
        // exact-ish and small edit distance both snap
        #expect(NewCategoryGuards.snapToExisting(name: "Coffee Shop", existing: existing)?.id == "Coffee Shops")
        #expect(NewCategoryGuards.snapToExisting(name: "coffee shops", existing: existing)?.id == "Coffee Shops")
    }

    @Test func doesNotSnapGenuinelyNewName() {
        let existing = [opt("Transport", "Transport")]
        #expect(NewCategoryGuards.snapToExisting(name: "Pet Supplies", existing: existing) == nil)
    }

    @Test func clustersProposalsByNormalizedName() {
        let p1 = NewCategoryProposal(name: "Coffee", kind: "spending", parentID: nil)
        let p2 = NewCategoryProposal(name: "coffee", kind: "spending", parentID: nil)
        let p3 = NewCategoryProposal(name: "Pets", kind: "spending", parentID: "x")
        let clusters = NewCategoryGuards.cluster([
            (itemID: "a", proposal: p1, confidence: 0.6),
            (itemID: "b", proposal: p2, confidence: 0.8),
            (itemID: "c", proposal: p3, confidence: 0.5),
        ])
        #expect(clusters.count == 2)
        let coffee = clusters.first { $0.proposal.name.lowercased() == "coffee" }
        #expect(coffee?.itemIDs.sorted() == ["a", "b"])
        #expect(coffee?.confidence == 0.8)   // max of the cluster
    }
}
```

- [ ] **Step 2: Run test to verify it fails**

Run: `cd apple && xcodegen generate && xcodebuild -project Tally.xcodeproj -scheme Tally -destination 'platform=macOS' -derivedDataPath build test | xcbeautify`
Expected: FAIL — `NewCategoryGuards` undefined.

- [ ] **Step 3: Write minimal implementation**

```swift
// apple/Tally/Services/Classification/NewCategoryGuards.swift
import Foundation

struct ClusteredNewCategory {
    var proposal: NewCategoryProposal
    var itemIDs: [String]
    var confidence: Double
}

/// Deterministic brakes on model-proposed new categories: fold near-duplicates
/// into existing categories, and collapse repeat proposals into one.
enum NewCategoryGuards {

    static func normalize(_ name: String) -> String {
        name.lowercased()
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
    }

    /// If `name` is a near-duplicate of an existing category, return that
    /// category so the caller can snap to it instead of creating a new one.
    static func snapToExisting(name: String, existing: [CategoryOption]) -> CategoryOption? {
        let n = normalize(name)
        guard !n.isEmpty else { return nil }
        // 1) exact normalized match or containment
        if let hit = existing.first(where: {
            let e = normalize($0.name)
            return e == n || e.contains(n) || n.contains(e)
        }) { return hit }
        // 2) small edit distance (handles singular/plural + typos)
        return existing.first { levenshtein(n, normalize($0.name)) <= 2 }
    }

    /// Collapse proposals that mean the same new category (by normalized name).
    /// Confidence of a cluster is the max of its members; the representative
    /// proposal is the highest-confidence member (keeping its parent/kind).
    static func cluster(
        _ proposals: [(itemID: String, proposal: NewCategoryProposal, confidence: Double)]
    ) -> [ClusteredNewCategory] {
        var buckets: [String: ClusteredNewCategory] = [:]
        for p in proposals {
            let key = normalize(p.proposal.name)
            if var existing = buckets[key] {
                existing.itemIDs.append(p.itemID)
                if p.confidence > existing.confidence {
                    existing.confidence = p.confidence
                    existing.proposal = p.proposal
                }
                buckets[key] = existing
            } else {
                buckets[key] = ClusteredNewCategory(proposal: p.proposal,
                                                    itemIDs: [p.itemID],
                                                    confidence: p.confidence)
            }
        }
        return Array(buckets.values)
    }

    static func levenshtein(_ a: String, _ b: String) -> Int {
        let s = Array(a), t = Array(b)
        if s.isEmpty { return t.count }
        if t.isEmpty { return s.count }
        var prev = Array(0...t.count)
        var cur = [Int](repeating: 0, count: t.count + 1)
        for i in 1...s.count {
            cur[0] = i
            for j in 1...t.count {
                let cost = s[i-1] == t[j-1] ? 0 : 1
                cur[j] = min(prev[j] + 1, cur[j-1] + 1, prev[j-1] + cost)
            }
            swap(&prev, &cur)
        }
        return prev[t.count]
    }
}
```

- [ ] **Step 4: Run test to verify it passes**

Run: `cd apple && xcodebuild -project Tally.xcodeproj -scheme Tally -destination 'platform=macOS' -derivedDataPath build test | xcbeautify` then read the xcresult summary.
Expected: PASS (NewCategoryGuardsTests green).

- [ ] **Step 5: Commit**

```bash
git add apple/Tally/Services/Classification/NewCategoryGuards.swift apple/TallyTests/NewCategoryGuardsTests.swift apple/Tally.xcodeproj
git commit -m "feat(classify): add deterministic new-category guardrails

Co-Authored-By: Claude Opus 4.8 <noreply@anthropic.com>"
```

---

### Task 4: ClassificationService — staging pipeline

**Files:**
- Create: `apple/Tally/Services/Classification/ClassificationService.swift`
- Test: `apple/TallyTests/ClassificationServiceTests.swift` (includes a `StubClassifier`)

**Interfaces:**
- Consumes: Tasks 1–3 types, `Transaction`, `SpendingCategory`, `CategoryKind`, `Merchant`, `ProposedCategory`, `AutoTagger`.
- Produces: `@MainActor enum ClassificationService` with `static func categoryOptions(in:) -> [CategoryOption]`, `static func propose(for:using:in:) async throws -> ProposeOutcome`, and `struct ProposeOutcome { var deterministic: Int; var model: Int; var newCategories: Int; var unsure: Int }`.

- [ ] **Step 1: Write the failing test**

```swift
// apple/TallyTests/ClassificationServiceTests.swift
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
```

- [ ] **Step 2: Run test to verify it fails**

Run: `cd apple && xcodegen generate && xcodebuild -project Tally.xcodeproj -scheme Tally -destination 'platform=macOS' -derivedDataPath build test | xcbeautify`
Expected: FAIL — `ClassificationService` undefined.

- [ ] **Step 3: Write minimal implementation**

```swift
// apple/Tally/Services/Classification/ClassificationService.swift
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
        let byID = Dictionary(uniqueKeysWithValues:
            ((try? context.fetch(FetchDescriptor<SpendingCategory>())) ?? [])
                .map { ($0.id.uuidString, $0) })

        // --- Stage 1: deterministic resolve ---
        var unresolved: [Transaction] = []
        for tx in transactions where tx.category == nil {
            if let hit = AutoTagger.suggest(for: tx.descriptionText, merchants: merchants) {
                stageExisting(tx, category: hit, confidence: 1.0, source: .deterministic, in: context)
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
            return ClassificationItem(itemID: key, merchantKey: key,
                                      description: sample.descriptionText,
                                      amount: sample.amount,
                                      currency: sample.originalCurrency.isEmpty
                                        ? (sample.account?.currencyCode ?? "") : sample.originalCurrency)
        }

        // --- Stage 3: classify ---
        let prompt = PromptBuilder.build(context: context)
        let results = try await classifier.classify(items, into: options, prompt: prompt)
        let resultByKey = Dictionary(uniqueKeysWithValues: results.map { ($0.itemID, $0) })

        // --- Stage 3b: guardrails + persist ---
        // Collect new-category proposals (after snapping) for clustering.
        var newProposals: [(itemID: String, proposal: NewCategoryProposal, confidence: Double)] = []
        var snappedExisting: [String: (SpendingCategory, Double)] = [:]   // merchantKey -> snapped category

        for (key, result) in resultByKey {
            switch result.decision {
            case .existing(let id):
                break // handled below after loop, needs byID
            case .newCategory(let proposal):
                if let snap = NewCategoryGuards.snapToExisting(name: proposal.name,
                                                               existing: options.filter { $0.isTopLevel == $0.isTopLevel }),
                   let cat = byID[snap.id] {
                    snappedExisting[key] = (cat, result.confidence)
                } else {
                    newProposals.append((itemID: key, proposal: proposal, confidence: result.confidence))
                }
            case .unsure:
                break
            }
        }

        let clusters = NewCategoryGuards.cluster(newProposals)

        for (key, txs) in groups {
            let result = resultByKey[key]
            if let (cat, conf) = snappedExisting[key] {
                for tx in txs { stageExisting(tx, category: cat, confidence: conf, source: .model, in: context) }
                outcome.model += txs.count
                continue
            }
            switch result?.decision {
            case .existing(let id):
                if let cat = byID[id] {
                    for tx in txs { stageExisting(tx, category: cat, confidence: result?.confidence ?? 0, source: .model, in: context) }
                    outcome.model += txs.count
                } else {
                    outcome.unsure += txs.count   // invalid id -> unsure
                }
            case .newCategory:
                break   // handled via clusters below
            default:
                outcome.unsure += txs.count
            }
        }

        // Materialize one ProposedCategory per cluster, linking all its transactions.
        for cluster in clusters {
            let parent = cluster.proposal.parentID.flatMap { byID[$0] }
            let proposed = ProposedCategory(
                name: cluster.proposal.name,
                kind: CategoryKind(rawValue: cluster.proposal.kind) ?? .spending,
                proposedParent: parent?.parent == nil ? parent : nil,   // one level deep only
                confidence: cluster.confidence)
            context.insert(proposed)
            for key in cluster.itemIDs {
                for tx in groups[key] ?? [] {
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
                                      confidence: Double, source: ProposalSource,
                                      in context: ModelContext) {
        tx.proposedCategory = category
        tx.proposalConfidence = confidence
        tx.proposalSource = source
        tx.proposedNewCategory = nil
    }
}
```

> **Note for the implementer:** the first `for (key, result)` loop above has a
> redundant `.existing` branch that does nothing (the real handling is the second
> loop with `byID` in scope) and a tautological `filter`. Simplify while keeping
> behavior: in the first loop handle only `.newCategory` (snap-or-collect); drop
> the empty `.existing`/`.unsure` cases and pass `options.filter { $0.isTopLevel }`
> as existing-category candidates for snapping against top-level names (snapping
> may also target any existing category — pass all `options`). Keep the tests
> green; they define the contract.

- [ ] **Step 4: Run test to verify it passes**

Run: `cd apple && xcodebuild -project Tally.xcodeproj -scheme Tally -destination 'platform=macOS' -derivedDataPath build test | xcbeautify` then read the xcresult summary.
Expected: PASS (all ClassificationServiceTests green). Note: this task also depends on `PromptBuilder` (Task 6). For Task 4 in isolation, temporarily inline `let prompt = PromptTemplate(instructions: "", examples: [])` and replace with `PromptBuilder.build` in Task 6; if executing strictly in order, add a tiny stand-in `enum PromptBuilder { static func build(context: ModelContext) -> PromptTemplate { .init(instructions: "", examples: []) } }` in this file and move it to its own file in Task 6.

- [ ] **Step 5: Commit**

```bash
git add apple/Tally/Services/Classification/ClassificationService.swift apple/TallyTests/ClassificationServiceTests.swift apple/Tally.xcodeproj
git commit -m "feat(classify): staging pipeline (resolve, dedupe, propose, guard)

Co-Authored-By: Claude Opus 4.8 <noreply@anthropic.com>"
```

---

### Task 5: ClassificationService — accept / create / reject + learning

**Files:**
- Modify: `apple/Tally/Services/Classification/ClassificationService.swift`
- Test: `apple/TallyTests/ProposalResolutionTests.swift`

**Interfaces:**
- Consumes: Task 4 service, `AutoTagger`, `ProposedCategory`, `SpendingCategory`.
- Produces: `ClassificationService.acceptProposal(for:in:)`, `.acceptProposals(for:in:)`, `.clearProposal(for:in:)`, `.createCategory(from:in:) -> SpendingCategory`, `.rejectProposedCategory(_:in:)`.

- [ ] **Step 1: Write the failing test**

```swift
// apple/TallyTests/ProposalResolutionTests.swift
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
```

- [ ] **Step 2: Run test to verify it fails**

Run: `cd apple && xcodebuild -project Tally.xcodeproj -scheme Tally -destination 'platform=macOS' -derivedDataPath build test | xcbeautify`
Expected: FAIL — resolution methods undefined.

- [ ] **Step 3: Write minimal implementation**

Append to `ClassificationService`:

```swift
    // MARK: - Resolution actions (user-driven; these commit to `category`)

    /// Apply a staged existing-category proposal and feed the learning loop.
    static func acceptProposal(for tx: Transaction, in context: ModelContext) {
        guard let cat = tx.proposedCategory else { return }
        tx.category = cat
        AutoTagger.learn(description: tx.descriptionText, category: cat, in: context)
        clearProposal(for: tx, in: context)
        try? context.save()
    }

    static func acceptProposals(for txs: [Transaction], in context: ModelContext) {
        for tx in txs where tx.proposedCategory != nil {
            tx.category = tx.proposedCategory
            if let cat = tx.category { AutoTagger.learn(description: tx.descriptionText, category: cat, in: context) }
            clearProposalFields(tx)
        }
        try? context.save()
    }

    /// Remove any staged proposal from a transaction without applying it.
    static func clearProposal(for tx: Transaction, in context: ModelContext) {
        clearProposalFields(tx)
    }

    private static func clearProposalFields(_ tx: Transaction) {
        tx.proposedCategory = nil
        tx.proposedNewCategory = nil
        tx.proposalConfidence = 0
        tx.proposalSource = .none
    }

    /// Create a real category from a proposal, apply it to the proposal's
    /// transactions (feeding the learning loop), and delete the proposal.
    @discardableResult
    static func createCategory(from proposed: ProposedCategory, in context: ModelContext) -> SpendingCategory {
        let maxOrder = ((try? context.fetch(FetchDescriptor<SpendingCategory>())) ?? [])
            .map(\.sortOrder).max() ?? 0
        let category = SpendingCategory(name: proposed.name, kind: proposed.kind,
                                        sortOrder: maxOrder + 1, parent: proposed.proposedParent)
        context.insert(category)
        for tx in proposed.transactions ?? [] {
            tx.category = category
            AutoTagger.learn(description: tx.descriptionText, category: category, in: context)
            clearProposalFields(tx)
        }
        context.delete(proposed)
        try? context.save()
        return category
    }

    /// Reject a proposed new category: unlink its transactions (they become
    /// unsure) and delete the proposal.
    static func rejectProposedCategory(_ proposed: ProposedCategory, in context: ModelContext) {
        for tx in proposed.transactions ?? [] { clearProposalFields(tx) }
        context.delete(proposed)
        try? context.save()
    }
```

- [ ] **Step 4: Run test to verify it passes**

Run: `cd apple && xcodebuild -project Tally.xcodeproj -scheme Tally -destination 'platform=macOS' -derivedDataPath build test | xcbeautify` then read the xcresult summary.
Expected: PASS (ProposalResolutionTests green).

- [ ] **Step 5: Commit**

```bash
git add apple/Tally/Services/Classification/ClassificationService.swift apple/TallyTests/ProposalResolutionTests.swift apple/Tally.xcodeproj
git commit -m "feat(classify): accept/create/reject proposal actions + learning

Co-Authored-By: Claude Opus 4.8 <noreply@anthropic.com>"
```

---

### Task 6: Prompt builder, classifier factory, Foundation Models edge

**Files:**
- Create: `apple/Tally/Services/Classification/PromptBuilder.swift`
- Create: `apple/Tally/Services/Classification/ClassifierFactory.swift`
- Create: `apple/Tally/Services/Classification/FoundationModelsClassifier.swift`
- Test: `apple/TallyTests/PromptBuilderTests.swift`

**Interfaces:**
- Consumes: Task 1 types, `Transaction`, `SpendingCategory`, `ModelContext`.
- Produces: `enum PromptBuilder { static func build(context:) -> PromptTemplate }`; `enum ClassifierFactory { @MainActor static func makeDefault() -> TransactionClassifier; static var isModelAvailable: Bool }`; `FoundationModelsClassifier` (macOS 26-gated).

- [ ] **Step 1: Write the failing test**

```swift
// apple/TallyTests/PromptBuilderTests.swift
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
```

- [ ] **Step 2: Run test to verify it fails**

Run: `cd apple && xcodegen generate && xcodebuild -project Tally.xcodeproj -scheme Tally -destination 'platform=macOS' -derivedDataPath build test | xcbeautify`
Expected: FAIL — `PromptBuilder` undefined (or duplicate if a stand-in was left in Task 4 — remove the stand-in now).

- [ ] **Step 3: Write minimal implementation**

```swift
// apple/Tally/Services/Classification/PromptBuilder.swift
import Foundation
import SwiftData

enum PromptBuilder {
    static let maxExamples = 12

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
        var descriptor = FetchDescriptor<Transaction>(
            predicate: #Predicate { $0.statusRaw == "confirmed" },
            sortBy: [SortDescriptor(\.date, order: .reverse)])
        descriptor.fetchLimit = 60
        let confirmed = (try? context.fetch(descriptor)) ?? []
        var seen = Set<String>()
        var examples: [PromptExample] = []
        for tx in confirmed {
            guard let cat = tx.category else { continue }
            let key = AutoTagger.merchantKey(from: tx.descriptionText)
            guard seen.insert(key).inserted else { continue }
            examples.append(PromptExample(text: tx.descriptionText, category: cat.displayPath))
            if examples.count >= maxExamples { break }
        }
        return PromptTemplate(instructions: instructions, examples: examples)
    }
}
```

```swift
// apple/Tally/Services/Classification/ClassifierFactory.swift
import Foundation

enum ClassifierFactory {
    /// Whether an on-device model is usable right now.
    static var isModelAvailable: Bool {
        if #available(macOS 26, *) { return FoundationModelsClassifier.isAvailable }
        return false
    }

    /// The best available classifier: Foundation Models when ready, else the
    /// deterministic-only fallback.
    @MainActor
    static func makeDefault() -> TransactionClassifier {
        if #available(macOS 26, *), FoundationModelsClassifier.isAvailable {
            return FoundationModelsClassifier()
        }
        return DeterministicOnlyClassifier()
    }
}
```

```swift
// apple/Tally/Services/Classification/FoundationModelsClassifier.swift
// The ONLY file that imports FoundationModels.
import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif

@available(macOS 26, *)
struct FoundationModelsClassifier: TransactionClassifier {

    /// Guided-generation shape. Encoded as a struct with a string `decision`
    /// field + optional fields (safer than enums-with-associated-values across
    /// the current @Generable surface). Mapped to ClassificationDecision below.
    @Generable
    struct FMChoice {
        @Guide(description: "One of: existing, new, unsure")
        var decision: String
        @Guide(description: "When decision=existing: the exact id of the chosen category from the list")
        var existingCategoryID: String
        @Guide(description: "When decision=new: a short Title Case category name")
        var newCategoryName: String
        @Guide(description: "When decision=new: id of an existing top-level category to nest under, or empty")
        var newCategoryParentID: String
        @Guide(description: "Confidence 0.0-1.0")
        var confidence: Double
    }

    static var isAvailable: Bool {
        switch SystemLanguageModel.default.availability {
        case .available: return true
        default: return false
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
```

> **Run-verification required (the edge):** The exact Foundation Models API —
> `SystemLanguageModel.default.availability`, `LanguageModelSession(instructions:)`,
> `session.respond(to:generating:)`, the `@Generable`/`@Guide` macros, and whether
> a dynamic `GenerationSchema` can constrain `existingCategoryID` to the real id
> set — must be confirmed against the installed SDK when building this task. The
> post-validation in `map(_:)` (rejecting ids not in `validIDs`) makes correctness
> hold even if the id cannot be hard-constrained. Adjust signatures to compile;
> keep the neutral mapping identical. Judge behavior by running the app (Task 7/8).

- [ ] **Step 4: Run test + build to verify**

Run: `cd apple && xcodebuild -project Tally.xcodeproj -scheme Tally -destination 'platform=macOS' -derivedDataPath build build | xcbeautify` (must compile, incl. the FM file) then `... test | xcbeautify` and read the xcresult summary.
Expected: PASS (PromptBuilderTests green; whole project compiles).

- [ ] **Step 5: Commit**

```bash
git add apple/Tally/Services/Classification/PromptBuilder.swift apple/Tally/Services/Classification/ClassifierFactory.swift apple/Tally/Services/Classification/FoundationModelsClassifier.swift apple/TallyTests/PromptBuilderTests.swift apple/Tally.xcodeproj
git commit -m "feat(classify): prompt builder, factory, Foundation Models classifier

Co-Authored-By: Claude Opus 4.8 <noreply@anthropic.com>"
```

---

### Task 7: Trigger classification after import

**Files:**
- Modify: `apple/Tally/Views/ImportView.swift` (run classification after `commit()`)

**Interfaces:**
- Consumes: `ClassificationService.propose`, `ClassifierFactory.makeDefault`, `ImportBatch.transactions`.
- Produces: user-visible "categorizing…" progress + result message; no new public API.

- [ ] **Step 1: Extend `commit()` to classify the batch**

Replace the body of `commit()` in `ImportView.swift` so that after a successful `ImportService.commit`, it runs classification on the batch's transactions off the main actor with a progress flag. Add `@State private var isCategorizing = false` near the other `@State`s.

```swift
    private func commit() {
        guard let account = selectedAccount else { return }
        do {
            let rows = previewRows.map(\.row)
            let batch = try ImportService.commit(rows: rows, to: account, fileName: fileName, in: context)
            let imported = batch.rowCount
            successMessage = "Imported \(imported) transaction\(imported == 1 ? "" : "s") into \(account.name)."
            previewRows = []
            classification = nil
            fileName = ""
            loadedCSV = nil

            let newTxs = batch.transactions ?? []
            guard !newTxs.isEmpty else { return }
            isCategorizing = true
            let classifier = ClassifierFactory.makeDefault()
            Task { @MainActor in
                defer { isCategorizing = false }
                do {
                    let outcome = try await ClassificationService.propose(for: newTxs, using: classifier, in: context)
                    let proposed = outcome.deterministic + outcome.model
                    var parts = ["Imported \(imported). Proposed categories for \(proposed)."]
                    if outcome.newCategories > 0 { parts.append("\(outcome.newCategories) new-category suggestion\(outcome.newCategories == 1 ? "" : "s") to review.") }
                    successMessage = parts.joined(separator: " ")
                } catch {
                    successMessage = "Imported \(imported). Auto-categorize skipped: \(error.localizedDescription)"
                }
            }
        } catch {
            errorMessage = "Import failed: \(error.localizedDescription)"
        }
    }
```

- [ ] **Step 2: Show the categorizing state in the controls**

In `controls`, after the `Import … New` button, add a spinner:

```swift
            if isCategorizing {
                ProgressView().controlSize(.small)
                Text("Categorizing…").font(.callout).foregroundStyle(.secondary)
            }
```

- [ ] **Step 3: Build + run to verify**

Run: `cd apple && xcodegen generate && xcodebuild -project Tally.xcodeproj -scheme Tally -destination 'platform=macOS' -derivedDataPath build build | xcbeautify`
Then launch and import the sample Swisscard CSV; confirm the success line reports proposed counts and that imported transactions show a suggested category in the ledger.
Run: `open build/Build/Products/Debug/Tally.app`
Expected: build succeeds; after an import the success message includes proposal counts; no hang on the main thread (spinner shows while categorizing).

- [ ] **Step 4: Run the test suite (no regressions)**

Run: `cd apple && xcodebuild -project Tally.xcodeproj -scheme Tally -destination 'platform=macOS' -derivedDataPath build test | xcbeautify` and read the summary.
Expected: all suites green.

- [ ] **Step 5: Commit**

```bash
git add apple/Tally/Views/ImportView.swift apple/Tally.xcodeproj
git commit -m "feat(classify): auto-categorize a batch after import

Co-Authored-By: Claude Opus 4.8 <noreply@anthropic.com>"
```

---

### Task 8: Review UI — new-category section + staged proposals + manual re-run

**Files:**
- Create: `apple/Tally/Views/ProposedCategoriesView.swift` (Stage 5a)
- Modify: `apple/Tally/Views/TransactionsView.swift` (surface staged `proposedCategory`; bulk accept; manual "Suggest categories"; present the 5a sheet when proposals exist)
- Modify: `apple/Tally/Views/ReviewSupport.swift:27-80` (`CategoryCell` prefers `tx.proposedCategory`)
- Modify: `apple/Tally/Support/DemoData.swift` (seed a couple of staged proposals + one `ProposedCategory` for `TALLY_UITEST` screenshots)

**Interfaces:**
- Consumes: `ClassificationService` accept/create/reject, `ClassifierFactory`, `ProposedCategory`, existing `CategoryCell`, `ReviewActions`.
- Produces: `struct ProposedCategoriesView: View` (list with Create / Create & edit / Reject); a "Suggest categories" action on the Transactions toolbar/menu.

- [ ] **Step 1: Build the Stage 5a view**

```swift
// apple/Tally/Views/ProposedCategoriesView.swift
import SwiftUI
import SwiftData

/// Resolve model-proposed NEW categories before accepting per-row proposals —
/// a transaction can't point at a category that doesn't exist yet.
struct ProposedCategoriesView: View {
    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    @Query(sort: \ProposedCategory.confidence, order: .reverse) private var proposals: [ProposedCategory]
    @Query(sort: [SortDescriptor(\SpendingCategory.sortOrder)]) private var categories: [SpendingCategory]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Proposed New Categories").font(.headline)
                Spacer()
                Button("Done") { dismiss() }
            }.padding(12)
            Divider()
            if proposals.isEmpty {
                ContentUnavailableView("No proposed categories", systemImage: "sparkles")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(proposals) { proposal in
                    ProposedCategoryRow(proposal: proposal, topLevel: categories.filter { $0.parent == nil })
                }
            }
        }
        .frame(width: 520, height: 460)
    }
}

private struct ProposedCategoryRow: View {
    @Environment(\.modelContext) private var context
    @Bindable var proposal: ProposedCategory
    let topLevel: [SpendingCategory]
    @State private var editing = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(proposal.name).font(.body.weight(.semibold))
                Text(proposal.placementLabel).font(.caption).foregroundStyle(.secondary)
                Spacer()
                Text("\(proposal.transactions?.count ?? 0) txns").font(.caption).foregroundStyle(.secondary)
            }
            if let examples = proposal.transactions?.prefix(3), !examples.isEmpty {
                Text(examples.map(\.descriptionText).joined(separator: " · "))
                    .font(.caption).foregroundStyle(.tertiary).lineLimit(1)
            }
            if editing {
                TextField("Name", text: $proposal.name).textFieldStyle(.roundedBorder)
                Picker("Parent", selection: Binding(
                    get: { proposal.proposedParent?.id },
                    set: { id in proposal.proposedParent = topLevel.first { $0.id == id } })) {
                    Text("Top-level").tag(Optional<UUID>.none)
                    ForEach(topLevel) { Text($0.name).tag(Optional($0.id)) }
                }
            }
            HStack {
                Button("Create") { ClassificationService.createCategory(from: proposal, in: context) }
                    .buttonStyle(.borderedProminent)
                Button(editing ? "Done editing" : "Create & edit…") { editing.toggle() }
                Spacer()
                Button(role: .destructive) { ClassificationService.rejectProposedCategory(proposal, in: context) } label: { Text("Reject") }
            }
        }
        .padding(.vertical, 4)
    }
}
```

- [ ] **Step 2: Prefer the staged proposal in `CategoryCell`**

In `ReviewSupport.swift`, change the `label` so a persisted `proposedCategory` is shown as the suggestion (falling back to the live `suggestion` param), and make accepting it feed learning (already does). Replace the `label` computed property:

```swift
    @ViewBuilder
    private var label: some View {
        if let c = tx.category {
            Label(c.displayPath, systemImage: c.symbolName).foregroundStyle(Color(hex: c.colorHex))
        } else if let p = tx.proposedCategory {
            Label("\(p.name)?", systemImage: "sparkles").foregroundStyle(.secondary)
        } else if let s = suggestion {
            Label("\(s.name)?", systemImage: "wand.and.stars").foregroundStyle(.secondary)
        } else {
            Text("Assign…").foregroundStyle(.tertiary)
        }
    }
```

- [ ] **Step 3: Add bulk accept + manual re-run to TransactionsView**

Add a toolbar menu (or extend the existing one) with two actions. Near the other `@State`s add `@State private var showingProposedCategories = false` and `@State private var isCategorizing = false`. Wire actions:

```swift
    /// Accept staged proposals for the currently selected rows (or all shown).
    private func acceptStagedProposals() {
        let targets = selectedTransactions.isEmpty ? displayRows : selectedTransactions
        ClassificationService.acceptProposals(for: targets.filter { $0.proposedCategory != nil }, in: context)
        recomputeDisplay()
    }

    /// Re-run classification on shown uncategorized rows (manual catch-up).
    private func suggestCategories() {
        let targets = (selectedTransactions.isEmpty ? displayRows : selectedTransactions)
            .filter { $0.category == nil }
        guard !targets.isEmpty else { return }
        isCategorizing = true
        let classifier = ClassifierFactory.makeDefault()
        Task { @MainActor in
            defer { isCategorizing = false }
            _ = try? await ClassificationService.propose(for: targets, using: classifier, in: context)
            recomputeDisplay()
        }
    }
```

> Use the view's actual names for the selected-rows helper and the shown-rows
> array — this file already has `selectedTransactions`-style access (`selection`
> + a `transactions.filter { selection.contains($0.id) }` helper around line 399)
> and `displayRows` (line ~60). Match them; do not introduce new names.

Add toolbar buttons presenting the sheet and running the actions, e.g. in the existing `.toolbar`:

```swift
            ToolbarItem {
                Button { showingProposedCategories = true } label: { Label("Proposed Categories", systemImage: "sparkles") }
            }
            ToolbarItem {
                Menu {
                    Button("Suggest Categories") { suggestCategories() }
                    Button("Accept Suggested") { acceptStagedProposals() }
                } label: { Label("Categorize", systemImage: "wand.and.stars") }
            }
```

And present the sheet on the root view:

```swift
        .sheet(isPresented: $showingProposedCategories) { ProposedCategoriesView() }
```

- [ ] **Step 4: Seed demo proposals for screenshots**

In `DemoData.swift`, where the demo store is built, add after categories/transactions exist: set a `proposedCategory` + `proposalSource = .model` on one or two uncategorized demo transactions, and insert one `ProposedCategory(name: "Coffee", kind: .spending, proposedParent: <Dining>, confidence: 0.72)` linked to a demo transaction. (Match the file's existing construction style.)

- [ ] **Step 5: Build, run, screenshot to verify**

Run: `cd apple && xcodegen generate && xcodebuild -project Tally.xcodeproj -scheme Tally -destination 'platform=macOS' -derivedDataPath build build | xcbeautify`
Then: `TALLY_UITEST=1 TALLY_VIEW=transactions build/Build/Products/Debug/Tally.app/Contents/MacOS/Tally`
Verify: staged proposals render as "Name?" with the sparkles icon; the "Proposed Categories" sheet lists the Coffee proposal with its placement, example txns, and Create / Create & edit / Reject; "Accept Suggested" applies staged proposals; "Suggest Categories" re-runs on uncategorized rows.

- [ ] **Step 6: Run the test suite**

Run: `cd apple && xcodebuild -project Tally.xcodeproj -scheme Tally -destination 'platform=macOS' -derivedDataPath build test | xcbeautify` and read the summary.
Expected: all suites green.

- [ ] **Step 7: Commit**

```bash
git add apple/Tally/Views/ProposedCategoriesView.swift apple/Tally/Views/TransactionsView.swift apple/Tally/Views/ReviewSupport.swift apple/Tally/Support/DemoData.swift apple/Tally.xcodeproj
git commit -m "feat(classify): review UI for proposals and new categories

Co-Authored-By: Claude Opus 4.8 <noreply@anthropic.com>"
```

---

### Task 9: Docs + final verification

**Files:**
- Modify: `docs/categories-and-autotagging.md`
- Modify: `docs/transactions-and-review.md`
- Modify: `docs/README.md` (link if a new page is added)

- [ ] **Step 1: Document the feature**

In `docs/categories-and-autotagging.md`, add a section "Automatic categorization" describing: deterministic-first (Merchant memory), on-device LLM for unknowns via Apple's on-device model (macOS 26+; off otherwise), proposals are staged and never applied without approval, model-proposed new categories with human-gated creation, and the learning loop. In `docs/transactions-and-review.md`, document the "Proposed Categories" sheet and the Categorize menu (Suggest / Accept). Keep wording accurate to the shipped behavior.

- [ ] **Step 2: Verify docs link up**

Run: `rg -n "Automatic categorization|Proposed Categories" docs`
Expected: matches in the two pages; `docs/README.md` still lists both pages.

- [ ] **Step 3: Full clean build + test**

Run:
```sh
cd apple && xcodegen generate \
 && xcodebuild -project Tally.xcodeproj -scheme Tally -destination 'platform=macOS' -derivedDataPath build build | xcbeautify \
 && xcodebuild -project Tally.xcodeproj -scheme Tally -destination 'platform=macOS' -derivedDataPath build test | xcbeautify
```
Then read the xcresult summary. Expected: build succeeds, every suite green.

- [ ] **Step 4: Commit**

```bash
git add docs
git commit -m "docs: document automatic transaction categorization

Co-Authored-By: Claude Opus 4.8 <noreply@anthropic.com>"
```

---

## Self-Review

**Spec coverage:**
- Modular task-level protocol + value types → Task 1. ✓
- Foundation Models isolated behind protocol; `import FoundationModels` in one file → Task 6. ✓
- Availability gating + `DeterministicOnlyClassifier` fallback, no OS-floor bump → Tasks 1, 6 + Global Constraints. ✓
- Prompt-as-data / few-shot from user's confirmed history → Task 6. ✓
- Stage 1 deterministic resolve → Task 4. ✓
- Stage 2 dedupe by merchant → Task 4. ✓
- Stage 3 constrained propose (existing / new / unsure) → Tasks 1, 4, 6. ✓
- Stage 3b guardrails (fuzzy-snap, cluster) → Tasks 3, 4. ✓
- Stage 4 persist proposals (Transaction fields + `ProposedCategory`) → Task 2, persisted in Task 4. ✓
- Stage 5a new-category review (create / create&edit / reject, placement, examples, count) → Tasks 5, 8. ✓
- Stage 5b bulk accept + inline override, status untouched → Tasks 5, 8 (override reuses existing `CategoryCell` assign, which already leaves status alone). ✓
- Stage 6 learning loop on accept/override/create → Task 5 (accept/create) + existing `CategoryCell.assign` (override). ✓
- Triggers: auto after import + manual command → Tasks 7, 8. ✓
- New categories never auto-created → enforced structurally: creation only via `createCategory` called from the review UI (Tasks 5, 8). ✓
- Error handling: invalid id → unsure (Task 4 + Task 6 `map`); model unavailable → fallback (Task 6); per-item model error → unsure (Task 6). ✓
- Testing: pure logic via `StubClassifier` (Tasks 1,3,4,5,6); FM edge judged by running (Tasks 6,7,8). ✓
- Docs updated same change → Task 9. ✓

**Placeholder scan:** No "TBD/TODO/handle edge cases". Two explicit run-verification notes (Task 4 simplification, Task 6 FM API) are honest external-dependency caveats with concrete fallbacks, not deferred work.

**Type consistency:** `ClassificationItem/CategoryOption/NewCategoryProposal/ClassificationDecision/ClassificationResult/PromptTemplate/PromptExample` (Task 1) are used with identical signatures in Tasks 3–6. `ProposalSource`/`ProposedCategory`/`Transaction.proposed*` (Task 2) match Tasks 4,5,8. `ClassificationService.propose(for:using:in:)`, `acceptProposals(for:in:)`, `createCategory(from:in:)`, `rejectProposedCategory(_:in:)` names are consistent across Tasks 4,5,7,8. `ClassifierFactory.makeDefault()`/`isModelAvailable` consistent (Tasks 6,7,8). `PromptBuilder.build(context:)` consistent (Tasks 4 note, 6).
