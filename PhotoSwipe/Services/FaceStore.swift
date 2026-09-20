import Foundation
import SwiftData

/// The on-disk SwiftData container for the face index. Created once and shared;
/// the schema is fixed, so a failure here is unrecoverable and fatal. Lives in
/// its own file (see `LocalStores`) so it never collides with the duplicate index.
enum FaceContainer {
    static let shared: ModelContainer = {
        _ = LocalStores.removeLegacyDefaultStore
        let schema = Schema([FaceRow.self, PersonRow.self, ScannedAssetRow.self, FaceMetadata.self])
        let configuration = ModelConfiguration(schema: schema,
                                               url: LocalStores.url(named: "faces"))
        do {
            return try ModelContainer(for: schema, configurations: [configuration])
        } catch {
            fatalError("Failed to create the face-index store: \(error)")
        }
    }()
}

/// Background-isolated gateway to the face index. `@ModelActor` gives it its own
/// `ModelContext` off the main actor, so scanning a large library never touches
/// the UI context. All methods return Sendable snapshots rather than model
/// objects. Writes are incremental (upsert by unique `faceID`); rows for assets
/// that no longer exist are purged. User names, merges, hides, and covers survive
/// the normal incremental scan path because they live on `PersonRow` — and
/// `applyClustering` only ever inserts new persons, never deletes existing ones.
/// Nothing re-clusters an existing store: the only paths that drop PersonRows
/// are `wipeAll()` (the embedding space itself changed) and a purge removing the
/// last face of a person.
///
/// Every read narrows its rows with a predicate and, where the 2 KB embedding
/// isn't needed, restricts the fetched columns with `propertiesToFetch`, so
/// listing people or counting faces never pulls every embedding into memory.
/// Lookups by ID go through chunked `contains` predicates rather than one
/// fetch per row.
@ModelActor
actor FaceStore {

    /// One background-created actor for every face-index caller. The task is
    /// lazy, so the SwiftData container is not opened until a feature actually
    /// needs saved people or the user starts a scan. Creating the `@ModelActor`
    /// off the main thread also keeps its fetches off the UI executor.
    private static let sharedTask = Task.detached(priority: .userInitiated) {
        let store = FaceStore(modelContainer: FaceContainer.shared)
        let embedder = FaceEmbedder.shared
        if embedder.isAvailable, let fingerprint = embedder.modelFingerprint {
            try? await store.prepareFaceEmbeddings(modelFingerprint: fingerprint)
        }
        return store
    }

    static func shared() async -> FaceStore {
        await sharedTask.value
    }

    /// Upper bound on IDs per `contains` predicate. Keeps the generated SQL
    /// well under SQLite's bound-variable limit while still batching well.
    private static let idChunk = 500
    private var isPrepared = false

    /// Set only by the People tab's Scan button. Lives here because the store
    /// is what the flag guards: opening it loads the face model, so a library
    /// change must not reach for it on an install that never opted in.
    static let scanEnabledKey = "PhotoSwipe.peopleScanEnabled"

    /// Prunes the faces of assets the library just removed. Called from the
    /// change observer, so People, Search's person filter and the duplicate
    /// keeper score all read a clean index without each sweeping the library
    /// themselves.
    static func pruneIfScanned(removingAssetIDs ids: [String]) async {
        guard !ids.isEmpty, UserDefaults.standard.bool(forKey: scanEnabledKey) else { return }
        try? await shared().purge(removingAssetIDs: ids)
    }

    /// The foreground-return path has no removed identifiers to work from —
    /// PhotoKit doesn't reliably notify about changes made while the app was
    /// suspended — so it sweeps against the set it just fetched anyway. An
    /// empty set is ignored: a failed fetch or revoked access would otherwise
    /// wipe an index that costs a full rescan to rebuild.
    static func pruneIfScanned(keepingAssetIDs keep: Set<String>) async {
        guard !keep.isEmpty, UserDefaults.standard.bool(forKey: scanEnabledKey) else { return }
        try? await shared().purge(keepingAssetIDs: keep)
    }

    /// Clears every face-derived row before a different embedding space can be
    /// read or extended. Call only with a validated installed-model fingerprint.
    func prepareFaceEmbeddings(modelFingerprint: String) throws {
        isPrepared = false
        let metadata = try modelContext.fetch(FetchDescriptor<FaceMetadata>()).first
        guard metadata?.modelFingerprint != modelFingerprint else {
            isPrepared = true
            return
        }
        try wipeAll()
        if let metadata {
            metadata.modelFingerprint = modelFingerprint
        } else {
            modelContext.insert(FaceMetadata(modelFingerprint: modelFingerprint))
        }
        try modelContext.save()
        isPrepared = true
    }

    // MARK: - Counts & bookkeeping

    /// Assets already run through detection (including zero-face ones) so the
    /// scan can skip them.
    func scannedAssetIdentifiers() throws -> Set<String> {
        guard isPrepared else { return [] }
        var descriptor = FetchDescriptor<ScannedAssetRow>()
        descriptor.propertiesToFetch = [\.localIdentifier]
        return Set(try modelContext.fetch(descriptor).map(\.localIdentifier))
    }

    /// Best face capture quality per asset, over non-ignored faces. Reads
    /// two columns only. Empty when no scan has run — the keeper score then
    /// drops its face term instead of treating every photo as faceless.
    func bestFaceQualityByAsset() throws -> [String: Float] {
        guard isPrepared else { return [:] }
        var descriptor = FetchDescriptor<FaceRow>(predicate: #Predicate { !$0.isIgnored })
        descriptor.propertiesToFetch = [\.localIdentifier, \.quality]
        var best: [String: Float] = [:]
        for row in try modelContext.fetch(descriptor) {
            best[row.localIdentifier] = max(best[row.localIdentifier] ?? 0, row.quality)
        }
        return best
    }

    // MARK: - Writes

    /// Inserts (or updates) freshly detected faces and marks their source assets
    /// scanned, in one save. Existing `personID`/`isIgnored` on an updated face
    /// are preserved. The batch's existing rows are looked up in two chunked
    /// fetches rather than one per face and one per asset.
    ///
    /// A face the scan held back (`canFoundPerson == false`) lands in the
    /// unsorted bucket here, not with no person at all. This is the only point
    /// where that decision is still known: clustering runs after the scan, off
    /// a store read, and Vision's yaw does not survive the round trip. A face
    /// the user has already filed keeps the person it was filed under, because
    /// an update never touches `personID`.
    func insert(faces: [FaceObservation], scannedAssetIDs: [String], at scannedAt: Date) throws {
        // `deleteEverything` clears `isPrepared`, so a scan still unwinding
        // after the user deleted their People data drops its last batch
        // instead of writing it back into the empty store.
        guard isPrepared else { return }
        let existingFaces = Dictionary(
            try faceRows(withIDs: faces.map(\.faceID)).map { ($0.faceID, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        for face in faces {
            let data = Self.data(from: face.embedding)
            let box = face.boundingBox
            if let row = existingFaces[face.faceID] {
                row.embedding = data
                row.quality = face.quality
                row.bboxX = Double(box.origin.x)
                row.bboxY = Double(box.origin.y)
                row.bboxWidth = Double(box.size.width)
                row.bboxHeight = Double(box.size.height)
                row.scannedAt = scannedAt
            } else {
                modelContext.insert(
                    FaceRow(faceID: face.faceID,
                            localIdentifier: face.localIdentifier,
                            faceIndex: face.faceIndex,
                            embedding: data,
                            quality: face.quality,
                            bboxX: Double(box.origin.x),
                            bboxY: Double(box.origin.y),
                            bboxWidth: Double(box.size.width),
                            bboxHeight: Double(box.size.height),
                            personID: face.canFoundPerson
                                ? face.personID : FaceClusterer.unsortedPersonID,
                            scannedAt: scannedAt)
                )
            }
        }

        let existingScanned = Dictionary(
            try scannedRows(withIDs: scannedAssetIDs).map { ($0.localIdentifier, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        for assetID in scannedAssetIDs {
            if let row = existingScanned[assetID] {
                row.scannedAt = scannedAt
            } else {
                modelContext.insert(ScannedAssetRow(localIdentifier: assetID, scannedAt: scannedAt))
            }
        }
        try modelContext.save()
    }

    /// Persists a clustering result: creates any brand-new persons, then assigns
    /// each face to its `personID`. The faces are fetched in chunks by ID with
    /// only the columns the assignment touches, so a full re-cluster of tens
    /// of thousands of faces is a few dozen fetches and no embedding reads.
    func applyClustering(newPersons: [PersonSeed],
                         assignments: [String: String],
                         at createdAt: Date) throws {
        let existingPersons = Set(try personRows(withIDs: newPersons.map(\.personID)).map(\.personID))
        for seed in newPersons where !existingPersons.contains(seed.personID) {
            modelContext.insert(
                PersonRow(personID: seed.personID,
                          coverAssetID: seed.coverAssetID,
                          coverFaceID: seed.coverFaceID,
                          createdAt: createdAt)
            )
        }
        for row in try faceRows(withIDs: Array(assignments.keys), properties: [\.faceID, \.personID]) {
            if let personID = assignments[row.faceID] {
                row.personID = personID
            }
        }
        try modelContext.save()
    }

    // MARK: - Reads

    /// Faces that still need a cluster: the new ones, plus the ones waiting in
    /// the unsorted bucket, which get another chance to join a person as
    /// centroids fill out. Their snapshots carry `canFoundPerson == false`, so
    /// joining is all they can do.
    func unclusteredFaces() throws -> [FaceObservation] {
        guard isPrepared else { return [] }
        let unsorted = FaceClusterer.unsortedPersonID
        return try modelContext.fetch(
            FetchDescriptor<FaceRow>(
                predicate: #Predicate { ($0.personID == nil || $0.personID == unsorted)
                    && !$0.isIgnored }
            )
        ).map(Self.snapshot)
    }

    /// Faces already assigned to a person (for computing centroids). The
    /// unsorted bucket is not a person: including it would give it a centroid
    /// to attract faces to, and a row in the merge suggestions.
    func clusteredFaces(includingUnsorted: Bool = false) throws -> [FaceObservation] {
        guard isPrepared else { return [] }
        let unsorted = FaceClusterer.unsortedPersonID
        return try modelContext.fetch(
            FetchDescriptor<FaceRow>(
                predicate: #Predicate { $0.personID != nil && !$0.isIgnored
                    && (includingUnsorted || $0.personID != unsorted) }
            )
        ).map(Self.snapshot)
    }

    /// Deletes the entire face index — faces, people, and scanned markers — so
    /// the next scan re-detects and re-embeds everything from scratch. Needed
    /// when the embedding computation itself changes.
    func wipeAll() throws {
        try modelContext.delete(model: FaceRow.self)
        try modelContext.delete(model: PersonRow.self)
        try modelContext.delete(model: ScannedAssetRow.self)
        try modelContext.save()
    }

    /// Settings' "Delete People data": everything above plus the stored model
    /// fingerprint, and the store goes back to unprepared so no write lands
    /// until the next scan's `prepareFaceEmbeddings` arms it again.
    func deleteEverything() throws {
        try wipeAll()
        try modelContext.delete(model: FaceMetadata.self)
        try modelContext.save()
        isPrepared = false
    }

    /// The person clusters for the People tab, biggest first. Cover falls back
    /// to the highest-quality face when the user hasn't chosen one, or when the
    /// one they chose is no longer in the library. Reads every column except
    /// the embedding.
    /// Only People asks for the unsorted bucket, and it shows it as its own
    /// tile; everywhere else — Search's person chips, the merge and move
    /// pickers, "Also with…" — a cluster is a person.
    func clusters(includingUnsorted: Bool = false) throws -> [PersonCluster] {
        guard isPrepared else { return [] }
        var descriptor = FetchDescriptor<FaceRow>(
            predicate: #Predicate { $0.personID != nil && !$0.isIgnored }
        )
        descriptor.propertiesToFetch = [
            \.faceID, \.localIdentifier, \.personID, \.quality,
            \.bboxX, \.bboxY, \.bboxWidth, \.bboxHeight,
        ]
        let faces = try modelContext.fetch(descriptor)
        let persons = try modelContext.fetch(FetchDescriptor<PersonRow>())
        let personByID = Dictionary(persons.map { ($0.personID, $0) },
                                    uniquingKeysWith: { first, _ in first })

        var grouped: [String: [FaceRow]] = [:]
        for face in faces {
            guard let pid = face.personID else { continue }
            grouped[pid, default: []].append(face)
        }
        if !includingUnsorted { grouped[FaceClusterer.unsortedPersonID] = nil }

        return grouped.map { pid, rows -> PersonCluster in
            let meta = personByID[pid]
            // The stored cover counts only while its face row is still here:
            // once a deleted photo's faces are purged it names a photo that no
            // longer exists, which drew a blank circle. Falling through picks
            // the highest-quality remaining face instead.
            let cover = rows.first { $0.faceID == meta?.coverFaceID }
                ?? rows.max { $0.quality < $1.quality }
            let coverBBox = cover.map {
                CGRect(x: $0.bboxX, y: $0.bboxY, width: $0.bboxWidth, height: $0.bboxHeight)
            }
            // Sorted so two reads of the same cluster compare equal.
            let photoIDs = Array(Set(rows.map(\.localIdentifier))).sorted()
            return PersonCluster(
                personID: pid,
                name: meta?.name,
                coverAssetID: cover?.localIdentifier,
                coverFaceID: cover?.faceID,
                coverBoundingBox: coverBBox,
                photoIDs: photoIDs,
                faceCount: rows.count,
                isHidden: meta?.isHidden ?? false
            )
        }
        .sorted { ($0.photoCount, $0.personID) > ($1.photoCount, $1.personID) }
    }

    // MARK: - Merge suggestions

    /// L2-normalised centroid per clustered person (non-ignored faces).
    func personCentroids() throws -> [String: [Float]] {
        guard isPrepared else { return [:] }
        return FaceClusterer.centroids(of: try clusteredFaces())
    }

    /// Order-independent keys (`MergeSuggestion.pairKey`) of pairs the user
    /// declined to merge.
    func dismissedMergePairs() throws -> Set<String> {
        guard isPrepared else { return [] }
        var keys = Set<String>()
        for person in try modelContext.fetch(FetchDescriptor<PersonRow>()) {
            for other in person.dismissedMergeIDs ?? [] {
                keys.insert(MergeSuggestion.pairKey(person.personID, other))
            }
        }
        return keys
    }

    /// Remembers that `a` and `b` are not the same person, on both rows.
    func dismissMerge(_ a: String, _ b: String) throws {
        for (this, other) in [(a, b), (b, a)] {
            guard let row = try person(this) else { continue }
            var ids = row.dismissedMergeIDs ?? []
            if !ids.contains(other) { ids.append(other) }
            row.dismissedMergeIDs = ids
        }
        try modelContext.save()
    }

    // MARK: - Cluster management

    func rename(personID: String, to name: String?) throws {
        guard let row = try person(personID) else { return }
        let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines)
        row.name = (trimmed?.isEmpty ?? true) ? nil : trimmed
        try modelContext.save()
    }

    func setHidden(personID: String, _ hidden: Bool) throws {
        guard let row = try person(personID) else { return }
        row.isHidden = hidden
        try modelContext.save()
    }

    /// Merges `source` into `dest`: reassigns the source's faces and deletes the
    /// now-empty source person. The user's name and cover on `dest` are kept;
    /// where `dest` has none, the source's carry over so a merge never loses
    /// a name the user typed.
    func merge(_ source: String, into dest: String) throws {
        guard source != dest else { return }
        var descriptor = FetchDescriptor<FaceRow>(predicate: #Predicate { $0.personID == source })
        descriptor.propertiesToFetch = [\.faceID, \.personID]
        for face in try modelContext.fetch(descriptor) { face.personID = dest }
        if let sourceRow = try person(source) {
            if let destRow = try person(dest) {
                if destRow.name == nil { destRow.name = sourceRow.name }
                if destRow.coverAssetID == nil {
                    destRow.coverAssetID = sourceRow.coverAssetID
                    destRow.coverFaceID = sourceRow.coverFaceID
                }
            }
            modelContext.delete(sourceRow)
        }
        try modelContext.save()
    }

    /// Moves this person's faces in `assetIDs` to another person — an existing
    /// `destination`, or a new one when it is nil — and returns the person they
    /// now belong to. The screen the user selects in is a photo grid, so the
    /// unit is a photo: where one photo holds two faces of this person, both
    /// of them move.
    ///
    /// The source keeps its name and falls back to another cover through
    /// `clusters()`; left with no faces at all it is deleted the way `purge`
    /// deletes an emptied person. The destination's name and cover are never
    /// touched.
    @discardableResult
    func move(personID source: String, assetIDs: Set<String>,
              into destination: String?, at createdAt: Date) throws -> String? {
        guard isPrepared, !assetIDs.isEmpty else { return nil }
        let moved = try faceRows(withAssetIDs: Array(assetIDs),
                                 properties: [\.faceID, \.localIdentifier, \.personID, \.quality])
            .filter { $0.personID == source }
        guard !moved.isEmpty else { return nil }

        let dest = destination ?? UUID().uuidString
        if destination == nil {
            // Cover by the same rule `clusters()` falls back to: the best face
            // of the ones that moved. The new person starts unnamed.
            let cover = moved.max { $0.quality < $1.quality }
            modelContext.insert(PersonRow(personID: dest,
                                          coverAssetID: cover?.localIdentifier,
                                          coverFaceID: cover?.faceID,
                                          createdAt: createdAt))
        }
        for row in moved { row.personID = dest }
        // Saved before the count below, so it cannot see a face this pass has
        // already moved away.
        try modelContext.save()

        var remaining = FetchDescriptor<FaceRow>(predicate: #Predicate { $0.personID == source })
        remaining.propertiesToFetch = [\.personID]
        let emptied = try modelContext.fetch(remaining).isEmpty
        // A source with no person row of its own has nothing to delete and
        // nothing to decline.
        if let sourceRow = try person(source) {
            if emptied {
                modelContext.delete(sourceRow)
                try forgetDismissedMerges(of: [source])
                try modelContext.save()
            } else {
                // The two centroids are close by construction, so without this
                // the split comes straight back as a merge suggestion.
                try dismissMerge(source, dest)
            }
        }
        return dest
    }

    /// Drops faces and scanned-asset markers for assets no longer in the library,
    /// then removes any person left with no faces. One pass over the face rows
    /// (identifier and person columns only) serves both the deletion and the
    /// live-person set.
    func purge(keepingAssetIDs keep: Set<String>) throws {
        var changed = false

        var faceDescriptor = FetchDescriptor<FaceRow>()
        faceDescriptor.propertiesToFetch = [\.localIdentifier, \.personID]
        var livePersonIDs = Set<String>()
        for face in try modelContext.fetch(faceDescriptor) {
            if keep.contains(face.localIdentifier) {
                if let pid = face.personID { livePersonIDs.insert(pid) }
            } else {
                modelContext.delete(face)
                changed = true
            }
        }

        var scannedDescriptor = FetchDescriptor<ScannedAssetRow>()
        scannedDescriptor.propertiesToFetch = [\.localIdentifier]
        for scanned in try modelContext.fetch(scannedDescriptor) where !keep.contains(scanned.localIdentifier) {
            modelContext.delete(scanned)
            changed = true
        }

        var removedPersonIDs = Set<String>()
        for person in try modelContext.fetch(FetchDescriptor<PersonRow>()) where !livePersonIDs.contains(person.personID) {
            removedPersonIDs.insert(person.personID)
            modelContext.delete(person)
            changed = true
        }
        try forgetDismissedMerges(of: removedPersonIDs)

        if changed { try modelContext.save() }
    }

    /// Drops the rows of assets the library just removed, then any person left
    /// with no faces. The cheap counterpart of the sweep above for the common
    /// case — one or a handful of photos deleted while the app is running —
    /// where the removed identifiers are known, so nothing walks the index.
    func purge(removingAssetIDs ids: [String]) throws {
        guard !ids.isEmpty else { return }
        var affectedPersonIDs = Set<String>()
        var changed = false

        for face in try faceRows(withAssetIDs: ids, properties: [\.localIdentifier, \.personID]) {
            if let pid = face.personID { affectedPersonIDs.insert(pid) }
            modelContext.delete(face)
            changed = true
        }
        for scanned in try scannedRows(withIDs: ids) {
            modelContext.delete(scanned)
            changed = true
        }
        guard changed else { return }
        // Saved before the counts below so they cannot see a face this pass
        // has already deleted.
        try modelContext.save()

        // Which of the people who lost a face still have one, in one fetch of
        // that column for exactly those people — a count per person turned a
        // hundred-photo deletion into seconds.
        // ponytail: the worst case (a deletion touching every person) reads the
        // whole column, which is the old full sweep's cost and never more.
        var survivingPersonIDs = Set<String>()
        for chunk in Self.chunks(of: Array(affectedPersonIDs)) {
            let ids: [String?] = chunk
            var descriptor = FetchDescriptor<FaceRow>(predicate: #Predicate { ids.contains($0.personID) })
            descriptor.propertiesToFetch = [\.personID]
            for row in try modelContext.fetch(descriptor) {
                if let pid = row.personID { survivingPersonIDs.insert(pid) }
            }
        }

        let removedPersonIDs = affectedPersonIDs.subtracting(survivingPersonIDs)
        for row in try personRows(withIDs: Array(removedPersonIDs)) {
            modelContext.delete(row)
        }
        try forgetDismissedMerges(of: removedPersonIDs)
        try modelContext.save()
    }

    /// Drops references to persons that no longer exist from the declined-merge
    /// lists. Without it a deleted person leaves its half of every pair the user
    /// dismissed behind, on rows that outlive it.
    private func forgetDismissedMerges(of removedPersonIDs: Set<String>) throws {
        guard !removedPersonIDs.isEmpty else { return }
        for person in try modelContext.fetch(FetchDescriptor<PersonRow>()) {
            guard let ids = person.dismissedMergeIDs,
                  ids.contains(where: removedPersonIDs.contains) else { continue }
            person.dismissedMergeIDs = ids.filter { !removedPersonIDs.contains($0) }
        }
    }

    // MARK: - Helpers

    private func person(_ personID: String) throws -> PersonRow? {
        try modelContext.fetch(
            FetchDescriptor<PersonRow>(predicate: #Predicate { $0.personID == personID })
        ).first
    }

    /// Face rows for the given IDs, fetched in chunks. `properties` limits the
    /// columns loaded eagerly; anything else faults in on access.
    private func faceRows(withIDs ids: [String],
                          properties: [PartialKeyPath<FaceRow>] = []) throws -> [FaceRow] {
        var rows: [FaceRow] = []
        rows.reserveCapacity(ids.count)
        for chunk in Self.chunks(of: ids) {
            var descriptor = FetchDescriptor<FaceRow>(predicate: #Predicate { chunk.contains($0.faceID) })
            if !properties.isEmpty { descriptor.propertiesToFetch = properties }
            rows += try modelContext.fetch(descriptor)
        }
        return rows
    }

    /// Face rows belonging to the given source assets, fetched in chunks.
    private func faceRows(withAssetIDs ids: [String],
                          properties: [PartialKeyPath<FaceRow>] = []) throws -> [FaceRow] {
        var rows: [FaceRow] = []
        for chunk in Self.chunks(of: ids) {
            var descriptor = FetchDescriptor<FaceRow>(
                predicate: #Predicate { chunk.contains($0.localIdentifier) }
            )
            if !properties.isEmpty { descriptor.propertiesToFetch = properties }
            rows += try modelContext.fetch(descriptor)
        }
        return rows
    }

    private func scannedRows(withIDs ids: [String]) throws -> [ScannedAssetRow] {
        var rows: [ScannedAssetRow] = []
        for chunk in Self.chunks(of: ids) {
            rows += try modelContext.fetch(
                FetchDescriptor<ScannedAssetRow>(predicate: #Predicate { chunk.contains($0.localIdentifier) })
            )
        }
        return rows
    }

    private func personRows(withIDs ids: [String]) throws -> [PersonRow] {
        var rows: [PersonRow] = []
        for chunk in Self.chunks(of: ids) {
            rows += try modelContext.fetch(
                FetchDescriptor<PersonRow>(predicate: #Predicate { chunk.contains($0.personID) })
            )
        }
        return rows
    }

    private static func chunks(of ids: [String]) -> [[String]] {
        stride(from: 0, to: ids.count, by: idChunk).map {
            Array(ids[$0..<min($0 + idChunk, ids.count)])
        }
    }

    private static func snapshot(_ row: FaceRow) -> FaceObservation {
        FaceObservation(
            localIdentifier: row.localIdentifier,
            faceIndex: row.faceIndex,
            embedding: floats(from: row.embedding),
            quality: row.quality,
            boundingBox: CGRect(x: row.bboxX, y: row.bboxY,
                                width: row.bboxWidth, height: row.bboxHeight),
            personID: row.personID,
            // A face already parked in the unsorted bucket was held back once
            // and stays held back: the yaw that decided it is long gone.
            canFoundPerson: row.personID == nil
        )
    }

    private static func data(from floats: [Float]) -> Data {
        floats.withUnsafeBufferPointer { Data(buffer: $0) }
    }

    private static func floats(from data: Data) -> [Float] {
        let count = data.count / MemoryLayout<Float>.stride
        guard count > 0 else { return [] }
        return data.withUnsafeBytes { raw in
            Array(raw.bindMemory(to: Float.self).prefix(count))
        }
    }
}
