import Foundation

@MainActor
final class SearchViewModel: ObservableObject {
    enum Phase: Equatable {
        case missingModel(SearchEmbedder.Availability)
        case consent
        case indexing
        case partial
        case ready
        case failed
    }

    static let enabledKey = "PhotoSwipe.searchEnabled"
    /// Read by the other scan screens so one shared walk fills in search
    /// embeddings too, instead of leaving Search a second pass to run.
    static var isEnabled: Bool { UserDefaults.standard.bool(forKey: enabledKey) }
    static let recentsKey = "PhotoSwipe.recentSearches"

    @Published var query = ""
    @Published private(set) var phase: Phase
    @Published private(set) var results: [SearchResult] = []
    @Published private(set) var assets: [PhotoAsset] = []
    /// Assets that carry a Vision label matching the query, and how strongly.
    /// They lead `results`; everything else came from the model alone.
    @Published private(set) var labelMatches: [String: Float] = [:]
    /// The Vision identifiers the query mapped to, for the testing header.
    @Published private(set) var matchedLabels: [String] = []
    @Published private(set) var processed = 0
    @Published private(set) var total = 0
    @Published private(set) var recentQueries: [String]
    @Published private(set) var people: [PersonCluster] = []
    @Published private(set) var selectedPeople: [PersonCluster] = []
    /// True from the keystroke (through the debounce) until the newest search
    /// lands, so the empty state reads "searching" rather than "no matches".
    @Published private(set) var isSearching = false
    /// Set when a query itself fails (model load, inference, store read). An
    /// empty result set and a broken query are different answers, and only one
    /// of them is fixed by trying again.
    @Published private(set) var queryFailed = false
    /// A refresh running underneath results that are already on screen. The
    /// first index takes over the screen; later ones never do.
    @Published private(set) var isIndexing = false

    var progress: Double { total > 0 ? Double(processed) / Double(total) : 0 }

    private let embedder = SearchEmbedder()
    private let indexService = LibraryIndexService()
    private let indexStore = IndexStore.shared
    private let queue = SerialTaskQueue()
    private var debounce: Task<Void, Never>?
    private var generation = 0
    private var loadedLibraryVersion: Int?
    /// Once an index exists, refreshes are silent — the same "load once,
    /// refresh silently" rule the decks and grids follow.
    private var hasIndexedBefore: Bool
    private var isVisible = false
    private var disappearGrace: Task<Void, Never>?
    /// The text tower costs seconds to load and compile for the Neural Engine
    /// (8.3 s measured on an A15). Loading it when the tab opens rather than
    /// on the first query moves that wait off the query path — it is the same
    /// work either way, just started while the user is still typing.
    private var hasWarmedTextTower = false
    /// Embedded once and kept: `SearchModelSpec.current` is a `static let`, so
    /// the installed model cannot change under a running process and this can
    /// never go stale. nil while it has not been embedded yet, or after a
    /// failure — search then runs on raw scores instead of failing.
    private var baselineVector: [Float]?

    init() {
        recentQueries = UserDefaults.standard.stringArray(forKey: Self.recentsKey) ?? []
        hasIndexedBefore = UserDefaults.standard.bool(forKey: Self.enabledKey)
        phase = Self.initialPhase(for: SearchEmbedder().availability)
    }

    deinit {
        debounce?.cancel()
        disappearGrace?.cancel()
    }

    func viewAppeared(using service: PhotoLibraryService) {
        isVisible = true
        disappearGrace?.cancel()
        refreshPeople(using: service)
        guard UserDefaults.standard.bool(forKey: Self.enabledKey) else { return }
        warmTextTower(libraryVersion: service.libraryVersion)
        enqueueIndex(using: service, onlyIfNeeded: true)
    }

    /// Loads the text tower in the background, once per session. Cheap to get
    /// wrong in the other direction: skipping it means the first search of a
    /// launch waits for the whole model.
    private func warmTextTower(libraryVersion: Int) {
        guard !hasWarmedTextTower, embedder.availability == .ready else { return }
        hasWarmedTextTower = true
        let embedder = self.embedder
        let store = indexStore
        // The warm-up doubles as the one embedding of the neutral prompt every
        // query's scores are corrected against.
        Task.detached(priority: .utility) { [weak self] in
            let vector = try? await embedder.textEmbedding(for: SearchEmbedder.baselinePrompt)
            await MainActor.run { self?.baselineVector = vector }
            // Then the labels→assets postings (~1.6 s at 30k rows), after the
            // tower because every query needs that and only some need these.
            // A label query arriving first just awaits the same build.
            try? await SearchIndex.shared.warmLabels(store: store, libraryVersion: libraryVersion)
        }
    }

    /// Leaving the tab stops the scan, like the other scan screens. The grace
    /// period keeps a quick tab bounce from restarting the walk.
    func viewDisappeared() {
        isVisible = false
        disappearGrace?.cancel()
        disappearGrace = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(700))
            guard let self, !Task.isCancelled, !self.isVisible else { return }
            self.cancel()
        }
    }

    func startIndex(using service: PhotoLibraryService) {
        UserDefaults.standard.set(true, forKey: Self.enabledKey)
        enqueueIndex(using: service, onlyIfNeeded: false)
    }

    /// Re-runs the whole pass, including rows an earlier run left behind.
    func rescan(using service: PhotoLibraryService) {
        loadedLibraryVersion = nil
        enqueueIndex(using: service, onlyIfNeeded: false)
    }

    func retry(using service: PhotoLibraryService) {
        enqueueIndex(using: service, onlyIfNeeded: false)
    }

    func libraryChanged(using service: PhotoLibraryService) {
        refreshPeople(using: service)
        guard UserDefaults.standard.bool(forKey: Self.enabledKey) else { return }
        enqueueIndex(using: service, onlyIfNeeded: true)
    }

    func cancel() {
        queue.cancelAll()
        // Leaving the tab while nothing is running must not move the screen
        // off the consent or missing-model state it was showing.
        guard isIndexing || phase == .indexing else { return }
        phase = hasIndexedBefore ? (results.isEmpty ? .partial : .ready) : .consent
    }

    func queryChanged(_ value: String, using service: PhotoLibraryService) {
        query = value
        generation &+= 1
        debounce?.cancel()
        guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            results = []
            assets = []
            labelMatches = [:]
            matchedLabels = []
            isSearching = false
            return
        }
        isSearching = true
        let generation = generation
        debounce = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(200))
            guard let self, !Task.isCancelled else { return }
            await self.runSearch(using: service, generation: generation, remember: false)
        }
    }

    func submit(using service: PhotoLibraryService) {
        debounce?.cancel()
        generation &+= 1
        let generation = generation
        Task { [weak self] in
            await self?.runSearch(using: service, generation: generation, remember: true)
        }
    }

    func useRecent(_ query: String, using service: PhotoLibraryService) {
        self.query = query
        submit(using: service)
    }

    /// The "Clear" button over the recents list, and the recents half of
    /// Settings' "Delete Search data".
    func clearRecents() {
        recentQueries = []
        UserDefaults.standard.removeObject(forKey: Self.recentsKey)
    }

    func togglePerson(_ person: PersonCluster, using service: PhotoLibraryService) {
        if let index = selectedPeople.firstIndex(where: { $0.personID == person.personID }) {
            selectedPeople.remove(at: index)
        } else {
            selectedPeople.append(person)
        }
        generation &+= 1
        let generation = generation
        Task { [weak self] in
            await self?.runSearch(using: service, generation: generation, remember: false)
        }
    }

    /// Settings deleted the stored search index. Stops the indexing pass, drops
    /// the results, the query and the recent searches, and puts the screen back
    /// on the consent explainer. Call it with `enabledKey` already false, since
    /// that is what `initialPhase` reads.
    func forgetStoredData() {
        queue.cancelAll()
        debounce?.cancel()
        query = ""
        results = []
        assets = []
        labelMatches = [:]
        matchedLabels = []
        clearRecents()
        baselineVector = nil
        isSearching = false
        isIndexing = false
        hasIndexedBefore = false
        loadedLibraryVersion = nil
        processed = 0
        total = 0
        phase = Self.initialPhase(for: embedder.availability)
    }

    /// Settings deleted the stored people: the chips and any person filter go
    /// with them, or the filter would keep narrowing results to a cluster that
    /// no longer exists.
    func forgetPeople() {
        people = []
        selectedPeople = []
    }

    private func enqueueIndex(using service: PhotoLibraryService, onlyIfNeeded: Bool) {
        guard embedder.availability == .ready else {
            phase = .missingModel(embedder.availability)
            return
        }
        guard !onlyIfNeeded || loadedLibraryVersion != service.libraryVersion else { return }
        queue.enqueue { [weak self] in
            guard let self else { return }
            await self.index(using: service)
        }
    }

    private func index(using service: PhotoLibraryService) async {
        guard !Task.isCancelled else { return }
        // Only the very first index owns the screen; after that the results
        // stay put and the progress shows in a strip above them.
        if !hasIndexedBefore { phase = .indexing }
        isIndexing = true
        defer { isIndexing = false }
        processed = 0
        total = 0
        let version = service.libraryVersion
        let photos = await service.fetchImages(source: .allPhotos)
        do {
            try await indexService.scan(
                assets: photos,
                store: indexStore,
                // Search's own pass now fills the Vision labels too: the
                // label-first path below is useless to a search-only user
                // who never opened Categories.
                includeCategories: true,
                includeSearch: true,
                searchEmbedder: embedder
            ) { [weak self] done, total in
                Task { @MainActor in
                    self?.processed = max(self?.processed ?? 0, done)
                    self?.total = total
                }
            }
            loadedLibraryVersion = version
            hasIndexedBefore = true
            let count = try await indexStore.searchEmbeddingCount()
            phase = count == photos.count ? .ready : .partial
            if !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                generation &+= 1
                await runSearch(using: service, generation: generation, remember: false)
            }
        } catch is CancellationError {
            phase = hasIndexedBefore ? .partial : .consent
        } catch {
            // A failed refresh must not throw away results already on screen.
            phase = hasIndexedBefore ? .partial : .failed
        }
    }

    private func runSearch(using service: PhotoLibraryService, generation: Int, remember: Bool) async {
        isSearching = true
        queryFailed = false
        // A superseded run must not clear the flag the newer run still owns.
        defer { if generation == self.generation { isSearching = false } }
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty,
              UserDefaults.standard.bool(forKey: Self.enabledKey),
              phase != .missingModel(embedder.availability) else { return }
        if remember { addRecent(text) }
        do {
            let eligible = selectedPeople.isEmpty ? nil : selectedPeople
                .map { Set($0.photoIDs) }
                .dropFirst()
                .reduce(Set(selectedPeople[0].photoIDs), { $0.intersection($1) })
            // The warm-up usually has this already; a query that arrives first
            // embeds it here, and a failure leaves the correction off rather
            // than failing the search.
            if baselineVector == nil {
                baselineVector = try? await embedder.textEmbedding(for: SearchEmbedder.baselinePrompt)
            }
            // Only the embedded text is templated; recents and the search
            // field keep whatever the user typed.
            let vector = try await embedder.textEmbedding(for: SearchEmbedder.searchPrompt(for: text))
            let labels = CategorySignals.labelIdentifiers(
                matching: text, in: IndexVisionProcessor.supportedLabelIdentifiers
            )
            // Answered from the memory-resident postings index, which the
            // warm-up above has usually built already; the per-query fetch and
            // 30k label decodes this replaced cost 1.62 s on an A15.
            let (labelled, rowsWithLabels) = try await SearchIndex.shared.labelMatches(
                identifiers: labels,
                eligible: eligible,
                store: indexStore,
                libraryVersion: service.libraryVersion
            )
            // Both passes rank the same scores, so the query costs one sgemv.
            let (rows, scores, rowBaseline) = try await SearchIndex.shared.rankingInputs(
                query: vector,
                store: indexStore,
                libraryVersion: service.libraryVersion,
                baseline: baselineVector
            )
            // Inside a set the labels already vouched for, the cosine floor is
            // not separating anything — it only throws away correct photos the
            // model happens to score low. Rank them, do not filter them.
            let labelResults = labelled.isEmpty || rows.isEmpty ? [] : SearchIndex.rank(
                identifiers: rows,
                scores: scores,
                eligibleIdentifiers: Set(labelled.keys),
                cutoff: -.greatestFiniteMagnitude,
                baseline: rowBaseline,
                applyMargin: false
            )
            let modelResults = rows.isEmpty ? [] : SearchIndex.rank(
                identifiers: rows,
                scores: scores,
                eligibleIdentifiers: eligible,
                cutoff: SearchIndex.defaultCutoff,
                baseline: rowBaseline
            )
            let found = SearchIndex.merge(labelMatches: labelResults, modelMatches: modelResults)
            #if DEBUG
            print("[search/labels] identifiers=\(labels.count) \(labels.sorted().prefix(8).joined(separator: ",")) "
                + "labelAssets=\(labelled.count) labelResults=\(labelResults.count) "
                + "modelResults=\(found.count - min(labelResults.count, found.count)) "
                // The index is not built when the query maps to nothing, and
                // not worth building just to fill this in.
                + "rowsWithLabels=\(labels.isEmpty ? "n/a" : String(rowsWithLabels))")
            #endif
            let photoByID = Dictionary(
                (await service.fetchAssets(withIDs: Set(found.map(\.assetID)))).map { ($0.id, $0) },
                uniquingKeysWith: { first, _ in first }
            )
            guard generation == self.generation, text == query.trimmingCharacters(in: .whitespacesAndNewlines) else { return }
            results = found
            assets = found.compactMap { photoByID[$0.assetID] }
            labelMatches = labelled
            matchedLabels = labels.sorted()
        } catch is CancellationError {
            return
        } catch {
            guard generation == self.generation else { return }
            // Keep whatever is on screen and say the query failed, rather
            // than reporting an empty library as "no matches".
            queryFailed = true
        }
    }

    private func refreshPeople(using service: PhotoLibraryService) {
        Task { [weak self] in
            let store = await FaceStore.shared()
            let clusters = (try? await store.clusters())?.filter { !$0.isHidden } ?? []
            guard let self else { return }
            people = clusters
            let previous = selectedPeople
            selectedPeople = selectedPeople.compactMap { selected in
                clusters.first { $0.personID == selected.personID }
            }
            // A rename is cosmetic, but a merge, a hide, or new photos change
            // which photos the filter admits — the shown results would
            // otherwise disagree with the chips above them.
            guard previous != selectedPeople,
                  !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            generation &+= 1
            await runSearch(using: service, generation: generation, remember: false)
        }
    }

    private func addRecent(_ text: String) {
        recentQueries.removeAll { $0.caseInsensitiveCompare(text) == .orderedSame }
        recentQueries.insert(text, at: 0)
        recentQueries = Array(recentQueries.prefix(10))
        UserDefaults.standard.set(recentQueries, forKey: Self.recentsKey)
    }

    private static func initialPhase(for availability: SearchEmbedder.Availability) -> Phase {
        availability == .ready
            ? (UserDefaults.standard.bool(forKey: enabledKey) ? .partial : .consent)
            : .missingModel(availability)
    }
}
