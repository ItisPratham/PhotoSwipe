import SwiftUI
#if DEBUG
import Vision
#endif

/// A person's detail screen. Photos are grouped by calendar day (newest-first
/// by default). Each date section has a swipe-this-day button. The "Clean all"
/// entry at the top launches the full swipe deck for the person. Tapping the
/// navigation title renames the person inline.
struct PersonDetailView: View {
    let service: PhotoLibraryService
    /// Observed so the kept / marked badges update after a deck session.
    @ObservedObject var store: ReviewStore
    /// Not observed: only handed to the "Also with…" deck.
    let stats: StatsStore
    let sizes: SizeStore
    @StateObject private var viewModel: PersonDetailViewModel
    @Environment(\.dismiss) private var dismiss

    @State private var showRename = false
    @State private var draftName = ""
    @State private var mergePicker: PersonCandidateList?
    @State private var movePicker: PersonCandidateList?
    @State private var alsoWithPicker: PersonCandidateList?
    /// Selection mode: the same grid, with the photos to move ticked.
    @State private var isSelecting = false
    @State private var selection: Set<String> = []
    @State private var isLoadingCandidates = false
    @State private var candidateErrorMessage: String?
    @State private var showCandidateError = false
    /// The person picked in the "Also with…" sheet. The grid is pushed from
    /// the sheet's onDismiss, not from inside it: pushing while the sheet is
    /// still animating away can leave the destination blank.
    @State private var alsoWithPick: PersonCluster?
    @State private var alsoWithRoute: AppRoute?
    #if DEBUG
    @State private var showAlignedCrops = false
    #endif

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 2), count: 3)

    init(cluster: PersonCluster, service: PhotoLibraryService, store: ReviewStore,
         stats: StatsStore, sizes: SizeStore) {
        self.service = service
        self.store = store
        self.stats = stats
        self.sizes = sizes
        _viewModel = StateObject(wrappedValue: PersonDetailViewModel(cluster: cluster))
    }

    var body: some View {
        content
            .navigationBarTitleDisplayMode(.inline)
            // Thicker bar material, same reason as Browse.
            .toolbarBackground(.thickMaterial, for: .navigationBar)
            .toolbar { principalTitle; sortButton; optionsMenu }
            .task { await viewModel.load(using: service) }
            .alert("Name this person", isPresented: $showRename) {
                TextField("Name", text: $draftName)
                Button("Save") { Task { await viewModel.rename(to: draftName) } }
                Button("Cancel", role: .cancel) {}
            }
            .sheet(item: $mergePicker) { payload in
                MergePickerView(
                    title: "Merge into",
                    candidates: payload.candidates,
                    emptyTitle: "No other people",
                    emptyDescription: "There's no one else to merge into yet.",
                    service: service
                ) { dest in
                    mergePicker = nil
                    Task { await viewModel.merge(into: dest.personID); dismiss() }
                }
            }
            .sheet(item: $movePicker) { payload in
                MergePickerView(
                    title: "Move to",
                    candidates: payload.candidates,
                    emptyTitle: "No other people",
                    emptyDescription: "There's no one else to move these photos to yet.",
                    service: service
                ) { dest in
                    movePicker = nil
                    move(into: dest.personID)
                }
            }
            .safeAreaInset(edge: .bottom) {
                if isSelecting { selectionBar }
            }
            .sheet(item: $alsoWithPicker, onDismiss: {
                guard let other = alsoWithPick else { return }
                alsoWithPick = nil
                let shared = viewModel.photoIDs(sharedWith: other)
                alsoWithRoute = .collection(.shared(with: other.displayName, ids: shared))
            }) { payload in
                MergePickerView(
                    title: "Also with",
                    candidates: payload.candidates,
                    emptyTitle: "No shared people",
                    emptyDescription: "This person doesn't appear in photos with anyone else.",
                    service: service
                ) { other in
                    alsoWithPick = other
                    alsoWithPicker = nil
                }
            }
            .navigationDestination(item: $alsoWithRoute) { route in
                switch route {
                case .collection(let collection):
                    PhotoCollectionView(
                        collection: collection,
                        service: service,
                        store: store,
                        sizes: sizes
                    )
                case .swipe(let source):
                    SwipeView(service: service, store: store, stats: stats, sizes: sizes, source: source)
                default:
                    EmptyView()
                }
            }
            .alert("Couldn't load people", isPresented: $showCandidateError) {
            } message: {
                Text(candidateErrorMessage ?? "Please try again.")
            }
            #if DEBUG
            .sheet(isPresented: $showAlignedCrops) {
                AlignedCropsView(personID: viewModel.personID,
                                 photoIDs: viewModel.photoIDs,
                                 service: service)
            }
            #endif
    }

    // MARK: - Body

    @ViewBuilder
    private var content: some View {
        if viewModel.isLoading {
            ProgressView()
                .controlSize(.large)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                ScrollBarInstaller().frame(height: 0)
                VStack(spacing: 0) {
                    cleanAllRow
                    dateGrid
                }
            }
        }
    }

    // MARK: - Subviews

    private var cleanAllRow: some View {
        NavigationLink(value: AppRoute.swipe(.person(viewModel.allSortedIDs))) {
            BrowseEntryRow(title: "Clean these photos",
                           subtitle: "Swipe through \(viewModel.assets.count) photos",
                           systemImage: "hand.tap.fill")
        }
        .buttonStyle(.plain)
        .padding(.horizontal, Theme.Spacing.screenMargin)
        .padding(.vertical, 12)
        .disabled(viewModel.assets.isEmpty)
    }

    private var dateGrid: some View {
        LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
            ForEach(viewModel.groupedByDate) { group in
                Section {
                    LazyVGrid(columns: columns, spacing: 2) {
                        ForEach(group.assets) { asset in
                            if isSelecting {
                                Button {
                                    if selection.contains(asset.id) {
                                        selection.remove(asset.id)
                                    } else {
                                        selection.insert(asset.id)
                                    }
                                } label: {
                                    cell(asset)
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel(asset.formattedDate)
                                .accessibilityValue(selection.contains(asset.id)
                                                    ? "Selected" : "Not selected")
                            } else {
                                NavigationLink(value: AppRoute.swipe(.person(
                                    viewModel.idsFrom(asset: asset, backwardIn: group)
                                ))) {
                                    cell(asset)
                                }
                                .buttonStyle(.plain)
                                .contextMenu {
                                    NavigationLink(value: AppRoute.swipe(.person(
                                        viewModel.idsFrom(asset: asset, backwardIn: group)
                                    ))) {
                                        Label("Swipe from here", systemImage: "play.circle")
                                    }
                                } preview: {
                                    ThumbnailPreview(asset: asset, service: service)
                                }
                            }
                        }
                    }
                } header: {
                    dateSectionHeader(group)
                }
            }
        }
    }

    /// One photo in the grid, with a tick and a dimmed backdrop while the user
    /// is choosing photos to move (the same marking the delete review uses).
    private func cell(_ asset: PhotoAsset) -> some View {
        let isSelected = selection.contains(asset.id)
        return Thumbnail(asset: asset,
                         service: service,
                         decision: store.decision(for: asset.id))
            .aspectRatio(1, contentMode: .fill)
            .clipped()
            .overlay {
                if isSelecting && !isSelected { Color.black.opacity(0.45) }
            }
            .overlay(alignment: .topTrailing) {
                if isSelecting {
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .font(.title3)
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(.white, isSelected ? Color.accentColor : .white.opacity(0.35))
                        .shadow(color: .black.opacity(0.35), radius: 2, y: 1)
                        .padding(6)
                }
            }
    }

    /// Bottom bar for selection mode. The destinations sit in a menu so the
    /// bar stays one line at every Dynamic Type size.
    private var selectionBar: some View {
        HStack {
            Button("Cancel") { isSelecting = false; selection = [] }
            Spacer()
            Text("\(selection.count) selected")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .monospacedDigit()
            Spacer()
            Menu {
                Button {
                    move(into: nil)
                } label: {
                    Label("Move to new person", systemImage: "person.crop.circle.badge.plus")
                }
                Button {
                    loadMoveCandidates()
                } label: {
                    Label("Move to…", systemImage: "person.2")
                }
            } label: {
                Text("Move").bold()
            }
            .disabled(selection.isEmpty || isLoadingCandidates)
        }
        .padding(.horizontal, Theme.Spacing.screenMargin)
        .padding(.vertical, 12)
        .background(.bar)
    }

    /// Runs the move, then leaves selection mode. The person is gone once its
    /// last photo has moved, so the screen goes with it.
    private func move(into destination: String?) {
        let moving = selection
        isSelecting = false
        selection = []
        Task {
            await viewModel.move(assetIDs: moving, into: destination)
            if viewModel.assets.isEmpty { dismiss() }
        }
    }

    // Tapping the date header swipes only that day's photos, newest → oldest.
    private func dateSectionHeader(_ group: PersonDetailViewModel.DateGroup) -> some View {
        NavigationLink(value: AppRoute.swipe(.person(viewModel.idsForDay(group)))) {
            HStack {
                Text(group.dateLabel)
                    .font(.subheadline.bold())
                    .foregroundStyle(.primary)
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, Theme.Spacing.screenMargin)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity)
            .background(.background)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: - Toolbar

    @ToolbarContentBuilder
    private var principalTitle: some ToolbarContent {
        ToolbarItem(placement: .principal) {
            // The unsorted bucket has no name to type on it.
            if viewModel.isUnsorted {
                Text("Unsorted faces").font(.headline)
            } else {
                Button {
                    draftName = viewModel.name ?? ""
                    showRename = true
                } label: {
                    Text(viewModel.name ?? "Unnamed")
                        .font(.headline)
                        .foregroundStyle(.primary)
                }
            }
        }
    }

    @ToolbarContentBuilder
    private var sortButton: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            Button {
                viewModel.sortAscending.toggle()
            } label: {
                Image(systemName: viewModel.sortAscending ? "arrow.up" : "arrow.down")
                    .accessibilityLabel(viewModel.sortAscending ? "Oldest first" : "Newest first")
            }
        }
    }

    @ToolbarContentBuilder
    private var optionsMenu: some ToolbarContent {
        ToolbarItem(placement: .topBarTrailing) {
            Menu {
                Button {
                    selection = []
                    isSelecting = true
                } label: {
                    Label("Select photos", systemImage: "checkmark.circle")
                }
                if !viewModel.isUnsorted {
                    Button {
                        loadMergeCandidates()
                    } label: {
                        Label("Merge into…", systemImage: "arrow.triangle.merge")
                    }
                    Button {
                        loadAlsoWithCandidates()
                    } label: {
                        Label("Also with…", systemImage: "person.2")
                    }
                    Button(role: .destructive) {
                        Task { await viewModel.hidePerson(); dismiss() }
                    } label: {
                        Label("Hide person", systemImage: "eye.slash")
                    }
                }
                #if DEBUG
                Button {
                    showAlignedCrops = true
                } label: {
                    Label("Aligned crops", systemImage: "square.grid.3x3")
                }
                #endif
            } label: {
                Label("Person options", systemImage: "ellipsis.circle")
                    .labelStyle(.iconOnly)
            }
            .disabled(isLoadingCandidates)
        }
    }

    private func loadMergeCandidates() {
        guard !isLoadingCandidates else { return }
        isLoadingCandidates = true
        Task {
            defer { isLoadingCandidates = false }
            do {
                mergePicker = PersonCandidateList(candidates: try await viewModel.mergeCandidates())
            } catch {
                candidateErrorMessage = "The saved people couldn't be read. Please try again."
                showCandidateError = true
            }
        }
    }

    private func loadMoveCandidates() {
        guard !isLoadingCandidates else { return }
        isLoadingCandidates = true
        Task {
            defer { isLoadingCandidates = false }
            do {
                movePicker = PersonCandidateList(candidates: try await viewModel.mergeCandidates())
            } catch {
                candidateErrorMessage = "The saved people couldn't be read. Please try again."
                showCandidateError = true
            }
        }
    }

    private func loadAlsoWithCandidates() {
        guard !isLoadingCandidates else { return }
        isLoadingCandidates = true
        Task {
            defer { isLoadingCandidates = false }
            do {
                alsoWithPicker = PersonCandidateList(candidates: try await viewModel.alsoWithCandidates())
            } catch {
                candidateErrorMessage = "The saved people couldn't be read. Please try again."
                showCandidateError = true
            }
        }
    }
}

// MARK: - Merge picker

private struct MergePickerView: View {
    let title: String
    let candidates: [PersonCluster]
    let emptyTitle: String
    let emptyDescription: String
    let service: PhotoLibraryService
    let onPick: (PersonCluster) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Group {
                if candidates.isEmpty {
                    ContentUnavailableView(emptyTitle,
                                          systemImage: "person.2.slash",
                                          description: Text(emptyDescription))
                } else {
                    List(candidates) { cluster in
                        Button { onPick(cluster) } label: {
                            MergeRow(cluster: cluster, service: service)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
    }
}

/// One person in the merge / "Also with…" pickers: the face-cropped cover
/// (same as the People grid, so a person is recognisable) with name and
/// count. Long-press previews the full cover photo.
private struct MergeRow: View {
    let cluster: PersonCluster
    let service: PhotoLibraryService

    var body: some View {
        HStack(spacing: 12) {
            PersonCoverView(cluster: cluster, service: service)
                .frame(width: 44, height: 44)
                .clipShape(Circle())
                .contentShape(.contextMenuPreview, Circle())
                .contextMenu {
                    Text(cluster.displayName)
                } preview: {
                    PersonCoverPreview(cluster: cluster, service: service)
                }

            VStack(alignment: .leading, spacing: 2) {
                Text(cluster.displayName)
                Text("\(cluster.photoCount) photos")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
        }
    }
}

#if DEBUG
// MARK: - DEBUG aligned crops (fix-59)

/// The 112×112 crops the embedder is actually fed for this person, so a bad
/// warp can be caught by eye instead of inferred from cluster numbers. Same
/// landmarks and same transform as the embedding path, via
/// `FaceAligner.debugAlignedCGImage`; the green rings mark where the ArcFace
/// template puts the two eyes, the nose tip and the two mouth corners, so on a
/// correct crop each ring sits on that feature. Nothing is stored and nothing
/// here compiles into Release.
private struct AlignedCropsView: View {
    let personID: String
    let photoIDs: [String]
    let service: PhotoLibraryService
    @Environment(\.dismiss) private var dismiss

    /// ponytail: the first 24 of the person's photos, one working-image decode
    /// and one Vision landmark pass each, off the main actor, nothing cached.
    /// Raise it if 24 crops are not enough to judge the alignment.
    private static let photoLimit = 24
    /// Detection and alignment both happen at `FaceIndexService`'s working
    /// size, which is private to it. Same number here so the crop matches the
    /// one that was embedded.
    private static let workingImageSide: CGFloat = 1024
    /// How far a detected box may sit from a stored one and still count as the
    /// same face, in normalised image units. Keeps a group photo from showing
    /// everyone else's crops.
    private static let matchTolerance: CGFloat = 0.05

    @State private var crops: [AlignedCrop] = []
    @State private var isLoading = true

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 8), count: 3)

    var body: some View {
        NavigationStack {
            Group {
                if isLoading {
                    ProgressView()
                        .controlSize(.large)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if crops.isEmpty {
                    ContentUnavailableView(
                        "No crops",
                        systemImage: "face.dashed",
                        description: Text("Vision found no landmarks in this person's photos.")
                    )
                } else {
                    ScrollView {
                        LazyVGrid(columns: columns, spacing: 12) {
                            ForEach(crops) { crop in cell(crop) }
                        }
                        .padding(Theme.Spacing.screenMargin)
                    }
                }
            }
            .navigationTitle("Aligned crops")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .task { await load() }
    }

    private func cell(_ crop: AlignedCrop) -> some View {
        VStack(spacing: 4) {
            Image(decorative: crop.image, scale: 1)
                .resizable()
                .aspectRatio(1, contentMode: .fit)
                .overlay {
                    GeometryReader { geometry in
                        let scale = geometry.size.width / CGFloat(FaceEmbedder.inputSide)
                        ForEach(Array(FaceAligner.debugTemplatePoints.enumerated()), id: \.offset) {
                            _, point in
                            Circle()
                                .strokeBorder(.green, lineWidth: 1)
                                .frame(width: 8, height: 8)
                                .position(x: point.x * scale, y: point.y * scale)
                        }
                    }
                }
            Text(crop.caption)
                .font(.caption2.monospaced())
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - Loading

    private func load() async {
        let store = await FaceStore.shared()
        // Including the unsorted bucket: its faces are the side-on ones, which
        // are exactly the crops worth looking at.
        let mine = ((try? await store.clusteredFaces(includingUnsorted: true)) ?? [])
            .filter { $0.personID == personID }
        var stored: [String: [(box: CGRect, quality: Float)]] = [:]
        for face in mine {
            stored[face.localIdentifier, default: []].append((face.boundingBox, face.quality))
        }
        let assets = await service.fetchAssets(withIDs: Set(photoIDs.prefix(Self.photoLimit)))
        crops = await Task.detached(priority: .userInitiated) {
            await Self.render(assets: assets, stored: stored)
        }.value
        isLoading = false
    }

    private static func render(assets: [PhotoAsset],
                               stored: [String: [(box: CGRect, quality: Float)]])
    async -> [AlignedCrop] {
        var out: [AlignedCrop] = []
        for asset in assets {
            guard let faces = stored[asset.id], !faces.isEmpty,
                  let image = await PhotoKitImages.workingImage(
                      for: asset.phAsset, side: workingImageSide, resizeMode: .exact)
            else { continue }
            let imageSize = CGSize(width: image.width, height: image.height)
            let request = VNDetectFaceLandmarksRequest()
            let handler = VNImageRequestHandler(cgImage: image, options: [:])
            guard (try? handler.perform([request])) != nil else { continue }

            for observation in request.results ?? [] {
                let centre = CGPoint(x: observation.boundingBox.midX,
                                     y: observation.boundingBox.midY)
                guard let match = faces.min(by: {
                    distance($0.box, centre) < distance($1.box, centre)
                }), distance(match.box, centre) < matchTolerance,
                      let crop = FaceAligner.debugAlignedCGImage(
                          cgImage: image, imageSize: imageSize, observation: observation)
                else { continue }
                out.append(AlignedCrop(id: "\(asset.id)#\(out.count)",
                                       image: crop,
                                       caption: caption(quality: match.quality,
                                                        observation: observation)))
            }
        }
        return out
    }

    private static func distance(_ box: CGRect, _ point: CGPoint) -> CGFloat {
        hypot(box.midX - point.x, box.midY - point.y)
    }

    /// Capture quality as stored, then roll and yaw in degrees where Vision
    /// reported them. A crop whose eyes are not level at a roll near zero is
    /// the warp being wrong, not the pose.
    private static func caption(quality: Float, observation: VNFaceObservation) -> String {
        func degrees(_ value: NSNumber?) -> String {
            guard let value else { return "--" }
            return String(format: "%.0f", value.doubleValue * 180 / .pi)
        }
        return String(format: "q%.2f r%@ y%@", quality,
                      degrees(observation.roll), degrees(observation.yaw))
    }

    private struct AlignedCrop: Identifiable, @unchecked Sendable {
        let id: String
        let image: CGImage
        let caption: String
    }
}
#endif
