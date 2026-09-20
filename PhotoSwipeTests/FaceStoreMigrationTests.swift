import Accelerate
import CoreGraphics
import CoreML
import SwiftData
import UIKit
import XCTest
@testable import PhotoSwipe

final class FaceStoreMigrationTests: XCTestCase {
    func testFingerprintPreservesMatchingRowsAndWipesMismatch() async throws {
        let schema = Schema([FaceRow.self, PersonRow.self, ScannedAssetRow.self, FaceMetadata.self])
        let container = try ModelContainer(
            for: schema,
            configurations: ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        )
        let store = FaceStore(modelContainer: container)

        try await store.prepareFaceEmbeddings(modelFingerprint: "auraface:a")
        try await store.insert(faces: [], scannedAssetIDs: ["asset"], at: .now)
        try await store.prepareFaceEmbeddings(modelFingerprint: "auraface:a")
        let preserved = try await store.scannedAssetIdentifiers()
        XCTAssertEqual(preserved, ["asset"])

        try await store.prepareFaceEmbeddings(modelFingerprint: "auraface:b")
        let wiped = try await store.scannedAssetIdentifiers()
        XCTAssertTrue(wiped.isEmpty)
    }

    /// `FaceContainer` calls `fatalError` when the store will not open, so a
    /// model change that needs a migration plan crashes the app on launch
    /// rather than degrading. This writes a real file-backed store, drops that
    /// container, and opens the file again with a second one: the scanned
    /// assets, the face quality and the cluster assignment all have to survive.
    ///
    /// `PHOTOSWIPE_FACE_STORE` puts the store at a chosen path and keeps it
    /// afterwards: pointed at a new path it writes one, pointed at a store an
    /// earlier build wrote it only reads. That pair is the migration check.
    func testAnOnDiskStoreReopensWithItsRowsIntact() async throws {
        let kept = ProcessInfo.processInfo.environment["PHOTOSWIPE_FACE_STORE"]
        let url = kept.map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.temporaryDirectory
                .appendingPathComponent("face-reopen-\(UUID().uuidString).store")
        print("[store] \(url.path)")
        if kept == nil {
            addTeardownBlock {
                for suffix in ["", "-shm", "-wal"] {
                    try? FileManager.default.removeItem(atPath: url.path + suffix)
                }
            }
        }

        let store = FaceStore(modelContainer: try Self.container(at: url))
        try await store.prepareFaceEmbeddings(modelFingerprint: Self.reopenFingerprint)
        if try await store.scannedAssetIdentifiers().isEmpty {
            try await store.insert(faces: [Self.reopenFace],
                                   scannedAssetIDs: ["asset", "faceless"],
                                   at: .now)
        }

        let reopened = FaceStore(modelContainer: try Self.container(at: url))
        // The same fingerprint, so `prepare` keeps the rows instead of wiping.
        try await reopened.prepareFaceEmbeddings(modelFingerprint: Self.reopenFingerprint)
        let scanned = try await reopened.scannedAssetIdentifiers()
        let quality = try await reopened.bestFaceQualityByAsset()
        let clustered = try await reopened.clusteredFaces()
        XCTAssertEqual(scanned, ["asset", "faceless"])
        XCTAssertEqual(quality, ["asset": 0.75])
        XCTAssertEqual(clustered.map(\.personID), ["person"])
    }

    private static let reopenFingerprint = "auraface:reopen"

    private static var reopenFace: FaceObservation {
        var embedding = [Float](repeating: 0, count: 512)
        embedding[0] = 1
        return FaceObservation(localIdentifier: "asset",
                               faceIndex: 0,
                               embedding: embedding,
                               quality: 0.75,
                               boundingBox: CGRect(x: 0.1, y: 0.2, width: 0.3, height: 0.4),
                               personID: "person")
    }

    private static func container(at url: URL) throws -> ModelContainer {
        let schema = Schema([FaceRow.self, PersonRow.self, ScannedAssetRow.self, FaceMetadata.self])
        return try ModelContainer(
            for: schema,
            configurations: ModelConfiguration(schema: schema, url: url)
        )
    }
}

/// Faces the scan holds back (fix-64, fix-66): a side-on or poor face groups
/// like any other, but it may not be the only reason a person exists. Groups
/// that earn nobody stay in the unsorted bucket, which is a reserved person id
/// and not a person.
final class FaceUnsortedAssignmentTests: XCTestCase {
    private static let dimension = 512

    func testAHeldBackFaceJoinsACloseEnoughPersonButNeverStartsOne() {
        let identity = Self.unitVector()
        let existing = Self.face("a", embedding: identity, personID: "p")
        let clusterer = FaceClusterer()

        // Close to the person: it joins, exactly like any other face.
        let near = Self.face("b", embedding: Self.blend(identity, Self.unitVector(), 0.3),
                             canFound: false)
        XCTAssertEqual(clusterer.assign(newFaces: [near], existingFaces: [existing])
            .assignments[near.faceID], "p")

        // Nothing like anybody: it waits in the bucket instead of becoming a
        // person of its own.
        let stranger = Self.face("c", embedding: Self.unitVector(), canFound: false)
        let result = clusterer.assign(newFaces: [stranger], existingFaces: [existing])
        XCTAssertEqual(result.assignments[stranger.faceID], FaceClusterer.unsortedPersonID)
        XCTAssertTrue(result.newPersons.isEmpty, "a held-back face must not start a person")

        // A good face in the same position does start one.
        let frontal = Self.face("d", embedding: Self.unitVector())
        let founded = clusterer.assign(newFaces: [frontal], existingFaces: [existing])
        XCTAssertEqual(founded.newPersons.count, 1)
        XCTAssertEqual(founded.assignments[frontal.faceID], founded.newPersons.first?.personID)
    }

    /// What the rest of the app sees: the bucket is not in the people, its
    /// photos stay scanned, its faces are still offered for joining (and only
    /// for joining), and the move from fix 62 files them.
    func testTheUnsortedBucketIsNotAPerson() async throws {
        let store = try await Self.emptyStore()
        let person = Self.face("a", embedding: Self.unitVector())
        let held = Self.face("b", embedding: Self.unitVector(), canFound: false)
        try await store.insert(faces: [person, held], scannedAssetIDs: ["a", "b"], at: .now)
        try await store.applyClustering(
            newPersons: [PersonSeed(personID: "p", coverAssetID: "a", coverFaceID: person.faceID)],
            assignments: [person.faceID: "p",
                          held.faceID: FaceClusterer.unsortedPersonID],
            at: .now
        )

        let people = try await store.clusters()
        XCTAssertEqual(people.map(\.personID), ["p"], "the bucket must not be counted as a person")
        let withBucket = try await store.clusters(includingUnsorted: true)
        let bucket = try XCTUnwrap(withBucket.first { $0.isUnsorted })
        XCTAssertEqual(bucket.displayName, "Unsorted faces")
        XCTAssertEqual(bucket.photoIDs, ["b"])
        XCTAssertNotNil(bucket.coverFaceID, "the tile needs a face to show")
        let centroidFaces = try await store.clusteredFaces()
        XCTAssertEqual(centroidFaces.map(\.faceID), [person.faceID],
                       "the bucket must not get a centroid of its own")

        // The photo stays scanned, so nothing re-detects or re-embeds it, and
        // the face comes back only as a candidate to join a person.
        let scanned = try await store.scannedAssetIdentifiers()
        XCTAssertEqual(scanned, ["a", "b"])
        let pending = try await store.unclusteredFaces()
        XCTAssertEqual(pending.map(\.faceID), [held.faceID])
        XCTAssertEqual(pending.first?.canFoundPerson, false)

        // And the owner can file it by hand, with no cannot-link left behind
        // naming a bucket.
        try await store.move(personID: FaceClusterer.unsortedPersonID,
                             assetIDs: ["b"], into: "p", at: .now)
        let after = try await store.clusters(includingUnsorted: true)
        XCTAssertEqual(after.count, 1)
        XCTAssertEqual(after.first?.photoIDs, ["a", "b"])
        let dismissed = try await store.dismissedMergePairs()
        XCTAssertTrue(dismissed.isEmpty)
    }

    /// The first scan of an empty library, through the steps the scan really
    /// takes: detection decides the flag, `insert` persists the batch, and
    /// clustering happens afterwards off `unclusteredFaces()`. The flag has to
    /// survive that round trip — it did not, and every held-back face founded a
    /// person of its own.
    func testAFirstScanParksSideOnAndPoorFacesInTheBucket() async throws {
        let store = try await Self.emptyStore()
        // Vision hands yaw in radians, nil when it reports none.
        let radians = { (degrees: Double) in degrees * .pi / 180 }
        let scanned = [
            Self.scanFace("frontal", yaw: 0, quality: 0.80),
            Self.scanFace("frontal2", yaw: radians(20), quality: 0.60),
            Self.scanFace("profile", yaw: radians(90), quality: 0.80),
            Self.scanFace("quarter", yaw: radians(45), quality: 0.90),
            Self.scanFace("poor", yaw: nil, quality: 0.20),
        ]
        try await store.insert(faces: scanned,
                               scannedAssetIDs: scanned.map(\.localIdentifier), at: .now)
        _ = try await Self.recluster(store)

        let people = try await store.clusters()
        XCTAssertEqual(people.count, 2, "only the two frontal faces may start people")
        XCTAssertEqual(people.flatMap(\.photoIDs).sorted(), ["frontal", "frontal2"])
        let bucket = try await XCTUnwrapBucket(store)
        XCTAssertEqual(bucket.photoIDs, ["poor", "profile", "quarter"],
                       "45° of yaw is held back, and so is quality under the floor")
        XCTAssertEqual(bucket.faceCount, 3)
    }

    /// A group of held-back faces that clearly match each other is a person,
    /// as it was before the bucket existed. Under the old rule none of them
    /// could seed a bucket at all, so the whole identity was lost.
    func testPoorFacesThatMatchEachOtherFormAPersonTheOldRuleThrewAway() {
        let faces = Self.poorFaces(of: Self.unitVector(), count: 12)
        let clusterer = FaceClusterer()

        let now = clusterer.assign(newFaces: faces, existingFaces: [])
        XCTAssertEqual(now.newPersons.count, 1, "twelve matching faces are a person")
        XCTAssertEqual(Set(now.assignments.values).count, 1)
        XCTAssertFalse(now.assignments.values.contains(FaceClusterer.unsortedPersonID))

        let before = clusterer.assign(newFaces: faces, existingFaces: [], minimumPoorGroupSize: nil)
        XCTAssertTrue(before.newPersons.isEmpty)
        XCTAssertEqual(Set(before.assignments.values), [FaceClusterer.unsortedPersonID],
                       "the pre-fix-66 rule parked every one of them")
    }

    /// The same twelve faces, with their person already in the store: the
    /// group rejoins them instead of founding a lookalike, and everything the
    /// owner set on that person survives.
    func testAPoorGroupRejoinsAnExistingNamedPerson() async throws {
        let store = try await Self.emptyStore()
        let identity = Self.unitVector()
        let known = Self.face("known", embedding: identity)
        let poor = Self.poorFaces(of: identity, count: 12)
        try await store.insert(faces: [known], scannedAssetIDs: ["known"], at: .now)
        try await store.applyClustering(
            newPersons: [PersonSeed(personID: "p", coverAssetID: "known",
                                    coverFaceID: known.faceID)],
            assignments: [known.faceID: "p"], at: .now
        )
        try await store.rename(personID: "p", to: "Ada")
        try await store.setHidden(personID: "p", true)

        try await store.insert(faces: poor, scannedAssetIDs: poor.map(\.localIdentifier), at: .now)
        let result = try await Self.recluster(store)

        XCTAssertTrue(result.newPersons.isEmpty, "the group belongs to somebody who exists")
        XCTAssertEqual(Set(poor.map { result.assignments[$0.faceID] }), ["p"])
        let people = try await store.clusters(includingUnsorted: true)
        XCTAssertEqual(people.count, 1)
        let person = try XCTUnwrap(people.first)
        XCTAssertEqual(person.name, "Ada")
        XCTAssertEqual(person.coverFaceID, known.faceID)
        XCTAssertTrue(person.isHidden)
        XCTAssertEqual(person.faceCount, 13)
    }

    /// Two people the owner already has stay two people, however close their
    /// centroids are: nothing in this path rewrites a face that belongs to
    /// somebody. Merging them is the suggestion he accepts by hand.
    func testTwoExistingPeopleAreNeverMergedAutomatically() async throws {
        let store = try await Self.emptyStore()
        let identity = Self.unitVector()
        let twins = ["x", "y"].map { Self.face($0, embedding: identity) }
        try await store.insert(faces: twins, scannedAssetIDs: ["x", "y"], at: .now)
        try await store.applyClustering(
            newPersons: ["p", "q"].map {
                PersonSeed(personID: $0, coverAssetID: nil, coverFaceID: nil)
            },
            assignments: [twins[0].faceID: "p", twins[1].faceID: "q"], at: .now
        )

        let newcomer = Self.face("z", embedding: Self.unitVector())
        try await store.insert(faces: [newcomer], scannedAssetIDs: ["z"], at: .now)
        let result = try await Self.recluster(store)

        XCTAssertNil(result.assignments[twins[0].faceID])
        XCTAssertNil(result.assignments[twins[1].faceID])
        let people = try await store.clusters()
        XCTAssertEqual(people.count, 3, "p, q and the newcomer")
    }

    /// A face the owner filed by hand is not offered to clustering at all, so
    /// no rule here can take it away from him again.
    func testHandFiledFacesAreNeverReclustered() async throws {
        let store = try await Self.emptyStore()
        let identity = Self.unitVector()
        let filed = Self.face("filed", embedding: Self.unitVector(), canFound: false)
        let poor = Self.poorFaces(of: identity, count: 12)
        try await store.insert(faces: [filed] + poor,
                               scannedAssetIDs: (["filed"] + poor.map(\.localIdentifier)), at: .now)
        // Exactly what "Select photos → Move to…" does with a bucket face.
        try await store.move(personID: FaceClusterer.unsortedPersonID,
                             assetIDs: ["filed"], into: nil, at: .now)
        let afterMove = try await store.clusters()
        let filedTo = try XCTUnwrap(afterMove.first?.personID)

        let pending = try await store.unclusteredFaces()
        XCTAssertFalse(pending.contains { $0.faceID == filed.faceID },
                       "a filed face must not reach assign()")
        let result = try await Self.recluster(store)
        XCTAssertNil(result.assignments[filed.faceID])
        let people = try await store.clusters()
        XCTAssertEqual(people.first { $0.personID == filedTo }?.photoIDs, ["filed"])
    }

    /// A poor face matching nothing is still a poor face: it waits.
    func testALonePoorFaceStaysUnsorted() {
        let lone = Self.face("a", embedding: Self.unitVector(), canFound: false)
        let result = FaceClusterer().assign(newFaces: [lone], existingFaces: [])
        XCTAssertTrue(result.newPersons.isEmpty)
        XCTAssertEqual(result.assignments[lone.faceID], FaceClusterer.unsortedPersonID)
    }

    /// The size rule itself, on the same two faces: a person at a minimum of
    /// two, back in the bucket at three.
    func testAPoorPairIsAPersonAtTwoAndUnsortedAtThree() {
        let centre = Self.unitVector()
        let pair = (0..<2).map {
            Self.face("p\($0)", embedding: Self.blend(centre, Self.unitVector(), 0.5),
                      canFound: false)
        }
        let clusterer = FaceClusterer()

        let atTwo = clusterer.assign(newFaces: pair, existingFaces: [], minimumPoorGroupSize: 2)
        XCTAssertEqual(atTwo.newPersons.count, 1)
        XCTAssertEqual(Set(atTwo.assignments.values).count, 1)

        let atThree = clusterer.assign(newFaces: pair, existingFaces: [], minimumPoorGroupSize: 3)
        XCTAssertTrue(atThree.newPersons.isEmpty)
        XCTAssertEqual(Set(atThree.assignments.values), [FaceClusterer.unsortedPersonID])
    }

    /// The overview has to print after a plain scan, before anybody is named,
    /// and it has to say how many faces the pass took out of the bucket.
    func testTheOverviewCountsHeldBackFacesWithNoNames() {
        let lines = FaceClusterer.debugGroupingReport(clusters: [],
                                                      unsortedQualities: [0.2, 0.3, 0.8, 0.9],
                                                      promotedFromUnsorted: 7)
        let unsorted = try? XCTUnwrap(lines.first { $0.contains("unsorted=") })
        XCTAssertEqual(unsorted?.contains(
            "unsorted=4 heldForQuality=2 heldForYaw=2 promotedLastPass=7"), true,
            lines.joined(separator: "\n"))

        // An emptied bucket still reports the promotion that emptied it.
        let drained = FaceClusterer.debugGroupingReport(clusters: [], promotedFromUnsorted: 3)
        XCTAssertEqual(drained.first { $0.contains("unsorted=") }?
            .contains("unsorted=0 heldForQuality=0 heldForYaw=0 promotedLastPass=3"), true,
            drained.joined(separator: "\n"))
    }

    // MARK: - Helpers

    private func XCTUnwrapBucket(_ store: FaceStore) async throws -> PersonCluster {
        let all = try await store.clusters(includingUnsorted: true)
        return try XCTUnwrap(all.first { $0.isUnsorted }, "no unsorted bucket at all")
    }

    /// An in-memory face index, armed so writes land.
    private static func emptyStore() async throws -> FaceStore {
        let schema = Schema([FaceRow.self, PersonRow.self, ScannedAssetRow.self, FaceMetadata.self])
        let container = try ModelContainer(
            for: schema,
            configurations: ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        )
        let store = FaceStore(modelContainer: container)
        try await store.prepareFaceEmbeddings(modelFingerprint: "test")
        return store
    }

    /// Exactly what `PeopleViewModel.reclusterIncremental` does after a scan.
    @discardableResult
    private static func recluster(_ store: FaceStore) async throws -> FaceClusterer.Result {
        let unclustered = try await store.unclusteredFaces()
        let existing = try await store.clusteredFaces()
        let result = FaceClusterer().assign(newFaces: unclustered, existingFaces: existing)
        try await store.applyClustering(newPersons: result.newPersons,
                                        assignments: result.assignments, at: .now)
        return result
    }

    /// A face as the scan produces it: the flag comes from the same decision
    /// `FaceIndexService` makes, on Vision's own units.
    private static func scanFace(_ assetID: String, yaw: Double?,
                                 quality: Float) -> FaceObservation {
        FaceObservation(localIdentifier: assetID, faceIndex: 0,
                        embedding: unitVector(), quality: quality,
                        boundingBox: CGRect(x: 0.4, y: 0.4, width: 0.2, height: 0.2),
                        personID: nil,
                        canFoundPerson: FaceClusterer.canFoundPerson(yaw: yaw, quality: quality))
    }

    private static func face(_ assetID: String, embedding: [Float],
                             personID: String? = nil, canFound: Bool = true) -> FaceObservation {
        FaceObservation(localIdentifier: assetID, faceIndex: 0, embedding: embedding,
                        quality: 0.5,
                        boundingBox: CGRect(x: 0.4, y: 0.4, width: 0.2, height: 0.2),
                        personID: personID, canFoundPerson: canFound)
    }

    private static func blend(_ base: [Float], _ other: [Float], _ weight: Float) -> [Float] {
        var scale = weight
        var out = [Float](repeating: 0, count: base.count)
        vDSP_vsma(other, 1, &scale, base, 1, &out, 1, vDSP_Length(base.count))
        return FaceEmbedder.l2normalized(out)
    }

    /// Faces of one identity in a pose the aligner handles badly: a shared
    /// offset away from the person plus one direction of noise each. Every
    /// direction is exactly orthogonal, so the three numbers that make this a
    /// test are the construction and not a sample of it —
    ///
    /// * face vs the identity's centroid **0.466**, under the 0.488 that would
    ///   let it join on its own;
    /// * face vs face **0.550**, over 0.488, so stage 1 groups them;
    /// * their averaged centroid vs the identity **0.607**, over the 0.548
    ///   stage 2 merges at.
    ///
    /// Weights: `1 : offset : noise` = 1 : 1.24 : 1.44 over 12 faces.
    private static func poorFaces(of identity: [Float], count: Int) -> [FaceObservation] {
        var basis = [identity, unitVector(orthogonalTo: [identity])]
        return (0..<count).map { i in
            let noise = unitVector(orthogonalTo: basis)
            basis.append(noise)
            var out = [Float](repeating: 0, count: dimension)
            for (vector, weight) in [(identity, Float(1)), (basis[1], 1.24), (noise, 1.44)] {
                var scale = weight
                vDSP_vsma(vector, 1, &scale, out, 1, &out, 1, vDSP_Length(dimension))
            }
            return face("poor-\(i)", embedding: FaceEmbedder.l2normalized(out), canFound: false)
        }
    }

    private static func unitVector() -> [Float] {
        FaceEmbedder.l2normalized((0..<dimension).map { _ in Float.random(in: -1...1) })
    }

    /// Gram-Schmidt: a random direction with every one of `basis` projected
    /// out of it. `basis` must already be orthonormal.
    private static func unitVector(orthogonalTo basis: [[Float]]) -> [Float] {
        var vector = unitVector()
        for base in basis {
            var projection: Float = 0
            vDSP_dotpr(vector, 1, base, 1, &projection, vDSP_Length(dimension))
            var scale = -projection
            vDSP_vsma(base, 1, &scale, vector, 1, &vector, 1, vDSP_Length(dimension))
        }
        return FaceEmbedder.l2normalized(vector)
    }
}

#if DEBUG
/// The DEBUG band diagnostic (fix-58) on planted labels: one identity split
/// across two people the owner named the same, plus a second identity with a
/// different name. The SAME band has to sit above the DIFF band, and the sweep
/// has to merge the one SAME pair and neither DIFF pair.
final class FaceGroupingDiagnosticTests: XCTestCase {
    private static let dimension = 512

    func testSameBandSitsAboveDiffBandOnPlantedLabels() throws {
        let identityA = Self.unitVector()
        let identityB = Self.unitVector()
        // Two sub-modes of A, 0.35 off its centre in different directions: a
        // person the greedy stage-1 pass splits by pose or lighting.
        let clusters = [
            Self.cluster(label: 0, around: Self.blend(identityA, Self.unitVector(), 0.35), count: 8),
            Self.cluster(label: 0, around: Self.blend(identityA, Self.unitVector(), 0.35), count: 4),
            Self.cluster(label: 1, around: identityB, count: 6),
        ]

        let lines = FaceClusterer.debugGroupingReport(clusters: clusters)
        print(lines.joined(separator: "\n"))

        let overview = try XCTUnwrap(lines.first)
        XCTAssertTrue(overview.contains("persons=3"), overview)
        XCTAssertTrue(overview.contains("faces=18"), overview)
        XCTAssertTrue(try XCTUnwrap(lines.first { $0.contains("SAMEpairs=") })
            .contains("SAMEpairs=1 DIFFpairs=2"))

        // The bands, from the owner's own labels: every same-name score above
        // every different-name score.
        for score in ["centroid", "top3member"] {
            let sameMin = try Self.value("min=", in: lines, tag: "SAME", score: score)
            let diffMax = try Self.value("max=", in: lines, tag: "DIFF", score: score)
            XCTAssertGreaterThan(sameMin, diffMax, "\(score): SAME band overlaps DIFF")
        }

        // Well-separated identities, so no rule should merge a DIFF pair, and
        // every rule except the k>=2 mutual one should catch the split. Two
        // compact clusters have exactly one mutual-nearest member pair, so
        // k>=2 is expected to miss here; on a real multi-modal person it is the
        // rule worth reading.
        let sweeps = lines.filter { $0.contains("would-merge") }
        XCTAssertEqual(sweeps.count, 12)
        for line in sweeps {
            XCTAssertTrue(line.contains("diff=0/2"), line)
            guard !line.contains("k>=2") else { continue }
            XCTAssertTrue(line.contains("same=1/1"), line)
        }
        XCTAssertEqual(lines.filter { $0.contains("] pair L") }.count, 1)
    }

    /// The nearest-person ranking: a two-face fragment of identity A, the big
    /// A cluster it broke off, and a differently-named identity B. The rule
    /// this measures would file the fragment into the person ranked first, so
    /// the fragment's own person has to be rank 1 and no margin may score a
    /// wrong hit.
    func testFragmentRanksItsOwnPersonFirst() throws {
        let identityA = Self.unitVector()
        let clusters = [
            Self.cluster(label: 0, around: identityA, count: 9),
            Self.cluster(label: 1, around: Self.unitVector(), count: 6),
            Self.cluster(label: 0, around: Self.blend(identityA, Self.unitVector(), 0.30), count: 2),
        ]

        let lines = FaceClusterer.debugGroupingReport(clusters: clusters)
        print(lines.joined(separator: "\n"))

        let nearest = try XCTUnwrap(lines.first { $0.contains("] nearest ") })
        XCTAssertTrue(nearest.hasPrefix("[people] nearest L0 P02→P00 rank=1/2 "), nearest)
        let summary = try XCTUnwrap(lines.first { $0.contains("autofile") })
        XCTAssertTrue(summary.contains("n=1 rank1=1"), summary)
        for floor in ["0.03", "0.05", "0.08", "0.10"] {
            XCTAssertTrue(summary.contains("margin>=\(floor) right=1 wrong=0"), summary)
        }
        // The big clusters are not fragments, so they contribute no lines.
        XCTAssertEqual(lines.filter { $0.contains("] nearest ") }.count, 1)
    }

    /// The what-if table on a planted store: six good faces of one identity and
    /// two poor ones of another. The rules have to disagree in the one way the
    /// constants are chosen from — whether the poor pair is a person.
    func testWhatIfTableSeparatesTheRules() throws {
        let good = Self.faces(around: Self.unitVector(), count: 6, quality: 0.80)
        let poor = Self.faces(around: Self.unitVector(), count: 2, quality: 0.20)
        let lines = FaceClusterer.debugWhatIfLines(faces: good + poor)
        print(lines.joined(separator: "\n"))

        XCTAssertEqual(lines.count, 6)
        XCTAssertTrue(try XCTUnwrap(lines.first).contains("what-if n=8"), lines[0])
        for (rule, expected) in [("everyoneMayFound", "persons=2 singletons=0 unsorted=0"),
                                 ("poorMayOnlyJoin", "persons=1 singletons=0 unsorted=2"),
                                 ("poorGroup>=1", "persons=2 singletons=0 unsorted=0"),
                                 ("poorGroup>=2", "persons=2 singletons=0 unsorted=0"),
                                 ("poorGroup>=3", "persons=1 singletons=0 unsorted=2")] {
            let line = try XCTUnwrap(lines.first { $0.contains("what-if \(rule) ") }, rule)
            XCTAssertTrue(line.contains(expected), line)
        }
    }

    /// Never prints a name: the labels are ordinals and the people are indices.
    func testReportCarriesNoIdentifiers() {
        let lines = FaceClusterer.debugGroupingReport(clusters: [
            Self.cluster(label: 0, around: Self.unitVector(), count: 2),
            Self.cluster(label: 0, around: Self.unitVector(), count: 2),
        ])
        for line in lines {
            XCTAssertTrue(line.hasPrefix("[people] "), line)
        }
    }

    // MARK: - Helpers

    private static func cluster(label: Int, around centre: [Float],
                                count: Int) -> FaceClusterer.DebugCluster {
        let members = (0..<count).map { _ in blend(centre, unitVector(), 0.12) }
        return FaceClusterer.DebugCluster(
            label: label,
            qualities: (0..<count).map { Float($0) / Float(count) },
            centroid: FaceEmbedder.l2normalized(mean(members)),
            sample: members
        )
    }

    /// A tight group of faces around `centre`, all at the same quality.
    private static func faces(around centre: [Float], count: Int,
                              quality: Float) -> [FaceObservation] {
        (0..<count).map { i in
            FaceObservation(localIdentifier: "q\(Int(quality * 100))-\(i)", faceIndex: 0,
                            embedding: blend(centre, unitVector(), 0.12), quality: quality,
                            boundingBox: CGRect(x: 0.4, y: 0.4, width: 0.2, height: 0.2),
                            personID: nil)
        }
    }

    /// `base` pulled `weight` of the way toward `other`, re-normalised.
    private static func blend(_ base: [Float], _ other: [Float], _ weight: Float) -> [Float] {
        var scale = weight
        var out = [Float](repeating: 0, count: base.count)
        vDSP_vsma(other, 1, &scale, base, 1, &out, 1, vDSP_Length(base.count))
        return FaceEmbedder.l2normalized(out)
    }

    private static func mean(_ vectors: [[Float]]) -> [Float] {
        var sum = [Float](repeating: 0, count: dimension)
        for vector in vectors {
            vDSP_vadd(sum, 1, vector, 1, &sum, 1, vDSP_Length(dimension))
        }
        var divisor = Float(vectors.count)
        var out = [Float](repeating: 0, count: dimension)
        vDSP_vsdiv(sum, 1, &divisor, &out, 1, vDSP_Length(dimension))
        return out
    }

    private static func unitVector() -> [Float] {
        FaceEmbedder.l2normalized((0..<dimension).map { _ in Float.random(in: -1...1) })
    }

    /// Reads one `key=` number out of the `tag` band line for `score`.
    private static func value(_ key: String, in lines: [String],
                              tag: String, score: String) throws -> Float {
        let line = try XCTUnwrap(lines.first { $0.contains("] \(tag) \(score)") },
                                 "no \(tag) \(score) line")
        let token = try XCTUnwrap(line.split(separator: " ").first { $0.hasPrefix(key) }, line)
        return try XCTUnwrap(Float(token.dropFirst(key.count)), line)
    }
}
#endif

/// People's half of the v6 numbers, which `SearchPerformanceTests` never
/// covered: what AuraFace costs per face, and what grouping costs per library.
///
/// **Run these on a device**, for the same reason the search ones say so — the
/// Simulator has no Neural Engine, so its Core ML timing is not a phone's.
/// Every measurement prints a line beginning with `[perf]`.
///
/// No time budget is asserted: nothing in the code or the notes states one for
/// People, and a budget set from Simulator numbers would be meaningless. The
/// owner's device run is what should set them.
final class FacePerformanceTests: XCTestCase {
    /// AuraFace's embedding width, and the dimension clustering works in.
    private static let dimension = 512
    /// Roughly a large personal library's worth of faces, and four times that.
    private static let faceCounts = [5_000, 20_000]
    private static let identities = 100
    /// The scale the deletion numbers are taken at: a 30,000-photo library
    /// where two thirds of the photos have a face in them.
    private static let scannedAssets = 30_000
    private static let storedFaces = 20_000
    private static let fingerprint = "perf"
    /// Noise added to an identity's centroid before re-normalising. Gives a
    /// same-identity cosine near 0.86, inside the 0.7–0.9 band real AuraFace
    /// embeddings of one person sit in, and comfortably over the pinned 0.488
    /// assignment threshold.
    private static let spread: Float = 0.6

    // MARK: - Embedding

    func testAuraFaceEmbeddingLatency() throws {
        // Gates on the provenance check rather than on `FaceEmbedder.shared`,
        // which would load the model and spend the cold measurement below.
        try XCTSkipUnless(
            FaceEmbedder.installedFingerprint() != nil,
            "AuraFace is not installed in this build; nothing to measure."
        )
        let input = try Self.alignedInput()
        let clock = ContinuousClock()

        // `shared` compiles and loads the model on first touch, so this covers
        // the load and the first prediction together — the same thing
        // `testColdLoadThenSteadyStateTextLatency` reports for the text tower.
        // Only honest once per process: anything that touched `FaceEmbedder`
        // earlier in the run has already paid it.
        var first: [Float]?
        let cold = clock.measure { first = FaceEmbedder.shared.embed(input) }
        let embedder = FaceEmbedder.shared
        XCTAssertEqual(try XCTUnwrap(first).count, Self.dimension)
        report("AuraFace cold load + first aligned face", cold)

        var samples: [Duration] = []
        for _ in 0..<10 {
            samples.append(clock.measure { _ = embedder.embed(input) })
        }
        report("AuraFace embedding, per aligned face", samples)
        // Alignment is excluded: FaceAligner needs a real VNFaceObservation's
        // landmarks, and the scan pays it per face on top of this.
    }

    // MARK: - Clustering

    func testClusteringSyntheticIdentities() throws {
        let clusterer = FaceClusterer()
        let clock = ContinuousClock()
        for count in Self.faceCounts {
            let faces = Self.faces(count: count)
            var samples: [Duration] = []
            var clusters = 0
            for _ in 0..<3 {
                samples.append(clock.measure {
                    clusters = clusterer.cluster(newFaces: faces, existing: []).newPersons.count
                })
            }
            report("clustering \(count) faces around \(Self.identities) identities "
                   + "(\(clusters) clusters)", samples)
            // Well-separated synthetic identities: the grouping should land
            // near the planted count, or the timing is of the wrong shape.
            XCTAssertEqual(Double(clusters), Double(Self.identities), accuracy: 20)
        }
    }

    // MARK: - Sustained load

    /// Opt-in probe of what a first full-library index does to the phone, for
    /// the owner's own understanding rather than for CI: it loops the real
    /// per-photo inference for N minutes and prints the thermal state and the
    /// throughput next to each other, so throttling shows up as photos per
    /// second falling as the state climbs.
    ///
    /// Skipped unless `PHOTOSWIPE_THERMAL_MINUTES` is set. `xcodebuild` forwards
    /// its **own** environment variables prefixed `TEST_RUNNER_` to the test
    /// process with the prefix stripped — as a trailing `TEST_RUNNER_…=10`
    /// argument it is only a build setting and never reaches the test, which is
    /// checked: the variable has to lead the command.
    ///
    /// ```
    /// TEST_RUNNER_PHOTOSWIPE_THERMAL_MINUTES=10 \
    ///   xcodebuild -project PhotoSwipe.xcodeproj -scheme PhotoSwipe \
    ///   -destination 'platform=iOS,name=<the iPhone>' \
    ///   -only-testing:PhotoSwipeTests/FacePerformanceTests/testSustainedIndexingLoad \
    ///   test
    /// ```
    ///
    /// A cable-connected run charges the phone, so the battery figures only
    /// mean something over wireless debugging; the thermal state and the
    /// throughput are valid either way. One `[thermal]` line every 30 s.
    ///
    /// The load is the three models the scan runs per photo — the image tower
    /// at its real input size, the Vision index pass (feature print, sharpness,
    /// aesthetics, classify/animals/text) on a working-size image, and AuraFace
    /// on an aligned face. Face *detection* is not driven: it needs a photo
    /// with a face in it, and the synthetic image has none.
    func testSustainedIndexingLoad() async throws {
        let minutes = ProcessInfo.processInfo.environment["PHOTOSWIPE_THERMAL_MINUTES"]
            .flatMap(Double.init)
        try XCTSkipUnless(
            minutes != nil,
            "Opt-in: lead the xcodebuild command with "
            + "TEST_RUNNER_PHOTOSWIPE_THERMAL_MINUTES=10 to run this."
        )
        let embedder = SearchEmbedder(bundle: .main)
        try XCTSkipUnless(
            embedder.availability == .ready && FaceEmbedder.installedFingerprint() != nil,
            "The search or AuraFace packages are not installed in this build; nothing to load with."
        )

        let towerImage = try Self.image(side: SearchEmbedder.imageSide)
        let visionImage = try Self.image(side: Self.workingImageSide)
        let alignedFace = try Self.alignedInput()
        let faceEmbedder = FaceEmbedder.shared
        await MainActor.run { UIDevice.current.isBatteryMonitoringEnabled = true }

        let clock = ContinuousClock()
        let start = clock.now
        var lastReport = start
        var photos = 0
        var photosAtLastReport = 0
        print("[thermal] 0s: \(await Self.stateLine()), running for \(minutes ?? 0) minutes")

        while Self.seconds(start.duration(to: clock.now)) < (minutes ?? 0) * 60 {
            _ = try await embedder.imageEmbedding(for: towerImage)
            _ = try await IndexVisionProcessor.shared.indexedAsset(
                localIdentifier: "thermal-\(photos)", image: visionImage,
                byteSize: 0, includeCategories: true
            )
            _ = faceEmbedder.embed(alignedFace)
            photos += 1

            let now = clock.now
            let window = Self.seconds(lastReport.duration(to: now))
            guard window >= 30 else { continue }
            let elapsed = Self.seconds(start.duration(to: now))
            print(String(format: "[thermal] %.0fs: %@, %.2f photos/s over the window, "
                         + "%.2f cumulative (%d photos)",
                         elapsed, await Self.stateLine(),
                         Double(photos - photosAtLastReport) / window,
                         Double(photos) / elapsed, photos))
            lastReport = now
            photosAtLastReport = photos
        }
        XCTAssertGreaterThan(photos, 0, "the probe never completed a photo's worth of work")
    }

    // MARK: - Deletion

    /// What one deletion costs the face index. Until this run People swept the
    /// whole index (and re-fetched the whole library) on every
    /// `libraryVersion` bump; the change observer now prunes just the removed
    /// identifiers. Both are timed on the same store so the two numbers are
    /// comparable, at a scale a real library reaches.
    func testPruneCostAtLibraryScale() async throws {
        let clock = ContinuousClock()

        var (store, assetIDs) = try await Self.populatedStore()
        let sweep = try await clock.measure { try await store.purge(keepingAssetIDs: Set(assetIDs)) }
        report("full sweep purge, \(Self.scannedAssets) scanned / \(Self.storedFaces) faces, "
               + "nothing removed", sweep)

        (store, assetIDs) = try await Self.populatedStore()
        let one = try await clock.measure { try await store.purge(removingAssetIDs: [assetIDs[0]]) }
        report("prune of 1 removed asset", one)

        (store, assetIDs) = try await Self.populatedStore()
        let hundred = try await clock.measure {
            try await store.purge(removingAssetIDs: Array(assetIDs.prefix(100)))
        }
        report("prune of 100 removed assets (\(Self.identities) people touched)", hundred)

        var clusters: [PersonCluster] = []
        let load = try await clock.measure { clusters = try await store.clusters() }
        report("clusters() over \(Self.storedFaces - 100) faces / \(Self.identities) people", load)
        XCTAssertEqual(clusters.count, Self.identities,
                       "every person still has faces at this scale, so none should have been removed")
        XCTAssertEqual(clusters.reduce(0) { $0 + $1.faceCount }, Self.storedFaces - 100)
    }

    // MARK: - Helpers

    /// A 30,000-scanned-asset store carrying 20,000 faces over `identities`
    /// people, in memory. Rows go in through a second context on the same
    /// container rather than `FaceStore.insert`, which looks every row up
    /// first — this is setup, and it is not what is timed.
    private static func populatedStore() async throws -> (FaceStore, [String]) {
        let schema = Schema([FaceRow.self, PersonRow.self, ScannedAssetRow.self, FaceMetadata.self])
        let container = try ModelContainer(
            for: schema,
            configurations: ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        )
        let context = ModelContext(container)
        let now = Date()
        context.insert(FaceMetadata(modelFingerprint: fingerprint))
        // One shared buffer: the purge paths never read the embedding column,
        // and 20,000 distinct 2 KB vectors would only slow the setup down.
        let embedding = Data(count: dimension * MemoryLayout<Float>.size)
        let assetIDs = (0..<scannedAssets).map { "asset-\($0)" }
        for (i, id) in assetIDs.enumerated() {
            context.insert(ScannedAssetRow(localIdentifier: id, scannedAt: now))
            guard i < storedFaces else { continue }
            context.insert(FaceRow(faceID: "\(id)#0", localIdentifier: id, faceIndex: 0,
                                   embedding: embedding, quality: Float(i % 100) / 100,
                                   bboxX: 0.4, bboxY: 0.4, bboxWidth: 0.2, bboxHeight: 0.2,
                                   personID: "person-\(i % identities)", scannedAt: now))
        }
        for person in 0..<identities {
            context.insert(PersonRow(personID: "person-\(person)", createdAt: now))
        }
        try context.save()
        let store = FaceStore(modelContainer: container)
        // Matches the metadata row above, so nothing is wiped.
        try await store.prepareFaceEmbeddings(modelFingerprint: fingerprint)
        return (store, assetIDs)
    }

    /// `FaceIndexService.workingImageSize`, which is private to it: the size
    /// the scan hands Vision per photo.
    private static let workingImageSide = 1024

    /// Thermal state, Low Power Mode and battery, in one line.
    @MainActor
    private static func stateLine() -> String {
        let info = ProcessInfo.processInfo
        let level = UIDevice.current.batteryLevel
        let battery = level < 0 ? "unknown" : String(format: "%.0f%%", level * 100)
        let thermal: String
        switch info.thermalState {
        case .nominal: thermal = "nominal"
        case .fair: thermal = "fair"
        case .serious: thermal = "serious"
        case .critical: thermal = "critical"
        @unknown default: thermal = "unknown"
        }
        let charge: String
        switch UIDevice.current.batteryState {
        case .charging: charge = "charging"
        case .full: charge = "full"
        case .unplugged: charge = "unplugged"
        default: charge = "unknown"
        }
        return "thermal \(thermal), lowPowerMode \(info.isLowPowerModeEnabled), "
            + "battery \(battery) \(charge)"
    }

    private static func seconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
    }

    /// A flat sRGB square. Content is irrelevant to what the models cost.
    private static func image(side: Int) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(red: 0.3, green: 0.6, blue: 0.4, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: side, height: side))
        return try XCTUnwrap(context.makeImage())
    }

    /// `count` faces drawn around `identities` near-orthogonal centroids.
    private static func faces(count: Int) -> [FaceObservation] {
        let centroids = (0..<identities).map { _ in unitVector() }
        return (0..<count).map { i in
            var embedding = centroids[i % identities]
            let noise = unitVector()
            var scale = spread
            var noisy = [Float](repeating: 0, count: dimension)
            vDSP_vsma(noise, 1, &scale, embedding, 1, &noisy, 1, vDSP_Length(dimension))
            embedding = FaceEmbedder.l2normalized(noisy)
            return FaceObservation(
                localIdentifier: "asset-\(i)", faceIndex: 0, embedding: embedding,
                quality: Float.random(in: 0...1),
                boundingBox: CGRect(x: 0.4, y: 0.4, width: 0.2, height: 0.2), personID: nil
            )
        }
    }

    private static func unitVector() -> [Float] {
        FaceEmbedder.l2normalized((0..<dimension).map { _ in Float.random(in: -1...1) })
    }

    /// A `[1, 3, 112, 112]` Float32 tensor in the `(px−127.5)/127.5` range
    /// FaceAligner hands the model. Content is irrelevant to latency.
    private static func alignedInput() throws -> MLMultiArray {
        let side = FaceEmbedder.inputSide
        let array = try MLMultiArray(
            shape: [1, 3, NSNumber(value: side), NSNumber(value: side)], dataType: .float32
        )
        let pointer = array.dataPointer.bindMemory(to: Float.self, capacity: array.count)
        for i in 0..<array.count { pointer[i] = Float.random(in: -1...1) }
        return array
    }

    private func median(_ samples: [Duration]) -> Duration {
        let sorted = samples.sorted()
        return sorted[sorted.count / 2]
    }

    private func format(_ duration: Duration) -> String {
        let seconds = Double(duration.components.seconds)
            + Double(duration.components.attoseconds) / 1e18
        return seconds >= 1 ? String(format: "%.2f s", seconds) : String(format: "%.1f ms", seconds * 1000)
    }

    private func report(_ label: String, _ sample: Duration) {
        print("[perf] \(label): \(format(sample))")
    }

    private func report(_ label: String, _ samples: [Duration]) {
        let sorted = samples.sorted()
        print("[perf] \(label): median \(format(median(samples))) "
              + "(min \(format(sorted.first!)), max \(format(sorted.last!)), n=\(samples.count))")
    }
}
