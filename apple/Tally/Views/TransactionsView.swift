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
    @State private var sortOrder = [KeyPathComparator(\LedgerRow.date, order: .reverse)]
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
    /// The category tree for the per-row pickers, rebuilt only when categories change.
    @State private var categoryMenu = CategoryMenu.empty
    /// Link-glyph tooltip per linked row ("Transfer with Savings"), so a cell
    /// doesn't scan the whole ledger for its partners on every render.
    @State private var linkHelpByID: [UUID: String] = [:]
    /// Rows in the current account scope (status-bar "of N").
    @State private var universeCount = 0
    /// Value snapshots of `displayRows`, which is all the table reads. Cells
    /// never touch live `@Model` objects: SwiftUI's per-read Observation
    /// tracking on those was ~half the main thread while scrolling.
    @State private var ledgerRows: [LedgerRow] = []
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
        var sort: [KeyPathComparator<LedgerRow>]
    }
    private var displayInputs: DisplayInputs {
        DisplayInputs(status: statusFilter, search: searchText,
                      suggested: showSuggestedTransfers, sort: sortOrder)
    }

    /// Recompute `displayRows` / `displayContextIDs` from the current filter,
    /// search, sort, and transfer-suggestion state.
    private func recomputeDisplay() {
        defer { didLoad = true }
        // Account-scoped universe, computed once; also drives the pending count.
        let universe = allTransactions.filter { accountID == nil || $0.account?.id == accountID }
        pendingCount = universe.reduce(0) { $0 + ($1.status == .pending ? 1 : 0) }
        universeCount = universe.count
        linkHelpByID = Self.linkHelp(for: allTransactions)
        if showSuggestedTransfers {
            // Ignore account scope / status filter / sort so each suggested
            // pair stays adjacent and ready to select-and-link.
            displayRows = transferCandidates.flatMap { [$0.outgoing, $0.incoming] }
            displayContextIDs = []
            rebuildLedgerRows()
            return
        }
        let terms = searchTerms(searchText)
        let (visible, context) = LinkGrouping.expandWithContext(universe) { tx in
            statusFilter.matches(tx) && tx.matches(searchTerms: terms)
        }
        displayContextIDs = context
        // Sort (by the snapshot the table shows), then keep each link group's
        // members adjacent under their anchor.
        let snaps = Dictionary(visible.map { ($0.id, snapshot($0)) }, uniquingKeysWith: { a, _ in a })
        let order = sortOrder
        let sorted = visible.sorted { a, b in
            guard let ra = snaps[a.id], let rb = snaps[b.id] else { return false }
            for c in order {
                switch c.compare(ra, rb) {
                case .orderedAscending: return true
                case .orderedDescending: return false
                case .orderedSame: continue
                }
            }
            return false
        }
        displayRows = LinkGrouping.orderedForDisplay(sorted)
        ledgerRows = displayRows.map { snaps[$0.id] ?? snapshot($0) }
    }

    /// Re-snapshot the shown rows in place (no re-filter/sort), after derived
    /// state such as suggestions or missing-work badges changes.
    private func rebuildLedgerRows() {
        ledgerRows = displayRows.map(snapshot)
    }

    private func snapshot(_ tx: Transaction) -> LedgerRow {
        LedgerRow(tx, suggestion: suggestions[tx.id],
                  isMissingWork: missingWorkIDs.contains(tx.id),
                  isDimmed: displayContextIDs.contains(tx.id),
                  linkHelp: linkHelpByID[tx.id] ?? "")
    }

    /// Tooltip text for every linked row: its kind plus the other members' accounts.
    private static func linkHelp(for txs: [Transaction]) -> [UUID: String] {
        let groups = Dictionary(grouping: txs.filter(\.isLinked)) { $0.linkGroupID! }
        var map: [UUID: String] = [:]
        for members in groups.values {
            for tx in members {
                let noun = tx.linkKind == .refund ? "Refund" : "Transfer"
                let others = members.filter { $0.id != tx.id }.compactMap { $0.account?.name }
                map[tx.id] = others.isEmpty ? noun : "\(noun) with \(others.joined(separator: ", "))"
            }
        }
        return map
    }

    /// The table stays mounted even when nothing matches, with the empty state
    /// laid over it: swapping the `Table` out for a `ContentUnavailableView`
    /// tore down and rebuilt the whole NSTableView on every "All Caught Up" ↔
    /// "All" switch (~200 ms each).
    private var mainContent: some View {
        LedgerTable(rows: ledgerRows, menu: categoryMenu, selection: $selection,
                    sortOrder: $sortOrder, actions: actions)
            .equatable()
            .opacity(didLoad && transactions.isEmpty ? 0 : 1)
            .allowsHitTesting(!transactions.isEmpty)
            .overlay {
                if didLoad && transactions.isEmpty {
                    Group {
                        if searchText.isEmpty {
                            ContentUnavailableView(emptyTitle, systemImage: "tray",
                                                   description: Text(emptyMessage))
                        } else {
                            ContentUnavailableView.search(text: searchText)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
    }

    var body: some View {
        mainContent
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if showStatusBar { statusBar }
        }
        .navigationTitle(account?.name ?? "Transactions")
        .searchable(text: $searchText, prompt: "Search transactions")
        .toolbar {
            LedgerToolbar(statusFilter: $statusFilter,
                          showSuggestedTransfers: $showSuggestedTransfers,
                          pendingCount: pendingCount,
                          transferCandidateCount: transferCandidates.count,
                          hasSelection: !selection.isEmpty,
                          isCategorizing: isCategorizing,
                          proposedCategoryCount: proposedCategories.count,
                          hasStagedProposals: ledgerRows.contains(where: \.hasStagedProposal),
                          actions: actions)
        }
        .focusedSceneValue(\.reviewActions, actions)
        .onAppear {
            wireActions()
            if let requested = router.requestedStatus {
                statusFilter = requested
                router.requestedStatus = nil
            }
            categoryMenu = CategoryMenu(categories: categories)
            recomputeDisplay()
            refreshDerived()
        }
        .onChange(of: selection) { actions.hasSelection = !selection.isEmpty }
        .onChange(of: allTransactions) {
            recomputeDisplay()
            refreshDerived()
        }
        .onChange(of: merchants) { recomputeSuggestions() }
        .onChange(of: categories) { categoryMenu = CategoryMenu(categories: categories) }
        .onChange(of: displayInputs) { recomputeDisplay() }
        // Snapshots don't observe the models, so refresh them on every save —
        // covers edits from sheets, the importer, and background categorization.
        .onReceive(NotificationCenter.default.publisher(for: ModelContext.didSave)) { _ in
            recomputeDisplay()
        }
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
        let total = universeCount
        if visible == total {
            return "\(total) \(total == 1 ? "transaction" : "transactions")"
        }
        return "Showing \(visible) of \(total) transactions"
    }

    /// Pending (unreviewed) count in the current account scope. Cached by
    /// `recomputeDisplay()` so the toolbar doesn't re-scan the store on every
    /// rebuild.
    @State private var pendingCount = 0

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

    private func recomputeSuggestions() {
        var map: [UUID: SpendingCategory] = [:]
        for tx in allTransactions where tx.category == nil {
            if let s = AutoTagger.suggest(for: tx.descriptionText, merchants: merchants) { map[tx.id] = s }
        }
        suggestions = map
        rebuildLedgerRows()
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
        rebuildLedgerRows()
    }

    /// Store-wide derived state — work-expense badges + category inheritance,
    /// category suggestions, and transfer candidates — in a single `reconcile`
    /// pass (rather than the two it used to take). Runs off the first-paint path.
    private func refreshDerived() {
        let result = ExpenseReconciler.reconcile(transactions: allTransactions, accounts: accounts)
        ExpenseReconciler.inheritCategories(from: result, in: context)
        missingWorkIDs = Set(result.missing.map(\.id))
        recomputeSuggestions()   // also re-snapshots the rows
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

    /// Inline-picker assignment for one row (nil clears). Keeps a link group's
    /// shared category in step, like the palette does.
    private func setCategory(_ category: SpendingCategory?, forID id: UUID) {
        guard let tx = allTransactions.first(where: { $0.id == id }) else { return }
        tx.category = category
        if let category { AutoTagger.learn(description: tx.descriptionText, category: category, in: context) }
        if let gid = tx.linkGroupID {
            LinkService.propagateCategory(category, groupID: gid, among: allTransactions, context: context)
        }
        try? context.save()
        recomputeSuggestions()
        recomputeDisplay()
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
        actions.setCategory = { id, category in setCategory(category, forID: id) }
        actions.toggleWorkFor = { id in
            guard let tx = allTransactions.first(where: { $0.id == id }) else { return }
            tx.isWorkExpense.toggle()
            try? context.save()
            recomputeMissingWork()
        }
        actions.selectedTransactions = { selectedTransactions() }
        actions.csv = { id in
            ExportService.csv(for: allTransactions.filter { $0.id == id })
        }
        actions.suggestCategories = { suggestCategories() }
        actions.acceptStaged = { acceptStagedProposals() }
        actions.showProposedCategories = { showingProposedCategories = true }
        actions.showImport = { importFileURL = nil; showingImport = true }
        actions.linkTransfer = { linkTransfer() }
        actions.linkRefund = { linkRefund() }
        actions.unlink = { unlinkSelection() }
        actions.hasSelection = !selection.isEmpty
    }
}

/// One ledger row as plain values — everything a cell shows, captured from a
/// `Transaction` when the display is recomputed. The table reads only these,
/// so scrolling never triggers SwiftData Observation tracking.
struct LedgerRow: Identifiable, Equatable {
    let id: UUID
    let date: Date
    let dateText: String
    /// Sort key ("" when there's no account); `accountLabel` is what's shown.
    let accountName: String
    let accountLabel: String
    let currencyCode: String
    let descriptionText: String
    /// SF Symbol for a linked row's glyph, nil when not linked.
    let linkGlyph: String?
    let linkHelp: String
    let amount: Decimal
    let amountText: String
    let categorySortKey: String
    let category: CategoryCellLabel
    let categoryID: UUID?
    let isWorkExpense: Bool
    let isMissingWork: Bool
    let statusRaw: String
    let isPending: Bool
    /// A linked partner shown only for context.
    let isDimmed: Bool
    let hasStagedProposal: Bool

    @MainActor
    init(_ tx: Transaction, suggestion: SpendingCategory?, isMissingWork: Bool,
         isDimmed: Bool, linkHelp: String) {
        id = tx.id
        date = tx.date
        dateText = DateText.string(tx.date)
        accountName = tx.accountName
        accountLabel = tx.account?.name ?? "—"
        currencyCode = tx.account?.currencyCode ?? ""
        descriptionText = tx.descriptionText
        linkGlyph = tx.isLinked ? (tx.linkKind == .refund ? "arrow.uturn.backward" : "arrow.left.arrow.right") : nil
        self.linkHelp = linkHelp
        amount = tx.amount
        amountText = Money.amount(tx.amount)
        categorySortKey = tx.categorySortKey
        categoryID = tx.category?.id
        isWorkExpense = tx.isWorkExpense
        self.isMissingWork = isMissingWork
        statusRaw = tx.statusRaw
        isPending = tx.status == .pending
        self.isDimmed = isDimmed
        hasStagedProposal = tx.proposedCategory != nil
        if let c = tx.category {
            category = .assigned(path: c.displayPath, symbol: c.symbolName, colorHex: c.colorHex)
        } else if let p = tx.proposedCategory {
            category = .proposed(p.name)
        } else if let np = tx.proposedNewCategory {
            category = .proposedNew(np.name)
        } else if let s = suggestion, tx.status == .pending {
            // Only surface the "?" suggestion while a transaction still needs review.
            category = .suggested(s.name)
        } else {
            category = .none
        }
    }
}

/// The ledger table. Equatable over value rows, so it re-renders only when
/// what's shown actually changes (not on selection changes), and its cells
/// read no live model objects.
private struct LedgerTable: View, @MainActor Equatable {
    let rows: [LedgerRow]
    let menu: CategoryMenu
    @Binding var selection: Set<UUID>
    @Binding var sortOrder: [KeyPathComparator<LedgerRow>]
    let actions: ReviewActions

    /// Bindings are excluded: they always point at the parent's same storage.
    static func == (a: LedgerTable, b: LedgerTable) -> Bool {
        a.actions === b.actions && a.rows == b.rows && a.menu == b.menu
    }

    var body: some View {
        Table(of: LedgerRow.self, selection: $selection, sortOrder: $sortOrder) {
            TableColumn("Date", value: \.date) { row in
                Text(row.dateText)
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .opacity(dim(row))
            }
            .width(min: 96, ideal: 104)
            TableColumn("Account", value: \.accountName) { row in
                Text(row.accountLabel).opacity(dim(row))
            }
            TableColumn("Description", value: \.descriptionText) { row in
                HStack(spacing: 6) {
                    if let glyph = row.linkGlyph {
                        Image(systemName: glyph)
                            .foregroundStyle(.tint)
                            .help(row.linkHelp)
                    }
                    Text(row.descriptionText).lineLimit(1)
                }
                .opacity(dim(row))
            }
            TableColumn("Amount", value: \.amount) { row in amountCell(row).opacity(dim(row)) }
                .width(min: 120, ideal: 140)
            TableColumn("Category", value: \.categorySortKey) { row in
                CategoryCell(rowID: row.id, label: row.category, currentID: row.categoryID,
                             menu: menu, actions: actions)
                    .equatable()
                    .opacity(dim(row))
            }
            .width(min: 150, ideal: 210, max: 320)
            TableColumn("Work") { row in workCell(row).opacity(dim(row)) }.width(60)
            TableColumn("Status", value: \.statusRaw) { row in statusBadge(row).opacity(dim(row)) }.width(90)
        } rows: {
            ForEach(rows) { row in
                TableRow(row)
                    .draggable(TransactionsCSV(csv: actions.csv(row.id)))
            }
        }
        .contextMenu(forSelectionType: UUID.self) { _ in
            Button("Assign Category…") { actions.assignCategory() }
            Button("Toggle Work Expense") { actions.toggleWork() }
            Divider()
            Button("Confirm") { actions.confirm() }
            let selected = actions.selectedTransactions()
            if TransferMatcher.canLink(selected) {
                Divider()
                Button { actions.linkTransfer() } label: {
                    Label("Link as Transfer", systemImage: "arrow.left.arrow.right")
                }
            }
            if LinkService.canLinkRefund(selected) {
                if !TransferMatcher.canLink(selected) { Divider() }
                Button { actions.linkRefund() } label: {
                    Label("Link as Refund", systemImage: "arrow.uturn.backward")
                }
            }
            if selected.contains(where: { $0.isLinked }) {
                Divider()
                Button { actions.unlink() } label: {
                    Label("Unlink", systemImage: "link.badge.plus")
                }
            }
        }
    }

    private func dim(_ row: LedgerRow) -> Double { row.isDimmed ? 0.4 : 1 }

    /// Currency code pinned left, number right-aligned, flexible gap between.
    private func amountCell(_ row: LedgerRow) -> some View {
        HStack(spacing: 8) {
            Text(row.currencyCode).foregroundStyle(.secondary)
            Spacer(minLength: 8)
            Text(row.amountText)
                .monospacedDigit()
                .foregroundStyle(row.amount < 0 ? Color.primary : Color.green)
        }
        .frame(maxWidth: .infinity)
    }

    private func workCell(_ row: LedgerRow) -> some View {
        HStack(spacing: 4) {
            Image(systemName: row.isWorkExpense ? "briefcase.fill" : "briefcase")
                .foregroundStyle(row.isWorkExpense ? Color.accentColor : Color.secondary)
                .onTapGesture { actions.toggleWorkFor(row.id) }
            if row.isMissingWork {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .help("Not yet posted to your work expense account")
            }
        }
    }

    @ViewBuilder
    private func statusBadge(_ row: LedgerRow) -> some View {
        if row.isPending {
            Text("To Review").foregroundStyle(.orange)
        } else {
            Text("Confirmed").foregroundStyle(.secondary)
        }
    }
}

/// The ledger toolbar, as its own `ToolbarContent` with plain-value inputs so
/// SwiftUI can skip rebuilding the AppKit toolbar when they're unchanged — it
/// used to be rebuilt (and re-laid-out) on every selection change. Actions go
/// through the stable `ReviewActions` object rather than per-render closures.
private struct LedgerToolbar: ToolbarContent {
    @Binding var statusFilter: StatusFilter
    @Binding var showSuggestedTransfers: Bool
    let pendingCount: Int
    let transferCandidateCount: Int
    let hasSelection: Bool
    let isCategorizing: Bool
    let proposedCategoryCount: Int
    let hasStagedProposals: Bool
    let actions: ReviewActions

    var body: some ToolbarContent {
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
                    .badge(transferCandidateCount)
                    .disabled(transferCandidateCount == 0 && !showSuggestedTransfers)
                } label: {
                    Label("Filter", systemImage: showSuggestedTransfers
                          ? "line.3.horizontal.decrease.circle.fill"
                          : "line.3.horizontal.decrease.circle")
                }
                .help("Show suggested transfers to link")

                // Overlaid as a sibling (not inside the Menu label) so the
                // toolbar doesn't flatten it to a monochrome template.
                CountBubble(count: transferCandidateCount)
                    .allowsHitTesting(false)
                    .offset(x: 5, y: -6)
            }

            Button { actions.assignCategory() } label: { Label("Assign Category", systemImage: "tag") }
                .disabled(!hasSelection)
                .keyboardShortcut("k", modifiers: .command)
            Button { actions.toggleWork() } label: { Label("Work", systemImage: "briefcase") }
                .disabled(!hasSelection)
                .keyboardShortcut("w", modifiers: .command)
            Button { actions.confirm() } label: { Label("Confirm", systemImage: "checkmark") }
                .disabled(!hasSelection)
                .keyboardShortcut(.return, modifiers: .command)

            if isCategorizing { ProgressView().controlSize(.small) }

            if proposedCategoryCount > 0 {
                Button { actions.showProposedCategories() } label: {
                    Label("Proposed Categories (\(proposedCategoryCount))", systemImage: "sparkles")
                }
                .help("Review model-proposed new categories")
            }

            Menu {
                Button("Suggest Categories") { actions.suggestCategories() }
                Button("Accept Suggested") { actions.acceptStaged() }
                    .disabled(!hasStagedProposals)
            } label: {
                Label("Categorize", systemImage: "wand.and.stars")
            }
            .help("Suggest categories for uncategorized rows, or accept staged suggestions")

            Menu {
                Button("Import Statement…") { actions.showImport() }
            } label: {
                Label("Add", systemImage: "plus")
            }
        }
    }

    /// Segment title; the "To Review" segment carries a live unreviewed count.
    private func segmentLabel(_ filter: StatusFilter) -> String {
        if filter == .toReview, pendingCount > 0 { return "\(filter.label) (\(pendingCount))" }
        return filter.label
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
