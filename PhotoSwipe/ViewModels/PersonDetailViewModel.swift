import Foundation
import SwiftUI

/// Backs the person-detail screen: resolves the cluster's photos, groups them
/// by calendar day for display, and performs cluster management (rename / hide /
/// merge).
@MainActor
final class PersonDetailViewModel: ObservableObject {

    struct DateGroup: Identifiable {
        let date: Date          // calendar start-of-day — used for sorting
        let dateLabel: String   // formatted for display, e.g. "3 September 2026"
        let assets: [PhotoAsset]
        /// The day's photo IDs newest-first, and each ID's position in that
        /// list. Both deck entry points on the grid derive from these, so a
        /// cell never sorts the group while the grid is being built.
        let newestFirstIDs: [String]
        let positionByID: [String: Int]
        var id: String { dateLabel }
    }

    @Published private(set) var assets: [PhotoAsset] = []
    /// Pre-sorted date groups — updated once on load and whenever the sort
    /// direction flips, avoiding repeated sorting during view renders.
    @Published private(set) var groupedByDate: [DateGroup] = []
    /// All photo IDs in the current sort order — used by the "Clean all"
    /// entry. Recomputed with the groups, not on every body pass.
    @Published private(set) var allSortedIDs: [String] = []
    @Published private(set) var isLoading = true
    @Published var name: String?
    /// Newest-first by default; toggled by the sort button in the toolbar.
    @Published var sortAscending = false {
        didSet { guard oldValue != sortAscending else { return }; recomputeGroups() }
    }

    let personID: String
    let photoIDs: [String]
    /// The unsorted bucket rather than a person: the screen then offers only
    /// the photo selection, since there is nothing to name, hide or merge.
    let isUnsorted: Bool
    private var cachedCandidates: [PersonCluster]?

    private let dateFormatter: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "d MMMM yyyy"; return f
    }()

    init(cluster: PersonCluster) {
        self.personID = cluster.personID
        self.photoIDs = cluster.photoIDs
        self.name = cluster.name
        self.isUnsorted = cluster.isUnsorted
    }

    // MARK: - Navigation helpers

    /// All of `group`'s photos newest→oldest — tapping a date header swipes only
    /// that day's photos from the newest one down to the oldest.
    func idsForDay(_ group: DateGroup) -> [String] {
        group.newestFirstIDs
    }

    /// From `asset` backward through the rest of that day — tapping a photo
    /// starts the deck at that photo and goes older within the same day only.
    func idsFrom(asset: PhotoAsset, backwardIn group: DateGroup) -> [String] {
        guard let idx = group.positionByID[asset.id] else { return group.newestFirstIDs }
        return Array(group.newestFirstIDs[idx...])
    }

    // MARK: - Loading

    func load(using service: PhotoLibraryService) async {
        assets = await service.fetchAssets(withIDs: Set(photoIDs))
        recomputeGroups()
        isLoading = false
    }

    // MARK: - Cluster management

    func rename(to newName: String?) async {
        let store = await FaceStore.shared()
        try? await store.rename(personID: personID, to: newName)
        let trimmed = newName?.trimmingCharacters(in: .whitespacesAndNewlines)
        name = (trimmed?.isEmpty ?? true) ? nil : trimmed
    }

    func hidePerson() async {
        let store = await FaceStore.shared()
        try? await store.setHidden(personID: personID, true)
    }

    /// Photos this person and `other` both appear in, oldest first. The
    /// current person's assets are already resolved in chronological order,
    /// so no second PhotoKit fetch is needed to establish the grid order.
    func photoIDs(sharedWith other: PersonCluster) -> [String] {
        let otherIDs = Set(other.photoIDs)
        return assets.lazy.filter { otherIDs.contains($0.id) }.map(\.id)
    }

    func mergeCandidates() async throws -> [PersonCluster] {
        try await allCandidates()
    }

    /// Only people who share at least one asset with the current person. The
    /// work is set membership over stored identifiers—no scan, embedding, or
    /// image load—and candidates with more shared photos appear first.
    func alsoWithCandidates() async throws -> [PersonCluster] {
        let ownIDs = Set(photoIDs)
        return try await allCandidates()
            .compactMap { candidate -> (PersonCluster, Int)? in
                let sharedCount = candidate.photoIDs.count { ownIDs.contains($0) }
                return sharedCount > 0 ? (candidate, sharedCount) : nil
            }
            .sorted {
                ($0.1, $0.0.photoCount, $0.0.personID)
                    > ($1.1, $1.0.photoCount, $1.0.personID)
            }
            .map(\.0)
    }

    func merge(into destID: String) async {
        let store = await FaceStore.shared()
        try? await store.merge(personID, into: destID)
    }

    /// Moves the chosen photos to another person (nil = a new one). Every face
    /// this person has in those photos goes, so the photos leave this screen —
    /// dropping them here instead of re-reading the cluster keeps the grid
    /// where the user left it. An empty grid means the person is gone.
    func move(assetIDs: Set<String>, into destination: String?) async {
        let store = await FaceStore.shared()
        _ = try? await store.move(personID: personID, assetIDs: assetIDs,
                                  into: destination, at: Date())
        assets.removeAll { assetIDs.contains($0.id) }
        cachedCandidates = nil
        recomputeGroups()
    }

    // MARK: - Private

    private func allCandidates() async throws -> [PersonCluster] {
        if let cachedCandidates { return cachedCandidates }
        let store = await FaceStore.shared()
        let candidates = try await store.clusters().filter {
            $0.personID != personID && !$0.isHidden
        }
        cachedCandidates = candidates
        return candidates
    }

    private func recomputeGroups() {
        let cal = Calendar.current
        let grouped = Dictionary(grouping: assets) { asset -> Date in
            cal.startOfDay(for: asset.creationDate ?? .distantPast)
        }
        groupedByDate = grouped
            .sorted { sortAscending ? $0.key < $1.key : $0.key > $1.key }
            .map { dayStart, dayAssets in
                // Newest-first is the deck order for both per-day entry
                // points; the displayed order follows the sort toggle.
                let newestFirst = dayAssets.sorted {
                    ($0.creationDate ?? .distantPast) > ($1.creationDate ?? .distantPast)
                }
                let displayed = sortAscending ? Array(newestFirst.reversed()) : newestFirst
                let ids = newestFirst.map(\.id)
                return DateGroup(date: dayStart,
                                 dateLabel: dateFormatter.string(from: dayStart),
                                 assets: displayed,
                                 newestFirstIDs: ids,
                                 positionByID: Dictionary(ids.enumerated().map { ($1, $0) },
                                                          uniquingKeysWith: { first, _ in first }))
            }
        allSortedIDs = groupedByDate.flatMap { $0.assets.map(\.id) }
    }
}
