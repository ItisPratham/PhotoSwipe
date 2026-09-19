import XCTest
@testable import PhotoSwipe

final class SearchEmbedderTests: XCTestCase {
    func testReleaseSearchModelSelection() throws {
        try XCTSkipUnless(
            SearchModelSpec.installed(in: .main) != nil,
            "Search packages are not installed in this build; nothing to select."
        )
        let spec = try XCTUnwrap(SearchModelSpec.installed(in: .main))
        XCTAssertEqual(spec.family, .peCoreS16)
        XCTAssertEqual(spec.imageSide, 384)
        XCTAssertEqual(spec.contextLength, 32)
        XCTAssertEqual(spec.dimension, 512)
        let embedder = SearchEmbedder()
        XCTAssertEqual(embedder.availability, .ready)
        XCTAssertNotNil(embedder.modelFingerprint)
    }

    func testEmbeddingStorageRoundTripsAsFixedFloat16Payload() throws {
        var vector = [Float](repeating: 0, count: SearchEmbedder.dimension)
        vector[0] = 1.25
        vector[1] = -0.5

        let data = try SearchEmbedder.float16Data(for: vector)

        XCTAssertEqual(data.count, SearchEmbedder.embeddingByteCount)
        XCTAssertEqual(SearchEmbedder.decodeFloat16(data)?.prefix(2), [1.25, -0.5])
    }

    func testSearchPromptWrapsOnlyOneAndTwoWordQueries() {
        XCTAssertEqual(SearchEmbedder.searchPrompt(for: "beach"), "a photo of beach")
        XCTAssertEqual(SearchEmbedder.searchPrompt(for: "birthday cake"), "a photo of birthday cake")
        XCTAssertEqual(SearchEmbedder.searchPrompt(for: "dog on the beach"), "dog on the beach")
        XCTAssertEqual(SearchEmbedder.searchPrompt(for: "  sunset "), "a photo of sunset")
        XCTAssertEqual(SearchEmbedder.searchPrompt(for: " birthday   cake "), "a photo of birthday cake")
        XCTAssertEqual(SearchEmbedder.searchPrompt(for: "   "), "")
    }

    func testEmbeddingStorageRejectsMalformedPayload() {
        XCTAssertNil(SearchEmbedder.decodeFloat16(Data(repeating: 0, count: 12)))
    }
}
