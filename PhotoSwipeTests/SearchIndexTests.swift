import XCTest
@testable import PhotoSwipe

final class SearchIndexTests: XCTestCase {
    func testResultIdentityIncludesAssetAndScore() {
        XCTAssertEqual(SearchResult(assetID: "a", score: 0.8), SearchResult(assetID: "a", score: 0.8))
        XCTAssertNotEqual(SearchResult(assetID: "a", score: 0.8), SearchResult(assetID: "b", score: 0.8))
    }

    func testRankingUsesCutoffThenDeterministicIdentifierTieBreak() {
        // All three survivors sit inside the top-score margin, so this is only
        // about the floor and the tie-break.
        let results = SearchIndex.rank(
            identifiers: ["z", "b", "a", "discard"],
            scores: [0.88, 0.9, 0.9, 0.19],
            cutoff: 0.20
        )
        XCTAssertEqual(results.map(\.assetID), ["a", "b", "z"])
    }

    func testPeopleEligibilityAppliesBeforeTheLimit() {
        let ids = (0..<201).map { "asset-\($0)" }
        let scores = (0..<201).map { 1 - Float($0) / 1_000 }
        let results = SearchIndex.rank(
            identifiers: ids,
            scores: scores,
            eligibleIdentifiers: ["asset-200"],
            cutoff: 0.15
        )
        XCTAssertEqual(results.map(\.assetID), ["asset-200"])
    }

    func testMarginAndAbsoluteFloorEachCutTheTail() {
        // A strong hit at 0.34 puts the margin floor at 0.28, so the tail
        // below that goes even though it clears the absolute floor.
        let margin = SearchIndex.rank(
            identifiers: ["hit", "close", "tail"],
            scores: [0.34, 0.29, 0.275],
            cutoff: 0.27
        )
        XCTAssertEqual(margin.map(\.assetID), ["hit", "close"])

        // A weaker top puts the margin floor at 0.24, under the absolute
        // floor, which then does the cutting instead.
        let absolute = SearchIndex.rank(
            identifiers: ["hit", "under"],
            scores: [0.30, 0.25],
            cutoff: 0.27
        )
        XCTAssertEqual(absolute.map(\.assetID), ["hit"])
    }

    func testBaselineSubtractionDemotesGenericallyHighRows() {
        // The first row scores higher against the query but also scores high
        // against the neutral prompt — it is photogenic, not relevant.
        let adjusted = SearchIndex.adjusted(scores: [0.34, 0.31], baseline: [0.30, 0.10])

        XCTAssertLessThan(adjusted[0], adjusted[1])
        // Re-adding the library mean keeps the raw scale: a row whose baseline
        // is exactly average comes out at its raw score.
        let average = SearchIndex.adjusted(scores: [0.34, 0.31], baseline: [0.2, 0.2])
        XCTAssertEqual(average[0], 0.34, accuracy: 1e-6)
        XCTAssertEqual(average[1], 0.31, accuracy: 1e-6)
        XCTAssertEqual(SearchIndex.adjusted(scores: [0.34, 0.31], baseline: nil), [0.34, 0.31])
    }

    // MARK: - Stored Vision labels

    func testLooseLabelsDoNotReachTheCategoryRules() {
        // "cat" at 0.9 would put this in Pets, but it only passed the wider
        // search gate, so the rules must not see it.
        let searchOnly = CategorySignals.decode(labels: "cat:0.900:0")
        XCTAssertEqual(searchOnly.first?.confidence, 0.9)
        XCTAssertFalse(AssetCategory.pets.matches(Self.signals("a", stored: "cat:0.900:0")))
        XCTAssertTrue(AssetCategory.pets.matches(Self.signals("a", stored: "cat:0.900")))
        // The search path still sees it.
        XCTAssertEqual(Self.signals("a", stored: "cat:0.900:0").bestConfidence(among: ["cat"]), 0.9)
    }

    func testDecoderAcceptsTheOldTwoFieldForm() {
        let old = CategorySignals.decode(labels: "beach:0.700,outdoor:0.500")

        XCTAssertEqual(old.map(\.identifier), ["beach", "outdoor"])
        XCTAssertTrue(old.allSatisfy(\.forCategories), "rows written before the split stay category-eligible")
        XCTAssertEqual(CategorySignals.decode(labels: nil).count, 0)
        XCTAssertEqual(CategorySignals.decode(labels: "malformed,beach:0.7").map(\.identifier), ["beach"])
        // Round trip.
        let encoded = CategorySignals.encode(labels: [
            CategorySignals.Label(identifier: "beach", confidence: 0.7, forCategories: true),
            CategorySignals.Label(identifier: "sand_beach", confidence: 0.6, forCategories: false),
        ])
        XCTAssertEqual(encoded, "beach:0.700,sand_beach:0.600:0")
        XCTAssertEqual(CategorySignals.decode(labels: encoded).map(\.forCategories), [true, false])
    }

    private static func signals(_ id: String, labels: [(String, Float)] = [],
                                stored: String? = nil) -> CategorySignals {
        CategorySignals(
            localIdentifier: id,
            labels: stored.map { CategorySignals.decode(labels: $0) }
                ?? labels.map { CategorySignals.Label(identifier: $0.0, confidence: $0.1, forCategories: true) },
            textCoverage: nil, sharpness: nil, isUtility: nil, hasAnimal: nil, isScreenshot: false
        )
    }
}
