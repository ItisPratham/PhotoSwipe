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
}
