import Foundation
import SwiftData

/// Identifies the embedding space stored in the face index.
@Model
final class FaceMetadata {
    @Attribute(.unique) var key: String
    var modelFingerprint: String

    init(key: String = "face", modelFingerprint: String) {
        self.key = key
        self.modelFingerprint = modelFingerprint
    }
}
