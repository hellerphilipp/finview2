import Foundation
import SwiftData

enum Persistence {
    /// The full model schema for the app.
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

    /// Build the app's model container.
    ///
    /// Runs against a local on-disk (or in-memory) store. CloudKit sync is
    /// intentionally *not* enabled here: it requires an iCloud entitlement +
    /// a signing team. To enable it later, add the entitlement and pass
    /// `cloudKitDatabase: .automatic` to the `ModelConfiguration` below — the
    /// model is already designed to satisfy CloudKit's constraints.
    static func makeContainer(inMemory: Bool = false) -> ModelContainer {
        let config: ModelConfiguration
        if inMemory {
            config = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        } else {
            migrateLegacyStoreIfNeeded()
            config = ModelConfiguration(schema: schema, url: storeURL)
        }
        do {
            return try ModelContainer(for: schema, configurations: [config])
        } catch {
            fatalError("Failed to create ModelContainer: \(error)")
        }
    }

    /// The app's on-disk store, pinned to an explicit, app-namespaced path.
    ///
    /// SwiftData's default location for a non-sandboxed app is the generic,
    /// un-namespaced `~/Library/Application Support/default.store`, which isn't
    /// tied to the bundle id — so it shifts when the app's identity/sandbox/
    /// config changes and can even collide with other non-sandboxed SwiftData
    /// apps. Pinning our own path keeps the store stable across those changes.
    static let storeURL: URL = {
        let dir = URL.applicationSupportDirectory.appending(path: "Tally", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appending(path: "Tally.store", directoryHint: .notDirectory)
    }()

    /// One-time migration: if we have no store at the pinned path yet but the
    /// legacy `default.store` exists, move it (plus its `-wal`/`-shm` sidecars)
    /// into the new location so existing data survives the path change.
    private static func migrateLegacyStoreIfNeeded() {
        let fm = FileManager.default
        guard !fm.fileExists(atPath: storeURL.path) else { return }
        let legacy = URL.applicationSupportDirectory.appending(path: "default.store", directoryHint: .notDirectory)
        guard fm.fileExists(atPath: legacy.path) else { return }
        for suffix in ["", "-wal", "-shm"] {
            let from = URL(fileURLWithPath: legacy.path + suffix)
            let to = URL(fileURLWithPath: storeURL.path + suffix)
            guard fm.fileExists(atPath: from.path) else { continue }
            try? fm.moveItem(at: from, to: to)
        }
    }
}
