import Foundation

/// Which search model this build actually has, and the constants that follow
/// from it.
///
/// PE-Core-S16-384 is the release search model, and the only one. Families are
/// not interchangeable at runtime — different tokenizers, input sizes, pixel
/// normalisation and embedding widths — so everything that differs lives here,
/// resolved once from whichever packages are installed, and the rest of the app
/// reads plain constants. The family name is part of the stored model
/// fingerprint, so a future swap clears the search columns and reindexes rather
/// than mixing two embedding spaces.
struct SearchModelSpec: Equatable {
    enum Family: String, Equatable {
        case peCoreS16
    }

    let family: Family
    let imageModelName: String
    let textModelName: String
    let provenanceResource: String
    let dimension: Int
    let imageSide: Int
    let contextLength: Int
    /// The tower sees `(value / 255 - pixelMean) / pixelStd`.
    let pixelMean: Float
    let pixelStd: Float
    /// PE's reference processor resizes the whole frame to a square and accepts
    /// the distortion; a processor that fills the square and crops instead
    /// shifts every embedding slightly.
    let squashesAspectRatio: Bool
    /// Cosine floor for a result, and **not** transferable between families:
    /// CLIP-style contrastive training puts a good match around 0.20-0.35,
    /// where a sigmoid-loss model compresses the same match below 0.15.
    let cutoff: Float

    var embeddingByteCount: Int { dimension * MemoryLayout<Float16>.size }

    static let peCoreS16 = SearchModelSpec(
        family: .peCoreS16,
        imageModelName: "PECoreS16Image",
        textModelName: "PECoreS16Text",
        provenanceResource: "pe-core-s16-provenance",
        dimension: 512,
        imageSide: 384,
        contextLength: 32,
        pixelMean: 0.5,
        pixelStd: 0.5,
        squashesAspectRatio: true,
        // Measured on the owner's library with the DEBUG score overlay:
        // correct hits ran 0.269-0.336 (sunset, cake, cat), wrong ones
        // 0.234-0.281 (beach, dog, stray cats). The bands overlap by about
        // 0.01, so this sits at the bottom of the correct band and favours
        // recall; the per-query floor in SearchIndex does the rest.
        cutoff: 0.27
    )

    /// Resolved once for the app's own bundle; every constant the rest of the
    /// app reads comes from here.
    static let current = installed(in: .main) ?? .peCoreS16

    /// The installed release family, or nil until all artifacts are present.
    static func installed(in bundle: Bundle) -> SearchModelSpec? {
        if peCoreS16.isComplete(in: bundle) { return peCoreS16.resolvingProvenance(in: bundle) }
        return nil
    }

    func modelURL(for role: Role, in bundle: Bundle) -> URL? {
        let name = role == .image ? imageModelName : textModelName
        return bundle.url(forResource: name, withExtension: "mlmodelc")
            ?? bundle.url(forResource: name, withExtension: "mlpackage")
    }

    enum Role { case image, text }

    var tokenizerResourceName: String { "clip-vocab.json" }

    func hasTokenizerResources(in bundle: Bundle) -> Bool {
        bundle.url(forResource: "clip-vocab", withExtension: "json") != nil
            && bundle.url(forResource: "clip-merges", withExtension: "txt") != nil
    }

    func provenanceURL(in bundle: Bundle) -> URL? {
        bundle.url(forResource: provenanceResource, withExtension: "json")
    }

    private func isComplete(in bundle: Bundle) -> Bool {
        modelURL(for: .image, in: bundle) != nil
            && modelURL(for: .text, in: bundle) != nil
            && hasTokenizerResources(in: bundle)
            && provenanceURL(in: bundle) != nil
    }

    /// Width and resolution depend on the checkpoint, so the converter records
    /// them next to the packages. Missing or nonsensical values keep the
    /// defaults rather than producing an unusable spec.
    private func resolvingProvenance(in bundle: Bundle) -> SearchModelSpec {
        guard let url = provenanceURL(in: bundle),
              let data = try? Data(contentsOf: url),
              let values = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return self
        }
        var spec = self
        if let dimension = values["embeddingDimension"] as? Int, dimension > 0, dimension <= 4_096 {
            spec = spec.with(dimension: dimension)
        }
        if let side = values["imageSide"] as? Int, side >= 64, side <= 1_024 {
            spec = spec.with(imageSide: side)
        }
        if let length = values["contextLength"] as? Int, length > 1, length <= 512 {
            spec = spec.with(contextLength: length)
        }
        return spec
    }

    private func with(dimension: Int? = nil, imageSide: Int? = nil, contextLength: Int? = nil) -> SearchModelSpec {
        SearchModelSpec(
            family: family,
            imageModelName: imageModelName,
            textModelName: textModelName,
            provenanceResource: provenanceResource,
            dimension: dimension ?? self.dimension,
            imageSide: imageSide ?? self.imageSide,
            contextLength: contextLength ?? self.contextLength,
            pixelMean: pixelMean,
            pixelStd: pixelStd,
            squashesAspectRatio: squashesAspectRatio,
            cutoff: cutoff
        )
    }
}
