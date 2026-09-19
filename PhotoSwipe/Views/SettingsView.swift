import SwiftUI

/// The settings gear, presented as a sheet from every tab's toolbar. Hosts the
/// utilities that used to live in Browse's overflow menu: the activity log, a
/// tutorial replay, support contact, and the destructive review-history reset.
struct SettingsView: View {
    let service: PhotoLibraryService
    @ObservedObject var store: ReviewStore
    @ObservedObject var stats: StatsStore
    /// Plain references, not observed: this sheet reads nothing from them, it
    /// only tells them their stored data is gone.
    let people: PeopleViewModel
    let search: SearchViewModel
    let categories: CategoriesViewModel

    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL

    @State private var showTutorial = false
    @State private var showStats = false
    @State private var showResetConfirm = false
    @State private var showDeletePeopleConfirm = false
    @State private var showDeleteSearchConfirm = false
    @State private var searchModelStatus = "Not installed"

    @AppStorage(SwipeUpAction.kindKey) private var swipeUpKind = "favorite"
    @AppStorage(SwipeUpAction.albumIDKey) private var swipeUpAlbumID = ""
    @AppStorage(SwipeUpAction.albumTitleKey) private var swipeUpAlbumTitle = ""

    var body: some View {
        NavigationStack {
            List {
                Section("Search") {
                    LabeledContent("Model", value: searchModelStatus)
                }
                Section {
                    Button {
                        showStats = true
                    } label: {
                        Label("Activity", systemImage: "chart.bar")
                    }
                }

                Section {
                    Picker(selection: $swipeUpKind) {
                        Label("Favorite", systemImage: "heart.fill").tag("favorite")
                        Label("Add to album", systemImage: "rectangle.stack.badge.plus").tag("album")
                    } label: {
                        Label("Swipe up does", systemImage: "arrow.up")
                    }
                    if swipeUpKind == "album" {
                        NavigationLink {
                            SwipeUpAlbumPicker(service: service,
                                               selectedID: $swipeUpAlbumID,
                                               selectedTitle: $swipeUpAlbumTitle)
                        } label: {
                            LabeledContent("Album") {
                                Text(swipeUpAlbumTitle.isEmpty ? "Choose…" : swipeUpAlbumTitle)
                                    .foregroundStyle(swipeUpAlbumTitle.isEmpty ? .secondary : .primary)
                            }
                        }
                    }
                } footer: {
                    Text(swipeUpKind == "album" && swipeUpAlbumTitle.isEmpty
                         ? "Swiping up keeps the photo. Pick an album to also add it there; until then it favorites."
                         : "Swiping up keeps the photo and \(swipeUpKind == "album" ? "adds it to the album" : "marks it as a favorite in Photos"). Undo reverts both.")
                }

                Section {
                    Button {
                        showTutorial = true
                    } label: {
                        Label("Show tutorial", systemImage: "questionmark.circle")
                    }
                    Button(action: openSupport) {
                        Label("Contact support", systemImage: "envelope")
                    }
                }

                Section {
                    Button(role: .destructive) {
                        showResetConfirm = true
                    } label: {
                        Label("Reset review history", systemImage: "arrow.counterclockwise")
                    }
                    Button(role: .destructive) {
                        showDeletePeopleConfirm = true
                    } label: {
                        Label("Delete People data", systemImage: "person.2.slash")
                    }
                    Button(role: .destructive) {
                        showDeleteSearchConfirm = true
                    } label: {
                        Label("Delete Search data", systemImage: "magnifyingglass")
                    }
                } footer: {
                    Text("Each delete also switches that feature back off, so it asks before scanning again.")
                }

                Section {
                    NavigationLink {
                        AcknowledgementsView()
                    } label: {
                        Label("Acknowledgements", systemImage: "c.circle")
                    }
                }

            }
            .navigationTitle("Settings")
            .task {
                if let model = SearchModelSpec.installed(in: .main) {
                    searchModelStatus = model.family == .peCoreS16 ? "PE-Core-S16-384" : "Unavailable"
                }
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .sheet(isPresented: $showTutorial) {
                OnboardingView { showTutorial = false }
            }
            .sheet(isPresented: $showStats) {
                StatsView(stats: stats)
            }
            .alert("Reset review history?", isPresented: $showResetConfirm) {
                Button("Reset", role: .destructive, action: store.resetAll)
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Everything you've kept or marked comes back into the deck. This only clears Album Sweep's own tracking; your Photos library isn't touched.")
            }
            .alert("Delete People data?", isPresented: $showDeletePeopleConfirm) {
                Button("Delete", role: .destructive) { Task { await deletePeopleData() } }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Every face found on this phone goes, and so do the groups, the names you typed and the merges you made. People asks before scanning again. Your photos aren't touched.")
            }
            .alert("Delete Search data?", isPresented: $showDeleteSearchConfirm) {
                Button("Delete", role: .destructive) { Task { await deleteSearchData() } }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("The search index, the photo labels behind Categories, and your recent searches go. Search and Categories both ask before scanning again. Duplicates, your review history and your photos stay.")
            }
        }
    }

    private func openSupport() {
        guard let url = ContactLink.makeSupportURL() else { return }
        openURL(url)
    }

    /// The screens hear about this through their own view models rather than by
    /// re-reading the flag: a sheet dismissal does not re-run their `task`.
    private func deletePeopleData() async {
        people.forgetStoredData()
        search.forgetPeople()
        let store = await FaceStore.shared()
        await StoredAnalysis.deletePeople(in: store)
    }

    private func deleteSearchData() async {
        await StoredAnalysis.deleteSearch(in: IndexStore.shared)
        search.forgetStoredData()
        categories.forgetStoredData()
    }
}

/// What the two destructive rows above actually delete. Separate from the view
/// so the tests can run them against an in-memory store and a scratch defaults
/// suite.
///
/// Each one turns the opt-in flag off **before** emptying the store: the flag
/// is what every other entry point checks, so leaving it on would let a library
/// change start the scan again over a half-deleted index.
enum StoredAnalysis {
    static func deletePeople(in store: FaceStore, defaults: UserDefaults = .standard) async {
        defaults.set(false, forKey: FaceStore.scanEnabledKey)
        try? await store.deleteEverything()
    }

    static func deleteSearch(in store: IndexStore, defaults: UserDefaults = .standard) async {
        defaults.set(false, forKey: SearchViewModel.enabledKey)
        defaults.set(false, forKey: CategoriesViewModel.enabledKey)
        // Every pass that writes these columns runs under this permit, so
        // holding it is what stops one still unwinding from putting an
        // embedding back into the store this just emptied.
        try? await IndexScanCoordinator.shared.withPermit {
            try await store.deleteSearchAndLabelData()
        }
        await SearchIndex.shared.releaseMemory()
    }
}

/// Lists the user's writable albums so swipe-up can add to one. Picking a
/// row stores the album's id and title; the deck reads both.
private struct SwipeUpAlbumPicker: View {
    let service: PhotoLibraryService
    @Binding var selectedID: String
    @Binding var selectedTitle: String

    @State private var albums: [PhotoLibraryService.AlbumSummary] = []
    @State private var isLoading = true
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Group {
            if isLoading {
                ProgressView().controlSize(.large)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if albums.isEmpty {
                ContentUnavailableView("No albums",
                                       systemImage: "rectangle.stack",
                                       description: Text("Create an album in the Photos app first."))
            } else {
                List(albums) { album in
                    Button {
                        selectedID = album.id
                        selectedTitle = album.title
                        dismiss()
                    } label: {
                        HStack {
                            Text(album.title).foregroundStyle(.primary)
                            Spacer()
                            if album.id == selectedID {
                                Image(systemName: "checkmark").foregroundStyle(.tint)
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle("Swipe-up album")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            albums = await service.fetchWritableAlbums()
            isLoading = false
        }
    }
}

#Preview {
    SettingsView(service: PhotoLibraryService(), store: ReviewStore(), stats: StatsStore(),
                 people: PeopleViewModel(), search: SearchViewModel(),
                 categories: CategoriesViewModel())
}
