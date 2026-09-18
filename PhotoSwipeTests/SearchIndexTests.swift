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
}
