import Photos
import XCTest
@testable import PhotoSwipe

/// The parts of `PhotoLibraryService` that decide what the user sees without
/// needing a library: the authorization mapping behind the permission screen.
/// `map` is static so none of this registers a change observer.
final class PhotoLibraryServiceTests: XCTestCase {

    func testLimitedAccessIsItsOwnStateNotBlocked() {
        // The screen has to say something different for a user who chose
        // "selected photos" than for one who said no, so these must not
        // collapse into one state.
        XCTAssertEqual(PhotoLibraryService.map(.limited), .limited)
        XCTAssertEqual(PhotoLibraryService.map(.denied), .blocked)
        XCTAssertEqual(PhotoLibraryService.map(.restricted), .blocked)
        XCTAssertEqual(PhotoLibraryService.map(.notDetermined), .undetermined)
        XCTAssertEqual(PhotoLibraryService.map(.authorized), .authorized)
    }

    // MARK: - Size fallback

    /// The canary for the undocumented `PHAssetResource.fileSize` key. While
    /// this passes the app is reading real sizes; the day it fails, the whole
    /// app is on the estimate below and the totals read "about".
    func testTheFileSizeKeyStillAnswersOnThisOS() {
        XCTAssertFalse(PhotoLibraryService.usesEstimatedSizes)
    }

    func testTheSizeEstimateIsNeverZeroAndPrefersTheLargerSignal() {
        // A 12 MP still: a quarter byte per pixel.
        XCTAssertEqual(PhotoLibraryService.estimatedSize(pixels: 12_000_000, seconds: 0),
                       3_000_000)
        // Ten seconds of 1080p: the duration term dominates the frame's pixels.
        XCTAssertEqual(PhotoLibraryService.estimatedSize(pixels: 1920 * 1080, seconds: 10),
                       20_000_000)
        // No usable metadata still reports something, so "Freed 0 bytes" — the
        // bug this replaces — can't come back.
        XCTAssertEqual(PhotoLibraryService.estimatedSize(pixels: 0, seconds: 0), 1)
    }
}
