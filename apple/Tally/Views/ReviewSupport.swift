import SwiftUI
import AppKit
import SwiftData

/// Actions the Transaction menu-bar commands operate on. Published to the
/// scene via `focusedSceneValue` so menu items + shortcuts work app-wide.
@MainActor
final class ReviewActions: ObservableObject {
    var confirm: () -> Void = {}
    var toggleWork: () -> Void = {}
    var assignCategory: () -> Void = {}
    var acceptSuggestion: () -> Void = {}
    var hasSelection: Bool = false

    // Ledger-only callbacks. Routed through this stable object (rather than
    // closures passed per row / per toolbar item) so cells and the toolbar keep
    // Equatable inputs and SwiftUI can skip re-rendering them.
    /// Set (or, with nil, clear) one row's category from its inline picker.
    var setCategory: (UUID, SpendingCategory?) -> Void = { _, _ in }
    var toggleWorkFor: (UUID) -> Void = { _ in }
    var selectedTransactions: () -> [Transaction] = { [] }
    /// CSV for one row (drag-out payload).
    var csv: (UUID) -> String = { _ in "" }
    var suggestCategories: () -> Void = {}
    var acceptStaged: () -> Void = {}
    var showProposedCategories: () -> Void = {}
    var showImport: () -> Void = {}
    var linkTransfer: () -> Void = {}
    var linkRefund: () -> Void = {}
    var unlink: () -> Void = {}
}

struct ReviewFocusKey: FocusedValueKey {
    typealias Value = ReviewActions
}
extension FocusedValues {
    var reviewActions: ReviewActions? {
        get { self[ReviewFocusKey.self] }
        set { self[ReviewFocusKey.self] = newValue }
    }
}

// MARK: - Category menu (precomputed category tree for the inline pickers)

/// The category tree flattened into plain values once per category change, so
/// each row's picker doesn't re-filter (and Observation-track) every
/// `SpendingCategory` on every render — that was O(categories²) model reads per
/// visible row per update. Equatable so unchanged rows can skip re-rendering.
struct CategoryMenu: Equatable {
    struct Item: Equatable, Identifiable {
        let id: UUID
        let name: String
        let symbolName: String
        let category: SpendingCategory
        static func == (a: Item, b: Item) -> Bool {
            a.id == b.id && a.name == b.name && a.symbolName == b.symbolName
        }
    }
    struct Group: Equatable, Identifiable {
        let parent: Item
        let children: [Item]
        var id: UUID { parent.id }
    }
    let groups: [Group]

    static var empty: CategoryMenu { CategoryMenu(groups: []) }

    /// `categories` in display order (e.g. by `sortOrder`).
    init(categories: [SpendingCategory]) {
        func item(_ c: SpendingCategory) -> Item {
            Item(id: c.id, name: c.name, symbolName: c.symbolName, category: c)
        }
        var childrenByParent: [UUID: [Item]] = [:]
        var topLevel: [SpendingCategory] = []
        for c in categories {
            if let p = c.parent { childrenByParent[p.id, default: []].append(item(c)) }
            else { topLevel.append(c) }
        }
        groups = topLevel.map { Group(parent: item($0), children: childrenByParent[$0.id] ?? []) }
    }

    private init(groups: [Group]) { self.groups = groups }
}

// MARK: - Category cell (inline category picker per row)

/// What a row's category cell shows, as plain values.
enum CategoryCellLabel: Equatable {
    case assigned(path: String, symbol: String, colorHex: String)
    case proposed(String)
    case proposedNew(String)
    case suggested(String)
    case none
}

/// Inline category picker for one ledger row. Built from plain values only (no
/// live model reads), and Equatable so unchanged rows skip re-rendering.
struct CategoryCell: View, @MainActor Equatable {
    let rowID: UUID
    let label: CategoryCellLabel
    let currentID: UUID?
    let menu: CategoryMenu
    /// Stable callback holder; applies the pick to the model.
    let actions: ReviewActions

    static func == (a: CategoryCell, b: CategoryCell) -> Bool {
        a.rowID == b.rowID && a.label == b.label && a.currentID == b.currentID
            && a.actions === b.actions && a.menu == b.menu
    }

    /// A plain SwiftUI label that pops up a native menu on click. Deliberately
    /// *not* a SwiftUI `Menu`: on macOS that's an `NSPopUpButton` hosted in
    /// every row, and creating + Auto-Layout-sizing one per inserted row made
    /// filtering/sorting the ledger take hundreds of milliseconds. The NSMenu
    /// here is built only when the user actually clicks.
    var body: some View {
        Button(action: showMenu) {
            HStack(spacing: 4) {
                labelView
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 0)
                Image(systemName: "chevron.down")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Choose a category")
    }

    private func showMenu() {
        let popup = CategoryPopupMenu()
        for group in menu.groups {
            popup.add(group.parent.name, symbol: group.parent.symbolName, indent: 0,
                      checked: currentID == group.parent.id) { assign(group.parent.category) }
            for child in group.children {
                popup.add(child.name, symbol: nil, indent: 1,
                          checked: currentID == child.id) { assign(child.category) }
            }
        }
        if currentID != nil {
            popup.menu.addItem(.separator())
            popup.add("Clear", symbol: nil, indent: 0, checked: false) { assign(nil) }
        }
        popup.show()
    }

    @ViewBuilder
    private var labelView: some View {
        switch label {
        case let .assigned(path, symbol, colorHex):
            Label(path, systemImage: symbol).foregroundStyle(Color(hex: colorHex))
        case .proposed(let name):
            Label("\(name)?", systemImage: "sparkles").foregroundStyle(.secondary)
        case .proposedNew(let name):
            Label("\(name)? (new)", systemImage: "sparkles").foregroundStyle(.secondary)
        case .suggested(let name):
            Label("\(name)?", systemImage: "wand.and.stars").foregroundStyle(.secondary)
        case .none:
            Text("Assign…").foregroundStyle(.tertiary)
        }
    }

    private func assign(_ category: SpendingCategory?) {
        actions.setCategory(rowID, category)
    }
}

/// Builds an `NSMenu` of closure-backed items and pops it up at the mouse.
/// `show()` runs the menu's tracking loop synchronously, so the items' handlers
/// (owned by this object) stay alive for the menu's whole lifetime.
@MainActor
private final class CategoryPopupMenu: NSObject {
    let menu = NSMenu()
    private var handlers: [() -> Void] = []

    func add(_ title: String, symbol: String?, indent: Int, checked: Bool,
             action: @escaping () -> Void) {
        let item = NSMenuItem(title: title, action: #selector(fire(_:)), keyEquivalent: "")
        item.target = self
        item.tag = handlers.count
        item.indentationLevel = indent
        item.state = checked ? .on : .off
        if let symbol { item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) }
        handlers.append(action)
        menu.addItem(item)
    }

    @objc private func fire(_ sender: NSMenuItem) { handlers[sender.tag]() }

    func show() {
        menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
    }
}

// MARK: - Category quick palette (⌘K)

struct CategoryPalette: View {
    @Environment(\.dismiss) private var dismiss
    let categories: [SpendingCategory]
    let onPick: (SpendingCategory) -> Void

    @State private var query = ""

    var body: some View {
        VStack(spacing: 0) {
            TextField("Search categories…", text: $query)
                .textFieldStyle(.roundedBorder)
                .padding(12)
            Divider()
            List(filtered) { category in
                Button {
                    onPick(category); dismiss()
                } label: {
                    Label(category.displayPath, systemImage: category.symbolName)
                        .foregroundStyle(Color(hex: category.colorHex))
                }
                .buttonStyle(.plain)
            }
        }
        .frame(width: 360, height: 420)
    }

    private var filtered: [SpendingCategory] {
        let sorted = categories.sorted { $0.displayPath < $1.displayPath }
        guard !query.isEmpty else { return sorted }
        return sorted.filter { $0.displayPath.localizedCaseInsensitiveContains(query) }
    }
}
