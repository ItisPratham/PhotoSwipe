import SwiftData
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

    // MARK: - Vision label path

    /// A small stand-in taxonomy; the real one is 1303 identifiers.
    private let taxonomy: Set<String> = [
        "beach", "sand_beach", "outdoor", "cake", "birthday_cake", "dog", "prairie_dog",
        "wedding", "flower", "cat_food",
    ]

    func testQueryMapsToLabelIdentifiers() {
        let match = { CategorySignals.labelIdentifiers(matching: $0, in: self.taxonomy) }
        // Exact, and any `_`-separated component of a compound identifier.
        XCTAssertEqual(match("beach"), ["beach", "sand_beach"])
        // Naive plural, both directions of the component rule.
        XCTAssertEqual(match("beaches"), ["beach", "sand_beach"])
        XCTAssertEqual(match("Cakes"), ["cake", "birthday_cake"])
        // Two words also try the joined identifier.
        XCTAssertEqual(match("birthday cake"), ["birthday_cake", "cake"])
        XCTAssertEqual(match("ocean"), [])
        // Three words or more are a description, which is the model's job.
        XCTAssertEqual(match("dog on the beach"), [])
        XCTAssertEqual(match("   "), [])
        // ponytail's known ceiling, asserted so it is a decision and not a
        // surprise: a bare component matches its compounds too.
        XCTAssertEqual(match("dog"), ["dog", "prairie_dog"])
    }

    func testLabelMatchesCollectBestConfidenceAndRespectThePersonFilter() {
        let signals = [
            Self.signals("a", labels: [("beach", 0.4), ("sand_beach", 0.8)]),
            Self.signals("b", labels: [("beach", 0.6)]),
            Self.signals("c", labels: [("outdoor", 0.9)]),
        ]
        let identifiers: Set<String> = ["beach", "sand_beach"]

        XCTAssertEqual(CategorySignals.labelMatches(in: signals, identifiers: identifiers, eligible: nil),
                       ["a": 0.8, "b": 0.6])
        XCTAssertEqual(CategorySignals.labelMatches(in: signals, identifiers: identifiers, eligible: ["b", "c"]),
                       ["b": 0.6])
        XCTAssertEqual(CategorySignals.labelMatches(in: signals, identifiers: [], eligible: nil), [:])
    }

    func testLabelPassKeepsEveryRowRegardlessOfFloorAndMargin() {
        // Inside a label-restricted set the labels have already vouched for
        // the rows, so neither the absolute floor nor the margin may drop
        // them — 0.02 here stands in for a correct background-object match.
        let results = SearchIndex.rank(
            identifiers: ["a", "b", "c"],
            scores: [0.31, 0.12, 0.02],
            cutoff: -.greatestFiniteMagnitude,
            applyMargin: false
        )

        XCTAssertEqual(results.map(\.assetID), ["a", "b", "c"])
    }

    func testMergePutsLabelMatchesFirstAndDeduplicates() {
        let label = [SearchResult(assetID: "a", score: 0.12), SearchResult(assetID: "b", score: 0.09)]
        let model = [SearchResult(assetID: "c", score: 0.40), SearchResult(assetID: "a", score: 0.12)]

        let merged = SearchIndex.merge(labelMatches: label, modelMatches: model)

        // Label matches lead even though "c" scores far higher, and "a" is
        // not repeated in the model section.
        XCTAssertEqual(merged.map(\.assetID), ["a", "b", "c"])
        XCTAssertEqual(SearchIndex.merge(labelMatches: label, modelMatches: model, limit: 2).map(\.assetID),
                       ["a", "b"])
        XCTAssertEqual(SearchIndex.merge(labelMatches: [], modelMatches: model).map(\.assetID), ["c", "a"])
    }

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

    // MARK: - The labels→assets index

    /// The postings index has to answer exactly what the fetch-and-decode path
    /// it replaced answered, including rows written in the old two-field form
    /// and rows whose only match is a search-only `:0` label.
    func testLabelIndexAnswersWhatDecodeAndSelectDid() async throws {
        let store = try Self.makeLabelledStore(rows: [
            ("a", "beach:0.700,outdoor:0.500"),          // old two-field form
            ("b", "sand_beach:0.900:0,cat:0.200"),       // search-only match
            ("c", "outdoor:0.400"),                      // no match at all
            ("d", "beach:0.100:0,sand_beach:0.300:0"),   // best of two matches
        ])
        let index = SearchIndex()
        let identifiers: Set<String> = ["beach", "sand_beach"]
        let signals = try await store.categorySignals(screenshotIDs: [])

        let all = try await index.labelMatches(identifiers: identifiers, eligible: nil,
                                               store: store, libraryVersion: 1)
        XCTAssertEqual(all.matches, ["a": 0.7, "b": 0.9, "d": 0.3])
        XCTAssertEqual(all.matches,
                       CategorySignals.labelMatches(in: signals, identifiers: identifiers, eligible: nil))
        XCTAssertEqual(all.rowsWithLabels, 4)

        // A person filter narrows it the same way, and an unmapped query still
        // costs nothing.
        let filtered = try await index.labelMatches(identifiers: identifiers, eligible: ["b", "c"],
                                                    store: store, libraryVersion: 1)
        XCTAssertEqual(filtered.matches,
                       CategorySignals.labelMatches(in: signals, identifiers: identifiers,
                                                    eligible: ["b", "c"]))
        let none = try await index.labelMatches(identifiers: [], eligible: nil,
                                                store: store, libraryVersion: 1)
        XCTAssertEqual(none.matches, [:])
    }

    /// The one-off label rescan writes in batches, so a partial index is
    /// legitimate — it has to converge without an app restart.
    func testLabelIndexRefreshesAfterLabelsChange() async throws {
        let store = try Self.makeLabelledStore(rows: [("a", "beach:0.700"), ("b", nil)])
        let index = SearchIndex()
        let before = try await index.labelMatches(identifiers: ["beach"], eligible: nil,
                                                 store: store, libraryVersion: 1).matches
        XCTAssertEqual(before, ["a": 0.7])

        // What a scan batch does when it reaches the row that was still pending.
        try await store.applyCategories(
            ["b": CategoryMeasurement(labels: "beach:0.400", textCoverage: 0, isUtility: nil,
                                      hasAnimal: false, sharpness: nil, aestheticScore: nil)],
            at: .now
        )

        let after = try await index.labelMatches(identifiers: ["beach"], eligible: nil,
                                                store: store, libraryVersion: 1).matches
        XCTAssertEqual(after, ["a": 0.7, "b": 0.4])
    }

    /// Settings' "Delete Search data" row. The search and label columns share
    /// their rows with the duplicate index, so this is the test that the row
    /// clears one and leaves the other alone.
    func testDeletingSearchDataClearsOnlyTheSearchAndLabelColumns() async throws {
        let schema = Schema([AssetIndex.self, IndexMetadata.self])
        let container = try ModelContainer(
            for: schema,
            configurations: ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        )
        let context = ModelContext(container)
        let row = AssetIndex(localIdentifier: "a", vector: Data([1, 2, 3, 4]), byteSize: 4_096,
                             scannedAt: .now, sharpness: 0.5, aestheticScore: 0.25)
        row.labels = "beach:0.700"
        row.textCoverage = 0.1
        row.hasAnimal = false
        row.categorizedAt = .now
        row.searchEmbedding = Data(repeating: 7, count: 4)
        row.embeddedAt = .now
        let metadata = IndexMetadata()
        metadata.searchModelFingerprint = "pe-core"
        metadata.labelsFormVersion = IndexStore.labelsFormVersion
        context.insert(row)
        context.insert(metadata)
        try context.save()

        let suite = "delete-search-data-test"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set(true, forKey: SearchViewModel.enabledKey)
        defaults.set(true, forKey: CategoriesViewModel.enabledKey)

        let store = IndexStore(modelContainer: container)
        await StoredAnalysis.deleteSearch(in: store, defaults: defaults)

        XCTAssertFalse(defaults.bool(forKey: SearchViewModel.enabledKey),
                       "Search must ask for consent again")
        XCTAssertFalse(defaults.bool(forKey: CategoriesViewModel.enabledKey),
                       "Categories reads the same labels, so it opts out with them")
        let embedded = try await store.searchEmbeddingCount()
        XCTAssertEqual(embedded, 0)
        let categorized = try await store.categorizedCount()
        XCTAssertEqual(categorized, 0)

        let survivors = try await store.allIndexed()
        XCTAssertEqual(survivors.count, 1, "the duplicate index keeps its row")
        XCTAssertEqual(survivors.first?.byteSize, 4_096)
        XCTAssertEqual(survivors.first?.sharpness, 0.5)
        XCTAssertEqual(survivors.first?.aestheticScore, 0.25)
        defaults.removePersistentDomain(forName: suite)
    }

    /// The "Clear" button over the recents list. Both copies go: the published
    /// one the list reads, and the stored one a relaunch would read back.
    @MainActor
    func testClearingRecentSearchesEmptiesTheListAndItsStorage() {
        let defaults = UserDefaults.standard
        let saved = defaults.stringArray(forKey: SearchViewModel.recentsKey)
        defer {
            if let saved { defaults.set(saved, forKey: SearchViewModel.recentsKey) }
            else { defaults.removeObject(forKey: SearchViewModel.recentsKey) }
        }

        defaults.set(["beach", "birthday cake"], forKey: SearchViewModel.recentsKey)
        let model = SearchViewModel()
        XCTAssertEqual(model.recentQueries, ["beach", "birthday cake"])

        model.clearRecents()
        XCTAssertTrue(model.recentQueries.isEmpty)
        XCTAssertNil(defaults.stringArray(forKey: SearchViewModel.recentsKey),
                     "a relaunch must not read the cleared searches back")
    }

    /// Rows with a nil `labels` string are inserted uncategorized, which is
    /// what a scan that has not reached them yet looks like.
    private static func makeLabelledStore(rows: [(String, String?)]) throws -> IndexStore {
        let schema = Schema([AssetIndex.self, IndexMetadata.self])
        let container = try ModelContainer(
            for: schema,
            configurations: ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        )
        let context = ModelContext(container)
        for (id, labels) in rows {
            let record = AssetIndex(localIdentifier: id, vector: Data(), byteSize: 0, scannedAt: .now)
            record.labels = labels
            if labels != nil { record.categorizedAt = .now }
            context.insert(record)
        }
        try context.save()
        return IndexStore(modelContainer: container)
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

    /// The label-first path ranks twice off one matrix product. This pins that
    /// the shared scores still carry each pass's own floor: the label pass
    /// keeps a row far below the model cutoff, and the model pass drops it.
    func testOneRankingInputsCallFeedsBothLabelAndModelPasses() async throws {
        let store = try Self.makeEmbeddedStore(cosines: ["a": 0.95, "b": 0.10])
        let index = SearchIndex()

        let (rows, scores, baseline) = try await index.rankingInputs(
            query: Self.unitVector(cosine: 1), store: store, libraryVersion: 1
        )

        XCTAssertEqual(Set(rows), ["a", "b"])
        XCTAssertEqual(rows.count, scores.count)
        XCTAssertNil(baseline, "no baseline vector was supplied")

        let labelPass = SearchIndex.rank(
            identifiers: rows, scores: scores, eligibleIdentifiers: ["b"],
            cutoff: -.greatestFiniteMagnitude, baseline: baseline, applyMargin: false
        )
        let modelPass = SearchIndex.rank(
            identifiers: rows, scores: scores,
            cutoff: SearchIndex.defaultCutoff, baseline: baseline
        )

        XCTAssertEqual(labelPass.map(\.assetID), ["b"])
        XCTAssertEqual(try XCTUnwrap(labelPass.first).score, 0.10, accuracy: 0.01)
        XCTAssertEqual(modelPass.map(\.assetID), ["a"])
        XCTAssertEqual(
            SearchIndex.merge(labelMatches: labelPass, modelMatches: modelPass).map(\.assetID),
            ["b", "a"]
        )
    }

    /// A unit vector whose cosine against the first basis vector is `cosine`.
    private static func unitVector(cosine: Float) -> [Float] {
        var vector = [Float](repeating: 0, count: SearchEmbedder.dimension)
        vector[0] = cosine
        vector[1] = (1 - cosine * cosine).squareRoot()
        return vector
    }

    private static func makeEmbeddedStore(cosines: [String: Float]) throws -> IndexStore {
        let schema = Schema([AssetIndex.self, IndexMetadata.self])
        let container = try ModelContainer(
            for: schema,
            configurations: ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        )
        let context = ModelContext(container)
        for (id, cosine) in cosines {
            let row = AssetIndex(localIdentifier: id, vector: Data(), byteSize: 0, scannedAt: .now)
            row.searchEmbedding = try SearchEmbedder.float16Data(for: unitVector(cosine: cosine))
            row.embeddedAt = .now
            context.insert(row)
        }
        try context.save()
        return IndexStore(modelContainer: container)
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

/// The person clusters the People grid, the merge pickers, and Search's person
/// filter all read. ponytail: parked in this file so the hand-managed pbxproj
/// stays untouched; move next to the other FaceStore tests when that file list
/// is edited anyway.
final class FaceStoreCoverTests: XCTestCase {
    func testDeletingTheCoverPhotoFallsBackToARemainingFace() async throws {
        let store = try await makeStore()

        // Two photos of one person; the cover is the better face, in "a".
        let faces = [face(in: "a", quality: 0.9), face(in: "b", quality: 0.5)]
        try await store.insert(faces: faces, scannedAssetIDs: ["a", "b"], at: .now)
        try await store.applyClustering(
            newPersons: [PersonSeed(personID: "p", coverAssetID: "a", coverFaceID: faces[0].faceID)],
            assignments: [faces[0].faceID: "p", faces[1].faceID: "p"],
            at: .now
        )

        // "a" is deleted from the library.
        try await store.purge(keepingAssetIDs: ["b"])

        let cluster = try await store.clusters().first
        XCTAssertEqual(cluster?.coverAssetID, "b")
        XCTAssertEqual(cluster?.coverFaceID, faces[1].faceID)
        XCTAssertNotNil(cluster?.coverBoundingBox, "the fallback face must carry its crop box")
    }

    /// A deletion with People closed: the change observer's per-identifier
    /// prune is the only thing that runs, and Search's person filter and the
    /// duplicate keeper score read the store from their own tabs afterwards.
    func testPruningRemovedAssetsClearsThePersonFilterAndKeeperScore() async throws {
        let store = try await makeStore()
        let faces = [face(in: "a", quality: 0.9), face(in: "b", quality: 0.5), face(in: "c", quality: 0.7)]
        try await store.insert(faces: faces, scannedAssetIDs: ["a", "b", "c"], at: .now)
        try await store.applyClustering(
            newPersons: [
                PersonSeed(personID: "p", coverAssetID: "a", coverFaceID: faces[0].faceID),
                PersonSeed(personID: "q", coverAssetID: "c", coverFaceID: faces[2].faceID),
            ],
            assignments: [faces[0].faceID: "p", faces[1].faceID: "p", faces[2].faceID: "q"],
            at: .now
        )

        try await store.dismissMerge("p", "q")

        try await store.purge(removingAssetIDs: ["a", "c"])

        let dismissed = try await store.dismissedMergePairs()
        XCTAssertTrue(dismissed.isEmpty, "a declined pair must not outlive the person it names")
        let clusters = try await store.clusters()
        XCTAssertEqual(clusters.map(\.personID), ["p"], "a person left with no faces must go too")
        XCTAssertEqual(clusters.first?.photoIDs, ["b"], "the person filter would still admit a deleted photo")
        XCTAssertEqual(clusters.first?.coverAssetID, "b")
        let quality = try await store.bestFaceQualityByAsset()
        XCTAssertEqual(quality.keys.sorted(), ["b"],
                       "the keeper score would still score a deleted photo on its faces")
        let scanned = try await store.scannedAssetIdentifiers()
        XCTAssertEqual(scanned, ["b"],
                       "a deleted photo must not stay marked scanned — restoring it re-scans")
    }

    /// With the strictness slider gone, the incremental scan is the only path
    /// that ever writes clusters, and it must not cost the user an edit: the
    /// slider's own path (`resetAssignments`) wiped every one of these, which is
    /// why nothing re-clusters an existing store any more.
    func testFoldingNewFacesInKeepsEveryUserEdit() async throws {
        let store = try await makeStore()
        let first = face(in: "a", quality: 0.9)
        try await store.insert(faces: [first], scannedAssetIDs: ["a"], at: .now)
        try await store.applyClustering(
            newPersons: [PersonSeed(personID: "p", coverAssetID: "a", coverFaceID: first.faceID),
                         PersonSeed(personID: "q", coverAssetID: "a", coverFaceID: first.faceID)],
            assignments: [first.faceID: "p"],
            at: .now
        )
        try await store.rename(personID: "p", to: "Ada")
        try await store.setHidden(personID: "p", true)
        try await store.dismissMerge("p", "q")

        // A later scan finds another photo of the same person.
        let second = face(in: "b", quality: 0.4)
        try await store.insert(faces: [second], scannedAssetIDs: ["b"], at: .now)
        try await store.applyClustering(newPersons: [], assignments: [second.faceID: "p"], at: .now)

        let person = try await store.clusters().first { $0.personID == "p" }
        XCTAssertEqual(person?.name, "Ada")
        XCTAssertEqual(person?.isHidden, true)
        XCTAssertEqual(person?.coverAssetID, "a", "the chosen cover must not move to the new face")
        XCTAssertEqual(person?.photoCount, 2)
        let dismissed = try await store.dismissedMergePairs()
        XCTAssertEqual(dismissed, [MergeSuggestion.pairKey("p", "q")])
    }

    /// Moving photos out of a person: the faces of the chosen photos, all of
    /// them in a photo holding two, go to a fresh person that starts unnamed
    /// with the best moved face as its cover. What the user typed on the
    /// source stays on the source.
    func testMovingPhotosToANewPersonKeepsTheSourceAsItWas() async throws {
        let store = try await makeStore()
        let faces = [face(in: "a", quality: 0.9), face(in: "b", quality: 0.4),
                     face(in: "b", quality: 0.6, index: 1), face(in: "c", quality: 0.5)]
        try await store.insert(faces: faces, scannedAssetIDs: ["a", "b", "c"], at: .now)
        try await store.applyClustering(
            newPersons: [PersonSeed(personID: "p", coverAssetID: "a", coverFaceID: faces[0].faceID)],
            assignments: Dictionary(uniqueKeysWithValues: faces.map { ($0.faceID, "p") }),
            at: .now
        )
        try await store.rename(personID: "p", to: "Ada")

        let moveResult = try await store.move(personID: "p", assetIDs: ["b"], into: nil, at: .now)
        let new = try XCTUnwrap(moveResult)

        let clusters = try await store.clusters()
        let source = try XCTUnwrap(clusters.first { $0.personID == "p" })
        XCTAssertEqual(source.name, "Ada")
        XCTAssertEqual(source.photoIDs, ["a", "c"])
        XCTAssertEqual(source.coverAssetID, "a", "the cover the user has must not move")
        let moved = try XCTUnwrap(clusters.first { $0.personID == new })
        XCTAssertNil(moved.name)
        XCTAssertEqual(moved.faceCount, 2, "both faces of that person in the photo must move")
        XCTAssertEqual(moved.coverFaceID, faces[2].faceID, "the best moved face is the cover")
        let dismissed = try await store.dismissedMergePairs()
        XCTAssertEqual(dismissed, [MergeSuggestion.pairKey("p", new)],
                       "a split must not come back as a merge suggestion")
    }

    /// Moving into an existing person is the same write with the destination
    /// named, and emptying the source deletes it the way a purge would.
    func testMovingEveryPhotoIntoAnotherPersonDeletesTheEmptiedSource() async throws {
        let store = try await makeStore()
        let faces = [face(in: "a", quality: 0.9), face(in: "b", quality: 0.4)]
        try await store.insert(faces: faces, scannedAssetIDs: ["a", "b"], at: .now)
        try await store.applyClustering(
            newPersons: [PersonSeed(personID: "p", coverAssetID: "a", coverFaceID: faces[0].faceID),
                         PersonSeed(personID: "q", coverAssetID: "b", coverFaceID: faces[1].faceID)],
            assignments: [faces[0].faceID: "p", faces[1].faceID: "q"],
            at: .now
        )
        try await store.rename(personID: "q", to: "Bob")
        try await store.dismissMerge("p", "q")

        try await store.move(personID: "p", assetIDs: ["a"], into: "q", at: .now)

        let clusters = try await store.clusters()
        XCTAssertEqual(clusters.map(\.personID), ["q"], "the emptied source must go")
        XCTAssertEqual(clusters.first?.name, "Bob", "the destination keeps its name")
        XCTAssertEqual(clusters.first?.coverAssetID, "b", "and its cover")
        XCTAssertEqual(clusters.first?.photoIDs, ["a", "b"])
        let dismissed = try await store.dismissedMergePairs()
        XCTAssertTrue(dismissed.isEmpty, "a declined pair must not outlive the person it names")
    }

    /// The move has to survive the next scan. Nothing re-clusters an assigned
    /// face: `unclusteredFaces` is what the incremental path reads, and a
    /// moved face is not in it.
    func testAMovedFaceStaysPutWhenALaterScanFoldsInNewFaces() async throws {
        let store = try await makeStore()
        let first = face(in: "a", quality: 0.9)
        try await store.insert(faces: [first], scannedAssetIDs: ["a"], at: .now)
        try await store.applyClustering(
            newPersons: [PersonSeed(personID: "p", coverAssetID: "a", coverFaceID: first.faceID)],
            assignments: [first.faceID: "p"],
            at: .now
        )
        let moveResult = try await store.move(personID: "p", assetIDs: ["a"], into: nil, at: .now)
        let new = try XCTUnwrap(moveResult)

        // A later scan finds another photo and clusters what it finds.
        let second = face(in: "b", quality: 0.5)
        try await store.insert(faces: [second], scannedAssetIDs: ["b"], at: .now)
        let pending = try await store.unclusteredFaces()
        XCTAssertEqual(pending.map(\.faceID), [second.faceID],
                       "a moved face must not be offered for clustering again")
        try await store.applyClustering(
            newPersons: [PersonSeed(personID: "r", coverAssetID: "b", coverFaceID: second.faceID)],
            assignments: [second.faceID: "r"],
            at: .now
        )

        let clusters = try await store.clusters()
        XCTAssertEqual(clusters.first { $0.personID == new }?.photoIDs, ["a"])
    }

    /// Settings' "Delete People data" row: the faces, the people and the names
    /// go, consent goes with them, and a scan that is still unwinding cannot
    /// put a batch back into the store that was just emptied.
    func testDeletingPeopleDataEmptiesTheStoreAndRevokesConsent() async throws {
        let schema = Schema([FaceRow.self, PersonRow.self, ScannedAssetRow.self, FaceMetadata.self])
        let container = try ModelContainer(
            for: schema,
            configurations: ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        )
        let store = FaceStore(modelContainer: container)
        try await store.prepareFaceEmbeddings(modelFingerprint: "test")

        let faces = [face(in: "a", quality: 0.9)]
        try await store.insert(faces: faces, scannedAssetIDs: ["a"], at: .now)
        try await store.applyClustering(
            newPersons: [PersonSeed(personID: "p", coverAssetID: "a", coverFaceID: faces[0].faceID)],
            assignments: [faces[0].faceID: "p"],
            at: .now
        )
        try await store.rename(personID: "p", to: "Ada")

        let suite = "delete-people-data-test"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set(true, forKey: FaceStore.scanEnabledKey)

        await StoredAnalysis.deletePeople(in: store, defaults: defaults)

        XCTAssertFalse(defaults.bool(forKey: FaceStore.scanEnabledKey),
                       "People must ask for consent again before it rescans")
        let context = ModelContext(container)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<FaceRow>()), 0)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<PersonRow>()), 0,
                       "the name the user typed lives here")
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<ScannedAssetRow>()), 0)

        try await store.insert(faces: faces, scannedAssetIDs: ["a"], at: .now)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<FaceRow>()), 0,
                       "an in-flight scan batch must not survive the delete")
        defaults.removePersistentDomain(forName: suite)
    }

    private func makeStore() async throws -> FaceStore {
        let schema = Schema([FaceRow.self, PersonRow.self, ScannedAssetRow.self, FaceMetadata.self])
        let container = try ModelContainer(
            for: schema,
            configurations: ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        )
        let store = FaceStore(modelContainer: container)
        // The store reads nothing until its embeddings are stamped.
        try await store.prepareFaceEmbeddings(modelFingerprint: "test")
        return store
    }

    private func face(in assetID: String, quality: Float, index: Int = 0) -> FaceObservation {
        FaceObservation(localIdentifier: assetID,
                        faceIndex: index,
                        embedding: [1, 0, 0],
                        quality: quality,
                        boundingBox: CGRect(x: 0.4, y: 0.4, width: 0.2, height: 0.2),
                        personID: nil)
    }
}
