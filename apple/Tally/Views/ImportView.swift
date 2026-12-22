import SwiftUI
import SwiftData
import UniformTypeIdentifiers
import ImportKit

struct ImportView: View {
    @Environment(\.modelContext) private var context
    @Query(sort: \Account.name) private var accounts: [Account]

    /// Account to pre-select (e.g. the one selected in the sidebar).
    let preselectedAccountID: UUID?
    /// A CSV to load immediately (e.g. one dropped onto the ledger).
    let initialFileURL: URL?

    init(preselectedAccountID: UUID? = nil, initialFileURL: URL? = nil) {
        self.preselectedAccountID = preselectedAccountID
        self.initialFileURL = initialFileURL
    }

    @State private var selectedAccountID: PersistentIdentifier?
    @State private var showingFileImporter = false
    @State private var fileName = ""
    /// The CSV text of the chosen file, kept so changing the account re-previews
    /// without re-reading (its security scope may already be gone).
    @State private var loadedCSV: String?
    @State private var didLoadInitial = false
    @State private var previewRows: [PreviewRow] = []
    @State private var classification: ImportService.PreviewResult?
    @State private var errorMessage: String?
    @State private var successMessage: String?
    @State private var isCategorizing = false

    private var selectedAccount: Account? {
        accounts.first { $0.persistentModelID == selectedAccountID }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            controls
            Divider()
            content
        }
        .navigationTitle("Import")
        .fileImporter(isPresented: $showingFileImporter,
                      allowedContentTypes: [.commaSeparatedText, .plainText, .text],
                      allowsMultipleSelection: false,
                      onCompletion: handleFile)
        .onAppear {
            if selectedAccountID == nil {
                let preselected = accounts.first { $0.id == preselectedAccountID }
                selectedAccountID = preselected?.persistentModelID ?? accounts.first?.persistentModelID
            }
            if let url = initialFileURL, !didLoadInitial {
                didLoadInitial = true
                loadURL(url)
            }
        }
        // Changing the account re-runs the preview against the loaded CSV.
        .onChange(of: selectedAccountID) { if loadedCSV != nil { repreview() } }
    }

    // MARK: Controls

    private var controls: some View {
        HStack(spacing: 12) {
            Picker("Account", selection: $selectedAccountID) {
                Text("Select…").tag(Optional<PersistentIdentifier>.none)
                ForEach(accounts) { Text($0.name).tag(Optional($0.persistentModelID)) }
            }
            .frame(maxWidth: 260)

            Button {
                showingFileImporter = true
            } label: {
                Label("Choose CSV…", systemImage: "doc.badge.plus")
            }
            .disabled(selectedAccount?.importProfile == nil)

            if !fileName.isEmpty {
                Text(fileName).font(.callout).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()

            if let c = classification, !previewRows.isEmpty {
                Button {
                    commit()
                } label: {
                    Label("Import \(c.newCount) New", systemImage: "square.and.arrow.down")
                }
                .buttonStyle(.borderedProminent)
                .disabled(c.newCount == 0)
                .keyboardShortcut(.return, modifiers: .command)
            }

            if isCategorizing {
                ProgressView().controlSize(.small)
                Text("Categorizing…").font(.callout).foregroundStyle(.secondary)
            }
        }
        .padding(12)
    }

    // MARK: Content

    @ViewBuilder
    private var content: some View {
        if let selectedAccount, selectedAccount.importProfile == nil {
            notice("This account has no import profile. Assign one in Accounts.",
                   systemImage: "exclamationmark.triangle", tint: .orange)
        } else if let errorMessage {
            notice(errorMessage, systemImage: "xmark.octagon", tint: .red)
        } else if let successMessage, previewRows.isEmpty {
            notice(successMessage, systemImage: "checkmark.circle", tint: .green)
        } else if previewRows.isEmpty {
            notice("Choose a CSV statement to preview transactions before importing.",
                   systemImage: "square.and.arrow.down")
        } else {
            previewTable
        }
    }

    private var previewTable: some View {
        let currency = selectedAccount?.currencyCode ?? ""
        return VStack(alignment: .leading, spacing: 0) {
            if let c = classification {
                HStack(spacing: 16) {
                    Text("\(c.rows.count) rows").bold()
                    Label("\(c.newCount) new", systemImage: "plus.circle").foregroundStyle(.green)
                    if c.duplicateCount > 0 {
                        Label("\(c.duplicateCount) already imported", systemImage: "arrow.triangle.2.circlepath")
                            .foregroundStyle(.secondary)
                    }
                }
                .font(.callout)
                .padding(.horizontal, 12).padding(.vertical, 8)
            }
            Table(previewRows) {
                TableColumn("Date") { Text(DateText.string($0.row.date)) }
                TableColumn("Description") { Text($0.row.description) }
                TableColumn("Amount") { r in
                    Text(Money.string(r.row.amount, currency: currency))
                        .foregroundStyle(r.row.amount < 0 ? Color.primary : Color.green)
                        .monospacedDigit()
                }
                TableColumn("Original") { r in
                    if r.row.originalCurrency != currency && !r.row.originalCurrency.isEmpty {
                        Text(Money.string(r.row.originalAmount, currency: r.row.originalCurrency))
                            .foregroundStyle(.secondary).monospacedDigit()
                    } else {
                        Text("—").foregroundStyle(.tertiary)
                    }
                }
                TableColumn("Status") { r in
                    r.isDuplicate
                        ? Text("Duplicate").foregroundStyle(.secondary)
                        : Text("New").foregroundStyle(.green)
                }
            }
        }
    }

    private func notice(_ text: String, systemImage: String, tint: Color = .secondary) -> some View {
        ContentUnavailableView {
            Label(text, systemImage: systemImage)
        }
        .foregroundStyle(tint == .secondary ? .secondary : tint)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: Actions

    private func handleFile(_ result: Result<[URL], Error>) {
        guard let url = try? result.get().first else { return }
        loadURL(url)
    }

    /// Read a CSV file once (caching its text) and preview it.
    private func loadURL(_ url: URL) {
        let needsScope = url.startAccessingSecurityScopedResource()
        defer { if needsScope { url.stopAccessingSecurityScopedResource() } }
        do {
            loadedCSV = try String(contentsOf: url, encoding: .utf8)
            fileName = url.lastPathComponent
            repreview()
        } catch {
            errorMessage = "Could not read \(url.lastPathComponent): \(error.localizedDescription)"
            previewRows = []
            classification = nil
        }
    }

    /// Re-run the preview for the cached CSV against the selected account.
    private func repreview() {
        errorMessage = nil
        successMessage = nil
        guard let text = loadedCSV else { return }
        guard let account = selectedAccount, let profile = account.importProfile else {
            previewRows = []
            classification = nil
            errorMessage = "Select an account with an import profile to preview \(fileName)."
            return
        }
        do {
            let rows = try ImportService.preview(csvText: text, profileYAML: profile.specYAML)
            let existing = existingFingerprints(for: account)
            previewRows = rows.map { row in
                PreviewRow(row: row,
                           isDuplicate: existing.contains(ImportService.fingerprint(accountID: account.id, row: row)))
            }
            classification = ImportService.classify(rows: rows, account: account, in: context)
        } catch {
            errorMessage = "Could not import: \(error.localizedDescription)"
            previewRows = []
            classification = nil
        }
    }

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
                    if outcome.newCategories > 0 {
                        parts.append("\(outcome.newCategories) new-category suggestion\(outcome.newCategories == 1 ? "" : "s") to review.")
                    }
                    if let note = ClassifierFactory.status.message { parts.append(note) }
                    successMessage = parts.joined(separator: " ")
                } catch {
                    successMessage = "Imported \(imported). Auto-categorize skipped: \(error.localizedDescription)"
                }
            }
        } catch {
            errorMessage = "Import failed: \(error.localizedDescription)"
        }
    }

    private func existingFingerprints(for account: Account) -> Set<String> {
        let all = (try? context.fetch(FetchDescriptor<Transaction>())) ?? []
        let id = account.id
        return Set(all.filter { $0.account?.id == id }.map(\.fingerprint))
    }
}

struct PreviewRow: Identifiable {
    let id = UUID()
    let row: NormalizedRow
    var isDuplicate: Bool
}
