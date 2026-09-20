import Foundation
import SwiftUI

/// Drives the People tab: runs the opt-in face scan (progress + cancel), folds
/// new faces into clusters, and exposes the resulting people. The heavy work
/// lives off the main actor (`FaceIndexService` detect+embed, `FaceClusterer`);
/// this just orchestrates and publishes state. Faces + clusters persist in
/// SwiftData via `FaceStore`, so a re-scan is incremental and user names /
/// merges / hides survive.
@MainActor
final class PeopleViewModel: ObservableObject {
    enum Phase: Equatable {
        case idle          // never scanned — show the explainer
        case preparing     // opening the store or loading the face model
        case scanning      // detecting + embedding, with progress
        case clustering    // grouping embeddings into people
        case results       // clusters found
        case empty         // scan complete, no faces
        case unavailable   // the AuraFace model isn't bundled
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var processed = 0
    @Published private(set) var total = 0
    @Published private(set) var clusters: [PersonCluster] = []
    /// Hidden people — kept out of the main grid but reachable so they can be
    /// unhidden. Without this the hide action would be a one-way trip.
    @Published private(set) var hiddenClusters: [PersonCluster] = []
    /// The faces no person took, as one row above the grid. Nil while there
    /// are none.
    @Published private(set) var unsorted: PersonCluster?
    /// True while re-running in the background with results already on screen.
    @Published private(set) var isRefreshing = false
    /// Pairs of visible people who may be the same person, most similar
    /// first. Refreshed with the clusters; dismissed pairs never return.
    @Published private(set) var mergeSuggestions: [MergeSuggestion] = []

    var progress: Double { total > 0 ? Double(processed) / Double(total) : 0 }

    private let indexService = FaceIndexService()
    private let clusterer = FaceClusterer()
    /// User-requested scans and regroups run strictly one at a time, so Cancel
    /// always reaches the real work and a later action waits for the current
    /// operation to unwind.
    private let queue = SerialTaskQueue()
    private var isRunning = false
    /// A user-requested run is waiting in the queue; repeated taps fold into it.
    private var isRunQueued = false
    /// Saved clusters are loaded at most once for this tab instance. This is
    /// deliberately separate from scanning: appearing never walks the library.
    private var didLoadSavedPeople = false
    /// The `libraryVersion` the clusters on screen were read at; nil until the
    /// first read, so opening the tab always re-reads once.
    private var loadedLibraryVersion: Int?
    /// How many faces the last clustering pass lifted out of the unsorted
    /// bucket into a person. Only the `[people]` overview reads it, but the
    /// pass that knows the number is not a DEBUG-only one.
    private var promotedFromUnsorted = 0
    #if DEBUG
    /// The last band report printed, so a reload that changed nothing stays
    /// quiet in the console.
    private var lastGroupingReport = ""
    #endif

    // MARK: - Entry points

    /// Opening People never scans the photo library. Before opt-in it does no
    /// face-store or Core ML work at all; after opt-in it only restores the
    /// clusters already on disk. Re-read on every appearance: a rename, hide,
    /// or cover change made in the detail screen must show once it pops.
    func onAppear() {
        guard UserDefaults.standard.bool(forKey: FaceStore.scanEnabledKey) else { return }
        if !didLoadSavedPeople {
            didLoadSavedPeople = true
            phase = .preparing
        }
        queue.enqueue { [weak self] in
            guard let self else { return }
            let availability = await Task.detached(priority: .userInitiated) {
                let embedder = FaceEmbedder.shared
                return (embedder.isAvailable, embedder.modelFingerprint)
            }.value
            guard availability.0, let fingerprint = availability.1 else {
                self.phase = .unavailable
                return
            }
            let store = await FaceStore.shared()
            do { try await store.prepareFaceEmbeddings(modelFingerprint: fingerprint) }
            catch { self.phase = .idle; return }
            await self.loadClusters()
        }
    }

    /// Photos were added or deleted — re-read the clusters. The index itself is
    /// pruned in `PhotoLibraryService`'s change observer before the version bump
    /// lands, so this is one store read per version rather than a library
    /// enumeration, and the pruning happens whether or not People is open.
    func libraryChanged(using service: PhotoLibraryService) {
        guard didLoadSavedPeople, loadedLibraryVersion != service.libraryVersion else { return }
        loadedLibraryVersion = service.libraryVersion
        queue.enqueue { [weak self] in await self?.loadClusters() }
    }

    /// The explainer's "Scan library" button — the opt-in first pass.
    func startFirstScan(using service: PhotoLibraryService) {
        service.invalidateFetchCache()
        enqueueRun(using: service)
    }

    /// Manual reload: must see the library as it is now, so the shared fetch
    /// cache is dropped first — a photo taken while the app was suspended
    /// may never have produced a change notification.
    func reload(using service: PhotoLibraryService) {
        service.invalidateFetchCache()
        enqueueRun(using: service)
    }

    /// Stops the running scan and drops anything queued behind it. `isRunning`
    /// is left to the run's own `defer` so a follow-up request can't overlap
    /// the cancelled run while it unwinds.
    func cancel() {
        queue.cancelAll()
        isRunQueued = false
        isRefreshing = false
        phase = clusters.isEmpty ? .idle : .results
    }

    private func enqueueRun(using service: PhotoLibraryService) {
        guard !isRunQueued else { return }
        isRunQueued = true
        phase = .preparing
        queue.enqueue { [weak self] in
            guard let self else { return }
            self.isRunQueued = false
            // Core ML model loading is synchronous and can take seconds on
            // device. Perform it only after consent and away from MainActor.
            let modelAvailable = await Task.detached(priority: .userInitiated) {
                FaceEmbedder.shared.isAvailable
            }.value
            guard modelAvailable else {
                self.phase = .unavailable
                return
            }
            guard !Task.isCancelled else { return }
            UserDefaults.standard.set(true, forKey: FaceStore.scanEnabledKey)
            self.didLoadSavedPeople = true
            await self.run(using: service)
        }
    }

    // MARK: - Run

    private func run(using service: PhotoLibraryService) async {
        guard !isRunning, !Task.isCancelled else { return }
        isRunning = true
        defer { isRunning = false; isRefreshing = false }

        let showProgress = clusters.isEmpty
        if showProgress {
            phase = .scanning
            processed = 0
            total = 0
        } else {
            isRefreshing = true
        }

        let assets = await service.fetchImages(source: DeckSource(scope: .allPhotos, media: .photos))
        do {
            let store = await FaceStore.shared()
            let embedder = FaceEmbedder.shared
            try await indexService.scan(assets: assets, store: store, embedder: embedder) { done, tot in
                Task { @MainActor in
                    // Hops can land out of order; the counter never steps back.
                    self.processed = max(self.processed, done)
                    self.total = tot
                }
            }
            if showProgress { phase = .clustering }
            await reclusterIncremental()
        } catch is CancellationError {
            phase = clusters.isEmpty ? .idle : .results
        } catch FaceScanError.modelUnavailable {
            phase = .unavailable
        } catch {
            phase = clusters.isEmpty ? .idle : .results
        }
    }

    /// Normal incremental path: only assigns faces that have no cluster yet.
    /// Existing clusters (and their names, merges, hides, and covers) are
    /// untouched. O(1) when nothing new has been scanned since the last run.
    private func reclusterIncremental() async {
        let store = await FaceStore.shared()
        let unclustered = (try? await store.unclusteredFaces()) ?? []
        guard !unclustered.isEmpty else {
            await loadClusters()
            return
        }
        let existing = (try? await store.clusteredFaces()) ?? []
        let clusterer = self.clusterer
        let result = await Task.detached(priority: .utility) {
            clusterer.assign(newFaces: unclustered, existingFaces: existing)
        }.value
        // Faces this pass took out of the bucket and gave to a person. Reading
        // the bucket's size afterwards cannot show this: the bucket also gains
        // faces in the same pass.
        promotedFromUnsorted = unclustered.count {
            $0.personID == FaceClusterer.unsortedPersonID
                && result.assignments[$0.faceID] != FaceClusterer.unsortedPersonID
        }
        try? await store.applyClustering(
            newPersons: result.newPersons,
            assignments: result.assignments,
            at: Date()
        )
        await loadClusters()
    }

    private func loadClusters() async {
        let store = await FaceStore.shared()
        let all = (try? await store.clusters(includingUnsorted: true)) ?? []
        unsorted = all.first { $0.isUnsorted }
        let people = all.filter { !$0.isUnsorted }
        clusters = people.filter { !$0.isHidden }
        hiddenClusters = people.filter { $0.isHidden }
        phase = (people.isEmpty && unsorted == nil) ? .empty : .results
        await refreshMergeSuggestions()
        #if DEBUG
        await logGroupingBands(people)
        #endif
    }

    /// Centroid pairs near the merge floor, minus hidden people and pairs
    /// the user already declined. The pairwise pass is k² over centroids —
    /// cheap; the centroid read is one pass over the embeddings.
    private func refreshMergeSuggestions() async {
        let store = await FaceStore.shared()
        guard clusters.count > 1,
              let centroids = try? await store.personCentroids()
        else { mergeSuggestions = []; return }
        let dismissed = (try? await store.dismissedMergePairs()) ?? []
        let byID = Dictionary(clusters.map { ($0.personID, $0) }, uniquingKeysWith: { first, _ in first })
        let visible = centroids.filter { byID[$0.key] != nil }
        let pairs = await Task.detached(priority: .utility) {
            FaceClusterer.mergeCandidates(centroids: visible)
        }.value
        mergeSuggestions = pairs.compactMap { pair in
            guard !dismissed.contains(MergeSuggestion.pairKey(pair.a, pair.b)),
                  let a = byID[pair.a], let b = byID[pair.b] else { return nil }
            return MergeSuggestion(a: a, b: b, similarity: pair.similarity)
        }
    }

    /// "Yes, same person": the smaller cluster joins the larger one (names
    /// and covers carry over where the larger has none).
    func acceptMerge(_ suggestion: MergeSuggestion) {
        let (source, dest) = suggestion.a.photoCount <= suggestion.b.photoCount
            ? (suggestion.a, suggestion.b) : (suggestion.b, suggestion.a)
        mergeSuggestions.removeAll { $0.id == suggestion.id }
        Task { [weak self] in
            guard let self else { return }
            let store = await FaceStore.shared()
            try? await store.merge(source.personID, into: dest.personID)
            await self.loadClusters()
        }
    }

    /// "No": remembered on both people so the pair is never asked again.
    func dismissMerge(_ suggestion: MergeSuggestion) {
        mergeSuggestions.removeAll { $0.id == suggestion.id }
        Task {
            let store = await FaceStore.shared()
            try? await store.dismissMerge(suggestion.a.personID, suggestion.b.personID)
        }
    }

    /// Settings deleted the stored people. Stop the scan first — it is the only
    /// thing that can still write faces — then drop everything on screen and
    /// go back to the explainer, so nothing runs again until the user opts in.
    func forgetStoredData() {
        queue.cancelAll()
        isRunQueued = false
        isRefreshing = false
        clusters = []
        hiddenClusters = []
        mergeSuggestions = []
        processed = 0
        total = 0
        didLoadSavedPeople = false
        loadedLibraryVersion = nil
        phase = .idle
    }

    #if DEBUG
    // MARK: - DEBUG band diagnostic (fix-58)

    /// Best-quality faces compared per person. The member scores only need
    /// enough faces to be stable, and this is the term the cost is quadratic in.
    private static let debugSampleCap = 12
    /// Above this many people the pass is skipped rather than slowing a Debug
    /// build down; raise it if a bigger library has to be measured.
    private static let debugPersonCap = 800

    /// Prints the SAME/DIFF similarity bands read off the owner's own names.
    /// The labelling tool is the app: name every fragment of one person the same
    /// name, and each pair of same-named people is a SAME pair here, while two
    /// different names are a DIFF pair. One block per load, and only when the
    /// numbers changed.
    ///
    /// ponytail: O(named pairs × sample²) dot products with the sample capped at
    /// `debugSampleCap` faces per person, skipped above `debugPersonCap` people,
    /// and both the embedding read and the arithmetic off the main actor. The
    /// read is the one the incremental scan already does per run, and the
    /// what-if table re-uses it rather than reading again.
    private func logGroupingBands(_ all: [PersonCluster]) async {
        guard all.count <= Self.debugPersonCap else { return }
        // No guard on how many people are named: the overview and the
        // held-back counts are what a plain scan needs to report, and naming
        // is what the owner does afterwards. Without a name the band and
        // ranking sections cost nothing — they have no pair to work on.
        let names = all.reduce(into: [String: String]()) { names, cluster in
            let trimmed = cluster.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !trimmed.isEmpty { names[cluster.personID] = trimmed.lowercased() }
        }
        let store = await FaceStore.shared()
        guard let faces = try? await store.clusteredFaces(includingUnsorted: true),
              !faces.isEmpty else { return }

        let order = all.map(\.personID)
        let cap = Self.debugSampleCap
        let promoted = promotedFromUnsorted
        let lines = await Task.detached(priority: .utility) { () -> [String] in
            // Name → ordinal, so a label in the output is an index and the name
            // the owner typed never leaves this closure.
            let labels = Dictionary(uniqueKeysWithValues:
                Set(names.values).sorted().enumerated().map { ($1, $0) })
            var members: [String: [FaceObservation]] = [:]
            for face in faces {
                guard let pid = face.personID else { continue }
                members[pid, default: []].append(face)
            }
            let unsortedQualities = members[FaceClusterer.unsortedPersonID]?.map(\.quality) ?? []
            let centroids = FaceClusterer.centroids(of: faces)
            let input: [FaceClusterer.DebugCluster] = order.compactMap { pid in
                guard let faces = members[pid], let centroid = centroids[pid] else { return nil }
                return FaceClusterer.DebugCluster(
                    label: names[pid].flatMap { labels[$0] },
                    qualities: faces.map(\.quality),
                    centroid: centroid,
                    sample: faces.sorted { $0.quality > $1.quality }.prefix(cap).map(\.embedding)
                )
            }
            return FaceClusterer.debugGroupingReport(clusters: input,
                                                    unsortedQualities: unsortedQualities,
                                                    promotedFromUnsorted: promoted)
                + FaceClusterer.debugWhatIfLines(faces: faces)
        }.value

        let report = lines.joined(separator: "\n")
        guard report != lastGroupingReport else { return }
        lastGroupingReport = report
        print(report)
    }
    #endif

    /// Restores a hidden person back into the main grid.
    func unhide(_ personID: String) {
        Task { [weak self] in
            guard let self else { return }
            let store = await FaceStore.shared()
            try? await store.setHidden(personID: personID, false)
            await self.loadClusters()
        }
    }
}
