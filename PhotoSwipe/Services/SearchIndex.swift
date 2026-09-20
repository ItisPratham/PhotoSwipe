import Accelerate
import Foundation
import UIKit

/// Memory-resident cosine-search matrix. It reads only the two search columns
/// from SwiftData and rebuilds when either the library or in-process search
/// revision changes.
actor SearchIndex {
    static let shared: SearchIndex = {
        SearchIndexMemoryPressure.start()
        return SearchIndex()
    }()
    /// Cosine floor for a result, taken from the installed model: the two
    /// families score on different scales, and a CLIP-calibrated floor filters
    /// out every SigLIP result. The former two-tier "Show more" was dropped;
    /// everything above the floor shows at once.
    static var defaultCutoff: Float { SearchEmbedder.spec.cutoff }
    static let resultLimit = 200
    /// How far below the best result a row may score and still be shown. This
    /// is what stops a long tail riding in behind one strong hit, and it is
    /// the only per-query test left.
    /// ponytail: starting value, tune on a real library with the DEBUG score
    /// overlay and the diagnostics line below.
    ///
    /// A per-query statistical floor (median + k·MAD over the whole library)
    /// was tried here and removed: measured on a real 1306-photo library,
    /// "wedding" scored rawTop 0.304 / adjustedTop 0.292 against median 0.235
    /// and robust sigma 0.030 — a personal library is a continuum of
    /// semi-related photos, not two modes. Any k ≥ ~1.9 puts the floor above
    /// the best score and returns nothing; any k ≤ ~1.2 falls under the
    /// measured 0.27 absolute floor and does nothing. There is no useful k.
    static let topScoreMargin: Float = 0.06
    /// How much of each row's neutral-prompt score to subtract. The scale is
    /// preserved by adding the library mean back, so the model's absolute
    /// floor still reads in raw units.
    ///
    /// Half, not all: at 1.0 on a 1306-photo library the correction helped
    /// cake (0.296 raw → 0.305 adjusted) and cat (0.293 → 0.308) but hurt
    /// flowers (0.306 → 0.284), tree (0.291 → 0.281) and beach (0.276 →
    /// 0.257). The query is templated to "a photo of X", which shares most of
    /// its tokens with the baseline "a photo", so subtracting the whole
    /// baseline takes real signal with the bias.
    /// ponytail: one weight for every query. Per-query weighting only if the
    /// tile overlay shows this one failing in both directions at once.
    static let baselineWeight: Float = 0.5

    private var identifiers: [String] = []
    private var matrix: [Float] = []
    private var loadedLibraryVersion: Int?
    private var loadedRevision: Int?
    /// One sgemv per loaded matrix rather than per query: the neutral prompt
    /// does not change while the process lives. Cleared everywhere the matrix
    /// is rebuilt or dropped.
    private var baselineVector: [Float]?
    private var baselineRowScores: [Float]?
    /// Labels→assets postings, built once instead of per query. Row numbers
    /// index `labelAssetIDs`; only ~1,300 Vision identifiers exist, so at 30k
    /// photos this is ~720k postings — about 6 MB of `(Int32, Float)` plus one
    /// copy of the identifier strings, against a 115 MB resident matrix.
    /// Confidence rides along because the DEBUG tile overlay shows it.
    private var labelAssetIDs: [String] = []
    private var labelPostings: [String: [(row: Int32, confidence: Float)]] = [:]
    /// What the DEBUG `[search/labels]` line reports; counted during the build
    /// so nothing has to walk every row again per query.
    private var labelRowsWithLabels = 0
    private var loadedLabelsVersion: Int?
    private var loadedLabelsRevision: Int?

    /// Everything `rank` needs for one query: the row identifiers, the query's
    /// scores against every row, and the cached baseline scores. One sgemv per
    /// query, so the label pass and the model pass rank the same numbers
    /// instead of each redoing the matrix product. `identifiers` comes back
    /// empty when there is nothing to rank.
    func rankingInputs(
        query: [Float],
        store: IndexStore,
        libraryVersion: Int,
        baseline: [Float]? = nil
    ) async throws -> (identifiers: [String], scores: [Float], baseline: [Float]?) {
        try Task.checkCancellation()
        try await loadIfNeeded(store: store, libraryVersion: libraryVersion)
        guard !identifiers.isEmpty, let query = Self.normalized(query) else { return ([], [], nil) }

        let scores = Self.scores(query: query, matrix: matrix, rows: identifiers.count)
        let baselineScores = cachedBaselineScores(for: baseline)
        try Task.checkCancellation()
        return (identifiers, scores, baselineScores)
    }

    /// nil whenever the caller has no baseline or it cannot be normalised —
    /// search then runs on raw scores rather than failing.
    private func cachedBaselineScores(for vector: [Float]?) -> [Float]? {
        guard let vector = vector.flatMap(Self.normalized) else { return nil }
        if baselineVector != vector || baselineRowScores?.count != identifiers.count {
            baselineVector = vector
            baselineRowScores = Self.scores(query: vector, matrix: matrix, rows: identifiers.count)
        }
        return baselineRowScores
    }

    // MARK: - Vision labels

    /// Assets carrying any of `identifiers`, with the best confidence for each,
    /// narrowed to `eligible` when a person filter is on — the same answer
    /// `CategorySignals.labelMatches` gives over freshly fetched rows, from the
    /// postings index instead of a fetch and 30k decodes per query.
    /// `rowsWithLabels` comes back with it for the DEBUG diagnostics line.
    func labelMatches(
        identifiers: Set<String>,
        eligible: Set<String>?,
        store: IndexStore,
        libraryVersion: Int
    ) async throws -> (matches: [String: Float], rowsWithLabels: Int) {
        guard !identifiers.isEmpty else { return ([:], 0) }
        try await loadLabelsIfNeeded(store: store, libraryVersion: libraryVersion)
        var matches: [String: Float] = [:]
        for identifier in identifiers {
            for posting in labelPostings[identifier] ?? [] {
                let assetID = labelAssetIDs[Int(posting.row)]
                guard eligible?.contains(assetID) != false else { continue }
                if let best = matches[assetID], best >= posting.confidence { continue }
                matches[assetID] = posting.confidence
            }
        }
        return (matches, labelRowsWithLabels)
    }

    /// Builds the postings ahead of the first label query. Called from the same
    /// warm-up that loads the text tower; a query arriving first simply awaits
    /// the build, because this actor serialises the two.
    func warmLabels(store: IndexStore, libraryVersion: Int) async throws {
        try await loadLabelsIfNeeded(store: store, libraryVersion: libraryVersion)
    }

    /// Reuses `categorySignals`, which is the fetch and decode this replaces —
    /// paid once per label change now rather than once per query (measured 1.62 s
    /// at 30k rows on an A15). Rebuilds on a new library version or any label
    /// write, so the one-off `prepareLabels` rescan converges batch by batch
    /// without an app restart.
    private func loadLabelsIfNeeded(store: IndexStore, libraryVersion: Int) async throws {
        let revision = SearchIndexRevision.labels
        guard loadedLabelsVersion != libraryVersion || loadedLabelsRevision != revision else { return }
        let signals = try await store.categorySignals(screenshotIDs: [])
        var assetIDs: [String] = []
        assetIDs.reserveCapacity(signals.count)
        var postings: [String: [(row: Int32, confidence: Float)]] = [:]
        var withLabels = 0
        for signal in signals {
            try Task.checkCancellation()
            let row = Int32(assetIDs.count)
            assetIDs.append(signal.localIdentifier)
            guard !signal.labels.isEmpty else { continue }
            withLabels += 1
            for label in signal.labels {
                postings[label.identifier, default: []].append((row, label.confidence))
            }
        }
        labelAssetIDs = assetIDs
        labelPostings = postings
        labelRowsWithLabels = withLabels
        loadedLabelsVersion = libraryVersion
        loadedLabelsRevision = revision
    }

    /// One matrix-vector product against the whole library. Separate so the
    /// performance tests can time the shipping path rather than a copy of it.
    static func scores(query: [Float], matrix: [Float], rows: Int,
                       dimension: Int = SearchEmbedder.dimension) -> [Float] {
        var scores = [Float](repeating: 0, count: rows)
        cblas_sgemv(
            CblasRowMajor, CblasNoTrans,
            Int32(rows), Int32(dimension),
            1, matrix, Int32(dimension), query, 1, 0, &scores, 1
        )
        return scores
    }

    static func rank(
        identifiers: [String],
        scores: [Float],
        eligibleIdentifiers: Set<String>? = nil,
        cutoff: Float,
        baseline: [Float]? = nil,
        applyMargin: Bool = true
    ) -> [SearchResult] {
        // Every test below — the absolute floor, the margin, the sort, and the
        // score each result carries — runs on the adjusted scores, which are
        // on the same scale as the raw ones.
        let adjusted = Self.adjusted(scores: scores, baseline: baseline)
        let restrictToEligible = eligibleIdentifiers != nil
        let eligible = zip(identifiers, adjusted).filter { id, score in
            score.isFinite && score >= cutoff && (!restrictToEligible || eligibleIdentifiers!.contains(id))
        }
        // The margin is measured against the best row the user actually sees,
        // so a person filter narrows the window to what it admits.
        let top = eligible.max(by: { $0.1 < $1.1 })?.1
        let marginFloor = applyMargin ? top.map { $0 - Self.topScoreMargin } : nil
        let floor = marginFloor.map { max(cutoff, $0) } ?? cutoff
        let results = eligible
            .filter { $0.1 >= floor }
            .sorted {
                $0.1 == $1.1 ? $0.0 < $1.0 : $0.1 > $1.1
            }
            .prefix(Self.resultLimit)
            .map { SearchResult(assetID: $0.0, score: $0.1) }
        #if DEBUG
        Self.printDiagnostics(
            rows: identifiers.count,
            // The label pass is the one that runs with both tests off.
            pass: applyMargin ? "model" : "labels",
            rawTop: scores.filter(\.isFinite).max(),
            adjustedTop: adjusted.filter(\.isFinite).max(),
            cutoff: cutoff,
            aboveAbsolute: adjusted.count { $0.isFinite && $0 >= cutoff },
            marginFloor: marginFloor,
            kept: results.count
        )
        #endif
        return results
    }

    /// Label matches first, then whatever the model found that the labels did
    /// not, with one shared limit. Pure so the ordering is testable without a
    /// store or a model.
    static func merge(labelMatches: [SearchResult], modelMatches: [SearchResult],
                      limit: Int = SearchIndex.resultLimit) -> [SearchResult] {
        let labelled = Set(labelMatches.map(\.assetID))
        return Array((labelMatches + modelMatches.filter { !labelled.contains($0.assetID) }).prefix(limit))
    }

    /// Removes the per-image bias a CLIP image tower carries: some photos
    /// score high against *any* text, and they are exactly the false
    /// positives a query like "beach" fills up with. `baseline` is each row's
    /// cosine against a neutral prompt; subtracting it and adding the library
    /// mean of it back cancels the bias while leaving the result on the raw
    /// cosine scale, so the measured absolute floor, the margin and the DEBUG
    /// overlay all keep reading in the units they were tuned in.
    static func adjusted(scores: [Float], baseline: [Float]?) -> [Float] {
        guard let baseline, baseline.count == scores.count, !scores.isEmpty else { return scores }
        var mean: Float = 0
        vDSP_meanv(baseline, 1, &mean, vDSP_Length(baseline.count))
        guard mean.isFinite else { return scores }
        // scores - w * (baseline - mean), in two passes so nothing aliases.
        var negatedMean = -mean
        var centred = [Float](repeating: 0, count: baseline.count)
        vDSP_vsadd(baseline, 1, &negatedMean, &centred, 1, vDSP_Length(baseline.count))
        var weight = -baselineWeight
        var output = [Float](repeating: 0, count: scores.count)
        vDSP_vsma(centred, 1, &weight, scores, 1, &output, 1, vDSP_Length(scores.count))
        return output
    }

    #if DEBUG
    /// One line per query. A query that returns nothing shows nothing in the
    /// tile overlay, which is exactly the case worth tuning, so the numbers
    /// have to come out somewhere else. Deliberately carries no query text and
    /// no asset identifiers: it is a tuning aid, not a log of what was
    /// searched for.
    /// ponytail: `print`, not a logging framework — it leaves with the overlay
    /// once the constants are settled.
    /// `aboveAbsolute` is the count across the whole library, which is what
    /// says whether the absolute floor is set too low: a query returning a
    /// hundred rows above it has a floor problem, not a margin problem.
    private static func printDiagnostics(
        rows: Int,
        pass: String,
        rawTop: Float?,
        adjustedTop: Float?,
        cutoff: Float,
        aboveAbsolute: Int,
        marginFloor: Float?,
        kept: Int
    ) {
        func show(_ value: Float?) -> String { value.map { String(format: "%.3f", $0) } ?? "n/a" }
        let absolute = cutoff > -.greatestFiniteMagnitude ? show(cutoff) : "off"
        print("[search] pass=\(pass) rows=\(rows) rawTop=\(show(rawTop)) adjustedTop=\(show(adjustedTop)) "
            + "floor(absolute)=\(absolute) aboveAbsolute=\(aboveAbsolute) "
            + "floor(top-margin)=\(show(marginFloor)) kept=\(kept)")
    }
    #endif

    func releaseMemory() {
        identifiers.removeAll(keepingCapacity: false)
        matrix.removeAll(keepingCapacity: false)
        loadedLibraryVersion = nil
        loadedRevision = nil
        baselineVector = nil
        baselineRowScores = nil
        labelAssetIDs.removeAll(keepingCapacity: false)
        labelPostings.removeAll(keepingCapacity: false)
        labelRowsWithLabels = 0
        loadedLabelsVersion = nil
        loadedLabelsRevision = nil
    }

    private func loadIfNeeded(store: IndexStore, libraryVersion: Int) async throws {
        let revision = SearchIndexRevision.current
        guard loadedLibraryVersion != libraryVersion || loadedRevision != revision else { return }
        let snapshots = try await store.searchEmbeddingSnapshots()
        var nextIDs: [String] = []
        var nextMatrix: [Float] = []
        nextIDs.reserveCapacity(snapshots.count)
        nextMatrix.reserveCapacity(snapshots.count * SearchEmbedder.dimension)
        for snapshot in snapshots {
            try Task.checkCancellation()
            guard let vector = SearchEmbedder.decodeFloat16(snapshot.embedding),
                  let normalized = Self.normalized(vector) else { continue }
            nextIDs.append(snapshot.localIdentifier)
            nextMatrix.append(contentsOf: normalized)
        }
        identifiers = nextIDs
        matrix = nextMatrix
        loadedLibraryVersion = libraryVersion
        loadedRevision = revision
        // The cached baseline scores belong to the matrix that just went away.
        baselineVector = nil
        baselineRowScores = nil
    }

    private static func normalized(_ vector: [Float]) -> [Float]? {
        guard vector.count == SearchEmbedder.dimension, vector.allSatisfy(\.isFinite) else { return nil }
        var sum: Float = 0
        vDSP_svesq(vector, 1, &sum, vDSP_Length(vector.count))
        let norm = sqrt(sum)
        guard norm.isFinite, norm > 0 else { return nil }
        var divisor = norm
        var output = [Float](repeating: 0, count: vector.count)
        vDSP_vsdiv(vector, 1, &divisor, &output, 1, vDSP_Length(vector.count))
        return output
    }
}

private enum SearchIndexMemoryPressure {
    private static let observer = NotificationCenter.default.addObserver(
        forName: UIApplication.didReceiveMemoryWarningNotification,
        object: nil,
        queue: nil
    ) { _ in
        Task { await SearchIndex.shared.releaseMemory() }
    }

    static func start() { _ = observer }
}
