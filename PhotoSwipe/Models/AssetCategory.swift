import Foundation

/// The per-photo signals the categorize pass measures on the scan thumbnail
/// (see `LibraryIndexService`), stored as optional `AssetIndex` columns and
/// read back as this snapshot. Everything here is nil-tolerant: a row that
/// predates the pass has nils and belongs to no category.
struct CategorySignals: Sendable, Hashable {
    /// One stored Vision label. Search wants recall (Apple's high-recall gate
    /// keeps "beach" on 9 of 20 real beach photos where the precision gate
    /// kept 1), Categories wants precision. Both live in the same column, and
    /// `forCategories` marks the subset the category rules are allowed to see
    /// so widening storage cannot move a photo into a category.
    struct Label: Sendable, Hashable {
        let identifier: String
        let confidence: Float
        let forCategories: Bool
    }

    let localIdentifier: String
    /// Vision scene labels that passed either storage gate, best first.
    let labels: [Label]
    /// Fraction of the image area covered by detected text rectangles, 0…1.
    let textCoverage: Float?
    /// Laplacian-variance sharpness on the 256 px thumbnail.
    let sharpness: Float?
    /// Vision (iOS 18) judged the image a utility shot: receipt, document, etc.
    let isUtility: Bool?
    /// `VNRecognizeAnimalsRequest` found a cat or dog.
    let hasAnimal: Bool?
    /// True for `PHAssetMediaSubtype.photoScreenshot`; those have their own
    /// Browse entry and are kept out of Memes.
    let isScreenshot: Bool

    func label(_ identifier: String) -> Float? {
        labels.first { $0.identifier == identifier }?.confidence
    }

    /// Whether any of `identifiers` was reported at or above `minConfidence`.
    /// Category rules only ever see the precision-gated subset.
    func hasAny(_ identifiers: Set<String>, minConfidence: Float = 0.45) -> Bool {
        labels.contains { $0.forCategories && identifiers.contains($0.identifier) && $0.confidence >= minConfidence }
    }

    /// Best confidence among `identifiers`, over *every* stored label —
    /// the search path wants the recall the category rules deliberately skip.
    func bestConfidence(among identifiers: Set<String>) -> Float? {
        labels.filter { identifiers.contains($0.identifier) }.map(\.confidence).max()
    }

    // Hashable/Equatable by identity; the tuple array isn't Hashable itself.
    static func == (lhs: CategorySignals, rhs: CategorySignals) -> Bool {
        lhs.localIdentifier == rhs.localIdentifier
    }
    func hash(into hasher: inout Hasher) { hasher.combine(localIdentifier) }

    /// Storage form of `labels`: `identifier:confidence` pairs, comma-joined,
    /// with `:0` appended to the search-only ones. Category-eligible labels
    /// keep the original two-field spelling, so rows written before this and
    /// rows read by an older build both behave exactly as they did: the old
    /// decoder parses two fields and drops the three-field search-only ones.
    static func encode(labels: [Label]) -> String {
        labels
            .map { "\($0.identifier):\(String(format: "%.3f", $0.confidence))\($0.forCategories ? "" : ":0")" }
            .joined(separator: ",")
    }

    static func decode(labels: String?) -> [Label] {
        guard let labels, !labels.isEmpty else { return [] }
        return labels.split(separator: ",").compactMap { pair in
            let parts = pair.split(separator: ":", maxSplits: 2)
            guard parts.count >= 2, let confidence = Float(parts[1]) else { return nil }
            return Label(identifier: String(parts[0]), confidence: confidence,
                         forCategories: parts.count < 3 || parts[2] != "0")
        }
    }

    /// Vision identifiers a typed query should look for, from the taxonomy
    /// `supported` lists. Matches the whole identifier, any `_`-separated
    /// component of it, a naively de-pluralised form of either, and for a
    /// two-word query the words joined with `_` ("birthday cake" →
    /// `birthday_cake`). Queries of three words or more get nothing: they are
    /// descriptions, which is the model's job.
    /// ponytail: component matching is naive, so "dog" also matches
    /// `prairie_dog` and "cat" matches `cat_food`. The upgrade is the
    /// taxonomy's own parent/child graph rather than string parts — worth it
    /// only if the wrong-component matches show up in real use.
    static func labelIdentifiers(matching query: String, in supported: Set<String>) -> Set<String> {
        let words = query.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        guard (1...2).contains(words.count) else { return [] }
        var terms = Set(words.map(singular))
        terms.formUnion(words)
        if words.count == 2 {
            terms.insert(words.joined(separator: "_"))
            terms.insert(singular(words.joined(separator: "_")))
        }
        return supported.filter { identifier in
            terms.contains(identifier)
                || identifier.split(separator: "_").contains { terms.contains(singular(String($0))) }
        }
    }

    /// "beaches" → "beach", but "cakes" → "cake": the "es" ending only comes
    /// off when the stem is one of the sounds that needs it, otherwise a bare
    /// "s" does.
    private static func singular(_ word: String) -> String {
        if word.hasSuffix("es"), word.count > 3,
           let stem = word.dropLast(2).last, "sxzh".contains(stem) {
            return String(word.dropLast(2))
        }
        if word.hasSuffix("s"), word.count > 2 { return String(word.dropLast()) }
        return word
    }

    /// Asset identifiers carrying any of `identifiers`, with the best
    /// confidence for each, narrowed to `eligible` when a person filter is on.
    ///
    /// There is deliberately no minimum confidence here. Measured on device,
    /// correct matches for a thing in the background (trees, flowers) carry
    /// label confidences as low as 0.01-0.02, while the one known wrong match
    /// — a cat carrying `dog` — sat at 0.21. The bands are inverted, so any
    /// bar that removes the wrong one removes a large share of the right ones.
    /// Membership is Apple's high-recall filter at scan time; ordering within
    /// the section is the model score.
    static func labelMatches(
        in signals: [CategorySignals],
        identifiers: Set<String>,
        eligible: Set<String>?
    ) -> [String: Float] {
        guard !identifiers.isEmpty else { return [:] }
        var matches: [String: Float] = [:]
        for signal in signals where eligible?.contains(signal.localIdentifier) != false {
            guard let best = signal.bestConfidence(among: identifiers) else { continue }
            matches[signal.localIdentifier] = best
        }
        return matches
    }
}

/// The Browse "Categories" entries. Each is a rule over `CategorySignals`;
/// first match wins in `AssetCategory.allCases` order, so a receipt is a
/// receipt before it is a document, and a document is never a meme. The label
/// identifiers are the exact ones `VNClassifyImageRequest` reports.
enum AssetCategory: String, CaseIterable, Hashable, Identifiable {
    case receipts, documents, whiteboards, food, pets, memes

    var id: String { rawValue }

    var title: String {
        switch self {
        case .receipts: return "Receipts"
        case .documents: return "Documents"
        case .whiteboards: return "Whiteboards"
        case .food: return "Food"
        case .pets: return "Pets"
        case .memes: return "Memes"
        }
    }

    var subtitle: String {
        switch self {
        case .receipts: return "Bills, invoices, and till receipts"
        case .documents: return "Pages, letters, notes, and prints"
        case .whiteboards: return "Whiteboards and chalkboards"
        case .food: return "Meals, drinks, and desserts"
        case .pets: return "Cats and dogs"
        case .memes: return "Text-heavy images and saved screenshots"
        }
    }

    var systemImage: String {
        switch self {
        case .receipts: return "doc.text"
        case .documents: return "doc.plaintext"
        case .whiteboards: return "rectangle.and.pencil.and.ellipsis"
        case .food: return "fork.knife"
        case .pets: return "pawprint"
        case .memes: return "text.bubble"
        }
    }

    // MARK: - Rules

    private static let receiptLabels: Set<String> = ["receipt", "ticket", "credit_card"]
    private static let documentLabels: Set<String> = [
        "document", "printed_page", "newspaper", "magazine", "book", "handwriting",
        "sticky_note", "chart", "diagram", "map", "checkbook",
    ]
    private static let whiteboardLabels: Set<String> = ["whiteboard", "chalkboard", "flipchart"]
    private static let foodLabels: Set<String> = ["food", "seafood", "dessert", "frozen_dessert", "drink", "tea_drink"]
    private static let petLabels: Set<String> = ["cat", "adult_cat", "dog", "bulldog", "sheepdog"]
    private static let memeLabels: Set<String> = ["screenshot"]

    /// Whether `signals` fall into this category. Tuned toward precision: a
    /// label alone needs a clear confidence, and
    /// text coverage on its own (which fires on foliage and patterns too)
    /// never makes a document. Better to miss a few than to fill a category
    /// with wrong photos.
    func matches(_ s: CategorySignals) -> Bool {
        let text = s.textCoverage ?? 0
        switch self {
        case .receipts:
            // Only with the label: "utility + text" alone is more often a
            // document than a receipt, and documents is checked next.
            return s.hasAny(Self.receiptLabels, minConfidence: 0.4)
        case .documents:
            return s.hasAny(Self.documentLabels, minConfidence: 0.5)
                || (s.hasAny(Self.documentLabels, minConfidence: 0.3) && text >= 0.3)
                || (s.isUtility == true && text >= 0.45 && !s.isScreenshot
                    && !s.hasAny(Self.whiteboardLabels))
        case .whiteboards:
            return s.hasAny(Self.whiteboardLabels, minConfidence: 0.5)
        case .food:
            return s.hasAny(Self.foodLabels, minConfidence: 0.55)
        case .pets:
            return s.hasAnimal == true || s.hasAny(Self.petLabels, minConfidence: 0.6)
        case .memes:
            guard !s.isScreenshot else { return false }
            return s.hasAny(Self.memeLabels, minConfidence: 0.5)
                || (text >= 0.45 && s.isUtility != false)
        }
    }

    /// The first matching category in declaration order, or nil.
    static func primary(for s: CategorySignals) -> AssetCategory? {
        allCases.first { $0.matches(s) }
    }
}
