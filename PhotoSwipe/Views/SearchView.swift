import SwiftUI

struct SearchView: View {
    @ObservedObject var service: PhotoLibraryService
    @ObservedObject var store: ReviewStore
    @ObservedObject var viewModel: SearchViewModel

    @State private var prefetcher = GridPrefetcher(targetSize: Thumbnail.requestSize)
    @State private var inspectedAsset: PhotoAsset?
    private let columns = Array(repeating: GridItem(.flexible(), spacing: 4), count: 4)

    var body: some View {
        content
            .navigationTitle("Search")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: Binding(
                get: { viewModel.query },
                set: { viewModel.queryChanged($0, using: service) }
            ), placement: .navigationBarDrawer(displayMode: .always), prompt: "Describe a photo")
            .onSubmit(of: .search) { viewModel.submit(using: service) }
            .task {
                prefetcher.attach(service)
                viewModel.viewAppeared(using: service)
            }
            .onChange(of: service.libraryVersion) { _, _ in viewModel.libraryChanged(using: service) }
            .onChange(of: viewModel.assets) { _, assets in prefetcher.update(assets: assets) }
            .onDisappear {
                prefetcher.release()
                viewModel.viewDisappeared()
            }
            .fullScreenCover(item: $inspectedAsset) { asset in
                PhotoZoomView(asset: asset, service: service)
            }
    }

    @ViewBuilder
    private var content: some View {
        switch viewModel.phase {
        case .missingModel:
            ContentUnavailableView(
                "Search model unavailable",
                systemImage: "magnifyingglass",
                description: Text("Install both local PE-Core-S16-384 packages and their provenance file to enable search.")
            )
        case .consent:
            ContentUnavailableView {
                Label("Search your photos", systemImage: "magnifyingglass")
            } description: {
                Text("Album Sweep can create an on-device search index. Nothing leaves your device.")
            } actions: {
                Button("Index my library") { viewModel.startIndex(using: service) }
                    .buttonStyle(.borderedProminent)
            }
        case .indexing:
            VStack(spacing: 16) {
                ProgressView(value: viewModel.progress)
                Text(viewModel.total == 0 ? "Preparing search…" : "Indexing \(viewModel.processed) of \(viewModel.total)…")
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                Button("Cancel") { viewModel.cancel() }
            }
            .padding(40)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .failed:
            ContentUnavailableView {
                Label("Search index needs attention", systemImage: "exclamationmark.triangle")
            } description: {
                Text("Your existing results are safe. Try indexing again.")
            } actions: {
                Button("Retry") { viewModel.retry(using: service) }
                    .buttonStyle(.borderedProminent)
            }
        case .partial, .ready:
            results
        }
    }

    private var results: some View {
        ScrollView {
            ScrollBarInstaller().frame(height: 0)
            LazyVStack(alignment: .leading, spacing: 12) {
                indexStatus
                peoplePicker
                if viewModel.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    recentSearches
                } else if viewModel.assets.isEmpty {
                    if viewModel.isSearching {
                        VStack(spacing: 12) {
                            ProgressView().controlSize(.large)
                            Text("Searching…").foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.top, 40)
                    } else if viewModel.queryFailed {
                        ContentUnavailableView {
                            Label("Search didn't finish", systemImage: "exclamationmark.triangle")
                        } description: {
                            Text("Something went wrong running that query.")
                        } actions: {
                            Button("Try again") { viewModel.submit(using: service) }
                                .buttonStyle(.borderedProminent)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.top, 40)
                    } else {
                        ContentUnavailableView("No matches", systemImage: "magnifyingglass")
                            .frame(maxWidth: .infinity)
                            .padding(.top, 40)
                    }
                } else {
                    if viewModel.queryFailed {
                        HStack {
                            Label("Search failed. Showing previous results.", systemImage: "exclamationmark.triangle")
                            Spacer()
                            Button("Retry") { viewModel.submit(using: service) }
                        }
                        .font(.caption)
                        .padding(.horizontal, Theme.Spacing.screenMargin)
                    }
                    if !viewModel.results.isEmpty {
                        NavigationLink(value: AppRoute.swipe(.search(
                            query: viewModel.query,
                            ids: viewModel.results.map(\.assetID)
                        ))) {
                            BrowseEntryRow(
                                title: "Swipe these",
                                subtitle: "\(viewModel.results.count) ranked photos",
                                systemImage: "hand.tap.fill"
                            )
                        }
                        .buttonStyle(.plain)
                        .padding(.horizontal, Theme.Spacing.screenMargin)
                    }
                    // One grid in the merged order — Vision's label matches,
                    // then the model's — with a break between them only when
                    // there are both of them to separate.
                    let labelled = viewModel.assets.filter { viewModel.labelMatches[$0.id] != nil }
                    let modelled = viewModel.assets.filter { viewModel.labelMatches[$0.id] == nil }
                    if !labelled.isEmpty { grid(labelled, offset: 0) }
                    if !labelled.isEmpty, !modelled.isEmpty {
                        resultsDivider(labelCount: labelled.count, modelCount: modelled.count)
                    }
                    if !modelled.isEmpty { grid(modelled, offset: labelled.count) }
                }
            }
            .padding(.top, 12)
        }
    }

    /// `offset` keeps the prefetcher's cell indices continuous across the two
    /// sections, which is what it counts.
    private func grid(_ assets: [PhotoAsset], offset: Int) -> some View {
        LazyVGrid(columns: columns, spacing: 4) {
            ForEach(Array(assets.enumerated()), id: \.element.id) { index, asset in
                Button { inspectedAsset = asset } label: {
                    Thumbnail(asset: asset, service: service, decision: store.decision(for: asset.id))
                        .overlay(alignment: .bottomLeading) { debugScore(for: asset) }
                }
                .buttonStyle(.plain)
                .onAppear { prefetcher.cellAppeared(offset + index) }
                .onDisappear { prefetcher.cellDisappeared(offset + index) }
            }
        }
        .padding(.horizontal, 12)
    }

    /// The quiet break between the two halves of the merged order. Release
    /// builds get the rule on its own; debug builds label it with the counts
    /// and the Vision identifiers the query mapped to, which is what the
    /// label matching is still tuned against.
    private func resultsDivider(labelCount: Int, modelCount: Int) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            #if DEBUG
            Text("\(labelCount) label · \(modelCount) model"
                 + (viewModel.matchedLabels.isEmpty ? "" : " · " + viewModel.matchedLabels.joined(separator: ", ")))
                .font(.caption2)
                .foregroundStyle(.secondary)
            #endif
            Divider()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, Theme.Spacing.screenMargin)
        .padding(.vertical, 4)
    }

    /// Debug builds print each tile's cosine score, so the adaptive cutoff's
    /// sigma count and top-score margin can be read off a real library.
    /// ponytail: linear lookup per tile and no caching — at most 200 results,
    /// and the whole overlay comes out once the two constants are settled.
    @ViewBuilder
    private func debugScore(for asset: PhotoAsset) -> some View {
        #if DEBUG
        if let score = viewModel.results.first(where: { $0.assetID == asset.id })?.score {
            // "L0.87 · 0.281" on a label match: the label confidence first, so
            // a minimum for it can be picked later from real numbers.
            Text((viewModel.labelMatches[asset.id].map { String(format: "L%.2f · ", $0) } ?? "")
                 + String(format: "%.3f", score))
                .font(.caption2)
                .monospacedDigit()
                .foregroundStyle(.white)
                .padding(.horizontal, 3)
                .background(.black.opacity(0.55), in: .rect(cornerRadius: 3))
                .padding(2)
        }
        #endif
    }

    /// Refreshes never take the results away; they report themselves here.
    /// A partial index says so and offers the two ways out of it.
    @ViewBuilder
    private var indexStatus: some View {
        if viewModel.isIndexing {
            HStack(spacing: 12) {
                ProgressView(value: viewModel.progress)
                Text(viewModel.total == 0 ? "Indexing…" : "\(viewModel.processed) of \(viewModel.total)")
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                Button("Cancel") { viewModel.cancel() }
                    .font(.caption)
            }
            .padding(.horizontal, Theme.Spacing.screenMargin)
        } else if viewModel.phase == .partial {
            HStack(spacing: 12) {
                Label("Some photos aren't indexed yet", systemImage: "clock.badge.exclamationmark")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
                Button("Resume") { viewModel.retry(using: service) }
                    .font(.caption)
                Button("Rescan") { viewModel.rescan(using: service) }
                    .font(.caption)
            }
            .padding(.horizontal, Theme.Spacing.screenMargin)
        }
    }

    private var peoplePicker: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !viewModel.selectedPeople.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack {
                        ForEach(viewModel.selectedPeople) { person in
                            Button {
                                viewModel.togglePerson(person, using: service)
                            } label: {
                                Label(person.displayName, systemImage: "xmark.circle.fill")
                            }
                            .buttonStyle(.bordered)
                        }
                    }
                    .padding(.horizontal, Theme.Spacing.screenMargin)
                }
            }
            Menu {
                ForEach(viewModel.people) { person in
                    Button {
                        viewModel.togglePerson(person, using: service)
                    } label: {
                        Label(
                            person.displayName,
                            systemImage: viewModel.selectedPeople.contains(where: { $0.personID == person.personID })
                                ? "checkmark" : "person"
                        )
                    }
                }
            } label: {
                Label("People", systemImage: "person.2")
            }
            .padding(.horizontal, Theme.Spacing.screenMargin)
        }
    }

    @ViewBuilder
    private var recentSearches: some View {
        if viewModel.recentQueries.isEmpty {
            ContentUnavailableView(
                "Describe what you want to find",
                systemImage: "text.magnifyingglass",
                description: Text("Try “beach”, “birthday cake”, or “with Priya”.")
            )
            .frame(maxWidth: .infinity)
            .padding(.top, 40)
        } else {
            HStack {
                Text("Recent searches")
                    .font(.headline)
                Spacer(minLength: 0)
                Button("Clear") { viewModel.clearRecents() }
                    .font(.subheadline)
                    .accessibilityLabel("Clear recent searches")
            }
            .padding(.horizontal, Theme.Spacing.screenMargin)
            ForEach(viewModel.recentQueries, id: \.self) { query in
                Button {
                    viewModel.useRecent(query, using: service)
                } label: {
                    Label(query, systemImage: "clock.arrow.circlepath")
                }
                .padding(.horizontal, Theme.Spacing.screenMargin)
            }
        }
    }
}
