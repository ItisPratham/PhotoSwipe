import AVFoundation
import os
import Photos
import SwiftUI
import UIKit

/// One caching manager for every image request in the app. The deck's
/// prefetch calls warm it, and `imageStream` reads through it, so a card that
/// was prefetched is served from memory. Thread-safe by contract, hence a
/// file-level constant rather than a main-actor property.
private let cachingImageManager = PHCachingImageManager()

/// Console diagnostics for the PhotoKit hangs seen on device. Counts the
/// image requests in flight per source and logs the count when it changes,
/// plus every library-change bump, so a run captured from Xcode's console
/// (subsystem `com.prathamshah.albumsweep`, category `photokit`) shows
/// whether requests stop completing and whether the library is churning.
enum PhotoKitDiag {
    static let log = Logger(subsystem: "com.prathamshah.albumsweep", category: "photokit")
    private static let lock = NSLock()
    private static var inFlight: [String: Int] = [:]
    private static var lastChange = Date()

    /// Every eight seconds, reports any source whose count has been
    /// non-zero with no change at all — the signature of a call that never
    /// returned. Started on first use.
    private static let watchdog: DispatchSourceTimer = {
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        timer.schedule(deadline: .now() + 8, repeating: 8)
        timer.setEventHandler {
            lock.lock()
            let stuck = inFlight.filter { $0.value > 0 }
            let idle = Date().timeIntervalSince(lastChange)
            lock.unlock()
            if !stuck.isEmpty, idle > 8 {
                log.warning("STALLED for \(Int(idle))s with no change: \(stuck.description, privacy: .public)")
            }
        }
        timer.resume()
        return timer
    }()

    static func requestStarted(_ source: String) {
        adjust(source, by: 1)
    }

    static func requestFinished(_ source: String) {
        adjust(source, by: -1)
    }

    private static func adjust(_ source: String, by delta: Int) {
        _ = watchdog
        lock.lock()
        let count = (inFlight[source] ?? 0) + delta
        inFlight[source] = count
        lastChange = Date()
        let snapshot = inFlight
        lock.unlock()
        // Log the milestones, not every tick, so the console stays readable.
        if count % 25 == 0 || count < 0 {
            log.debug("in flight: \(snapshot.description, privacy: .public)")
        }
    }
}

/// Keeps the all-assets fetch result PhotoKit change notifications are
/// diffed against. Reading `PHChange.changeDetails(for:)` tells us whether a
/// notification touched any asset at all; album edits, sync bookkeeping, and
/// other non-asset changes come back with no details and are ignored.
/// Accessed from PhotoKit's observer queue, hence the lock.
private final class AssetChangeTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var fetchResult = PHAsset.fetchAssets(with: nil)
    /// Assets the app itself just edited in place (a swipe-up favorite). The
    /// resulting change notification only "changes" those assets; it is
    /// swallowed so a metadata write of ours doesn't refetch every deck.
    private var selfEdited: Set<String> = []

    /// Applies `change` to the tracked result. Returns nil when nothing
    /// relevant changed — including when the only changes are to assets we
    /// edited ourselves — otherwise the local identifiers of assets removed
    /// from the library, empty for a change that removed nothing.
    func apply(_ change: PHChange) -> [String]? {
        lock.lock()
        defer { lock.unlock() }
        guard let details = change.changeDetails(for: fetchResult) else { return nil }
        fetchResult = details.fetchResultAfterChanges
        guard details.hasIncrementalChanges else { return [] }
        let removedIDs = details.removedObjects.map(\.localIdentifier)
        let structural = !removedIDs.isEmpty
            || !details.insertedObjects.isEmpty
            || details.hasMoves
        let changedIDs = details.changedObjects.map(\.localIdentifier)
        let onlySelfEdits = !changedIDs.isEmpty
            && changedIDs.allSatisfy(selfEdited.contains)
        selfEdited.subtract(changedIDs)
        PhotoKitDiag.log.debug("library change: +\(details.insertedObjects.count) −\(removedIDs.count) ~\(changedIDs.count) moves=\(details.hasMoves) selfEdits=\(onlySelfEdits)")
        if structural { return removedIDs }
        return (!changedIDs.isEmpty && !onlySelfEdits) ? [] : nil
    }

    /// Records that the app is about to edit `id` in place, so the matching
    /// change notification is not treated as a library change.
    func noteSelfEdit(_ id: String) {
        lock.lock()
        selfEdited.insert(id)
        lock.unlock()
    }

    /// Re-baselines after access is granted, when the library first becomes
    /// visible to the app.
    func reset() {
        lock.lock()
        fetchResult = PHAsset.fetchAssets(with: nil)
        lock.unlock()
    }

    /// Re-fetches the asset set and, when it drifted from what we were
    /// tracking, returns the identifiers it now holds. Used on return to the
    /// foreground: PhotoKit doesn't reliably deliver notifications for changes
    /// made while the app was suspended (a photo taken in Camera, say), so the
    /// count is compared directly. Same-count edits are still caught by normal
    /// notifications. The identifiers come out because this path knows what
    /// survived but not what was removed, so pruning here can only sweep.
    func reconcile() -> Set<String>? {
        let fresh = PHAsset.fetchAssets(with: nil)
        lock.lock()
        let drifted = fresh.count != fetchResult.count
        fetchResult = fresh
        lock.unlock()
        guard drifted else { return nil }
        var ids = Set<String>(minimumCapacity: fresh.count)
        fresh.enumerateObjects { asset, _, _ in ids.insert(asset.localIdentifier) }
        return ids
    }
}

/// Owns photo-library authorization, asset fetching, image loading, and the
/// batched-delete bridge to PhotoKit. Also observes the library so features
/// (e.g. Duplicates) can auto-refresh when photos are added, deleted, edited,
/// or captured.
@MainActor
final class PhotoLibraryService: NSObject, ObservableObject, PHPhotoLibraryChangeObserver {

    /// App-level access state. We only proceed with the swipe flow on full
    /// access — `.limited` can't support bulk cleaning — but it is its own
    /// state rather than "blocked", because the screen has to say something
    /// different: the user made a choice, and the way out is Full Access in
    /// Settings, not a first-time prompt.
    enum AccessState: Equatable {
        case undetermined
        case authorized   // full read/write access
        case limited      // the user picked selected photos only
        case blocked      // denied or restricted
    }

    @Published private(set) var accessState: AccessState
    /// Bumped when the set of assets changes (add, delete, edit, move).
    /// Observers watch this to know the library is out of date without
    /// diffing PhotoKit themselves. Changes that don't touch assets (album
    /// edits, metadata syncs elsewhere) are filtered out by `assetTracker`.
    @Published private(set) var libraryVersion = 0

    /// The all-assets fetch result each change notification is diffed
    /// against, so only real asset changes bump `libraryVersion`.
    private let assetTracker = AssetChangeTracker()

    /// One fetch per (source, library version), shared by every screen that
    /// asks for it. At launch Clean, Browse, Duplicates, and People all want
    /// the same all-photos list; this makes that one PhotoKit enumeration
    /// instead of four, and a later screen at the same version gets the
    /// cached array. Only whole-library sources are cached; day-start decks
    /// are one-offs.
    private var sharedFetches: [DeckSource: (version: Int, task: Task<[PhotoAsset], Never>)] = [:]

    override init() {
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        accessState = Self.map(status)
        super.init()
        PHPhotoLibrary.shared().register(self)
    }

    deinit {
        PHPhotoLibrary.shared().unregisterChangeObserver(self)
    }

    /// PHPhotoLibraryChangeObserver — fires on an arbitrary queue. Diff the
    /// change against the tracked asset set there, and hop to the main actor
    /// only when something actually changed.
    nonisolated func photoLibraryDidChange(_ changeInstance: PHChange) {
        guard let removedIDs = assetTracker.apply(changeInstance) else { return }
        Task { @MainActor in
            // Faces of just-deleted photos go before observers react, so every
            // reader of the face index — People, Search's person filter, the
            // duplicate keeper score — sees the same clean store without each
            // screen sweeping the library for itself.
            await FaceStore.pruneIfScanned(removingAssetIDs: removedIDs)
            self.libraryVersion &+= 1
        }
    }

    /// Prompts for full access if undetermined. On already-resolved statuses
    /// this just refreshes our cached state.
    func requestAuthorization() async {
        let status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        updateAccessState(Self.map(status))
    }

    /// Re-reads the current status — call when returning from Settings.
    func refreshAccessState() {
        updateAccessState(Self.map(PHPhotoLibrary.authorizationStatus(for: .readWrite)))
    }

    /// Call on return to the foreground. Checks, off the main actor, whether
    /// the library changed while we were suspended and bumps the version if
    /// so, since the change notification for that may never have arrived.
    func checkForMissedChanges() {
        guard accessState == .authorized else { return }
        let tracker = assetTracker
        // Strong capture: a main-actor class is Sendable, and the task is
        // short-lived.
        Task.detached(priority: .userInitiated) {
            guard let identifiers = tracker.reconcile() else { return }
            // Deletions made while we were suspended arrive with no removed
            // identifiers, so this is the one path that still sweeps — once per
            // foreground drift, against the set it just fetched.
            await FaceStore.pruneIfScanned(keepingAssetIDs: identifiers)
            await MainActor.run { self.libraryVersion &+= 1 }
        }
    }

    /// Forgets the shared per-version fetch results, so the next
    /// `fetchImages` enumerates PhotoKit again even at the same version. Used
    /// by explicit reload buttons, which must see the library as it is now
    /// regardless of whether a change notification was delivered.
    func invalidateFetchCache() {
        sharedFetches.removeAll()
    }

    /// Gaining access changes what the tracked fetch can see, so the tracker
    /// re-baselines instead of diffing against a pre-authorisation snapshot.
    private func updateAccessState(_ state: AccessState) {
        let gainedAccess = state == .authorized && accessState != .authorized
        accessState = state
        if gainedAccess {
            assetTracker.reset()
            libraryVersion &+= 1
        }
    }

    /// Internal and nonisolated, not private, so the mapping can be asserted
    /// without standing up the service (whose init registers a library
    /// observer) or hopping to the main actor. It is pure.
    nonisolated static func map(_ status: PHAuthorizationStatus) -> AccessState {
        switch status {
        case .authorized:
            return .authorized
        case .notDetermined:
            return .undetermined
        case .limited:
            return .limited
        case .denied, .restricted:
            return .blocked
        @unknown default:
            return .blocked
        }
    }

    // MARK: - Fetch

    /// Fetches assets in chronological order, oldest first, honouring the
    /// supplied `DeckSource` — scope (all photos or a specific album), media
    /// kind (photos / videos / both), and an optional `startFrom` cutoff. The
    /// media filter is applied at the predicate layer, so the default `.photos`
    /// source never surfaces a video. The enumeration runs off the main actor;
    /// whole-library sources are shared per library version (see
    /// `sharedFetches`), so concurrent or repeated callers await one task.
    func fetchImages(source: DeckSource) async -> [PhotoAsset] {
        let shareable = source.scope == .allPhotos && source.startFrom == nil
        let version = libraryVersion
        if shareable, let entry = sharedFetches[source], entry.version == version {
            return await entry.task.value
        }
        let task = Task.detached(priority: .userInitiated) {
            Self.performFetch(source: source)
        }
        if shareable {
            sharedFetches = sharedFetches.filter { $0.value.version == version }
            sharedFetches[source] = (version, task)
        }
        return await task.value
    }

    nonisolated private static func performFetch(source: DeckSource) -> [PhotoAsset] {
        let options = PHFetchOptions()
        options.sortDescriptors = [
            NSSortDescriptor(key: "creationDate", ascending: true)
        ]

        var predicates: [NSPredicate] = []
        switch source.media {
        case .photos:
            predicates.append(NSPredicate(format: "mediaType = %d",
                                          PHAssetMediaType.image.rawValue))
        case .videos:
            predicates.append(NSPredicate(format: "mediaType = %d",
                                          PHAssetMediaType.video.rawValue))
        case .all:
            break // no media-type restriction
        }
        switch source.subtype {
        case .screenshots:
            predicates.append(NSPredicate(format: "(mediaSubtypes & %d) != 0",
                                          PHAssetMediaSubtype.photoScreenshot.rawValue))
        case nil:
            break
        }
        if let startFrom = source.startFrom {
            predicates.append(NSPredicate(format: "creationDate >= %@",
                                          startFrom as NSDate))
        }
        options.predicate = predicates.isEmpty
            ? nil
            : predicates.count == 1
                ? predicates[0]
                : NSCompoundPredicate(andPredicateWithSubpredicates: predicates)

        let result: PHFetchResult<PHAsset>
        switch source.scope {
        case .allPhotos:
            result = PHAsset.fetchAssets(with: options)
        case .album(let collection):
            result = PHAsset.fetchAssets(in: collection, options: options)
        case .duplicateGroup(let ids):
            // A specific, already-chosen set — media/date filters don't
            // apply. The grouping pass hands the ids oldest-first and a tap
            // may start partway through, so the caller's order is kept.
            options.predicate = nil
            options.sortDescriptors = nil
            result = PHAsset.fetchAssets(withLocalIdentifiers: ids, options: options)
        case .selection(let ids):
            // An explicit mixed-media selection whose caller-defined order is
            // restored below.
            options.predicate = nil
            options.sortDescriptors = nil
            result = PHAsset.fetchAssets(withLocalIdentifiers: ids, options: options)
        case .person(let ids, let preservesOrder):
            // Media/date filters don't apply to an explicit id set. When
            // the caller's order is authoritative we re-order after the
            // fetch; otherwise keep PhotoKit's oldest-first sort.
            options.predicate = nil
            if preservesOrder { options.sortDescriptors = nil }
            result = PHAsset.fetchAssets(withLocalIdentifiers: ids, options: options)
        case .similar(_, let ids):
            // Nearest-first order from the finder is authoritative; re-ordered
            // after the fetch like a person deck.
            options.predicate = nil
            options.sortDescriptors = nil
            result = PHAsset.fetchAssets(withLocalIdentifiers: ids, options: options)
        case .category(_, let ids):
            // An explicit id set in PhotoKit's oldest-first order.
            options.predicate = nil
            result = PHAsset.fetchAssets(withLocalIdentifiers: ids, options: options)
        case .search(_, let ids):
            // Ranking order is restored below; PhotoKit never preserves the
            // order supplied to this identifier fetch.
            options.predicate = nil
            options.sortDescriptors = nil
            result = PHAsset.fetchAssets(withLocalIdentifiers: ids, options: options)
        case .onThisDay:
            // Media filter stays; the date filter is one range per past year.
            var all = predicates
            all.append(Self.onThisDayPredicate())
            options.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: all)
            result = PHAsset.fetchAssets(with: options)
        }

        var assets: [PhotoAsset] = []
        assets.reserveCapacity(result.count)
        result.enumerateObjects { asset, _, _ in
            assets.append(PhotoAsset(phAsset: asset))
        }

        // PHAsset.fetchAssets(withLocalIdentifiers:) ignores the input order
        // and sorts by options.sortDescriptors. For person scope we re-order
        // the result to match the caller's sequence exactly (e.g. newest→oldest
        // per day, or from a tapped photo backward through the rest of that day).
        let orderedIDs: [String]?
        switch source.scope {
        case .selection(let ids): orderedIDs = ids
        case .person(let ids, true): orderedIDs = ids
        case .similar(_, let ids): orderedIDs = ids
        case .duplicateGroup(let ids): orderedIDs = ids
        case .search(_, let ids): orderedIDs = ids
        default: orderedIDs = nil
        }
        if let orderedIDs {
            let byID = Dictionary(uniqueKeysWithValues: assets.map { ($0.id, $0) })
            assets = orderedIDs.compactMap { byID[$0] }
        }

        return assets
    }

    /// `creationDate` within today's calendar day in each of the last
    /// `yearsBack` years, OR-ed together. PhotoKit predicates can't extract
    /// month/day, so the ranges are spelled out; ~50 clauses is fine.
    nonisolated static func onThisDayPredicate(now: Date = Date(),
                                               calendar: Calendar = .current,
                                               yearsBack: Int = 50) -> NSPredicate {
        let today = calendar.startOfDay(for: now)
        var ranges: [NSPredicate] = []
        for back in 1...yearsBack {
            guard let start = calendar.date(byAdding: .year, value: -back, to: today),
                  let end = calendar.date(byAdding: .day, value: 1, to: start)
            else { continue }
            ranges.append(NSPredicate(format: "creationDate >= %@ AND creationDate < %@",
                                      start as NSDate, end as NSDate))
        }
        return NSCompoundPredicate(orPredicateWithSubpredicates: ranges)
    }

    // MARK: - Image loading

    /// Streams images for a single asset using `.opportunistic` delivery: a
    /// quick degraded thumbnail arrives almost immediately, followed by the
    /// full-quality image when ready. `isNetworkAccessAllowed` lets iCloud
    /// originals download, but the UI never blocks waiting on them — the
    /// thumbnail keeps the card responsive.
    ///
    /// The underlying PhotoKit request is cancelled when the consuming task is
    /// cancelled (e.g. when the user swipes to the next card).
    ///
    /// `contentMode` defaults to aspect-fill, which lets PhotoKit hand back a
    /// crop for thumbnails. Pass `.aspectFit` when the caller does its own
    /// geometry on the result (the face-crop cover) and needs the full frame.
    nonisolated func imageStream(
        for asset: PhotoAsset,
        targetSize: CGSize,
        contentMode: PHImageContentMode = .aspectFill
    ) -> AsyncStream<UIImage> {
        AsyncStream { continuation in
            PhotoKitDiag.requestStarted("ui")
            let finished = OSAllocatedUnfairLock(initialState: false)
            let requestID = cachingImageManager.requestImage(
                for: asset.phAsset,
                targetSize: targetSize,
                contentMode: contentMode,
                options: Self.streamOptions()
            ) { image, info in
                if let image {
                    continuation.yield(image)
                }
                let isDegraded = (info?[PHImageResultIsDegradedKey] as? Bool) ?? false
                if !isDegraded {
                    if !finished.withLock({ done in defer { done = true }; return done }) {
                        PhotoKitDiag.requestFinished("ui")
                    }
                    continuation.finish()
                }
            }

            continuation.onTermination = { _ in
                cachingImageManager.cancelImageRequest(requestID)
                if !finished.withLock({ done in defer { done = true }; return done }) {
                    PhotoKitDiag.requestFinished("ui")
                }
            }
        }
    }

    /// Drops every image the caching manager is holding or fetching. Used
    /// when a grid leaves the screen or its data is replaced, instead of
    /// per-asset `stopCaching` calls: cancelling requests in batches during a
    /// scroll was the pattern that preceded the on-device freeze.
    nonisolated func stopCachingAll() {
        cachingImageManager.stopCachingImagesForAllAssets()
    }

    /// Options shared by `imageStream` and the prefetch calls. They must match
    /// exactly: the caching manager keys prepared images on asset, size,
    /// content mode, and options, so a mismatch turns a prefetch into wasted
    /// work and a second fetch.
    nonisolated private static func streamOptions() -> PHImageRequestOptions {
        let options = PHImageRequestOptions()
        options.deliveryMode = .opportunistic
        options.isNetworkAccessAllowed = true
        options.resizeMode = .fast
        return options
    }

    // MARK: - Prefetch

    /// Warms the cache for upcoming deck cards at the exact size the card will
    /// request, so advancing the deck lands on a ready image instead of a
    /// thumbnail-then-full transition. Safe to call with assets already
    /// cached; PhotoKit de-duplicates.
    nonisolated func startCaching(_ assets: [PhotoAsset], targetSize: CGSize) {
        guard !assets.isEmpty, targetSize.width > 0, targetSize.height > 0 else { return }
        cachingImageManager.startCachingImages(
            for: assets.map(\.phAsset),
            targetSize: targetSize,
            contentMode: .aspectFill,
            options: Self.streamOptions()
        )
    }

    /// Releases cards that left the prefetch window, at the size they were
    /// cached with.
    nonisolated func stopCaching(_ assets: [PhotoAsset], targetSize: CGSize) {
        guard !assets.isEmpty, targetSize.width > 0, targetSize.height > 0 else { return }
        cachingImageManager.stopCachingImages(
            for: assets.map(\.phAsset),
            targetSize: targetSize,
            contentMode: .aspectFill,
            options: Self.streamOptions()
        )
    }

    /// Resolves an `AVPlayerItem` for a video asset. `isNetworkAccessAllowed`
    /// lets an iCloud original stream in; the caller shows the poster thumbnail
    /// first and never blocks on this. Returns nil if PhotoKit can't provide a
    /// playable item.
    nonisolated func playerItem(for asset: PhotoAsset) async -> AVPlayerItem? {
        await withCheckedContinuation { continuation in
            let options = PHVideoRequestOptions()
            options.isNetworkAccessAllowed = true
            options.deliveryMode = .automatic
            PHImageManager.default().requestPlayerItem(
                forVideo: asset.phAsset,
                options: options
            ) { item, _ in
                continuation.resume(returning: item)
            }
        }
    }

    // MARK: - Batch operations

    /// Resolves a set of local identifiers to `PhotoAsset`s, sorted by
    /// creation date (oldest first). IDs that no longer exist on device are
    /// silently dropped.
    nonisolated func fetchAssets(withIDs ids: Set<String>) async -> [PhotoAsset] {
        guard !ids.isEmpty else { return [] }
        return await Task.detached(priority: .userInitiated) {
            let options = PHFetchOptions()
            options.sortDescriptors = [
                NSSortDescriptor(key: "creationDate", ascending: true)
            ]
            let result = PHAsset.fetchAssets(
                withLocalIdentifiers: Array(ids),
                options: options
            )
            var assets: [PhotoAsset] = []
            assets.reserveCapacity(result.count)
            result.enumerateObjects { asset, _, _ in
                assets.append(PhotoAsset(phAsset: asset))
            }
            return assets
        }.value
    }

    /// Which of `ids` still resolve to an asset. Used to prune decisions for
    /// photos deleted outside the app. Fetched in chunks so the identifier
    /// predicate stays a sane size for very large sets, at utility priority
    /// off the main actor.
    nonisolated func existingIdentifiers(among ids: Set<String>) async -> Set<String> {
        guard !ids.isEmpty else { return [] }
        return await Task.detached(priority: .utility) {
            let all = Array(ids)
            var found = Set<String>()
            found.reserveCapacity(all.count)
            var start = 0
            while start < all.count {
                let end = min(all.count, start + 500)
                let result = PHAsset.fetchAssets(
                    withLocalIdentifiers: Array(all[start..<end]),
                    options: nil
                )
                result.enumerateObjects { asset, _, _ in
                    found.insert(asset.localIdentifier)
                }
                start = end
            }
            return found
        }.value
    }

    /// Sums on-device file sizes for the given assets, through the one sizing
    /// path (`resourceSize(of:)`).
    nonisolated func totalSize(forIDs ids: Set<String>) async -> Int64 {
        guard !ids.isEmpty else { return 0 }
        return await Task.detached(priority: .utility) {
            let fetch = PHAsset.fetchAssets(
                withLocalIdentifiers: Array(ids),
                options: nil
            )
            var total: Int64 = 0
            fetch.enumerateObjects { asset, _, _ in
                total += Self.resourceSize(of: asset)
            }
            return total
        }.value
    }

    /// Measures on-device byte size per asset from `PHAssetResource` metadata
    /// (no download), returning a map keyed by `localIdentifier`. Callers pass
    /// only the assets they don't already have cached. Assets with multiple
    /// resources (RAW + JPEG, edits) sum them all, since they all reclaim
    /// space on delete.
    ///
    /// Runs on the generic executor (nonisolated async), not detached, so the
    /// caller's cancellation reaches it: it checks between chunks and throws
    /// `CancellationError`. `onProgress` reports `(measured, total)` after
    /// each chunk, from a background thread.
    nonisolated func byteSizes(
        for assets: [PhotoAsset],
        chunkSize: Int = 250,
        onProgress: @escaping @Sendable (Int, Int) -> Void = { _, _ in }
    ) async throws -> [String: Int64] {
        guard !assets.isEmpty else { return [:] }
        var result: [String: Int64] = [:]
        result.reserveCapacity(assets.count)
        var start = 0
        while start < assets.count {
            try Task.checkCancellation()
            let end = min(assets.count, start + max(1, chunkSize))
            for asset in assets[start..<end] {
                result[asset.id] = Self.resourceSize(of: asset.phAsset)
            }
            start = end
            onProgress(start, assets.count)
        }
        return result
    }

    /// True once `PHAssetResource` stops answering the undocumented `fileSize`
    /// key, in which case every size the app shows is an estimate and the UI
    /// says so. One property on one class, so it is all-or-nothing and is
    /// worth checking exactly once.
    ///
    /// ponytail: KVC on a private key is the only way PhotoKit offers to size
    /// thousands of assets without downloading their data, so the mechanism
    /// stays. If a public bulk-size API ever lands, this whole pair goes.
    nonisolated static let usesEstimatedSizes: Bool =
        !PHAssetResource.instancesRespond(to: Selector(("fileSize")))

    /// The one place a byte size is produced — Biggest files, the freed-space
    /// stats, and the duplicate index all come through here.
    ///
    /// Reads `PHAssetResource.fileSize` via KVC. `value(forKey:)` on an
    /// unknown key raises an ObjC exception Swift cannot catch, so the read is
    /// gated on `usesEstimatedSizes` rather than attempted and recovered from.
    /// A renamed key, or a resource list that sizes to nothing, falls back to
    /// an estimate instead of 0 — which used to mean the UI reported
    /// "Freed 0 bytes" and Biggest files sorted arbitrarily. Assets with
    /// several resources (RAW + JPEG, edits) sum them all, since they all
    /// reclaim space on delete.
    nonisolated static func resourceSize(of asset: PHAsset) -> Int64 {
        guard !usesEstimatedSizes else { return estimatedSize(of: asset) }
        var total: Int64 = 0
        for resource in PHAssetResource.assetResources(for: asset) {
            if let size = resource.value(forKey: "fileSize") as? Int64 {
                total += size
            } else if let size = resource.value(forKey: "fileSize") as? NSNumber {
                total += size.int64Value
            }
        }
        return total > 0 ? total : estimatedSize(of: asset)
    }

    /// Order-of-magnitude fallback from metadata every asset carries. Never
    /// shown as exact; see `usesEstimatedSizes`.
    nonisolated static func estimatedSize(of asset: PHAsset) -> Int64 {
        estimatedSize(pixels: Int64(asset.pixelWidth) * Int64(asset.pixelHeight),
                      seconds: asset.mediaType == .video ? asset.duration : 0)
    }

    /// The arithmetic on its own, so it can be asserted without a library:
    /// HEIC and JPEG land near a quarter byte per pixel, and phone video near
    /// 2 MB per second, whichever is larger. Wrong in detail, right in
    /// ranking — enough to keep Biggest files useful — and never zero, since
    /// zero is what made the UI claim "Freed 0 bytes".
    nonisolated static func estimatedSize(pixels: Int64, seconds: Double) -> Int64 {
        max(Int64(seconds * 2_000_000), pixels / 4, 1)
    }

    /// Lightweight summary of a user album — enough for a list row without
    /// forcing the caller to touch PhotoKit directly. Holds the collection
    /// itself so we can build a DeckSource without re-resolving.
    struct AlbumSummary: Identifiable {
        let id: String
        let title: String
        let count: Int
        let cover: PhotoAsset?
        let collection: PHAssetCollection
    }

    /// Fetches every user-created album that has at least one image asset,
    /// sorted alphabetically. Videos are excluded from the count so it
    /// matches what the user will actually see in the swipe deck.
    nonisolated func fetchUserAlbums() async -> [AlbumSummary] {
        await Task.detached(priority: .userInitiated) {
            let albumOptions = PHFetchOptions()
            albumOptions.sortDescriptors = [
                NSSortDescriptor(key: "localizedTitle", ascending: true)
            ]
            let collections = PHAssetCollection.fetchAssetCollections(
                with: .album,
                subtype: .any,
                options: albumOptions
            )

            let assetOptions = PHFetchOptions()
            assetOptions.predicate = NSPredicate(
                format: "mediaType = %d",
                PHAssetMediaType.image.rawValue
            )
            assetOptions.sortDescriptors = [
                NSSortDescriptor(key: "creationDate", ascending: false)
            ]

            var summaries: [AlbumSummary] = []
            collections.enumerateObjects { collection, _, _ in
                let assets = PHAsset.fetchAssets(in: collection, options: assetOptions)
                guard assets.count > 0 else { return }
                let title = collection.localizedTitle ?? "Untitled"
                let cover = assets.firstObject.map(PhotoAsset.init(phAsset:))
                summaries.append(AlbumSummary(
                    id: collection.localIdentifier,
                    title: title,
                    count: assets.count,
                    cover: cover,
                    collection: collection
                ))
            }
            return summaries
        }.value
    }

    /// Sets or clears the Photos favorite flag. Unlike deletion this needs no
    /// system confirmation, so it completes silently and quickly. The change
    /// is noted with the tracker first so our own edit doesn't bump
    /// `libraryVersion` and refetch every deck. Returns whether it applied.
    @discardableResult
    func setFavorite(id: String, _ favorite: Bool) async -> Bool {
        let fetch = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil)
        guard let asset = fetch.firstObject else { return false }
        guard asset.isFavorite != favorite else { return true }
        assetTracker.noteSelfEdit(id)
        return await withCheckedContinuation { continuation in
            PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest(for: asset).isFavorite = favorite
            } completionHandler: { success, _ in
                continuation.resume(returning: success)
            }
        }
    }

    /// Adds the asset to a user album (swipe-up in album mode). No system
    /// confirmation is needed. Returns false if the album is gone or can't
    /// take content. A no-op (true) when the photo is already in it.
    @discardableResult
    func addToAlbum(id: String, albumID: String) async -> Bool {
        guard let (asset, collection) = Self.resolve(assetID: id, albumID: albumID) else { return false }
        guard !Self.album(collection, contains: asset) else { return true }
        assetTracker.noteSelfEdit(id)
        return await withCheckedContinuation { continuation in
            PHPhotoLibrary.shared().performChanges {
                PHAssetCollectionChangeRequest(for: collection)?.addAssets([asset] as NSArray)
            } completionHandler: { success, _ in
                continuation.resume(returning: success)
            }
        }
    }

    /// Reverts `addToAlbum` on Undo.
    @discardableResult
    func removeFromAlbum(id: String, albumID: String) async -> Bool {
        guard let (asset, collection) = Self.resolve(assetID: id, albumID: albumID) else { return false }
        assetTracker.noteSelfEdit(id)
        return await withCheckedContinuation { continuation in
            PHPhotoLibrary.shared().performChanges {
                PHAssetCollectionChangeRequest(for: collection)?.removeAssets([asset] as NSArray)
            } completionHandler: { success, _ in
                continuation.resume(returning: success)
            }
        }
    }

    /// Whether the album still exists and accepts content — used by the
    /// Settings picker to validate a remembered choice.
    nonisolated func albumAcceptsContent(id albumID: String) -> Bool {
        let collections = PHAssetCollection.fetchAssetCollections(
            withLocalIdentifiers: [albumID], options: nil)
        guard let collection = collections.firstObject else { return false }
        return collection.canPerform(.addContent)
    }

    nonisolated private static func resolve(assetID: String, albumID: String) -> (PHAsset, PHAssetCollection)? {
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [assetID], options: nil).firstObject,
              let collection = PHAssetCollection.fetchAssetCollections(
                withLocalIdentifiers: [albumID], options: nil).firstObject,
              collection.canPerform(.addContent)
        else { return nil }
        return (asset, collection)
    }

    nonisolated private static func album(_ collection: PHAssetCollection, contains asset: PHAsset) -> Bool {
        let options = PHFetchOptions()
        options.predicate = NSPredicate(format: "localIdentifier == %@", asset.localIdentifier)
        options.fetchLimit = 1
        return PHAsset.fetchAssets(in: collection, options: options).count > 0
    }

    /// Every user album that can take content, including empty ones, for the
    /// swipe-up album picker. Sorted alphabetically.
    nonisolated func fetchWritableAlbums() async -> [AlbumSummary] {
        await Task.detached(priority: .userInitiated) {
            let albumOptions = PHFetchOptions()
            albumOptions.sortDescriptors = [NSSortDescriptor(key: "localizedTitle", ascending: true)]
            let collections = PHAssetCollection.fetchAssetCollections(
                with: .album, subtype: .albumRegular, options: albumOptions)
            let coverOptions = PHFetchOptions()
            coverOptions.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
            coverOptions.fetchLimit = 1
            var summaries: [AlbumSummary] = []
            collections.enumerateObjects { collection, _, _ in
                guard collection.canPerform(.addContent) else { return }
                let cover = PHAsset.fetchAssets(in: collection, options: coverOptions).firstObject
                summaries.append(AlbumSummary(
                    id: collection.localIdentifier,
                    title: collection.localizedTitle ?? "Untitled",
                    count: collection.estimatedAssetCount,
                    cover: cover.map(PhotoAsset.init(phAsset:)),
                    collection: collection
                ))
            }
            return summaries
        }.value
    }

    /// Deletes the supplied assets via a single batched PhotoKit request. iOS
    /// always shows a system confirmation dialog — there's no silent path.
    /// Returns `true` only when the user confirmed and the delete succeeded.
    nonisolated func deleteAssets(ids: Set<String>) async -> Bool {
        guard !ids.isEmpty else { return false }
        let fetchResult = PHAsset.fetchAssets(
            withLocalIdentifiers: Array(ids),
            options: nil
        )
        guard fetchResult.count > 0 else { return false }

        var assets: [PHAsset] = []
        assets.reserveCapacity(fetchResult.count)
        fetchResult.enumerateObjects { asset, _, _ in
            assets.append(asset)
        }

        return await withCheckedContinuation { continuation in
            PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.deleteAssets(assets as NSArray)
            } completionHandler: { success, _ in
                continuation.resume(returning: success)
            }
        }
    }
}
