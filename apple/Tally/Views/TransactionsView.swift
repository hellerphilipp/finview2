import SwiftUI
import SwiftData
import UniformTypeIdentifiers

/// CSV payload for dragging transaction rows out to Finder/Numbers/Mail.
struct TransactionsCSV: Transferable {
    let csv: String
    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .commaSeparatedText) { Data($0.csv.utf8) }
        ProxyRepresentation(exporting: \.csv)
    }
}

struct TransactionsView: View {
    @Environment(\.modelContext) private var context
    @Environment(AppRouter.self) private var router

    /// nil = all accounts; otherwise scope to this account.
    let accountID: UUID?

    @Query(sort: \Transaction.date, order: .reverse) private var allTransactions: [Transaction]
    @Query private var merchants: [Merchant]
    @Query private var accounts: [Account]
    @Query(sort: [SortDescriptor(\SpendingCategory.sortOrder)]) private var categories: [SpendingCategory]
    @Query private var proposedCategories: [ProposedCategory]

    @AppStorage("showStatusBar") private var showStatusBar = false
    @State private var statusFilter: StatusFilter = .all
    @State private var searchText = ""
    @State private var sortOrder = [KeyPathComparator(\Transaction.date, order: .reverse)]
    @State private var selection = Set<UUID>()
    /// When on, the table shows only the auto-matcher's suggested transfer legs
    /// (across all accounts), each pair adjacent, so they can be linked.
    @State private var showSuggestedTransfers = false
    /// Cached suggested transfer pairs (drives the funnel count + filtered rows).
    @State private var transferCandidates: [TransferMatcher.Candidate] = []
    @State private var showingPalette = false
    @State private var showingImport = false
    @State private var showingProposedCategories = false
    @State private var isCategorizing = false
    /// A CSV dropped onto the ledger, handed to the import sheet.
    @State private var importFileURL: URL?
    @State private var isDropTargeted = false
    /// Cached so they aren't recomputed per row while scrolling.
    @State private var missingWorkIDs: Set<UUID> = []
    @State private var suggestions: [UUID: SpendingCategory] = [:]
    @StateObject private var actions = ReviewActions()

    private var account: Account? { accounts.first { $0.id == accountID } }

    /// Cached display rows + the ids to render dimmed (a linked partner that the
    /// status filter / search hid, pulled back in for context). Derived by
    /// `recomputeDisplay()` only when an input changes — never inside `body` or
    /// per cell, since the derivation is O(n log n) over the whole ledger.
    @State private var displayRows: [Transaction] = []
    @State private var displayContextIDs: Set<UUID> = []
    /// Guards the empty-state view from flashing before the first `recomputeDisplay()`.
    @State private var didLoad = false

    private var transactions: [Transaction] { displayRows }

    /// The inputs that determine `displayRows`; a single Equatable value so one
    /// `.onChange` covers filter / search / sort / suggested-transfer toggles.
    private struct DisplayInputs: Equatable {
        var status: StatusFilter
        var search: String
        var suggested: Bool
        var sort: [KeyPathComparator<Transaction>]
    }
    private var displayInputs: DisplayInputs {
        DisplayInputs(status: statusFilter, search: searchText,
                      suggested: showSuggestedTransfers, sort: sortOrder)
    }

    /// A linked partner shown only for context (its sibling matched the filter).
    private func isContext(_ tx: Transaction) -> Bool { displayContextIDs.contains(tx.id) }

    /// Recompute `displayRows` / `displayContextIDs` from the current filter,
    /// search, sort, and transfer-suggestion state.
    private func recomputeDisplay() {
        defer { didLoad = true }
        // Account-scoped universe, computed once; also drives the pending count.
        let universe = allTransactions.filter { accountID == nil || $0.account?.id == accountID }
        pendingCount = universe.reduce(0) { $0 + ($1.status == .pending ? 1 : 0) }
        if showSuggestedTransfers {
            // Ignore account scope / status filter / sort so each suggested
            // pair stays adjacent and ready to select-and-link.
            displayRows = transferCandidates.flatMap { [$0.outgoing, $0.incoming] }
            displayContextIDs = []
            return
        }
        let terms = searchTerms(searchText)
        let (visible, context) = LinkGrouping.expandWithContext(universe) { tx in
            statusFilter.matches(tx) && tx.matches(searchTerms: terms)
        }
        // Sort, then keep each link group's members adjacent under their anchor.
        displayRows = LinkGrouping.orderedForDisplay(visible.sorted(using: sortOrder))
        displayContextIDs = context
    }

    @ViewBuilder
    private var mainContent: some View {
        if !didLoad {
            Color.clear
        } else if transactions.isEmpty {
            if searchText.isEmpty {
                ContentUnavailableView(emptyTitle, systemImage: "tray",
                                       description: Text(emptyMessage))
            } else {
                ContentUnavailableView.search(text: searchText)
            }
        } else {
            table
        }
    }

    var body: some View {
        mainContent
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if showStatusBar { statusBar }
        }
        .navigationTitle(account?.name ?? "Transactions")
        .searchable(text: $searchText, prompt: "Search transactions")
        .toolbar { toolbarContent }
        .focusedSceneValue(\.reviewActions, actions)
        .onAppear {
            wireActions()
            if let requested = router.requestedStatus {
                statusFilter = requested
                router.requestedStatus = nil
            }
            recomputeDisplay()
            refreshDerived()
        }
        .onChange(of: selection) { actions.hasSelection = !selection.isEmpty }
        .onChange(of: allTransactions) {
            recomputeDisplay()
            refreshDerived()
        }
        .onChange(of: merchants) { recomputeSuggestions() }
        .onChange(of: displayInputs) { recomputeDisplay() }
        .sheet(isPresented: $showingPalette) {
            CategoryPalette(categories: categories) { assignCategory($0) }
        }
        .sheet(isPresented: $showingProposedCategories) {
            ProposedCategoriesView()
        }
        .sheet(isPresented: $showingImport, onDismiss: { importFileURL = nil }) {
            NavigationStack {
                ImportView(preselectedAccountID: accountID, initialFileURL: importFileURL)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done") { showingImport = false }
                        }
                    }
            }
            .frame(minWidth: 640, minHeight: 460)
        }
        // Drop a CSV anywhere on the ledger to open the importer (which already
        // previews the parsed rows before anything is saved).
        .dropDestination(for: URL.self) { urls, _ in
            guard let url = urls.first(where: isImportable) else { return false }
            importFileURL = url
            showingImport = true
            return true
        } isTargeted: { isDropTargeted = $0 }
    }

    /// Accept only CSV/text-ish files as drop targets.
    private func isImportable(_ url: URL) -> Bool {
        ["csv", "txt", "tsv"].contains(url.pathExtension.lowercased())
    }

    private var table: some View {
        Table(of: Transaction.self, selection: $selection, sortOrder: $sortOrder) {
            TableColumn("Date", value: \.date) { tx in
                Text(DateText.string(tx.date))
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .opacity(dim(tx))
            }
            .width(min: 96, ideal: 104)
            TableColumn("Account", value: \.accountName) { tx in
                Text(tx.account?.name ?? "—").opacity(dim(tx))
            }
            TableColumn("Description", value: \.descriptionText) { tx in
                HStack(spacing: 6) {
                    if tx.isLinked {
                        Image(systemName: linkGlyph(tx))
                            .foregroundStyle(.tint)
                            .help(linkHelp(tx))
                    }
                    Text(tx.descriptionText).lineLimit(1)
                }
                .opacity(dim(tx))
            }
            TableColumn("Amount", value: \.amount) { tx in amountCell(tx).opacity(dim(tx)) }
                .width(min: 120, ideal: 140)
            TableColumn("Category", value: \.categorySortKey) { tx in
                CategoryCell(tx: tx, categories: categories, suggestion: suggestion(for: tx)) {
                    recomputeSuggestions(); recomputeDisplay()
                }
                .opacity(dim(tx))
            }
            .width(min: 150, ideal: 210, max: 320)
            TableColumn("Work") { tx in workCell(tx).opacity(dim(tx)) }.width(60)
            TableColumn("Status", value: \.statusRaw) { tx in statusBadge(tx).opacity(dim(tx)) }.width(90)
        } rows: {
            ForEach(transactions) { tx in
                TableRow(tx)
                    .draggable(TransactionsCSV(csv: ExportService.csv(for: [tx])))
            }
        }
        .contextMenu(forSelectionType: UUID.self) { _ in
            Button("Assign Category…") { showingPalette = true }
            Button("Toggle Work Expense") { toggleWork() }
            Divider()
            Button("Confirm") { confirmSelection() }
            let selected = selectedTransactions()
            if TransferMatcher.canLink(selected) {
                Divider()
                Button { linkTransfer() } label: {
                    Label("Link as Transfer", systemImage: "arrow.left.arrow.right")
                }
            }
            if LinkService.canLinkRefund(selected) {
                if !TransferMatcher.canLink(selected) { Divider() }
                Button { linkRefund() } label: {
                    Label("Link as Refund", systemImage: "arrow.uturn.backward")
                }
            }
            if selected.contains(where: { $0.isLinked }) {
                Divider()
                Button { unlinkSelection() } label: {
                    Label("Unlink", systemImage: "link.badge.plus")
                }
            }
        }
    }

    /// Finder-style bottom bar: a right-aligned summary of the ledger. Shows the
    /// visible/total transaction count, or a selected count + sum when 2+ rows
    /// are selected (the sum only when they share one currency).
    private var statusBar: some View {
        HStack(spacing: 0) {
            Spacer(minLength: 0)
            Text(statusBarText)
                .font(.callout)
                .monospacedDigit()
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 3)
        .frame(maxWidth: .infinity)
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
    }

    private var statusBarText: String {
        if isDropTargeted { return "Drop file to import transactions" }
        if selection.count > 1 {
            let sel = selectedTransactions()
            let codes = Set(sel.map { $0.account?.currencyCode ?? "" })
            if codes.count == 1, let code = codes.first {
                let total = sel.map(\.amount).reduce(Decimal.zero, +)
                return "\(sel.count) transactions selected. Sum: \(Money.string(total, currency: code))"
            }
            return "\(sel.count) transactions selected"
        }
        let visible = transactions.count
        let total = allTransactions.filter { accountID == nil || $0.account?.id == accountID }.count
        if visible == total {
            return "\(total) \(total == 1 ? "transaction" : "transactions")"
        }
        return "Showing \(visible) of \(total) transactions"
    }

    /// Currency code pinned left, number right-aligned, flexible gap between.
    private func amountCell(_ tx: Transaction) -> some View {
        HStack(spacing: 8) {
            Text(tx.account?.currencyCode ?? "").foregroundStyle(.secondary)
            Spacer(minLength: 8)
            Text(Money.amount(tx.amount))
                .monospacedDigit()
                .foregroundStyle(tx.amount < 0 ? Color.primary : Color.green)
        }
        .frame(maxWidth: .infinity)
    }

    private func workCell(_ tx: Transaction) -> some View {
        HStack(spacing: 4) {
            Image(systemName: tx.isWorkExpense ? "briefcase.fill" : "briefcase")
                .foregroundStyle(tx.isWorkExpense ? Color.accentColor : Color.secondary)
                .onTapGesture { tx.isWorkExpense.toggle(); try? context.save() }
            if missingWorkIDs.contains(tx.id) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .help("Not yet posted to your work expense account")
            }
        }
    }

    @ViewBuilder
    private func statusBadge(_ tx: Transaction) -> some View {
        switch tx.status {
        case .pending: Text("To Review").foregroundStyle(.orange)
        case .confirmed: Text("Confirmed").foregroundStyle(.secondary)
        }
    }

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItem(placement: .principal) {
            Picker("Status", selection: $statusFilter) {
                ForEach(StatusFilter.allCases) { filter in
                    Text(segmentLabel(filter)).tag(filter)
                }
            }
            .pickerStyle(.segmented)
            .fixedSize()
        }
        ToolbarItemGroup(placement: .primaryAction) {
            ZStack(alignment: .topTrailing) {
                Menu {
                    Toggle(isOn: $showSuggestedTransfers) {
                        Text("Suggested Transfers")
                    }
                    .badge(transferCandidates.count)
                    .disabled(transferCandidates.isEmpty && !showSuggestedTransfers)
                } label: {
                    Label("Filter", systemImage: showSuggestedTransfers
                          ? "line.3.horizontal.decrease.circle.fill"
                          : "line.3.horizontal.decrease.circle")
                }
                .help("Show suggested transfers to link")

                // Overlaid as a sibling (not inside the Menu label) so the
                // toolbar doesn't flatten it to a monochrome template.
                CountBubble(count: transferCandidates.count)
                    .allowsHitTesting(false)
                    .offset(x: 5, y: -6)
            }

            Button { showingPalette = true } label: { Label("Assign Category", systemImage: "tag") }
                .disabled(selection.isEmpty)
                .keyboardShortcut("k", modifiers: .command)
            Button { toggleWork() } label: { Label("Work", systemImage: "briefcase") }
                .disabled(selection.isEmpty)
                .keyboardShortcut("w", modifiers: .command)
            Button { confirmSelection() } label: { Label("Confirm", systemImage: "checkmark") }
                .disabled(selection.isEmpty)
                .keyboardShortcut(.return, modifiers: .command)

            if isCategorizing { ProgressView().controlSize(.small) }

            if !proposedCategories.isEmpty {
                Button { showingProposedCategories = true } label: {
                    Label("Proposed Categories (\(proposedCategories.count))", systemImage: "sparkles")
                }
                .help("Review model-proposed new categories")
            }

            Menu {
                Button("Suggest Categories") { suggestCategories() }
                Button("Accept Suggested") { acceptStagedProposals() }
                    .disabled(!transactions.contains { $0.proposedCategory != nil })
            } label: {
                Label("Categorize", systemImage: "wand.and.stars")
            }
            .help("Suggest categories for uncategorized rows, or accept staged suggestions")

            Menu {
                Button("Import Statement…") { importFileURL = nil; showingImport = true }
            } label: {
                Label("Add", systemImage: "plus")
            }
        }
    }

    /// Pending (unreviewed) count in the current account scope. Cached by
    /// `recomputeDisplay()` so `segmentLabel` doesn't re-scan the store on every
    /// toolbar/body rebuild.
    @State private var pendingCount = 0

    /// Segment title; the "To Review" segment carries a live unreviewed count.
    private func segmentLabel(_ filter: StatusFilter) -> String {
        if filter == .toReview, pendingCount > 0 { return "\(filter.label) (\(pendingCount))" }
        return filter.label
    }

    // MARK: Empty-state text

    private var emptyTitle: String {
        switch statusFilter {
        case .toReview: "All Caught Up"
        default: "No Transactions"
        }
    }
    private var emptyMessage: String {
        switch statusFilter {
        case .toReview: "Nothing to review here."
        case .confirmed: "No confirmed transactions yet."
        case .all: account == nil ? "Import a statement to get started (＋ in the toolbar)." : "No transactions for this account yet."
        }
    }

    // MARK: Suggestions + actions

    private func suggestion(for tx: Transaction) -> SpendingCategory? {
        // Only surface the "?" suggestion while a transaction still needs review.
        guard tx.category == nil, tx.status == .pending else { return nil }
        return suggestions[tx.id]
    }

    private func recomputeSuggestions() {
        var map: [UUID: SpendingCategory] = [:]
        for tx in allTransactions where tx.category == nil {
            if let s = AutoTagger.suggest(for: tx.descriptionText, merchants: merchants) { map[tx.id] = s }
        }
        suggestions = map
    }

    private func selectedTransactions() -> [Transaction] {
        transactions.filter { selection.contains($0.id) }
    }

    private func assignCategory(_ category: SpendingCategory) {
        let selected = selectedTransactions()
        for tx in selected {
            tx.category = category
            AutoTagger.learn(description: tx.descriptionText, category: category, in: context)
        }
        // Keep every link group's "one shared category" invariant: a recategorized
        // member drags its whole group (incl. a dimmed partner) along.
        for gid in Set(selected.compactMap { $0.linkGroupID }) {
            LinkService.propagateCategory(category, groupID: gid, among: allTransactions, context: context)
        }
        try? context.save()
        propagateWorkCategories()
        recomputeSuggestions()
        recomputeDisplay()
    }

    private func acceptSuggestions() {
        for tx in selectedTransactions() {
            if let s = AutoTagger.suggest(for: tx.descriptionText, merchants: merchants) { tx.category = s }
        }
        try? context.save()
        propagateWorkCategories()
        recomputeSuggestions()
        recomputeDisplay()
    }

    /// Apply staged existing-category proposals for the selected rows (or every
    /// shown row when nothing is selected).
    private func acceptStagedProposals() {
        let sel = selectedTransactions()
        let targets = (sel.isEmpty ? transactions : sel).filter { $0.proposedCategory != nil }
        guard !targets.isEmpty else { return }
        ClassificationService.acceptProposals(for: targets, in: context)
        propagateWorkCategories()
        recomputeSuggestions()
        recomputeDisplay()
    }

    /// Re-run classification on uncategorized shown rows (or the selection) —
    /// a manual catch-up for history or when the model was unavailable earlier.
    private func suggestCategories() {
        let sel = selectedTransactions()
        let targets = (sel.isEmpty ? transactions : sel).filter { $0.category == nil }
        guard !targets.isEmpty else { return }
        isCategorizing = true
        let classifier = ClassifierFactory.makeDefault()
        Task { @MainActor in
            defer { isCategorizing = false }
            _ = try? await ClassificationService.propose(for: targets, using: classifier, in: context)
            recomputeSuggestions()
            recomputeDisplay()
        }
    }

    /// After categorizing, let matched expense-account line items inherit the
    /// category of their originating work charge.
    private func propagateWorkCategories() {
        let result = ExpenseReconciler.reconcile(transactions: allTransactions, accounts: accounts)
        ExpenseReconciler.inheritCategories(from: result, in: context)
    }

    /// Recompute the cached set of unmatched work-charge IDs (drives ⚠️).
    private func recomputeMissingWork() {
        missingWorkIDs = Set(ExpenseReconciler.reconcile(transactions: allTransactions, accounts: accounts)
            .missing.map(\.id))
    }

    /// Store-wide derived state — work-expense badges + category inheritance,
    /// category suggestions, and transfer candidates — in a single `reconcile`
    /// pass (rather than the two it used to take). Runs off the first-paint path.
    private func refreshDerived() {
        let result = ExpenseReconciler.reconcile(transactions: allTransactions, accounts: accounts)
        ExpenseReconciler.inheritCategories(from: result, in: context)
        missingWorkIDs = Set(result.missing.map(\.id))
        recomputeSuggestions()
        recomputeTransferCandidates()
    }

    private func toggleWork() {
        let txs = selectedTransactions()
        let allWork = txs.allSatisfy(\.isWorkExpense)
        txs.forEach { $0.isWorkExpense = !allWork }
        try? context.save()
        recomputeMissingWork()
    }

    private func confirmSelection() {
        // Confirming with an accepted suggestion applies it — the user has
        // verified the auto-tag, so it becomes a real category (no more wand/?).
        for tx in selectedTransactions() where tx.category == nil {
            if let s = suggestions[tx.id] {
                tx.category = s
                AutoTagger.learn(description: tx.descriptionText, category: s, in: context)
            }
        }
        setStatus(.confirmed)
        recomputeSuggestions()
        propagateWorkCategories()
    }

    private func recomputeTransferCandidates() {
        transferCandidates = TransferMatcher.candidates(allTransactions)
        if transferCandidates.isEmpty { showSuggestedTransfers = false }
    }

    private func linkTransfer() {
        TransferMatcher.link(selectedTransactions(), in: context)
        selection.removeAll()
        recomputeTransferCandidates()
        recomputeMissingWork()
        recomputeDisplay()
    }

    private func linkRefund() {
        LinkService.link(selectedTransactions(), kind: .refund, in: context)
        selection.removeAll()
        recomputeTransferCandidates()
        recomputeMissingWork()
        recomputeDisplay()
    }

    private func unlinkSelection() {
        let groups = Set(selectedTransactions().compactMap { $0.linkGroupID })
        for gid in groups {
            LinkService.unlink(groupID: gid, in: allTransactions, context: context)
        }
        selection.removeAll()
        recomputeTransferCandidates()
        recomputeMissingWork()
        recomputeDisplay()
    }

    /// Dim a linked partner that's only present for context.
    private func dim(_ tx: Transaction) -> Double { isContext(tx) ? 0.4 : 1 }

    private func linkGlyph(_ tx: Transaction) -> String {
        tx.linkKind == .refund ? "arrow.uturn.backward" : "arrow.left.arrow.right"
    }

    /// Tooltip for the link glyph: names the account(s) on the other side.
    private func linkHelp(_ tx: Transaction) -> String {
        guard let gid = tx.linkGroupID else { return "" }
        let noun = tx.linkKind == .refund ? "Refund" : "Transfer"
        let others = allTransactions
            .filter { $0.linkGroupID == gid && $0.id != tx.id }
            .compactMap { $0.account?.name }
        return others.isEmpty ? noun : "\(noun) with \(others.joined(separator: ", "))"
    }

    private func setStatus(_ status: TransactionStatus) {
        selectedTransactions().forEach { $0.status = status }
        selection.removeAll()
        try? context.save()
        recomputeMissingWork()
        recomputeDisplay()
    }

    private func wireActions() {
        actions.confirm = { confirmSelection() }
        actions.toggleWork = { toggleWork() }
        actions.assignCategory = { showingPalette = true }
        actions.acceptSuggestion = { acceptSuggestions() }
        actions.hasSelection = !selection.isEmpty
    }
}

/// A small red count "bubble" for overlaying on a toolbar glyph. Renders
/// nothing when `count` is zero.
private struct CountBubble: View {
    let count: Int

    var body: some View {
        if count > 0 {
            Text("\(count)")
                .font(.system(size: 9, weight: .bold))
                .foregroundStyle(.white)
                .padding(.horizontal, 4)
                .frame(minWidth: 15, minHeight: 15)
                .background(Capsule().fill(.red))
                .fixedSize()
        }
    }
}
