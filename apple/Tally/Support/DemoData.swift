import Foundation
import SwiftData

/// Seeds representative multi-account example data. Used both for UI
/// verification screenshots (`TALLY_UITEST=1`) and for the in-app
/// "Load Sample Data" command. All accounts are prefixed "Sample " so they're
/// easy to spot and remove; safe to call repeatedly (no-ops if already loaded).
enum DemoData {
    static let samplePrefix = "Sample "

    @MainActor
    static func isLoaded(_ ctx: ModelContext) -> Bool {
        let accounts = (try? ctx.fetch(FetchDescriptor<Account>())) ?? []
        return accounts.contains { $0.name.hasPrefix(samplePrefix) }
    }

    /// Remove all sample accounts (cascades to their transactions/batches).
    @MainActor
    static func removeSamples(_ ctx: ModelContext) {
        let accounts = (try? ctx.fetch(FetchDescriptor<Account>())) ?? []
        for account in accounts where account.name.hasPrefix(samplePrefix) {
            ctx.delete(account)
        }
        try? ctx.save()
    }

    @MainActor
    static func seed(_ ctx: ModelContext) {
        Seeder.seedIfNeeded(ctx)
        guard !isLoaded(ctx) else { return }   // already loaded
        let cats = (try? ctx.fetch(FetchDescriptor<SpendingCategory>())) ?? []
        func cat(_ name: String) -> SpendingCategory? { cats.first { $0.name == name } }

        let current = Account(name: "Sample Current", institution: "PostFinance", currencyCode: "CHF", colorHex: "#4C8BF5")
        let savings = Account(name: "Sample Savings", institution: "PostFinance", currencyCode: "CHF", colorHex: "#34C759")
        let amex = Account(name: "Sample AMEX", institution: "Swisscard", currencyCode: "CHF", colorHex: "#FF9500")
        let expenses = Account(name: "Sample Expenses", institution: "Work", currencyCode: "CHF", colorHex: "#AF52DE")
        expenses.isExpenseAccount = true
        [current, savings, amex, expenses].forEach { ctx.insert($0) }

        func add(_ acc: Account, _ desc: String, _ amount: String, daysAgo: Int,
                 category: SpendingCategory? = nil, status: TransactionStatus = .confirmed,
                 work: Bool = false, origCurrency: String = "CHF", origAmount: String? = nil) {
            let date = Calendar.current.date(byAdding: .day, value: -daysAgo, to: .now)!
            let tx = Transaction(date: date, descriptionText: desc, rawDescription: desc,
                                 amount: Decimal(string: amount)!,
                                 originalAmount: Decimal(string: origAmount ?? amount)!,
                                 originalCurrency: origCurrency, status: status)
            tx.account = acc
            tx.category = category
            tx.isWorkExpense = work
            tx.importedAt = date
            ctx.insert(tx)
        }

        // A cross-account transfer (pending + ungrouped → shows as a suggested match).
        add(current, "Transfer to Savings (Savings)", "-2000.00", daysAgo: 8, status: .pending)
        add(savings, "Transfer from Current (Current)", "2000.00", daysAgo: 8, status: .pending)

        // Everyday spending across a few months, categorized.
        add(current, "COOP Zurich (COOP Store)", "-42.50", daysAgo: 5, category: cat("Supermarket"))
        add(current, "Migros Bahnhof (Migros)", "-23.90", daysAgo: 20, category: cat("Supermarket"))
        add(amex, "Dinner (Kle Restaurant)", "-88.00", daysAgo: 12, category: cat("Restaurants"))
        add(amex, "Starbucks NYC (Starbucks)", "-8.30", daysAgo: 40, category: cat("Coffee"), origCurrency: "USD", origAmount: "-9.10")
        add(current, "SBB Mobile (SBB)", "-12.40", daysAgo: 33, category: cat("Public Transit"))
        add(current, "Rent October (Immobilien AG)", "-1850.00", daysAgo: 27, category: cat("Rent"))
        add(amex, "Amazon.de (Amazon)", "-64.00", daysAgo: 55, category: cat("Electronics"), origCurrency: "EUR", origAmount: "-59.90")

        // A monthly subscription → recurring detection.
        for i in 0..<4 {
            add(amex, "Netflix.com (Netflix)", "-19.90", daysAgo: 10 + i * 30, category: cat("Streaming"))
        }

        // Work expenses: two paid on cards and tagged work. One was posted to
        // the expense account (matched); two were not (missing / unclaimed).
        add(amex, "Team dinner (Kle Restaurant)", "-88.00", daysAgo: 12, category: cat("Restaurants"), work: true)
        add(expenses, "Team dinner reimbursement", "88.00", daysAgo: 6)     // posted line item → matches
        add(amex, "Client lunch (Bistro Central)", "-45.00", daysAgo: 9, category: cat("Restaurants"), work: true)   // not expensed
        add(current, "Taxi to client (Uber)", "-32.50", daysAgo: 7, category: cat("Taxi"), work: true)               // not expensed

        // A partially-refunded online order: a −250 charge and a later +50 refund
        // on the same card, ready to select-and-"Link as Refund" (nets to 200).
        add(amex, "Zalando order (Zalando)", "-250.00", daysAgo: 22, category: cat("Clothing"))
        add(amex, "Zalando refund (Zalando)", "50.00", daysAgo: 8, category: cat("Clothing"))

        // A couple pending, uncategorized items to review.
        add(amex, "Denner (Denner)", "-31.20", daysAgo: 2, status: .pending)
        add(current, "Apotheke (Amavita)", "-18.60", daysAgo: 3, status: .pending)

        try? ctx.save()
        seedProposals(ctx, cat: cat)
    }

    /// Stage a few classification proposals so the review UI has something to
    /// show in screenshots: one existing-category suggestion, plus one proposed
    /// new category ("Pet Supplies") aggregating two pet-shop transactions.
    @MainActor
    private static func seedProposals(_ ctx: ModelContext, cat: (String) -> SpendingCategory?) {
        let amex = (try? ctx.fetch(FetchDescriptor<Account>()))?.first { $0.name == "Sample AMEX" }
        func pending(_ acc: Account?, _ desc: String, _ amount: String, daysAgo: Int) -> Transaction {
            let date = Calendar.current.date(byAdding: .day, value: -daysAgo, to: .now)!
            let tx = Transaction(date: date, descriptionText: desc, rawDescription: desc,
                                 amount: Decimal(string: amount)!, originalAmount: Decimal(string: amount)!,
                                 originalCurrency: "CHF", status: .pending)
            tx.account = acc; tx.importedAt = date
            ctx.insert(tx)
            return tx
        }

        // Existing-category proposal (model is confident it's Dining › Restaurants).
        let bistro = pending(amex, "Lunch (Osteria Nuova)", "-28.00", daysAgo: 1)
        if let restaurants = cat("Restaurants") {
            bistro.proposedCategory = restaurants
            bistro.proposalConfidence = 0.86
            bistro.proposalSource = .model
        }

        // Proposed NEW category aggregating two pet-shop charges.
        let proposed = ProposedCategory(name: "Pet Supplies", kind: .spending,
                                        proposedParent: cat("Shopping"), confidence: 0.74)
        ctx.insert(proposed)
        for (desc, amt, d) in [("Qualipet (Qualipet)", "-54.90", 4), ("Fressnapf (Fressnapf)", "-22.30", 6)] {
            let tx = pending(amex, desc, amt, daysAgo: d)
            tx.proposedNewCategory = proposed
            tx.proposalSource = .newCategory
            tx.proposalConfidence = 0.74
        }

        try? ctx.save()
    }
}
