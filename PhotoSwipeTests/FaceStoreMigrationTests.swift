import Accelerate
import CoreGraphics
import CoreML
import SwiftData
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
}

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
    /// Noise added to an identity's centroid before re-normalising. Gives a
    /// same-identity cosine near 0.86, inside the 0.7–0.9 band real AuraFace
    /// embeddings of one person sit in, and comfortably over the 0.65 default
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

    // MARK: - Helpers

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
