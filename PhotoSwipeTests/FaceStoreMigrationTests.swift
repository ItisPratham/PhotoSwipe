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
