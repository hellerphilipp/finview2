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
