import Foundation
import Photos
import UIKit
import Vision

enum FaceScanError: Error {
    /// The AuraFace-v1 Core ML model isn't bundled — nothing to embed with.
    case modelUnavailable
}

/// Runs the opt-in face scan off the main actor (this type is intentionally not
/// `@MainActor`, so its `async` methods hop to a background executor). For each
/// not-yet-scanned photo it fetches a working-size image, detects faces +
/// landmarks (Vision), aligns and embeds each face (`FaceAligner` →
/// `FaceEmbedder`), and upserts the results in batches. Cancelable; incremental
/// — only new assets are processed, and rows for deleted assets are purged.
///
/// Up to `maxConcurrency` assets are in-flight at once through
/// `ConcurrentScan`, with cancelable image fetches from `PhotoKitImages`.
final class FaceIndexService: @unchecked Sendable {

    /// Working resolution for detection + alignment. Big enough for accurate
    /// landmarks, small enough to keep the scan light. Faces are re-sampled to
    /// 112 from here.
    private let workingImageSize: CGFloat = 1024

    /// Ignore faces smaller than this fraction of the image — too small to embed
    /// reliably, and they only pollute clusters.
    private let minFaceFraction: CGFloat = 0.05

    /// How many assets to fetch + detect + embed simultaneously. Bounded to keep
    /// memory pressure reasonable; 4 is enough to saturate a typical iCloud
    /// fetch pipeline without overwhelming the Neural Engine.
    private let maxConcurrency = 4

    /// Detects and embeds faces for every not-yet-scanned photo, reporting
    /// `(processed, total)`. Throws `FaceScanError.modelUnavailable` if the
    /// AuraFace model isn't bundled, or `CancellationError` if cancelled.
    func scan(
        assets: [PhotoAsset],
        store: FaceStore,
        embedder: FaceEmbedder,
        onProgress: @escaping @Sendable (Int, Int) -> Void
    ) async throws {
        guard embedder.isAvailable, let fingerprint = embedder.modelFingerprint else {
            throw FaceScanError.modelUnavailable
        }
        try await store.prepareFaceEmbeddings(modelFingerprint: fingerprint)

        let alreadyScanned = try await store.scannedAssetIdentifiers()
        // Faces live in photos; skip videos and already-scanned assets.
        let pending = assets.filter { !$0.isVideo && !alreadyScanned.contains($0.id) }
        let total = pending.count
        onProgress(0, total)

        var faceBatch: [FaceObservation] = []
        var scannedBatch: [String] = []
        var processed = 0

        // A nil result means the image itself couldn't be fetched (offline,
        // iCloud download failed): the asset is *not* marked scanned, so the
        // next scan retries it instead of remembering it as "no faces" forever.
        try await ConcurrentScan.run(pending, maxConcurrency: maxConcurrency) { [self] asset in
            await self.detectAndEmbed(asset: asset, embedder: embedder)
        } onResult: { asset, faces in
            if let faces {
                faceBatch.append(contentsOf: faces)
                scannedBatch.append(asset.id)
            }
            processed += 1
            onProgress(processed, total)

            if scannedBatch.count >= 40 {
                try await store.insert(faces: faceBatch, scannedAssetIDs: scannedBatch, at: Date())
                faceBatch.removeAll(keepingCapacity: true)
                scannedBatch.removeAll(keepingCapacity: true)
            }
        }

        if !scannedBatch.isEmpty {
            try await store.insert(faces: faceBatch, scannedAssetIDs: scannedBatch, at: Date())
        }
        // Keep the index in step with the library — drop stale rows.
        try await store.purge(keepingAssetIDs: Set(assets.map(\.id)))
    }

    // MARK: - Detection + embedding

    /// Returns nil when the working image couldn't be loaded at all, and an
    /// (possibly empty) array once detection actually ran on the pixels.
    private func detectAndEmbed(asset: PhotoAsset, embedder: FaceEmbedder) async -> [FaceObservation]? {
        guard let cgImage = await PhotoKitImages.workingImage(
            for: asset.phAsset, side: workingImageSize, resizeMode: .exact
        ) else { return nil }
        // Vision detect + CoreML embed are synchronous CPU work; wrap in an
        // autoreleasepool so CGImages from PHImageManager don't linger on the
        // cooperative thread between assets.
        return autoreleasepool {
            let imageSize = CGSize(width: cgImage.width, height: cgImage.height)
            let landmarkReq = VNDetectFaceLandmarksRequest()
            let qualityReq = VNDetectFaceCaptureQualityRequest()
            let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
            do { try handler.perform([landmarkReq, qualityReq]) } catch { return [] }
            guard let results = landmarkReq.results, !results.isEmpty else { return [] }

            // Both requests share the same face detector under the hood.
            // Match each landmark obs to the nearest quality obs by bbox center
            // (robust to any ordering differences) then fall back to bbox area.
            let qualityObs = qualityReq.results ?? []

            var faces: [FaceObservation] = []
            var index = 0
            for observation in results
            where observation.boundingBox.width >= minFaceFraction
                && observation.boundingBox.height >= minFaceFraction {
                guard let input = FaceAligner.alignedMultiArray(
                        cgImage: cgImage, imageSize: imageSize, observation: observation),
                      let embedding = embedder.embed(input)
                else { continue }

                let cx = observation.boundingBox.midX
                let cy = observation.boundingBox.midY
                let matched = qualityObs.min {
                    hypot($0.boundingBox.midX - cx, $0.boundingBox.midY - cy) <
                    hypot($1.boundingBox.midX - cx, $1.boundingBox.midY - cy)
                }
                let quality = matched?.faceCaptureQuality
                    ?? Float(observation.boundingBox.width * observation.boundingBox.height)

                // Yaw is only available here, on Vision's observation, so the
                // "may this face start a person" decision is made here too and
                // travels with the face.
                let yaw = observation.yaw.map { abs($0.doubleValue) * 180 / .pi } ?? 0
                faces.append(FaceObservation(
                    localIdentifier: asset.id,
                    faceIndex: index,
                    embedding: embedding,
                    quality: quality,
                    boundingBox: observation.boundingBox,
                    personID: nil,
                    canFoundPerson: yaw < FaceClusterer.maxFoundingYaw
                        && quality >= FaceClusterer.minFoundingQuality
                ))
                index += 1
            }
            return faces
        }
    }
}
