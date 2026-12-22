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
