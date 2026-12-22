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
                    .keyboardShortcut(.defaultAction)
            }
            .padding(12)
            Divider()
            if proposals.isEmpty {
                ContentUnavailableView("No proposed categories", systemImage: "sparkles",
                                       description: Text("When the model suggests a category that doesn't exist yet, it shows up here for your approval."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(proposals) { proposal in
                    ProposedCategoryRow(proposal: proposal, topLevel: categories.filter { $0.parent == nil })
                }
            }
        }
        .frame(width: 540, height: 480)
    }
}

private struct ProposedCategoryRow: View {
    @Environment(\.modelContext) private var context
    @Bindable var proposal: ProposedCategory
    let topLevel: [SpendingCategory]
    @State private var editing = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: "sparkles").foregroundStyle(.tint)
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
                Button(editing ? "Done Editing" : "Create & Edit…") { editing.toggle() }
                Spacer()
                Button(role: .destructive) {
                    ClassificationService.rejectProposedCategory(proposal, in: context)
                } label: { Text("Reject") }
            }
        }
        .padding(.vertical, 4)
    }
}
