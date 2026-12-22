# Local-LLM augmentation for Tally — design

**Date:** 2026-12-22
**Status:** Approved design, pre-implementation
**Scope:** Phase 1 (transaction classification) in full; Phase 2 (import-spec
generation) sketched for a later spec.

## Goal

Remove most of the manual effort in Tally while keeping a human in the loop and
preferring deterministic methods wherever they work. Two capabilities:

1. **Auto-classify transactions** into the user's existing categories, in bulk,
   at import time. *(Phase 1 — this spec.)*
2. **Auto-generate import specs** (YAML/CEL, like `swisscard.yaml`) when a new
   account's statement format is first seen. *(Phase 2 — deferred, sketched below.)*

All inference runs **on-device**. The user's machine is an M1 Max / 32 GB; the
app must also keep working on machines without on-device AI.

## Decisions (made during brainstorming)

- **Inference foundation:** Apple **Foundation Models** framework (built-in
  on-device model, native guided generation, zero download/bundle, private).
  Chosen for a zero-friction prototype, behind a swappable protocol so other
  engines/models can be evaluated later.
- **Modularity:** a task-level protocol seam so the rest of the app never
  depends on Foundation Models, and so a future eval pipeline is nearly free.
- **Order:** classification first, schema generation second.
- **Automation level:** propose a category for *every* transaction, commit
  nothing until the human approves (bulk accept + inline override).
- **New categories:** the classifier may propose creating a *new* category when
  no existing one fits, prioritizing existing categories. Proposed new
  categories show examples + placement and are **never** created without an
  explicit human yes.
- **OS strategy:** no deployment-floor bump. App stays at macOS 15; AI features
  are gated with `if #available(macOS 26)` + a runtime availability check, and
  degrade to a deterministic-only path when the model is unavailable.

### Why these

- Research (Dec 2026) shows MLX is fastest only on M4/M5-class silicon; on M1
  `llama.cpp`/Metal is often comparable once prompt prefill is counted. So
  "MLX = fastest" does not clearly hold for this machine, and the engine choice
  should not be hard-wired.
- Small models are unreliable at free-form JSON; **constrained/guided decoding**
  is essential. Foundation Models provides this natively via `@Generable`,
  guaranteeing a structurally valid decision — an existing category id drawn from
  the real set, or a well-formed new-category proposal, never garbage. This is
  the single biggest reliability lever and it comes for free.
- Classification is the high-value, low-risk starting point: the app already has
  a deterministic layer (`AutoTagger` + `Merchant` memory), the work is bulk and
  review-tolerant, and a wrong guess is a cheap, reversible edit.

## Architecture

### The modular boundary

The seam sits at the **task level**, not the token level. The app hands over a
classification task and receives structured choices; it never knows an LLM
exists.

```swift
protocol TransactionClassifier {
    func classify(_ items: [ClassificationItem],
                  into categories: [CategoryOption],
                  prompt: PromptTemplate) async throws -> [ClassificationResult]
}
```

All crossing types are plain `Codable` value types:

- `ClassificationItem` — merchant key, description, amount, currency; a stable
  `itemID` to correlate results back.
- `CategoryOption` — category `id` (UUID string), display name, full path, kind;
  a `topLevel` flag (only top-level categories are valid parents for a new one).
- `ClassificationResult` — `itemID`, a `decision`, `confidence` (0–1), optional
  one-line `rationale`. `decision` is a three-way enum:
  - `.existing(categoryId)` — pick an existing category (the strong default).
  - `.newCategory(NewCategoryProposal)` — propose creating one.
  - `.unsure` — no confident answer.
- `NewCategoryProposal` — `name`, `kind`, optional `parentId` constrained to an
  existing **top-level** category (one level of nesting, matching the model).
- `PromptTemplate` — instructions text + few-shot `(item, category)` examples.

> **Guided-generation note:** Foundation Models' `@Generable` support for
> enums-with-associated-values may be limited. The guided type will likely be a
> struct with a `decision` field (`existing` | `new` | `unsure`) plus optional
> `existingCategoryId` / `newCategoryName` / `newCategoryParentId` fields, mapped
> to the clean `ClassificationResult` enum at the boundary. Verify against the
> live API during build; the neutral value types above do not change either way.

Conformers:

- `FoundationModelsClassifier` — the **only** file importing `FoundationModels`.
  Holds the `LanguageModelSession`, defines the `@Generable` guided-generation
  types, maps them to/from the neutral value types. Translating the neutral
  schema into another engine's constraint format (XGrammar / GBNF) would live
  inside that engine's own conformer; callers are unchanged.
- `DeterministicOnlyClassifier` — returns `.unsure` for everything (deterministic
  Stage 1 having already run); used when the model is unavailable or on macOS < 26.
- `StubClassifier` (test target) — deterministic fake for unit tests; no model.

Prompts are **data** (`PromptTemplate`), injected per call, so a future eval
harness sweeps prompts without code changes.

### Where it lives

A small pure-logic area (new `Tally/Services/Classification/` group, or an
`IntelligenceKit` SwiftPM target mirroring `ImportKit` if we want `swift test`
coverage). No UI. Unit-tested with `StubClassifier`.

### Availability & degradation

- Compile-time: `if #available(macOS 26, *)` around all Foundation Models use.
- Runtime: check `SystemLanguageModel.availability` (OS too old, Apple
  Intelligence off, model not yet downloaded). Any non-available state selects
  `DeterministicOnlyClassifier` and surfaces a quiet banner explaining AI is off.
- The app is fully functional (import, manual categorize, reports) with AI off.

## Phase 1 — classification pipeline

Orchestrated by a new pure-logic `ClassificationService` (stages 1–4 + merge /
learning). UI surfaces stage 5.

### Stage 1 — Deterministic resolve (no model)
Each new pending transaction runs through existing `AutoTagger.suggest` against
`Merchant` memory. Known merchants get a high-confidence proposal immediately.

### Stage 2 — Dedupe by merchant
Unresolved transactions are grouped by `AutoTagger.merchantKey`. Each **unique
merchant is classified once**; the result fans out to all its transactions.

### Stage 3 — LLM propose (constrained)
`ClassificationService` calls the injected `TransactionClassifier` with the
unique unknowns, the user's `SpendingCategory` set as `CategoryOption`s, and a
`PromptTemplate` whose few-shot examples are sampled from the user's own
recently-confirmed `(merchant → category)` pairs. Guided generation returns a
`decision` (existing id / new-category proposal / `.unsure`), confidence,
optional rationale. Runs off the main actor, in bounded chunks, with progress +
cancellation.

The prompt **strongly prefers existing categories**; a new category is proposed
only when none is a reasonable fit, and the proposal should suggest a parent from
the existing top-level categories when it belongs under one.

### Stage 3b — New-category guardrails (deterministic)
Before new-category proposals reach review, `ClassificationService`:
- **Fuzzy-matches** each proposed name against existing categories; a close match
  snaps the decision to the existing category instead (prevents taxonomy sprawl
  from near-duplicates like "Coffee" vs an existing "Coffee shops").
- **Clusters** surviving proposals by normalized name, so many merchants that
  imply the same new category yield a single proposal carrying all of them.

### Stage 4 — Stage, don't commit
Proposals are **persisted** beside each transaction, not applied.

Existing-category proposals — new fields on `Transaction` (SwiftData lightweight
migration; all optional / defaulted):
- `proposedCategory: SpendingCategory?` (relationship, `.nullify`)
- `proposalConfidence: Double = 0`
- `proposalSourceRaw: String = ""` — `deterministic` | `model` | `newCategory` |
  (empty = none)

New-category proposals aggregate (many transactions → one proposed category), so
rather than more `Transaction` fields they get a small model:
- `ProposedCategory` `@Model` — `name`, `kindRaw`, `proposedParent:
  SpendingCategory?`, `confidence`, `createdAt`, with a `@Relationship` to the
  transactions that suggested it (`Transaction.proposedNewCategory:
  ProposedCategory?`, `.nullify`). A transaction with a new-category proposal has
  `proposalSourceRaw == "newCategory"` and `proposedNewCategory` set.

Persisting (vs. in-memory) lets review survive relaunch and happen later. Every
transaction ends Stage 4 with a proposal and remains `.pending`.

### Stage 5 — Bulk-approve review (UI)

**5a — Proposed new categories (first).** A transaction can't point at a
category that doesn't exist yet, so new-category proposals are resolved first. A
"**Proposed new categories (N)**" section lists each `ProposedCategory` with its
**name**, **kind**, **placement** (top-level, or "under Food & Drink ›"), the
**example merchants** that triggered it, and the **count** of transactions that
would use it. Per proposal:
- **Create** — materialize a real `SpendingCategory` (name/kind/parent), apply it
  to its linked transactions, delete the `ProposedCategory`, feed the learning loop.
- **Create & edit** — rename or re-parent first, then create.
- **Reject** — unlink; those transactions fall to `.unsure` and sit in review.
New categories are **never** created automatically — this human yes is required.

**5b — Existing-category proposals.** The Transactions table gains a "needs
review" filter; each row shows its proposed category pre-filled, a confidence
indicator, and sorts low-confidence / `unsure` to the top. Actions:
- **Accept all / accept selected** → applies `proposedCategory` → `category`,
  clears the proposal fields.
- **Inline override** → pick a different category (existing, or one just created
  in 5a); also clears proposal fields.
- Status workflow (`pending`/`confirmed`) is **untouched**: accepting a category
  does not confirm the transaction.

### Stage 6 — Learning loop
Every accept *or* override calls existing `AutoTagger.learn(description:category:)`,
growing `Merchant` memory. Overrides especially: next import resolves them in
Stage 1 and never pays for the LLM again. The system gets cheaper and more
accurate with use.

### Triggers
- **Automatic**, non-blocking, right after `ImportService.commit`; results land
  in the review filter.
- **Manual** "Suggest categories" command over any selection of uncategorized
  transactions (re-run, or catch up historical rows).

### Error handling
- Model unavailable → Stage 3 skipped; deterministic proposals only; banner.
- A classify call throwing or returning a bad existing id → that item becomes
  `.unsure`; never crashes, never silently applies an invalid category.
- A new-category proposal is always inert until the human creates it, so a bad
  proposal costs nothing but a review line the user can reject.
- Cancellation leaves already-staged proposals intact.

### Testing
- `ClassificationService` staging / dedupe / fan-out / merge / learning logic,
  plus the new-category guardrails (fuzzy-snap to existing, cluster by name) and
  create/reject application: unit-tested with `StubClassifier` (deterministic, no
  model) in `TallyTests` (or `IntelligenceKit` tests). The stub can emit
  `.newCategory` decisions to exercise the whole Stage 5a path without a model.
- `FoundationModelsClassifier`: thin edge, judged by running the app
  (`TALLY_UITEST` demo path can seed uncategorized rows).
- Existing `AutoTaggerTests` continue to cover Stage 1 behavior.

### Components summary
| Unit | Purpose | Depends on |
|------|---------|------------|
| `TransactionClassifier` (protocol) + value types | Engine-agnostic task seam | — |
| `FoundationModelsClassifier` | Foundation Models impl, `@Generable` | FoundationModels (only here) |
| `DeterministicOnlyClassifier` | Fallback when AI off | — |
| `ClassificationService` | Orchestrate stages 1–4, new-cat guardrails, merge, learn | protocol, AutoTagger, Merchant |
| `Transaction` proposal fields | Persist existing-category proposals for review | SwiftData migration |
| `ProposedCategory` `@Model` | Aggregate + persist new-category proposals | SwiftData migration |
| Review UI: new-category section + "needs review" filter | Stage 5a/5b create / approve / override | ClassificationService |
| `StubClassifier` (tests) | Deterministic fake | — |

## Phase 2 — import-spec generation (deferred sketch)

Same spine: **deterministic scaffold → constrained LLM propose → run-and-validate
→ human confirm**.

- On a new account whose format is unknown, read the CSV header + a few sample
  rows. Deterministic heuristics guess delimiter, header row, and likely column
  roles (date / amount / currency / description) by pattern.
- A `SpecProposer` (same protocol pattern) proposes the 5 field **mappings** as
  CEL expressions, constrained to a grammar/structured form where feasible.
- **Critical safety net:** the app *runs* the proposed spec on the sample rows
  via the existing `ImportKit` CEL interpreter + `ImportService.preview`, and
  shows a live before/after table. The validator — not the model — is trusted.
- Human edits/confirms; the confirmed spec is saved as an `ImportProfile`.

Generating free-form CEL from a ~3B model is error-prone, which is exactly why
the run-and-validate loop and human confirmation are load-bearing here. Full
spec to follow when Phase 1 lands.

## Out of scope / YAGNI (now)
- The eval harness itself (the protocol makes it cheap later; not built now).
- Non-Foundation-Models engine conformers (MLX, llama.cpp).
- Cloud inference of any kind.
- Phase 2 implementation.

## Docs impact
Per project convention, update `docs/` in the same change: extend
`docs/categories-and-autotagging.md` and `docs/transactions-and-review.md` for
the proposal/review flow, link from `docs/README.md`.
