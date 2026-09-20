import Accelerate
import Foundation

/// Clusters face embeddings into people in two stages, which together fight both
/// failure modes of a naive threshold:
///
/// 1. **Assignment** — greedy, highest-quality faces first: each face joins the
///    nearest cluster centroid whose cosine similarity clears `threshold`, else
///    it seeds a new cluster. A slightly strict threshold here keeps *different*
///    people from being pulled into one cluster (less over-merge).
/// 2. **Centroid merge** — clusters whose *averaged* centroids are clearly the
///    same person (similarity ≥ `threshold`) are merged, to fixpoint. Averaging
///    denoises pose/lighting, so same-person splits re-join while genuinely
///    different people (whose centroids sit well below the threshold) stay apart
///    (less over-split).
///
/// Embeddings are L2-normalized, so cosine similarity is a dot product.
/// Stateless, so `Sendable` — the view model runs it off the main actor.
final class FaceClusterer: Sendable {

    /// The cosine floor for grouping. Higher = stricter = more, smaller
    /// clusters. Fixed, not a setting: on a real library AuraFace almost never
    /// merged two different people even at the loosest setting the People
    /// slider offered (five wrong photos in the whole library), while it missed
    /// many groupings that should have merged. So the slider is gone and the
    /// value ships at 90% of its span toward the loose end:
    /// strictest 0.65 (slider 1), loosest 0.47 (slider 10), span 0.18 →
    /// 0.65 − 0.9 × 0.18 = 0.488.
    static let defaultThreshold: Float = 0.488

    /// The bucket for faces that did not end up in a person. Not a person: it
    /// has no `PersonRow`, it is never named, hidden, merged or offered as a
    /// merge candidate, and People shows it as one row above the grid.
    ///
    /// ponytail: a reserved id rather than leaving these faces unassigned.
    /// Unassigned is what the *next* scan re-clusters, and by then Vision's
    /// yaw is gone — the face would found a person on the second pass instead
    /// of the first. The bucket is where "held back" persists without a
    /// column. Upgrade path if a per-face flag ever gets stored: drop the
    /// reserved id and read the flag.
    static let unsortedPersonID = "unsorted"

    /// How many held-back faces on their own make a person. A group that
    /// stage 1 built and stage 2 could not attach to anybody becomes a person
    /// when it holds at least one face allowed to found one, or at least this
    /// many faces of any kind; otherwise its faces wait in the bucket.
    ///
    /// ponytail: 2 is a starting value, not a measured one. On the owner's
    /// device the founding rule alone parked 642 of 1,863 faces (393 for
    /// quality, 249 for yaw) and cost the biggest person ~150 of its 478
    /// faces, because a held-back face could only ever join an already-known
    /// centroid — on a from-scratch scan there are none. 2 is the smallest
    /// value that still refuses a lone poor face. Confirm it against the
    /// `[people] what-if` table before treating it as settled.
    static let minimumPoorGroupSize = 2

    /// May this face start a person of its own? `yaw` is Vision's, in
    /// **radians** and nil when it reports none, which is how
    /// `VNFaceObservation` carries it — the conversion lives here so no caller
    /// can compare radians against a figure in degrees. A missing yaw counts
    /// as frontal: quality then decides alone, rather than a face being held
    /// back for metadata Vision did not supply.
    static func canFoundPerson(yaw: Double?, quality: Float) -> Bool {
        let degrees = yaw.map { abs($0) * 180 / .pi } ?? 0
        return degrees < maxFoundingYaw && quality >= minFoundingQuality
    }

    /// A face at or past this yaw, in degrees, may not start a person. Vision
    /// reported ±45…±90 on every fragment the owner identified on his own
    /// library: at that angle one eye is hidden, so the five-point warp fills
    /// half the crop with background and the embedding is not the person's.
    static let maxFoundingYaw: Double = 45

    /// And the capture-quality floor for the same decision. Starting value,
    /// not a measured one.
    ///
    /// ponytail: 0.35 sits between the owner's fragments (best quality 0.23 to
    /// 0.45) and his library (p10 0.29, p50 0.46), so it holds back the worst
    /// faces without touching an ordinary one. Re-measure it against the
    /// `[people] unsorted=` counts and the quality percentiles from the same
    /// report before treating it as settled.
    static let minFoundingQuality: Float = 0.35

    /// Stage-2 centroid-merge floor. Tracks the assignment threshold with a
    /// small margin (merging uses *averaged*, denoised centroids, so it can be
    /// only slightly stricter) and, crucially, has **no high floor** — so
    /// loosening `threshold` to fix over-splitting actually lets a person's
    /// pose/lighting sub-clusters fuse instead of being pinned apart at 0.72.
    static func mergeThreshold(for threshold: Float) -> Float {
        min(threshold + 0.06, 0.82)
    }

    struct Result: Sendable {
        /// Every final cluster, with its chosen cover face.
        let newPersons: [PersonSeed]
        /// faceID → personID for every face.
        let assignments: [String: String]
    }

    /// Clusters all supplied faces from scratch. `existing` and `newFaces` are
    /// pooled and re-clustered together (deterministic per threshold). No app
    /// path re-clusters an existing store since the strictness slider went, so
    /// this is the measured from-scratch entry point (`FacePerformanceTests`);
    /// `assign` with no existing faces does the same work.
    func cluster(newFaces: [FaceObservation],
                 existing: [FaceObservation],
                 threshold: Float = FaceClusterer.defaultThreshold) -> Result {
        let faces = (existing + newFaces).filter { !$0.embedding.isEmpty }

        // Stage 1: greedy assignment, best faces first.
        var buckets: [Bucket] = []
        for face in faces.sorted(by: { $0.quality > $1.quality }) {
            var bestIndex = -1
            var bestSim: Float = -1
            for (i, bucket) in buckets.enumerated() {
                let sim = dot(face.embedding, bucket.normMean)
                if sim > bestSim {
                    bestSim = sim
                    bestIndex = i
                }
            }
            if bestIndex >= 0, bestSim >= threshold {
                buckets[bestIndex].add(face)
            } else {
                buckets.append(Bucket(face: face))
            }
        }

        // Stage 2: merge same-person clusters by stricter centroid similarity.
        // Assignment can be moderately permissive so one person's varied poses
        // collect; centroid merging must be stricter because it is transitive and
        // can otherwise create large mixed-person clusters.
        let mergeThreshold = Self.mergeThreshold(for: threshold)
        mergeToFixpoint(&buckets, threshold: mergeThreshold)

        // Materialize.
        var newPersons: [PersonSeed] = []
        var assignments: [String: String] = [:]
        for bucket in buckets {
            let personID = UUID().uuidString
            newPersons.append(
                PersonSeed(personID: personID,
                           coverAssetID: bucket.coverAssetID,
                           coverFaceID: bucket.coverFaceID)
            )
            for faceID in bucket.members {
                assignments[faceID] = personID
            }
        }
        return Result(newPersons: newPersons, assignments: assignments)
    }

    /// Assigns unclustered `newFaces` to the nearest existing cluster (keyed by
    /// `personID` on the faces in `existingFaces`) or creates new clusters for
    /// them. Existing assignments are **never touched** — this is the normal
    /// incremental path that preserves user names, merges, hides, and covers.
    ///
    /// Each new face (sorted best-quality first) checks every existing centroid
    /// and joins the nearest one above `threshold`. Faces that don't fit any
    /// existing cluster form new same-run buckets, which are merged to fixpoint
    /// and then offered to the existing people once more — as a centroid this
    /// time — before any of them is materialized as a brand-new person.
    ///
    /// A held-back face (`canFoundPerson == false`) takes part in all of that
    /// like any other face — it just may not be the *only* reason a person
    /// exists. Its group has to earn one: hold a face allowed to found a
    /// person, match somebody already in the store, or reach
    /// `minimumPoorGroupSize` faces. Everything else goes to the bucket, which
    /// the next scan re-considers.
    ///
    /// Centroids are computed once from `existingFaces` and are not updated as
    /// new faces are assigned — this keeps existing cluster identity stable and
    /// prevents a misassignment from drifting an already-named centroid.
    ///
    /// Nothing clears existing assignments before this method — it is the only
    /// clustering path the app runs, so user names, merges, hides and covers
    /// survive every scan. `newFaces` is `FaceStore.unclusteredFaces()`, which
    /// is faces with no person plus faces in the bucket, so a face the owner
    /// filed by hand is never offered here in the first place.
    ///
    /// `minimumPoorGroupSize` of nil reproduces the rule before fix 66 — a
    /// held-back face may only join a person that already exists — and is
    /// there for the DEBUG what-if table, which needs both rules on one store.
    func assign(
        newFaces: [FaceObservation],
        existingFaces: [FaceObservation],
        threshold: Float = FaceClusterer.defaultThreshold,
        minimumPoorGroupSize: Int? = FaceClusterer.minimumPoorGroupSize
    ) -> Result {
        let validNew = newFaces.filter { !$0.embedding.isEmpty }
        guard !validNew.isEmpty else { return Result(newPersons: [], assignments: [:]) }

        let existingCentroids: [(pid: String, normMean: [Float])] =
            Self.centroids(of: existingFaces).map { ($0.key, $0.value) }

        // Assign each new face (best quality first) to the nearest existing
        // cluster, or accumulate into a fresh same-run bucket.
        var newBuckets: [Bucket] = []
        var assignments: [String: String] = [:]

        for face in validNew.sorted(by: { $0.quality > $1.quality }) {
            var bestPID: String? = nil
            var bestSim: Float = -1
            for entry in existingCentroids {
                let s = dot(face.embedding, entry.normMean)
                if s > bestSim { bestSim = s; bestPID = entry.pid }
            }
            if bestSim >= threshold, let pid = bestPID {
                assignments[face.faceID] = pid
                continue
            }
            // The pre-fix-66 rule, kept for the what-if table: a held-back
            // face may only ever join a person that already exists.
            guard minimumPoorGroupSize != nil || face.canFoundPerson else {
                assignments[face.faceID] = Self.unsortedPersonID
                continue
            }
            var bestIdx = -1
            bestSim = -1
            for (i, b) in newBuckets.enumerated() {
                let s = dot(face.embedding, b.normMean)
                if s > bestSim { bestSim = s; bestIdx = i }
            }
            if bestIdx >= 0, bestSim >= threshold {
                newBuckets[bestIdx].add(face)
            } else {
                newBuckets.append(Bucket(face: face))
            }
        }

        let mergeThreshold = Self.mergeThreshold(for: threshold)
        mergeToFixpoint(&newBuckets, threshold: mergeThreshold)

        var newPersons: [PersonSeed] = []
        for bucket in newBuckets {
            // A group whose averaged centroid matches somebody the store
            // already knows joins them, at the same floor stage 2 merges two
            // new groups at. Without this a fragment can never rejoin an
            // existing person on an incremental scan: stage 1 judges one face
            // at a time, and averaging is exactly what rescues a face that
            // missed on its own.
            //
            // Only the new faces move. The existing person keeps its name,
            // cover, hidden flag and declined merges, and two existing people
            // are never merged into each other — nothing here rewrites a face
            // that already belongs to a person. A brand-new group has no
            // person id yet, so it has no declined pairs of its own and none
            // to inherit; the stored centroids `centroids(of:)` returns are
            // recomputed from the faces on every run, so nothing needs
            // refreshing after this.
            var bestPID: String? = nil
            var bestSim: Float = -1
            for entry in existingCentroids {
                let s = dot(bucket.normMean, entry.normMean)
                if s > bestSim { bestSim = s; bestPID = entry.pid }
            }
            if bestSim >= mergeThreshold, let pid = bestPID {
                for faceID in bucket.members { assignments[faceID] = pid }
                continue
            }
            // A group with nothing allowed to found a person behind it has to
            // be big enough to stand on its own; otherwise its faces wait in
            // the bucket, and the next scan re-considers them against whatever
            // people exist by then.
            guard bucket.hasFounder || bucket.count >= (minimumPoorGroupSize ?? .max) else {
                for faceID in bucket.members { assignments[faceID] = Self.unsortedPersonID }
                continue
            }
            let pid = UUID().uuidString
            newPersons.append(PersonSeed(personID: pid,
                                         coverAssetID: bucket.coverAssetID,
                                         coverFaceID: bucket.coverFaceID))
            for faceID in bucket.members { assignments[faceID] = pid }
        }
        return Result(newPersons: newPersons, assignments: assignments)
    }

    /// One L2-normalised centroid per person from their stored faces.
    static func centroids(of faces: [FaceObservation]) -> [String: [Float]] {
        var sums: [String: [Float]] = [:]
        var counts: [String: Int] = [:]
        for face in faces where !face.embedding.isEmpty {
            guard let pid = face.personID else { continue }
            if let existing = sums[pid], existing.count == face.embedding.count {
                var added = [Float](repeating: 0, count: existing.count)
                vDSP_vadd(existing, 1, face.embedding, 1, &added, 1, vDSP_Length(existing.count))
                sums[pid] = added
                counts[pid]! += 1
            } else if sums[pid] == nil {
                sums[pid] = face.embedding
                counts[pid] = 1
            }
        }
        return sums.reduce(into: [:]) { result, entry in
            var mean = [Float](repeating: 0, count: entry.value.count)
            var divisor = Float(counts[entry.key] ?? 1)
            vDSP_vsdiv(entry.value, 1, &divisor, &mean, 1, vDSP_Length(mean.count))
            result[entry.key] = FaceEmbedder.l2normalized(mean)
        }
    }

    /// Pairs of existing people whose centroids are close enough to be the
    /// same person — at or above `mergeThreshold − margin`. The incremental
    /// path never merges existing clusters on its own, so these are surfaced
    /// as suggestions. Most similar first, capped at `limit`.
    static func mergeCandidates(
        centroids: [String: [Float]],
        threshold: Float = FaceClusterer.defaultThreshold,
        margin: Float = 0.08,
        limit: Int = 20
    ) -> [(a: String, b: String, similarity: Float)] {
        let floor = mergeThreshold(for: threshold) - margin
        let ids = centroids.keys.sorted()
        var pairs: [(a: String, b: String, similarity: Float)] = []
        for i in ids.indices {
            for j in (i + 1)..<ids.count {
                guard let x = centroids[ids[i]], let y = centroids[ids[j]],
                      x.count == y.count, !x.isEmpty else { continue }
                var sim: Float = 0
                vDSP_dotpr(x, 1, y, 1, &sim, vDSP_Length(x.count))
                if sim >= floor { pairs.append((ids[i], ids[j], sim)) }
            }
        }
        pairs.sort { $0.similarity > $1.similarity }
        return Array(pairs.prefix(limit))
    }

    /// Merges buckets whose centroids clear `threshold` until no pair does.
    /// Each pass scans every pair once; a bucket that absorbs another keeps
    /// scanning with its updated centroid, and a pass that merges nothing
    /// ends the loop. That is a few O(k²) passes in practice, instead of
    /// restarting from the first pair after every single merge (cubic in
    /// the cluster count).
    private func mergeToFixpoint(_ buckets: inout [Bucket], threshold: Float) {
        var merged = true
        while merged {
            merged = false
            var i = 0
            while i < buckets.count {
                var j = i + 1
                while j < buckets.count {
                    if dot(buckets[i].normMean, buckets[j].normMean) >= threshold {
                        buckets[i].merge(buckets[j])
                        buckets.remove(at: j)
                        merged = true
                    } else {
                        j += 1
                    }
                }
                i += 1
            }
        }
    }

    private func dot(_ a: [Float], _ b: [Float]) -> Float {
        guard a.count == b.count, !a.isEmpty else { return -1 }
        var result: Float = 0
        vDSP_dotpr(a, 1, b, 1, &result, vDSP_Length(a.count))
        return result
    }
}

#if DEBUG
// MARK: - DEBUG band diagnostic (fix-58)

extension FaceClusterer {

    /// One person as the band diagnostic sees it. `label` stands in for the
    /// user-typed name — equal labels mean the owner typed the same name on both
    /// people, nil means unnamed — so no name, asset id or face id ever reaches
    /// this function or its output.
    struct DebugCluster {
        let label: Int?
        /// Every face's capture quality, for the size and quality percentiles.
        let qualities: [Float]
        /// The person's L2-normalised centroid over *all* their faces — the same
        /// vector `centroids(of:)` hands the merge suggestions.
        let centroid: [Float]
        /// Best-by-quality member embeddings, capped by the caller.
        let sample: [[Float]]
    }

    /// The `[people]` report, as lines. Pure: the caller reads the store and
    /// maps names to ordinals, this only counts.
    ///
    /// Pairs are formed over *named* people only — SAME = two people the owner
    /// gave the same name (so they are one person the grouping split), DIFF =
    /// two people with different names. Every score is a **cosine similarity
    /// between L2-normalised vectors** (1 = identical, higher = closer), the one
    /// convention `assign`, `mergeToFixpoint` and `mergeCandidates` use — never
    /// a distance.
    static func debugGroupingReport(clusters: [DebugCluster],
                                    unsortedQualities: [Float] = [],
                                    promotedFromUnsorted: Int = 0,
                                    threshold: Float = FaceClusterer.defaultThreshold,
                                    maxPairLines: Int = 20) -> [String] {
        let merge2 = mergeThreshold(for: threshold)
        let suggest = merge2 - 0.08
        let sizes = clusters.map { Float($0.qualities.count) }.sorted()
        let quality = clusters.flatMap(\.qualities).sorted()

        var out: [String] = []
        out.append(String(format: "[people] persons=%d singletons=%d faces=%.0f "
                          + "facesPerPerson p10=%.0f p50=%.0f p90=%.0f max=%.0f",
                          clusters.count, sizes.filter { $0 == 1 }.count, sizes.reduce(0, +),
                          pct(sizes, 0.10), pct(sizes, 0.50), pct(sizes, 0.90), pct(sizes, 1)))
        out.append(String(format: "[people] quality p10=%.2f p50=%.2f p90=%.2f | "
                          + "scores are cosine similarity on L2-normalised embeddings "
                          + "(1 = identical); assign>=%.3f stage2merge>=%.3f suggestFloor>=%.3f",
                          pct(quality, 0.10), pct(quality, 0.50), pct(quality, 0.90),
                          threshold, merge2, suggest))
        if !unsortedQualities.isEmpty || promotedFromUnsorted > 0 {
            // Anything under the floor was held back for its quality; the rest
            // got there on yaw alone. `promotedLastPass` is how many faces the
            // last clustering pass took *out* of the bucket and gave to a
            // person — the number that says whether the bucket is draining.
            let poor = unsortedQualities.count { $0 < minFoundingQuality }
            out.append(String(format: "[people] unsorted=%d heldForQuality=%d heldForYaw=%d "
                              + "promotedLastPass=%d (floors: quality>=%.2f yaw<%.0f°)",
                              unsortedQualities.count, poor, unsortedQualities.count - poor,
                              promotedFromUnsorted, minFoundingQuality, maxFoundingYaw))
        }

        // Sweep floors: a small grid around the thresholds in force.
        let centroidGrid: [Float] = [threshold - 0.10, threshold - 0.05, threshold, merge2]
        let top3Grid: [Float] = [threshold, threshold + 0.05, threshold + 0.10, threshold + 0.15]
        let mutualGrid: [Float] = [threshold, merge2]
        // Both k values, because two compact clusters produce exactly one
        // mutual-nearest pair: k >= 2 only fires when a cluster is genuinely
        // multi-modal, which is the case this whole diagnostic is chasing.
        let mutualKs = [1, 2]

        let named = clusters.indices.filter { clusters[$0].label != nil }
        var pairs: [DebugPair] = []
        for x in named.indices {
            for y in (x + 1)..<named.count {
                pairs.append(pair(clusters[named[x]], clusters[named[y]],
                                  a: named[x], b: named[y],
                                  threshold: threshold, mutualFloors: mutualGrid))
            }
        }
        let same = pairs.filter(\.same)
        let diff = pairs.filter { !$0.same }
        let labels = Set(named.compactMap { clusters[$0].label }).count
        out.append(String(format: "[people] named=%d nameGroups=%d SAMEpairs=%d DIFFpairs=%d "
                          + "membersPerPerson<=%d",
                          named.count, labels, same.count, diff.count,
                          clusters.map(\.sample.count).max() ?? 0))
        guard !pairs.isEmpty else {
            out.append("[people] no named pair yet; give every fragment of one person the same name")
            return out
        }

        for (tag, set) in [("SAME", same), ("DIFF", diff)] where !set.isEmpty {
            out.append(band(tag, "centroid  ", set.map(\.centroid)))
            out.append(band(tag, "top3member", set.map(\.top3)))
            out.append(band(tag, "fracAbove ", set.map(\.fracAbove)))
        }

        for floor in centroidGrid {
            out.append(sweep(String(format: "centroid>=%.3f", floor), same, diff) {
                $0.centroid >= floor
            })
        }
        for floor in top3Grid {
            out.append(sweep(String(format: "top3member>=%.3f", floor), same, diff) {
                $0.top3 >= floor
            })
        }
        for (index, floor) in mutualGrid.enumerated() {
            for k in mutualKs {
                out.append(sweep(String(format: "mutualMembers>=%.3f k>=%d", floor, k),
                                 same, diff) { $0.mutual[index] >= k })
            }
        }

        out += nearestPersonLines(clusters, maxLines: maxPairLines)

        // Furthest-apart SAME pairs first: those are the splits to explain.
        for entry in same.sorted(by: { $0.centroid < $1.centroid }).prefix(maxPairLines) {
            let a = clusters[entry.a], b = clusters[entry.b]
            out.append(String(format: "[people] pair L%d P%02dxP%02d n=%d,%d qmax=%.2f,%.2f "
                              + "cent=%.3f top3=%.3f frac=%.2f mutual@%.3f=%d",
                              a.label ?? -1, entry.a, entry.b,
                              a.qualities.count, b.qualities.count,
                              a.qualities.max() ?? 0, b.qualities.max() ?? 0,
                              entry.centroid, entry.top3, entry.fracAbove,
                              mutualGrid.first ?? threshold, entry.mutual.first ?? 0))
        }
        return out
    }

    // MARK: - DEBUG what-if table (fix-66)

    /// Above this many faces the simulation is skipped rather than slowing a
    /// Debug build's People reload down.
    private static let whatIfFaceCap = 50_000

    /// What the owner's own faces would group into under the rules this round
    /// chose between. Clusters every stored face from scratch, in memory, once
    /// per rule; writes nothing and touches no store.
    ///
    /// "Poor" here is **capture quality alone**. Yaw lives on Vision's
    /// observation and is never stored, so a sharp side-on face counts as a
    /// good one in every row — on the owner's device that was 249 of the 642
    /// faces the shipped rule held back. So each row understates the effect by
    /// about that much, and the rows are honest against *each other*, which is
    /// what a constant gets chosen from.
    ///
    /// ponytail: five from-scratch clusterings on the detached task that has
    /// already read the faces, bounded by `whatIfFaceCap` and timed in the
    /// header so a library where this stops being free says so.
    static func debugWhatIfLines(faces: [FaceObservation],
                                 threshold: Float = FaceClusterer.defaultThreshold) -> [String] {
        guard !faces.isEmpty, faces.count <= whatIfFaceCap else { return [] }
        let clusterer = FaceClusterer()
        let poorAware = faces.map { withFounding($0, $0.quality >= minFoundingQuality) }
        let everyone = faces.map { withFounding($0, true) }

        var rows: [String] = []
        let elapsed = ContinuousClock().measure {
            rows.append(whatIfLine("everyoneMayFound", clusterer.assign(
                newFaces: everyone, existingFaces: [],
                threshold: threshold, minimumPoorGroupSize: 1)))
            rows.append(whatIfLine("poorMayOnlyJoin", clusterer.assign(
                newFaces: poorAware, existingFaces: [],
                threshold: threshold, minimumPoorGroupSize: nil)))
            for size in [1, 2, 3] {
                rows.append(whatIfLine("poorGroup>=\(size)", clusterer.assign(
                    newFaces: poorAware, existingFaces: [],
                    threshold: threshold, minimumPoorGroupSize: size)))
            }
        }
        let seconds = Double(elapsed.components.seconds)
            + Double(elapsed.components.attoseconds) / 1e18
        return [String(format: "[people] what-if n=%d from scratch in %.2fs, nothing written; "
                       + "poor = quality<%.2f only, yaw is not stored so every row understates it",
                       faces.count, seconds, minFoundingQuality)] + rows
    }

    private static func withFounding(_ face: FaceObservation, _ canFound: Bool) -> FaceObservation {
        var copy = face
        copy.canFoundPerson = canFound
        return copy
    }

    private static func whatIfLine(_ rule: String, _ result: Result) -> String {
        var sizes: [String: Int] = [:]
        var unsorted = 0
        for personID in result.assignments.values {
            if personID == unsortedPersonID { unsorted += 1 } else { sizes[personID, default: 0] += 1 }
        }
        let counts = sizes.values.sorted()
        return String(format: "[people] what-if %@ persons=%d singletons=%d unsorted=%d max=%d "
                      + "facesInPeople>=5=%d",
                      rule.padding(toLength: 16, withPad: " ", startingAt: 0),
                      counts.count, counts.count { $0 == 1 }, unsorted,
                      counts.last ?? 0, counts.filter { $0 >= 5 }.reduce(0, +))
    }

    // MARK: - DEBUG nearest-person ranking

    /// A cluster this small is a fragment: a few faces the grouping broke off
    /// somebody who also has a proper cluster. The device numbers put 139 of
    /// 220 people at one face.
    private static let fragmentMaxFaces = 3
    /// How far ahead of the runner-up the nearest person has to be before an
    /// automatic "file it there" rule would fire. Nothing uses these yet —
    /// they are the grid this report sweeps.
    private static let marginGrid: [Float] = [0.03, 0.05, 0.08, 0.10]

    /// Could a fragment be filed automatically into the person it belongs to?
    /// For every small named cluster this ranks every *other* person by
    /// centroid similarity and reports where the bigger cluster of the same
    /// name landed, then counts what the margin rule would get right and
    /// wrong. A wrong answer here files somebody's face under another name,
    /// so the wrong column is the one that decides whether the rule ships.
    ///
    /// ponytail: fragments × persons dot products on top of the pair pass this
    /// report already runs, same DEBUG-only cost bounds.
    private static func nearestPersonLines(_ clusters: [DebugCluster], maxLines: Int) -> [String] {
        var fragments = 0
        var rank1 = 0
        var right = [Int](repeating: 0, count: marginGrid.count)
        var wrong = [Int](repeating: 0, count: marginGrid.count)
        var lines: [(rank: Int, text: String)] = []

        for index in clusters.indices {
            guard let label = clusters[index].label,
                  clusters[index].qualities.count <= fragmentMaxFaces else { continue }
            let ranked = clusters.indices
                .filter { $0 != index }
                .map { ($0, sim(clusters[index].centroid, clusters[$0].centroid)) }
                .sorted { $0.1 > $1.1 }
            guard let top = ranked.first else { continue }
            let runnerUp = ranked.count > 1 ? ranked[1].1 : -1
            let margin = top.1 - runnerUp
            let winner = clusters[top.0].label
            fragments += 1
            if winner == label { rank1 += 1 }
            for (slot, floor) in marginGrid.enumerated() where margin >= floor {
                if winner == label { right[slot] += 1 } else if winner != nil { wrong[slot] += 1 }
            }
            // The same name on a bigger cluster is the answer the rule should
            // have found; without one there is nothing to rank against.
            guard let target = clusters.indices
                    .filter({ $0 != index && clusters[$0].label == label })
                    .max(by: { clusters[$0].qualities.count < clusters[$1].qualities.count }),
                  let position = ranked.firstIndex(where: { $0.0 == target })
            else { continue }
            lines.append((position + 1, String(
                format: "[people] nearest L%d P%02d→P%02d rank=%d/%d top1=%.3f top2=%.3f margin=%.3f",
                label, index, target, position + 1, ranked.count, top.1, runnerUp, margin)))
        }
        guard fragments > 0 else { return [] }

        // Worst rank first: a fragment whose own person is not even close is
        // the case no margin can rescue.
        var out = lines.sorted { $0.rank > $1.rank }.prefix(maxLines).map(\.text)
        var summary = String(format: "[people] autofile fragments<=%dfaces n=%d rank1=%d",
                             fragmentMaxFaces, fragments, rank1)
        for (slot, floor) in marginGrid.enumerated() {
            summary += String(format: " | margin>=%.2f right=%d wrong=%d",
                              floor, right[slot], wrong[slot])
        }
        out.append(summary)
        return out
    }

    // MARK: - DEBUG helpers

    private struct DebugPair {
        let a: Int, b: Int
        let same: Bool
        let centroid: Float
        /// Mean of the three highest member–member similarities across the pair.
        let top3: Float
        /// Fraction of cross member pairs at or above the assignment threshold.
        let fracAbove: Float
        /// Mutual-nearest member pairs at or above each floor handed in.
        let mutual: [Int]
    }

    private static func pair(_ a: DebugCluster, _ b: DebugCluster,
                             a index: Int, b other: Int,
                             threshold: Float, mutualFloors: [Float]) -> DebugPair {
        var cross: [Float] = []
        var bestForA = [Float](repeating: -1, count: a.sample.count)
        var argForA = [Int](repeating: -1, count: a.sample.count)
        var bestForB = [Float](repeating: -1, count: b.sample.count)
        var argForB = [Int](repeating: -1, count: b.sample.count)
        for (i, va) in a.sample.enumerated() {
            for (j, vb) in b.sample.enumerated() {
                let s = sim(va, vb)
                cross.append(s)
                if s > bestForA[i] { bestForA[i] = s; argForA[i] = j }
                if s > bestForB[j] { bestForB[j] = s; argForB[j] = i }
            }
        }
        let top = cross.sorted(by: >).prefix(3)
        let mutual = mutualFloors.map { floor in
            a.sample.indices.filter { i in
                let j = argForA[i]
                return j >= 0 && argForB[j] == i && bestForA[i] >= floor
            }.count
        }
        return DebugPair(
            a: index, b: other,
            same: a.label != nil && a.label == b.label,
            centroid: sim(a.centroid, b.centroid),
            top3: top.isEmpty ? -1 : top.reduce(0, +) / Float(top.count),
            fracAbove: cross.isEmpty ? 0
                : Float(cross.filter { $0 >= threshold }.count) / Float(cross.count),
            mutual: mutual
        )
    }

    private static func band(_ tag: String, _ what: String, _ values: [Float]) -> String {
        let v = values.sorted()
        return String(format: "[people] %@ %@ n=%d min=%.3f p10=%.3f p50=%.3f p90=%.3f max=%.3f",
                      tag, what, v.count,
                      pct(v, 0), pct(v, 0.10), pct(v, 0.50), pct(v, 0.90), pct(v, 1))
    }

    private static func sweep(_ rule: String,
                              _ same: [DebugPair], _ diff: [DebugPair],
                              _ merges: (DebugPair) -> Bool) -> String {
        String(format: "[people] would-merge %@ same=%d/%d diff=%d/%d",
               rule, same.filter(merges).count, same.count,
               diff.filter(merges).count, diff.count)
    }

    /// Nearest-rank percentile of an already-sorted array.
    private static func pct(_ sorted: [Float], _ p: Double) -> Float {
        guard !sorted.isEmpty else { return 0 }
        let i = Int((Double(sorted.count - 1) * p).rounded())
        return sorted[min(max(i, 0), sorted.count - 1)]
    }

    private static func sim(_ a: [Float], _ b: [Float]) -> Float {
        guard a.count == b.count, !a.isEmpty else { return -1 }
        var s: Float = 0
        vDSP_dotpr(a, 1, b, 1, &s, vDSP_Length(a.count))
        return s
    }
}
#endif

/// A growing cluster: the summed embedding (for a running centroid), its member
/// face ids, and the highest-quality face seen (used as the cover).
private final class Bucket {
    private(set) var sum: [Float]
    private(set) var count: Int
    private(set) var members: [String]
    private(set) var normMean: [Float]
    private(set) var bestQuality: Float
    private(set) var coverAssetID: String
    private(set) var coverFaceID: String
    /// Whether any member is allowed to start a person. A group of held-back
    /// faces alone has to clear `minimumPoorGroupSize` to become one.
    private(set) var hasFounder: Bool

    init(face: FaceObservation) {
        sum = face.embedding
        count = 1
        members = [face.faceID]
        normMean = FaceEmbedder.l2normalized(face.embedding)
        bestQuality = face.quality
        hasFounder = face.canFoundPerson
        coverAssetID = face.localIdentifier
        coverFaceID = face.faceID
    }

    func add(_ face: FaceObservation) {
        sum = Bucket.add(sum, face.embedding)
        count += 1
        members.append(face.faceID)
        hasFounder = hasFounder || face.canFoundPerson
        if face.quality > bestQuality {
            bestQuality = face.quality
            coverAssetID = face.localIdentifier
            coverFaceID = face.faceID
        }
        recomputeMean()
    }

    func merge(_ other: Bucket) {
        sum = Bucket.add(sum, other.sum)
        count += other.count
        members.append(contentsOf: other.members)
        hasFounder = hasFounder || other.hasFounder
        if other.bestQuality > bestQuality {
            bestQuality = other.bestQuality
            coverAssetID = other.coverAssetID
            coverFaceID = other.coverFaceID
        }
        recomputeMean()
    }

    private func recomputeMean() {
        var mean = [Float](repeating: 0, count: sum.count)
        var divisor = Float(count)
        vDSP_vsdiv(sum, 1, &divisor, &mean, 1, vDSP_Length(sum.count))
        normMean = FaceEmbedder.l2normalized(mean)
    }

    private static func add(_ a: [Float], _ b: [Float]) -> [Float] {
        var out = [Float](repeating: 0, count: a.count)
        vDSP_vadd(a, 1, b, 1, &out, 1, vDSP_Length(a.count))
        return out
    }
}
