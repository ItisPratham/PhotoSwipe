import CoreGraphics
import Foundation

/// Sendable snapshot of a detected face, safe to hand across actor boundaries
/// (the `@Model` `FaceRow` is not Sendable). Serves double duty: as the
/// pipeline's output (a freshly computed `embedding`, `personID` nil) and as a
/// read back from `FaceStore` (carrying its cluster assignment).
struct FaceObservation: Sendable, Hashable, Identifiable {
    let localIdentifier: String
    let faceIndex: Int
    /// L2-normalized 512-d AuraFace embedding.
    let embedding: [Float]
    let quality: Float
    /// Normalized face bounding box in Vision coordinate space (bottom-left
    /// origin, y-axis up, all values in 0…1).
    let boundingBox: CGRect
    var personID: String?
    /// Whether this face is allowed to start a new person. False for the
    /// side-on and poor faces the scan holds back (`FaceClusterer`), and for
    /// anything already waiting in the unsorted bucket. Computed per face and
    /// never stored: yaw is only in hand while Vision's observation is.
    var canFoundPerson: Bool = true

    /// Stable unique id across the whole library.
    var id: String { "\(localIdentifier)#\(faceIndex)" }
    var faceID: String { id }
}
