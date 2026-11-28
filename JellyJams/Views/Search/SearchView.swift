import SwiftUI

struct SearchView: View {
    @Environment(SessionStore.self) private var session
    @Environment(PlayerController.self) private var player
    @Environment(PreferencesStore.self) private var preferences

    @State private var query = ""
    @State private var loader = LoadableModel(LibraryRepository.SearchResults())
    /// What the next "More lyrics results" click asks the backend for: the
    /// step the first time, then the step added again after every answer
    /// that still had more. Reset with the results, so a new term starts
    /// at the highlight again.
    @State private var nextLyricMatchLimit = LibraryRepository.lyricMatchStep
    /// Whether the backend's last wider answer was smaller than the ask —
    /// the whole match set is in, so the button greys out rather than hides.
    @State private var lyricMatchesExhausted = false

    private var results: LibraryRepository.SearchResults { loader.value }

    var body: some View {
        List {
            if !results.lyricMatches.isEmpty {
                Section {
                    ForEach(Array(results.lyricMatches.enumerated()), id: \.element.id) { index, song in
                        // Whole-row taps, like the songs below — see the note
                        // there for why this List keeps no selection model.
                        TrackRow(track: song, showArtwork: true, tapBehavior: .play) {
                            player.play(results.lyricMatches, startAt: index)
                        }
                    }
                    Button("More lyrics results") {
                        Task { await expandLyricMatches() }
                    }
                    .disabled(lyricMatchesExhausted || loader.isLoading)
                    // The section only shows once results have landed, so a
                    // load in flight here is always a widening.
                    if loader.isLoading {
                        HStack { Spacer(); ProgressView(); Spacer() }
                            #if !os(tvOS)
                            .listRowSeparator(.hidden)
                            #endif
                    }
                } header: {
                    Text("Lyric Matches")
                }
            }
            if !results.songs.isEmpty {
                Section("Songs") {
                    ForEach(Array(results.songs.enumerated()), id: \.element.id) { index, song in
                        // Tap-to-play: this List is a navigation list for its
                        // other sections, and a selection-bound List forces
                        // double-clicks to navigate on macOS — so the songs
                        // here keep whole-row taps rather than a selection
                        // model that would break the genres/artists/albums
                        // rows above them.
                        TrackRow(track: song, showArtwork: true, tapBehavior: .play) {
                            player.play(results.songs, startAt: index)
                        }
                    }
                }
            }
            if !results.artists.isEmpty {
                Section("Artists") {
                    ForEach(results.artists) { artist in
                        NavigationLink(value: artist) {
                            ItemRow(item: artist, circular: true, placeholderSystemImage: "music.mic")
                        }
                    }
                }
            }
            if !results.albums.isEmpty {
                Section("Albums") {
                    ForEach(results.albums) { album in
                        NavigationLink(value: album) {
                            ItemRow(item: album)
                        }
                    }
                }
            }
            if !results.genres.isEmpty {
                Section("Genres") {
                    ForEach(results.genres) { genre in
                        NavigationLink(value: genre) {
                            ItemRow(item: genre, placeholderSystemImage: "guitars")
                        }
                    }
                }
            }
        }
        .listStyle(.plain)
        .navigationTitle("Search")
        .searchable(text: $query, prompt: "Artists, albums, songs, genres")
        .overlay { overlay }
        .task(id: query) { await runSearch() }
    }

    @ViewBuilder private var overlay: some View {
        let trimmed = currentTerm
        if trimmed.isEmpty {
            ContentUnavailableView("Search your library", systemImage: "magnifyingglass")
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
        // The wider lyric search resets with them — it answered the old term.
        loader.reset()
        nextLyricMatchLimit = LibraryRepository.lyricMatchStep
        lyricMatchesExhausted = false
        guard !term.isEmpty else { return }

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

    /// The "More lyrics results" button: a brand new lyric search asking for
    /// `nextLyricMatchLimit` matches — the step the first click, the step
    /// added again each click after — folded into the results already on
    /// screen. The fold is what keeps a song matched both ways shown once.
    ///
    /// When the backend returns fewer picks than were asked for, that is the
    /// whole match set and the button greys out. A failed answer keeps the
    /// matches already shown standing and the button live for a retry, the
    /// same silence the lyric side of a search keeps. Loading through the
    /// loader means a term change supersedes this answer like any other.
    private func expandLyricMatches() async {
        let term = currentTerm
        let limit = nextLyricMatchLimit
        var answer = LibraryRepository.MoreLyricMatches()
        await loader.load {
            answer = await session.library.moreLyricMatches(term: term, limit: limit, destination: lyricSearchDestination)
            var expanded = loader.value
            if !answer.tracks.isEmpty {
                expanded.foldInLyricMatches(answer.tracks)
            }
            return expanded
        }
        // A term change supersedes the answer, and runSearch has already
        // reset the widening state for the new term — leave it alone.
        guard currentTerm == term else { return }
        lyricMatchesExhausted = !answer.hasMore
        if answer.hasMore {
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
