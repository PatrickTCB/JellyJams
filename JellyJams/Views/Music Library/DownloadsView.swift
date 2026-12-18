import SwiftUI

/// How a Downloads list can be ordered: the manifest's own order — the order
/// files arrived in, newest first — or any field the saved tracks or derived
/// groups carry, sorted the way the server would sort it.
enum DownloadSort: SortOption {
    case recentlyDownloaded
    case field(SortBy)

    var displayName: String {
        switch self {
        case .recentlyDownloaded: "Recently Downloaded"
        case .field(let field): field.displayName
        }
    }
}

extension Array where Element == DownloadStore.DownloadGroup {
    /// Groups ordered the way the server orders albums for the same sort: the
    /// track comparator run over each group's stand-in item, so a downloaded
    /// album sorts exactly as its online counterpart would be sorted. Fields
    /// the stand-in does not carry fall back to the name tiebreak; the option
    /// lists below only offer fields they do.
    func sorted(by field: SortBy, order: SortOrder) -> [Element] {
        let ascending = order == .ascending
        return sorted { lhs, rhs in
            ascending
                ? [BaseItemDto].precedes(lhs.item, rhs.item, by: field)
                : [BaseItemDto].precedes(rhs.item, lhs.item, by: field)
        }
    }

    /// Groups newest-arrival first: an album is as recent as its newest song
    /// on disk, an artist as recent as its newest album. The store's name
    /// order breaks ties.
    func mostRecentFirst() -> [Element] {
        sorted { lhs, rhs in
            lhs.mostRecentOrder != rhs.mostRecentOrder
                ? lhs.mostRecentOrder > rhs.mostRecentOrder
                : lhs.title < rhs.title
        }
    }
}

/// The Downloads section: every song saved for offline playback. A segmented
/// Albums / Artists / Playlists / Songs picker — the pattern Favourites uses —
/// with albums and artists as the same artwork grids those sections show
/// (square album covers, circular artist photos), songs and playlists as
/// lists, and a ``DownloadStatusBar`` under the picker while downloads run.
/// Albums and artists are views derived from the songs' own metadata,
/// playlists are saved membership records, and browsing asks the server for
/// nothing: the section is wrapped in ``downloadsBrowsing()``, cells and rows
/// read the manifest, and artwork comes from saved files. The exceptions are
/// the deliberate, signed-in actions the user invokes — the artist-artwork
/// refresh, an album's "Download Missing Songs", an offline playlist's
/// refresh. Removing a collection deletes the songs it stands for, whatever
/// else required them; the collections left behind keep listing and report
/// what they still have.
///
/// The Albums tab starts filtered to albums that are fully on disk — the filter
/// menu in the toolbar shows the partial ones, and the choice is remembered in
/// ``PreferencesStore/showsCompleteAlbumsOnly``. The Songs, Albums and Artists
/// tabs each carry a sort menu: the fields their online lists offer, applied
/// here to what is on disk, led by the section's own recency.
struct DownloadsView: View {
    enum Tab: String, CaseIterable, Identifiable {
        case albums, artists, playlists, songs

        var id: String { rawValue }
        var title: String { rawValue.capitalized }

        /// The derived view this tab lists, or `nil` for songs, which are the
        /// files themselves rather than a grouping of them.
        var groupKind: DownloadStore.GroupKind? {
            switch self {
            case .albums: .album
            case .artists: .artist
            case .playlists: .playlist
            case .songs: nil
            }
        }
    }

    @Environment(DownloadStore.self) private var downloads
    @Environment(PlaybackRouter.self) private var playbackRouter
    @Environment(PreferencesStore.self) private var preferences
    @Environment(SessionStore.self) private var session
    @State private var tab: Tab = .albums
    @State private var confirmingDeleteAll = false
    /// A press event for the Delete All confirmation's haptic — the queue's
    /// Clear arrangement.
    @State private var deleteAllPresses = 0
    /// The downloaded songs the user has selected (rows are keyed by track
    /// id): click to select, double-click to play, shift-arrow to extend.
    @State private var songSelection: Set<String> = []
    @State private var songSort: DownloadSort = .field(.albumArtistTrackOrder)
    @State private var songSortOrder: SortOrder = .ascending
    /// The Albums and Artists grids open on the defaults their online lists
    /// open on — albums by album artist, artists by name.
    @State private var albumSort: DownloadSort = .field(.albumArtist)
    @State private var albumSortOrder: SortOrder = .ascending
    @State private var artistSort: DownloadSort = .field(.sortName)
    @State private var artistSortOrder: SortOrder = .ascending

    /// The selected songs in list order — what selection actions act on.
    private var selectedSongs: [BaseItemDto] {
        TrackEntry.rows(songs).filter { songSelection.contains($0.id) }.map(\.item)
    }

    /// The same fields the Library songs list sorts by, led by the section's
    /// own recency, plus the track-order album-artist sort only this list
    /// offers. The list opens on that one: artist by artist, album by album,
    /// in track order.
    private let songSortOptions: [DownloadSort] = [
        .recentlyDownloaded,
        .field(.artist), .field(.sortName), .field(.album), .field(.albumArtist),
        .field(.albumArtistTrackOrder),
        .field(.dateCreated), .field(.datePlayed), .field(.runtime), .field(.random),
    ]

    /// What the Library and Favourites album lists offer, led by the
    /// section's own recency: the albums grid sorts derived albums by the
    /// fields their stand-in items carry.
    private let albumSortOptions: [DownloadSort] = [
        .recentlyDownloaded,
        .field(.albumArtist), .field(.sortName), .field(.dateCreated),
        .field(.productionYear), .field(.random),
    ]

    /// A derived artist carries a name and an id, so the picker matches the
    /// Favourites artists tab — plus the section's recency.
    private let artistSortOptions: [DownloadSort] = [
        .recentlyDownloaded,
        .field(.sortName), .field(.random),
    ]

    private var songs: [BaseItemDto] {
        switch songSort {
        case .recentlyDownloaded:
            let newestFirst = downloads.downloadedSongs()
            return songSortOrder == .descending ? newestFirst : Array(newestFirst.reversed())
        case .field(let field):
            return downloads.downloadedSongs().sorted(by: field, order: songSortOrder)
        }
    }

    /// One tab's derived groups in the order its sort menu chose. Playlists
    /// have no menu: they keep the store's name order.
    private func sortedGroups(kind: DownloadStore.GroupKind) -> [DownloadStore.DownloadGroup] {
        let groups = downloads.groups(kind: kind)
        let sort: DownloadSort
        let order: SortOrder
        switch kind {
        case .album:
            (sort, order) = (albumSort, albumSortOrder)
        case .artist:
            (sort, order) = (artistSort, artistSortOrder)
        case .playlist, .genre:
            return groups
        }
        switch sort {
        case .recentlyDownloaded:
            let newestFirst = groups.mostRecentFirst()
            return order == .descending ? newestFirst : Array(newestFirst.reversed())
        case .field(let field):
            return groups.sorted(by: field, order: order)
        }
    }

    var body: some View {
        if let message = session.currentUser?.downloadsDisabledMessage {
            ContentUnavailableView(
                "Downloads Disabled",
                systemImage: "exclamationmark.triangle",
                description: Text(verbatim: message)
            )
            .navigationTitle("Downloads")
        } else {
            downloadedLibrary
        }
    }

    private var downloadedLibrary: some View {
        VStack(spacing: 0) {
            Picker("View", selection: $tab) {
                ForEach(Tab.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.horizontal)
            .padding(.vertical, 8)

            // Live progress for every running download. This replaces the
            // rows the songs list used to show; the tab bar's icon and badge
            // keep telling the rest of the app a download is running.
            if !downloads.batches.isEmpty {
                DownloadStatusBar()
            }

            switch tab {
            case .songs: songsList
            case .albums, .artists: groupsGrid(tab: tab)
            case .playlists: playlistsList
            }
        }
        .navigationTitle("Downloads")
        .tvScrollingBar(title: "Downloads") { tabActions }
        .downloadsBrowsing()
        .toolbar {
            ToolbarItemGroup(placement: .automatic) { tabActions }
        }
        .alert("Delete all downloaded music?", isPresented: $confirmingDeleteAll) {
            Button("Delete All Downloads", role: .destructive) {
                downloads.removeAll()
                deleteAllPresses += 1
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            if !downloads.batches.isEmpty {
                Text("Downloads in progress will be cancelled.")
            }
        }
        .sensoryFeedback(.success, trigger: deleteAllPresses)
    }

    /// The selected tab's actions, shared by the system toolbar and the
    /// tvOS scrolling bar.
    @ViewBuilder private var tabActions: some View {
        if tab == .albums {
            // A filtered grid says so with a filled glyph, and the toggle
            // that turns it off lives in the menu it opens.
            Menu {
                Toggle("Complete Albums Only", isOn: Bindable(preferences).showsCompleteAlbumsOnly)
            } label: {
                Image(systemName: preferences.showsCompleteAlbumsOnly
                        ? "line.3.horizontal.decrease.circle.fill"
                        : "line.3.horizontal.decrease.circle")
            }
            .help("Filter the downloaded albums by what is fully on disk")
            .accessibilityLabel("Album filter")
        }
        Button(role: .destructive) { confirmingDeleteAll = true } label: {
            Label("Delete All", systemImage: "trash")
        }
        // Deliberately not disabled while downloads run: deleting
        // everything cancels them, so a stuck batch is a reason to
        // reach for this, not a reason to grey it out. Nor while files
        // no record names are on disk: the unreadable-manifest alert
        // sends the user here to clear them.
        .disabled(downloads.isEmpty)
        if tab == .songs, !selectedSongs.isEmpty {
            TrackSelectionMenu(tracks: selectedSongs)
        }
        if tab == .songs {
            SortMenu(sortBy: $songSort, sortOrder: $songSortOrder, options: songSortOptions)
        }
        if tab == .albums {
            SortMenu(sortBy: $albumSort, sortOrder: $albumSortOrder, options: albumSortOptions)
        }
        if tab == .artists {
            // A downloaded artist's picture is a snapshot: one saved
            // before the server's current picture stays old until
            // refreshed. This is the same pass sign-in runs — filling in
            // missing pictures, reclaiming ones whose artist is no longer
            // downloaded — and, like the offline playlist's refresh, a
            // deliberate, online-only action.
            Button {
                downloads.refreshArtistArtwork()
            } label: {
                if downloads.isSyncingArtistArtwork {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: "arrow.clockwise")
                }
            }
            .disabled(!session.serverReachable || downloads.isSyncingArtistArtwork)
            .help(session.serverReachable
                ? "Refresh downloaded artist artwork"
                : "Connect to your server to refresh downloaded artist artwork")
            SortMenu(sortBy: $artistSort, sortOrder: $artistSortOrder, options: artistSortOptions)
        }
    }

    @ViewBuilder
    private var songsList: some View {
        // Resolved once; `songs` re-derives the downloaded list, so naming it
        // inside the `ForEach` would redo that work per row.
        let tracks = songs
        let entries = TrackEntry.rows(tracks)
        List(selection: $songSelection) {
            TVScrollingBarSlot()
            Section {
                ForEach(entries) { entry in
                    TrackRow(track: entry.item, showArtwork: true) {
                        playbackRouter.surface.play(tracks, startAt: tracks.firstIndex { $0.id == entry.item.id } ?? 0)
                    }
                }
            } header: {
                Text(countWithSize(Format.songCount(songs.count)))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
        .listStyle(.plain)
        #if !os(tvOS)
        // The native selection interactions: click to select, double-click to
        // play, and a context menu that acts on the whole selection.
        .trackListContextMenu(entries: entries)
        // ⌘C copies the selection as library items — and as text another app
        // can paste.
        .copyable(LibraryItemTransfer.selected(entries, in: songSelection))
        #endif
        .shiftArrowSelection($songSelection, ids: songs.compactMap(\.id))
        .onKeyPress(.escape) {
            songSelection = []
            return .handled
        }
        #if !os(tvOS)
        // Keyboard platforms need the list itself focusable for the selection
        // keys; on tvOS it would make the whole list one focus target, and the
        // remote could reach neither the rows nor the scrolling bar's buttons.
        .focusable()
        #endif
        .overlay {
            if songs.isEmpty && downloads.batches.isEmpty {
                ContentUnavailableView("No downloaded songs", systemImage: "music.note")
            }
        }
    }

    /// One tab's groups as the same artwork grid the Library sections show:
    /// adaptive cells of big covers — square for albums, circular for artists
    /// — over a count header, in the order the tab's sort menu chose. Like
    /// every other browse path here, a cell's artwork is its saved file and
    /// its push opens the offline detail.
    private func groupsGrid(tab: Tab) -> some View {
        let kind = tab.groupKind ?? .album
        let all = sortedGroups(kind: kind)
        // Only albums are filtered: artists are their own list, and songs are
        // files rather than groupings that can be incomplete.
        let filtered = kind == .album && preferences.showsCompleteAlbumsOnly
        let visible = filtered ? all.filter(\.isFullyDownloaded) : all
        let hidden = all.count - visible.count
        let minCellWidth: CGFloat = (tab == .artists ? 150 : 160) * ArtworkImage.sizeMultiplier
        return ScrollView {
            TVScrollingBarSlot()
            Section {
                LazyVGrid(
                    columns: [GridItem(.adaptive(minimum: minCellWidth), spacing: 16)],
                    spacing: 20
                ) {
                    ForEach(visible) { group in
                        NavigationLink(value: DownloadedGroupRef(group)) {
                            DownloadedGroupCell(group: group)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding()

                // A filter that hides things says so where the results end;
                // the toolbar's filter menu is how they come back.
                if filtered, hidden > 0 {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Hiding \(Format.albumCount(hidden)) not downloaded in full.")
                    }
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal)
                    .padding(.bottom)
                }
            } header: {
                Text(countWithSize(countText(for: kind, visible.count)))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
        .overlay {
            if visible.isEmpty {
                if filtered, hidden > 0 {
                    // The filter emptied the grid rather than there being
                    // nothing downloaded.
                    ContentUnavailableView {
                        Label("No complete albums", systemImage: placeholder(for: kind))
                    } description: {
                        Text("Nothing is downloaded in full yet.")
                    }
                } else {
                    ContentUnavailableView(
                        "No downloaded \(tab.title.lowercased())",
                        systemImage: placeholder(for: kind)
                    )
                }
            }
        }
    }

    /// The Playlists tab: the saved membership records as a list. (Albums and
    /// artists render as grids; songs are the files themselves.)
    private var playlistsList: some View {
        let playlists = downloads.groups(kind: .playlist)
        return List {
            TVScrollingBarSlot()
            Section {
                ForEach(playlists) { group in
                    DownloadedItemRow(group: group)
                }
            } header: {
                Text(countWithSize(Format.playlistCount(playlists.count)))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
        .listStyle(.plain)
        .overlay {
            if playlists.isEmpty {
                ContentUnavailableView("No downloaded playlists", systemImage: "music.note.list")
            }
        }
    }

    private func countText(for kind: DownloadStore.GroupKind, _ count: Int) -> String {
        switch kind {
        case .album: Format.albumCount(count)
        case .artist: Format.artistCount(count)
        case .playlist, .genre: Format.playlistCount(count)
        }
    }

    /// A tab's count line with the section's whole disk usage appended —
    /// "3 albums | 150 MB". Every tab reports the same total: the tabs are
    /// views over one shared set of files, and per-tab sizes would
    /// double-count a song two collections share. The size is left out while
    /// nothing is on disk, so an empty section just reports its counts.
    private func countWithSize(_ countText: String) -> String {
        let bytes = downloads.totalByteCount
        guard bytes > 0 else { return countText }
        return "\(countText) | \(Format.byteCount(bytes))"
    }

    private func placeholder(for kind: DownloadStore.GroupKind) -> String {
        switch kind {
        case .album: "square.stack"
        case .artist: "music.mic"
        case .playlist, .genre: "music.note.list"
        }
    }
}

/// One row of the Downloads Playlists tab: a saved playlist, with how much of
/// it is on disk, the full ``DownloadedGroupContextMenu`` of offline actions,
/// and a swipe to remove.
struct DownloadedItemRow: View {
    @Environment(DownloadStore.self) private var downloads
    let group: DownloadStore.DownloadGroup

    var body: some View {
        // Value-based so the push registers in ``LibraryNavigator/path``; the
        // ref resolves to the offline detail, not the online one.
        NavigationLink(value: DownloadedGroupRef(group)) {
            rowContent
        }
        .modifier(DownloadedGroupContextMenu(group: group))
        #if !os(tvOS)
        .swipeActions(edge: .trailing) {
            Button(role: .destructive, action: { downloads.remove(group.item) }) {
                Label("Remove Download", systemImage: "trash")
            }
        }
        #endif
    }

    private var rowContent: some View {
        HStack(spacing: 12) {
            // No server artwork URL: a downloaded row's cover is its saved file
            // or a placeholder, never a request.
            ArtworkImage(
                url: nil,
                localURL: downloads.localArtworkURL(for: group),
                cornerRadius: 6,
                placeholderSystemImage: placeholder
            )
            .frame(width: 44, height: 44)
            VStack(alignment: .leading, spacing: 2) {
                Text(group.title).lineLimit(1)
                Text(subtitleText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            .buttonStyle(.borderless)
        }
    }

    private var placeholder: String {
        switch group.kind {
        case .album: "square.stack"
        case .artist: "music.mic"
        case .playlist, .genre: "music.note.list"
        }
    }

    /// What the group holds offline: songs for an album or playlist (with the
    /// server's total when it was known, so a partial album says "3 songs of 12"),
    /// albums for an artist.
    private var subtitleText: String {
        if group.kind == .artist {
            return Format.albumCount(downloads.downloadedAlbums(forArtistID: group.id).count)
        }
        if let total = group.totalSongs, total > group.downloadedSongs {
            return "\(Format.songCount(group.downloadedSongs)) of \(total)"
        }
        return Format.songCount(group.downloadedSongs)
    }
}

/// One tile of the Downloads albums and artists grids: the same artwork tile
/// the Library grids show — a big square album cover or a circular artist
/// photo, with title, favourite mark and subtitle — reading the group's saved
/// cover from disk. No server artwork URL is ever built; a downloaded tile's
/// cover is its saved file or a placeholder, never a request.
struct DownloadedGroupCell: View {
    @Environment(DownloadStore.self) private var downloads
    @Environment(FavouriteStore.self) private var favourites
    let group: DownloadStore.DownloadGroup

    private var isArtist: Bool { group.kind == .artist }

    /// The album artist an album tile shows under its title; artists get
    /// none, the way the Library artist grid shows them.
    private var subtitle: String? {
        group.kind == .album ? group.item.subtitleAlbumArtist : nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ArtworkImage(
                url: nil,
                localURL: downloads.localArtworkURL(for: group),
                cornerRadius: isArtist ? 500 : 6,
                placeholderSystemImage: isArtist ? "music.mic" : "record.circle.fill"
            )
            .shadow(color: .black.opacity(0.15), radius: 3, y: 2)

            HStack(spacing: 4) {
                if isArtist { Spacer(minLength: 0) }
                Text(group.title)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
                    .multilineTextAlignment(.leading)
                if favourites.isFavourite(group.item) {
                    Image(systemName: "heart.fill")
                        .font(.caption2)
                        .foregroundStyle(.red)
                        .accessibilityLabel("Favourite")
                }
                Spacer(minLength: 0)
            }

            if let subtitle {
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .contentShape(Rectangle())
        .modifier(DownloadedGroupContextMenu(group: group))
    }
}

/// Right-click (macOS) and long-press (iOS / iPadOS) actions for a downloaded
/// group, whether it was downloaded itself or surfaced through another
/// collection. The playback actions match the ones a Library tile offers, but
/// every one is answered from the manifest: Play and Shuffle start the group's
/// songs on disk with playback resolving each to its saved file, Play Next
/// and Add to Queue enqueue them the same way. An album that isn't complete
/// also gets a fill-in action while the server is reachable: the one
/// deliberate, online exception, mirroring the offline playlist detail's
/// refresh button. And removing
/// deletes the group's songs from disk — whatever else required them keeps
/// what it still has, a playlist keeping its membership and warning it is
/// incomplete until refreshed — so the action is offered on every group,
/// borrowed or not. (A grid tile has no swipe; a playlist row does, and this
/// menu works there too.)
private struct DownloadedGroupContextMenu: ViewModifier {
    let group: DownloadStore.DownloadGroup

    @Environment(SessionStore.self) private var session
    @Environment(DownloadStore.self) private var downloads
    @Environment(PlaybackRouter.self) private var playbackRouter

    #if !os(tvOS)
    @State private var isPresentingShare = false
    #endif

    func body(content: Content) -> some View {
        content.contextMenu {
            Button { playbackRouter.surface.play(tracks) } label: { Label("Play", systemImage: "play.fill") }
            Button { playbackRouter.surface.play(tracks, shuffled: true) } label: { Label("Shuffle", systemImage: "shuffle") }
            Button { playbackRouter.surface.playNext(tracks) } label: { Label("Play Next", systemImage: "text.insert") }
            Button { playbackRouter.surface.addToQueue(tracks) } label: { Label("Add to Queue", systemImage: "text.append") }

            if group.kind == .album, !group.isFullyDownloaded, session.serverReachable {
                Divider()
                // Songs already on disk just gain the album's reference,
                // so downloading the album fetches exactly what is missing.
                Button { downloads.download(group.item) } label: {
                    Label("Download Missing Songs", systemImage: "arrow.down.circle")
                }
                .disabled(downloads.isBusy(group.item))
            }

            #if !os(tvOS)
            // The link is built from the saved account, not the server, so
            // sharing works offline like the playback actions above. No
            // system share sheet on tvOS.
            Divider()
            if let transfer = LibraryItemTransfer(item: group.item) {
                Button { LibraryItemTransfer.copyToPasteboard([transfer]) } label: {
                    Label("Copy", systemImage: "doc.on.doc")
                }
            }
            Button { presentShareDialog() } label: {
                Label("Share…", systemImage: "square.and.arrow.up")
            }
            .disabled(group.item.id == nil || session.currentUser == nil)
            #endif

            Divider()
            Button(role: .destructive) { downloads.remove(group.item) } label: {
                Label("Remove Download", systemImage: "trash")
            }
            .disabled(downloads.isBusy(group.item))
        }
        #if !os(tvOS)
        // A downloaded collection drags and copies like its online
        // counterpart; the destination expands it from disk when offline.
        .libraryItemTransferable(group.item)
        .sheet(isPresented: $isPresentingShare) {
            ItemShareDialog(item: group.item)
        }
        #endif
    }

    #if !os(tvOS)
    /// Presentations raised in the same run loop turn as a dismissing context
    /// menu are swallowed, so the dialog waits for the menu to leave the
    /// screen first — the rule the library menus follow.
    private func presentShareDialog() {
        Task {
            try? await Task.sleep(for: .milliseconds(300))
            isPresentingShare = true
        }
    }
    #endif

    /// Resolved when an action is chosen, not on every render: a long list
    /// costs nothing until a menu is used.
    private var tracks: [BaseItemDto] {
        if group.kind == .artist {
            // Album by album, each in the order its detail lists — the same
            // order the artist's own Play button starts.
            return downloads.downloadedAlbums(forArtistID: group.id)
                .flatMap { downloads.tracks(in: $0).inAlbumOrder() }
        }
        if group.kind == .playlist {
            // The user's own order, not the album's.
            return downloads.tracks(for: group.item)
        }
        return downloads.tracks(for: group.item).inAlbumOrder()
    }
}
