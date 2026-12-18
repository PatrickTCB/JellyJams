import SwiftUI

struct SearchView: View {
    @Environment(SessionStore.self) private var session
    @Environment(LibraryCache.self) private var cache
    @Environment(PlaybackRouter.self) private var playbackRouter
    @Environment(PreferencesStore.self) private var preferences
    @Environment(DownloadStore.self) private var downloads
    @Environment(SearchPresentation.self) private var searchPresentation

    @State private var query = ""
    #if !os(tvOS)
    @FocusState private var isSearchFieldFocused: Bool
    #endif
    @State private var loader = LoadableModel(LibraryRepository.SearchResults())
    /// What the next "More results" click asks the backend for lyric-wise:
    /// the step the first time, then the step added again after every answer
    /// that still had more. Reset with the results, so a new term starts at
    /// the highlight again.
    @State private var nextLyricMatchLimit = LibraryRepository.lyricMatchStep

    /// The result sections, for tracking which the user has collapsed.
    private enum ResultSection {
        case lyrics, songs, artists, albums, genres, playlists
    }
    /// Collapsed sections. Kept across searches and "More" loads so skipping
    /// past the noise — an ever-growing lyric list, say — stays put while the
    /// term is refined, rather than springing open on every keystroke.
    @State private var collapsedSections: Set<ResultSection> = []

    private var results: LibraryRepository.SearchResults { loader.value }

    private func isExpanded(_ section: ResultSection) -> Bool {
        !collapsedSections.contains(section)
    }

    /// A section header that collapses its rows on tap. The count stays
    /// visible when collapsed, so a hidden section still says how much it
    /// holds — the point is to skip past the noise to the section you want
    /// without losing track of what is there. A plain `Button` keeps it a
    /// focus-and-select target on tvOS like every other control here.
    @ViewBuilder
    private func collapsibleHeader(_ title: String, count: Int, section: ResultSection) -> some View {
        Button {
            withAnimation(.easeInOut(duration: 0.2)) {
                if collapsedSections.contains(section) {
                    collapsedSections.remove(section)
                } else {
                    collapsedSections.insert(section)
                }
            }
        } label: {
            HStack(spacing: 6) {
                Text(title)
                Text("\(count)")
                    .monospacedDigit()
                Spacer()
                Image(systemName: "chevron.down")
                    .rotationEffect(.degrees(isExpanded(section) ? 0 : -90))
            }
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    /// Whether search answers from the downloads instead of the server.
    /// tvOS offers no downloads at all, so there the online search stands
    /// even while the server is away — its failure overlay says so.
    private var isOffline: Bool {
        #if os(tvOS)
        false
        #else
        !session.serverReachable
        #endif
    }

    /// What one search run answers: the term as typed, and whether it runs
    /// against the server or the downloads — a connectivity flip re-runs it.
    private struct SearchKey: Equatable {
        let term: String
        let offline: Bool
    }

    var body: some View {
        List {
            if isOffline {
                offlineSections
            } else {
                onlineSections
            }
        }
        .listStyle(.plain)
        .navigationTitle(isOffline ? "Search (offline)" : "Search")
        .searchable(text: $query, prompt: searchPrompt)
        #if !os(tvOS)
        .searchFocused($isSearchFieldFocused)
        #endif
        // Offline, the results are downloads: rows keep their artwork and
        // context menus off the network, the same promise the Downloads
        // section makes.
        .environment(\.offlineBrowsing, isOffline)
        .overlay { overlay }
        .task(id: cache.loadKey(SearchKey(term: query, offline: isOffline))) { await runSearch() }
        #if !os(tvOS)
        // ⌘F is a keyboard affordance; tvOS has no searchFocused to aim it.
        .onAppear { focusSearchIfRequested() }
        .onChange(of: searchPresentation.isFocusRequested) { _, _ in focusSearchIfRequested() }
        #endif
    }

    private var searchPrompt: String {
        isOffline ? "Artists, albums, songs, playlists" : "Artists, albums, songs, genres"
    }

    #if !os(tvOS)
    /// Takes a pending ⌘F request once the field exists to focus — on appear
    /// when the shortcut switched tabs to get here, on change when it arrived
    /// while search was already up. The shell leaves the flag standing until
    /// this view consumes it, so a request that predates the tab survives.
    private func focusSearchIfRequested() {
        guard searchPresentation.isFocusRequested else { return }
        searchPresentation.isFocusRequested = false
        isSearchFieldFocused = true
    }
    #endif

    /// The online answer: Jellyfin's sections with the backend's lyric
    /// matches beside them, and one "More results" button paging them all.
    @ViewBuilder private var onlineSections: some View {
        if !results.lyricMatches.isEmpty {
            Section {
                if isExpanded(.lyrics) {
                    ForEach(Array(results.lyricMatches.enumerated()), id: \.element.id) { index, song in
                        // Whole-row taps, like the songs below — see the note
                        // there for why this List keeps no selection model.
                        TrackRow(track: song, showArtwork: true, tapBehavior: .play) {
                            playbackRouter.surface.play(results.lyricMatches, startAt: index)
                        }
                    }
                }
            } header: {
                collapsibleHeader("Lyric Matches", count: results.lyricMatches.count, section: .lyrics)
            }
        }
        if !results.songs.isEmpty {
            Section {
                if isExpanded(.songs) {
                    ForEach(Array(results.songs.enumerated()), id: \.element.id) { index, song in
                        // Tap-to-play: this List is a navigation list for its
                        // other sections, and a selection-bound List forces
                        // double-clicks to navigate on macOS — so the songs
                        // here keep whole-row taps rather than a selection
                        // model that would break the artists/albums/genres
                        // rows below them.
                        TrackRow(track: song, showArtwork: true, tapBehavior: .play) {
                            playbackRouter.surface.play(results.songs, startAt: index)
                        }
                    }
                }
            } header: {
                collapsibleHeader("Songs", count: results.songs.count, section: .songs)
            }
        }
        if !results.artists.isEmpty {
            Section {
                if isExpanded(.artists) {
                    ForEach(results.artists) { artist in
                        NavigationLink(value: artist) {
                            ItemRow(item: artist, circular: true, placeholderSystemImage: "music.mic")
                        }
                        #if !os(tvOS)
                        .libraryItemTransferable(artist)
                        #endif
                    }
                }
            } header: {
                collapsibleHeader("Artists", count: results.artists.count, section: .artists)
            }
        }
        if !results.albums.isEmpty {
            Section {
                if isExpanded(.albums) {
                    ForEach(results.albums) { album in
                        NavigationLink(value: album) {
                            ItemRow(item: album)
                        }
                        #if !os(tvOS)
                        .libraryItemTransferable(album)
                        #endif
                    }
                }
            } header: {
                collapsibleHeader("Albums", count: results.albums.count, section: .albums)
            }
        }
        if !results.genres.isEmpty {
            Section {
                if isExpanded(.genres) {
                    ForEach(results.genres) { genre in
                        NavigationLink(value: genre) {
                            ItemRow(item: genre, placeholderSystemImage: "guitars")
                        }
                    }
                }
            } header: {
                collapsibleHeader("Genres", count: results.genres.count, section: .genres)
            }
        }
        // One button for the whole screen: it pages every Jellyfin
        // section that still has more and widens the lyric matches in
        // the same click. It lives at the foot of the list rather than
        // in the lyric section so it works with no backend at all, and
        // greys out only once every section has run out.
        if !results.isEmpty {
            Button("More results") {
                Task { await loadMore() }
            }
            .buttonStyle(.glass)
            .disabled(!results.canLoadMore || loader.isLoading)
            if loader.isLoading {
                HStack { Spacer(); ProgressView(); Spacer() }
                    #if !os(tvOS)
                    .listRowSeparator(.hidden)
                    #endif
            }
        }
    }

    /// The offline answer: the same collapsible sections over what is on
    /// disk, computed straight from the manifest as the body renders — so a
    /// song landing mid-search joins the results without a refetch. Rows are
    /// the Downloads section's own: saved artwork, offline details, and
    /// tap-to-play songs. There is no "More results": the manifest is
    /// exhaustive, so everything a term matches is already here.
    @ViewBuilder private var offlineSections: some View {
        let results = offlineResults
        if !results.songs.isEmpty {
            Section {
                if isExpanded(.songs) {
                    ForEach(Array(results.songs.enumerated()), id: \.element.id) { index, song in
                        TrackRow(track: song, showArtwork: true, tapBehavior: .play) {
                            playbackRouter.surface.play(results.songs, startAt: index)
                        }
                    }
                }
            } header: {
                collapsibleHeader("Songs", count: results.songs.count, section: .songs)
            }
        }
        if !results.artists.isEmpty {
            Section {
                if isExpanded(.artists) {
                    ForEach(results.artists) { artist in
                        DownloadedItemRow(group: artist)
                    }
                }
            } header: {
                collapsibleHeader("Artists", count: results.artists.count, section: .artists)
            }
        }
        if !results.albums.isEmpty {
            Section {
                if isExpanded(.albums) {
                    ForEach(results.albums) { album in
                        DownloadedItemRow(group: album)
                    }
                }
            } header: {
                collapsibleHeader("Albums", count: results.albums.count, section: .albums)
            }
        }
        if !results.playlists.isEmpty {
            Section {
                if isExpanded(.playlists) {
                    ForEach(results.playlists) { playlist in
                        DownloadedItemRow(group: playlist)
                    }
                }
            } header: {
                collapsibleHeader("Playlists", count: results.playlists.count, section: .playlists)
            }
        }
    }

    private var offlineResults: DownloadStore.SearchResults {
        downloads.search(term: currentTerm)
    }

    @ViewBuilder private var overlay: some View {
        let trimmed = currentTerm
        if trimmed.isEmpty {
            ContentUnavailableView(
                isOffline ? "Search your downloads" : "Search your library",
                systemImage: "magnifyingglass"
            )
        } else if isOffline {
            // The manifest answer is definitive: an empty one is "no match",
            // never a failure or a wait.
            if offlineResults.isEmpty {
                ContentUnavailableView.search(text: trimmed)
            }
        } else if let errorMessage = loader.errorMessage {
            LoadFailureOverlay(title: "Couldn’t Search", message: errorMessage) {
                await runSearch()
                return loader.errorMessage == nil
            }
        } else if loader.isPending, results.isEmpty {
            ProgressView()
        } else if results.isEmpty {
            ContentUnavailableView.search(text: trimmed)
        }
    }

    private func runSearch() async {
        let term = currentTerm
        // Clear first: the previous term's results are not an answer to this
        // one, and resetting is what puts a spinner up during the debounce.
        // The lyric widening resets with them — it answered the old term.
        loader.reset()
        nextLyricMatchLimit = LibraryRepository.lyricMatchStep
        // Offline the answer is computed straight from the manifest as the
        // body renders — nothing to fetch, debounce or page.
        guard !isOffline, !term.isEmpty else { return }

        // Debounce rapid typing. `.task(id:)` cancels this task whenever the
        // term changes, so a superseded search never reaches the server.
        do {
            try await Task.sleep(for: .milliseconds(300))
        } catch {
            return
        }
        guard !Task.isCancelled, currentTerm == term else { return }

        await loader.load {
            try await session.library.search(term: term, lyricSearch: lyricSearchDestination)
        }
    }

    /// The "More results" button: pages every Jellyfin section that still has
    /// more and widens the lyric matches, in one round of concurrent fetches
    /// folded into the results already on screen. The sections stay
    /// independent lenses — a song matched by both lyrics and name appears in
    /// both. Loading through the loader means a term change supersedes this
    /// answer like any other.
    private func loadMore() async {
        let term = currentTerm
        let askingLyrics = results.hasMoreLyrics
        let lyricLimit = nextLyricMatchLimit
        await loader.load {
            await session.library.moreSearchResults(
                term: term,
                after: loader.value,
                lyricLimit: lyricLimit,
                lyricSearch: lyricSearchDestination
            )
        }
        // A term change supersedes the answer, and runSearch has already
        // reset the widening for the new term — leave it alone.
        guard currentTerm == term else { return }
        // Only advance the lyric ask when lyrics were actually fetched and
        // still had more; an exhausted or skipped lyric side stays put.
        if askingLyrics && results.hasMoreLyrics {
            nextLyricMatchLimit += LibraryRepository.lyricMatchStep
        }
    }

    /// The backend to ask for lyric matches beside the Jellyfin results —
    /// nil when no backend is configured or nobody is signed in, which is
    /// every search that runs on Jellyfin alone. A configured backend's
    /// lyric matches join the results silently: no switch to turn on, and
    /// a backend that cannot answer simply adds nothing.
    private var lyricSearchDestination: BackendDestination? {
        BackendDestination(
            address: preferences.jellyJamsBackendAddress,
            deviceInfo: session.deviceInfo,
            userID: session.currentUser?.id
        )
    }

    private var currentTerm: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
