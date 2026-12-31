import SwiftUI

/// Shared layout for a "collection of tracks" detail screen (an album or a
/// playlist): a large header with artwork, metadata and Play/Shuffle actions
/// (plus Instant Mix when online), followed by the track list.
struct TrackListDetail: View {
    let headerItem: BaseItemDto
    var subtitle: String?
    /// The library item the subtitle names (the album's artist), so it can be
    /// pushed. Nil for callers with a plain-text subtitle or none.
    var subtitleItem: BaseItemDto?
    var showArtworkInRows = false
    /// Opt-in so playlists, which are user-assembled and carry no genre tags of
    /// their own, don't grow an empty section.
    var showsGenres = false
    /// Opt-in for the same reason: Jellyfin has no "similar playlists" notion,
    /// only `/Albums/{id}/Similar`. Shows a Similar Albums button — in the
    /// toolbar, or the header's action row on tvOS, where the remote cannot
    /// reach toolbar items — that opens ``SimilarItemsSheet``.
    var showsSimilarAlbums = false
    /// Opt-in: an ellipsis button that opens the item's own context menu —
    /// the one its tile offers in the library grids (``ItemContextMenuButton``)
    /// — from the detail screen itself. In the toolbar, or the header's action
    /// row on tvOS, where the remote cannot reach toolbar items. Albums opt
    /// in; playlists and downloaded collections keep their own actions.
    var showsContextMenuButton = false
    var downloaded = false
    
    @Environment(SessionStore.self) private var session
    @Environment(PreferencesStore.self) private var preferences
    @Environment(LibraryCache.self) private var cache
    @Environment(LibraryNavigator.self) private var navigator
    @Environment(DownloadStore.self) private var downloads
    @Environment(PlaylistStore.self) private var playlistStore
    @Environment(PlaybackRouter.self) private var playbackRouter
    @State private var loader = LoadableModel<[BaseItemDto]>([])
    /// The selected rows — playlist entries keyed by entry id
    /// (`playlistItemID`), which stays unique even when the same song is in
    /// the playlist twice; album rows by track id. Selection exists on every
    /// collection — the List's native interactions handle it (click to
    /// select, double-click to play on macOS; tap to play, edit mode to
    /// select on iOS) — for multi-track actions; only server-backed playlists
    /// also support removal and reordering, since albums are disc/track
    /// sorted and downloaded collections are offline copies.
    @State private var selection: Set<String> = []
    /// True while a drag's server replay is still settling, so a second
    /// drag can't race the first one's POSTs and interleave the sequences.
    @State private var isReplayingMoves = false
    /// The remote's wrap-to-top focus target: the header's Play button.
    @FocusState private var isTopFocused: Bool
    /// Whether the Similar Albums sheet is up.
    @State private var isShowingSimilarAlbums = false
    /// A press event for the Remove button's haptic — the queue's Clear
    /// arrangement.
    @State private var removePresses = 0
    /// Whether the header cover's full-artwork zoom is showing.
    @State private var isZoomingArtwork = false
    
    private var tracks: [BaseItemDto] {
        let raw = downloaded
            ? downloads.tracks(for: headerItem)
            : loader.value
        // Download order is a global save counter, so a track first saved by
        // another collection keeps that position here. Albums re-sort by disc
        // then track (missing numbers sink to the end); playlists keep their
        // user-assembled order.
        guard headerItem.itemType == .musicAlbum else { return raw }
        return raw.inAlbumOrder()
    }

    var body: some View {
        // Resolved once for the rows and the selection menu: `trackEntries`
        // re-derives — and for albums re-sorts — the whole list.
        let entries = trackEntries
        List(selection: $selection) {
            Section {
                header
                    // One focus unit for the remote: entering and leaving the
                    // header goes through its full-width frame rather than
                    // the narrow frame of whichever control holds focus.
                    .remoteFocusSection()
                    .listRowInsets(EdgeInsets(top: 16, leading: 16, bottom: 16, trailing: 16))
                    #if !os(tvOS)
                    .listRowSeparator(.hidden)
                    #endif
            }

            Section {
                trackRows(entries: entries)
            }

            if showsGenres {
                Section {
                    GenreChips(
                        genres: headerItem.genreRefs,
                        onWrapDown: focusBottom == .genres ? { isTopFocused = true } : nil
                    )
                    .listRowInsets(EdgeInsets(top: 16, leading: 16, bottom: 16, trailing: 16))
                    #if !os(tvOS)
                    .listRowSeparator(.hidden)
                    #endif
                }
            }
        }
        .listStyle(.plain)
        #if !os(tvOS)
        // The native selection interactions: click to select, double-click to
        // play, and a context menu that acts on the whole selection. tvOS
        // rows keep their press-to-play button and per-row menu.
        .trackListContextMenu(
            entries: entries,
            source: headerItem,
            onRemoveFromPlaylist: isEditablePlaylist ? { removeEntries($0) } : nil
        )
        // ⌘C copies the selection as library items — and as text another app
        // can paste.
        .copyable(LibraryItemTransfer.selected(entries, in: selection))
        // Songs, albums, artists and playlists dropped or pasted here add
        // their songs to this playlist — server-backed playlists only; an
        // album or a downloaded collection has nothing to add to. Permission
        // is judged by the add itself, which reports a read-only playlist.
        .libraryItemDestination(isEnabled: headerItem.itemType == .playlist && !downloaded) { tracks in
            addPastedTracks(tracks)
        }
        #endif
        // Hosted on the list, not the header cover: the cover lives inside a
        // `ViewThatFits` whose candidates swap as the page resizes, and a
        // sheet hosted by the losing candidate would leave with it.
        .sheet(isPresented: $isZoomingArtwork) {
            ArtworkZoomView(
                url: downloaded ? nil : session.library.artworkURL(for: headerItem),
                localURL: downloads.localArtworkURL(for: headerItem)
            )
        }
        // The similar lookup lives behind a button rather than inline in this
        // List: the List's selection context menu would swallow the suggestion
        // tiles' own menus (see ``SimilarItemsSheet``).
        .sheet(isPresented: $isShowingSimilarAlbums) {
            SimilarItemsSheet(kind: .albums, item: headerItem)
        }
        #if os(iOS)
        // The reordering API's container: rows marked `.reorderable()` (the
        // playlist's track rows) can be dragged — alone or, when selected,
        // with the whole selection lifted together as the system's stacked
        // drag previews. Albums have no reorderable rows, so this stays inert
        // for them.
        .reorderContainer(for: TrackEntry.self) { difference in
            // The API declares this closure nonisolated, but a drop is a UI
            // event on the main actor; assert that so the state changes
            // inside are permitted under Swift 6 concurrency.
            MainActor.assumeIsolated {
                moveEntries(within: difference)
            }
        }
        .dragContainerSelection(Array(selection))
        #endif
        .shiftArrowSelection($selection, ids: rowIds)
        .onKeyPress(.escape) {
            selection = []
            return .handled
        }
        #if !os(tvOS)
        // Keyboard platforms need the list itself focusable for the selection
        // keys; on tvOS it would put the whole list ahead of the header's
        // controls in the focus order.
        .focusable()
        #endif
        .overlay {
            // Empty, failed and loading states sit centred over the list
            // rather than in a top row: a `ContentUnavailableView` in a List
            // cell hugs the row's top-left instead of the window's centre.
            if let errorMessage = loader.errorMessage, tracks.isEmpty {
                LoadFailureOverlay(message: errorMessage) {
                    await reload()
                    return loader.errorMessage == nil
                }
            } else if loader.isPending, tracks.isEmpty {
                ProgressView()
            } else if tracks.isEmpty, downloaded || loader.hasLoadedOnce {
                // A downloaded collection never loads, so "loaded once" can't
                // be the condition for its empty state.
                ContentUnavailableView(
                    "No songs",
                    systemImage: headerItem.itemType == .playlist ? "music.note.list" : "square.stack"
                )
            }
        }
        #if !os(tvOS)
        // tvOS renders the navigation title as a large heading over the
        // content — a second copy of the name the header already shows.
        .navigationTitle(headerItem.displayName)
        #endif
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            #if os(iOS)
            // Touch devices need edit mode to select and drag; iPad with a
            // trackpad selects directly, macOS needs no edit mode at all.
            if isEditablePlaylist {
                ToolbarItem { EditButton() }
            }
            #endif
            #if !os(tvOS)
            // On tvOS these live in the header's action row instead — the
            // remote cannot reach toolbar items from the list's focus.
            if !session.isBrowseOnly {
                ToolbarItem { FavouriteButton(item: headerItem) }
            }
            if session.canDownload {
                ToolbarItem { DownloadButton(item: headerItem) }
            }
            if session.canDownload && downloaded && headerItem.itemType == .playlist {
                // A membership snapshot ages. Refreshing is the only way it
                // changes, and it is a deliberate, online-only action — never
                // something browsing downloads does by itself.
                ToolbarItem {
                    Button {
                        downloads.refreshPlaylist(headerItem.id ?? "")
                    } label: {
                        if downloads.isBusy(headerItem) {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: "arrow.clockwise")
                        }
                    }
                    .disabled(!session.serverReachable || downloads.isBusy(headerItem))
                    .help(session.serverReachable
                        ? "Check this playlist for new songs"
                        : "Connect to your server to check this playlist for new songs")
                }
            }
            // An explicit button rather than an inline row: this List's
            // selection context menu would swallow the suggestion tiles' own
            // menus, so the lookup lives in a sheet (``SimilarItemsSheet``).
            if showsSimilarAlbums && preferences.showsSimilarItems {
                ToolbarItem {
                    Button { isShowingSimilarAlbums = true } label: {
                        Label("Similar Albums", systemImage: "rectangle.stack")
                    }
                    .help("Find albums similar to “\(headerItem.displayName)”")
                }
            }
            if showsContextMenuButton {
                ToolbarItem { ItemContextMenuButton(item: headerItem) }
            }
            #endif
            if !session.isBrowseOnly && !selectedTracks.isEmpty {
                ToolbarItem { TrackSelectionMenu(tracks: selectedTracks) }
            }
            if isEditablePlaylist && !selection.isEmpty {
                ToolbarItem {
                    Button(role: .destructive, action: removeSelectedTracks) {
                        Label("Remove \(selection.count) from Playlist", systemImage: "minus.circle")
                    }
                }
            }
        }
        // On the list, not the toolbar button: Remove leaves with the
        // selection it just emptied.
        .sensoryFeedback(.success, trigger: removePresses)
        .loadPlaylistAccess(for: downloaded ? nil : headerItem)
        .task(id: cache.loadKey(headerItem.id)) { await reload() }
        .refreshableWhenAvailable(!downloaded) { await reload() }
        .refreshToolbarItem(isAvailable: showsRefreshToolbarItem) { await reload() }
    }

    /// The toolbar Refresh button stays off tvOS: the remote cannot reach
    /// toolbar items from the list, so the header's action row carries the
    /// refresh instead.
    private var showsRefreshToolbarItem: Bool {
        #if os(tvOS)
        false
        #else
        !downloaded
        #endif
    }

    // MARK: - Track rows

    /// The track section's rows. Rows are ``TrackEntry``s — keyed by an id
    /// unique within the list rather than by position, so a reload that
    /// reorders or replaces the list carries each row's state (the
    /// current-track highlight, a swipe in progress) with the track, not to
    /// row 3 — and selection exists everywhere. Drag reordering only exists
    /// where the user owns the order — a playlist: albums re-sort by disc
    /// and track on every render, so a drag there would fight the sort and
    /// snap straight back, and downloaded collections are offline copies
    /// whose order no server call would change.
    ///
    /// `entries` and `items` are resolved once by the body and passed down:
    /// a `row(...)` call that re-derived them would — for albums — re-sort
    /// the whole list once *per row*, which is what made a 100-track album
    /// stutter. Selection never reaches the rows at all: the List's native
    /// interactions own it, so a selection change leaves every row's inputs
    /// untouched.
    @ViewBuilder
    private func trackRows(entries: [TrackEntry]) -> some View {
        let items = entries.map(\.item)
        if isEditablePlaylist {
            playlistRows(entries: entries, items: items)
        } else {
            ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                row(entry.item, at: index, in: items)
            }
        }
    }

    /// A server-backed playlist's rows: reorderable, with the single tap
    /// belonging to the List's native selection interactions. iOS uses the
    /// reordering API — a drag carries the whole checkmark selection and
    /// stacks the previews under the finger — while macOS keeps `onMove`,
    /// where dragging any selected row moves the whole selection together
    /// with AppKit's native multi-row drag image.
    @ViewBuilder
    private func playlistRows(entries: [TrackEntry], items: [BaseItemDto]) -> some View {
        #if os(iOS)
        ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
            row(entry.item, at: index, in: items)
        }
        .reorderable()
        #elseif os(macOS)
        ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
            row(entry.item, at: index, in: items)
        }
        .onMove(perform: move)
        #else
        // tvOS has no drag-to-reorder; the rows play on select.
        ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
            row(entry.item, at: index, in: items)
        }
        #endif
    }

    /// Every track as a row, keyed by an id unique within the list: the
    /// playlist entry id in playlists (unique even when the same song is in
    /// the playlist twice), the track id everywhere else. A List binds
    /// selection by row id and Jellyfin's ids are optional, so rows carry a
    /// non-optional id here — a String?-keyed row never matches a
    /// `Set<String>` selection. `JellyfinService` rejects id-less payloads,
    /// so the failable init never actually fails.
    private var trackEntries: [TrackEntry] {
        tracks.compactMap { TrackEntry(id: $0.playlistItemID ?? $0.id, item: $0) }
    }

    /// One track row. `items` comes in precomputed from the rows' builder —
    /// never re-derived here.
    private func row(_ track: BaseItemDto, at index: Int, in items: [BaseItemDto]) -> some View {
        TrackRow(
            track: track,
            showArtwork: showArtworkInRows,
            tapBehavior: rowTapBehavior,
            allowsDrag: !isEditablePlaylist,
            onRemoveFromPlaylist: isEditablePlaylist ? { removeFromPlaylist(track) } : nil,
            onWrapDown: focusBottom == .tracks && index == items.count - 1 ? { isTopFocused = true } : nil
        ) {
            playbackRouter.surface.play(items, startAt: index, source: headerItem)
        }
        .remotePlayAction { playbackRouter.surface.play(items, startAt: index, source: headerItem) }
    }

    /// On tvOS the single press belongs to playback: there is no selection
    /// gesture to give it to — no edit mode, no drag, no keyboard — so rows
    /// play on select, as the tvOS branch of ``playlistRows`` intends.
    private var rowTapBehavior: TrackRow.TapBehavior {
        #if os(tvOS)
        .play
        #else
        .select
        #endif
    }

    /// The page's bottom-most focus section, where a down press wraps back to
    /// the header's controls. Genres only exist when the item carries any.
    private var focusBottom: FocusBottom {
        if showsGenres && !headerItem.genreRefs.isEmpty { return .genres }
        return .tracks
    }

    private enum FocusBottom { case tracks, genres }

    // MARK: - Header

    /// The header cover's width in the side-by-side layout.
    private static let headerArtworkWidth: CGFloat = 180

    private var header: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .bottom, spacing: 20) {
                artwork.frame(width: Self.headerArtworkWidth * ArtworkImage.sizeMultiplier,
                              height: Self.headerArtworkWidth * ArtworkImage.sizeMultiplier)
                info(alignment: .leading)
                Spacer(minLength: 0)
            }
            VStack(spacing: 16) {
                artwork.frame(maxWidth: 240 * ArtworkImage.sizeMultiplier)
                info(alignment: .center)
            }
        }
    }

    private var artwork: some View {
        /// Downloaded collections show the cover saved alongside their songs;
        /// the server is never asked for it.
        var localArtworkURL: URL? { downloads.localArtworkURL(for: headerItem) }
        return Button {
            isZoomingArtwork = true
        } label: {
            ArtworkImage(
                url: downloaded ? nil : session.library.artworkURL(for: headerItem, size: 500),
                localURL: localArtworkURL,
                cornerRadius: 8,
                placeholderSystemImage: headerItem.itemType == .playlist ? "music.note.list" : "square.stack"
            )
            .shadow(color: .black.opacity(0.2), radius: 8, y: 4)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("View artwork")
    }

    private func info(alignment: HorizontalAlignment) -> some View {
        VStack(alignment: alignment, spacing: 6) {
            Text(headerItem.displayName)
                .font(.title.bold())
                .lineLimit(3)
                .multilineTextAlignment(alignment == .center ? .center : .leading)
            if let subtitle {
                // A plain Button pushing through ``LibraryNavigator``, not a
                // `NavigationLink`: the subtitle sits in the header's List
                // row, where a `NavigationLink` would make the whole row one
                // tap target. Same reason as the chips in ``GenreChips``.
                if let subtitleItem {
                    Button {
                        navigator.open(subtitleItem)
                    } label: {
                        subtitleText(subtitle)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Open artist \(subtitle)")
                } else {
                    subtitleText(subtitle)
                }
            }
            Text(metaLine)
                .font(.subheadline)
                .foregroundStyle(.secondary)
            if showsIncompleteWarning {
                // Songs can be removed from under a saved playlist — the
                // membership record outlives the files. The refresh button in
                // the toolbar is the way back to a complete copy.
                Text("This playlist is incomplete. You can use the refresh button to update it from the server.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(alignment == .center ? .center : .leading)
            }
            if !session.isBrowseOnly {
                actions
                    .padding(.top, 6)
            }
        }
        .frame(maxWidth: alignment == .center ? .infinity : nil,
               alignment: alignment == .center ? .center : .leading)
    }

    private var actions: some View {
        HStack(spacing: 12) {
            playButton

            Button {
                playbackRouter.surface.play(tracks, shuffled: true, source: headerItem)
            } label: {
                Image(systemName: "shuffle")
            }
            .buttonStyle(.bordered)
            .disabled(tracks.isEmpty)

            if !downloaded {
                InstantMixButton(item: headerItem)
                    .labelStyle(.iconOnly)
                    .buttonStyle(.bordered)
            }
            #if os(tvOS)
            // The top bar's actions live here on tvOS: toolbar items sit in a
            // focus environment the remote cannot reach from the list, so
            // they join the header's controls, where left/right finds them —
            // the same arrangement the artist page's header uses. No download
            // toggle: tvOS can purge downloaded files without warning, so the
            // feature is hidden there — and with no Downloads section, no
            // downloaded collection ever opens to need its refresh either.
            FavouriteButton(item: headerItem)
            if showsContextMenuButton {
                ItemContextMenuButton(item: headerItem)
                    .buttonStyle(.bordered)
            }
            Button {
                Task { await reload() }
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .buttonStyle(.bordered)
            .help("Refresh")
            if showsSimilarAlbums && preferences.showsSimilarItems {
                Button { isShowingSimilarAlbums = true } label: {
                    Image(systemName: "rectangle.on.rectangle")
                }
                .buttonStyle(.bordered)
                .help("Similar Albums")
            }
            #endif
        }
    }

    /// The header's Play button — the remote's wrap-to-top focus target.
    @ViewBuilder private var playButton: some View {
        let button = Button {
            playbackRouter.surface.play(tracks, source: headerItem)
        } label: {
            Image(systemName: "play.fill")
        }
        .buttonStyle(.borderedProminent)
        .disabled(tracks.isEmpty)
        #if os(tvOS)
        button.focused($isTopFocused)
        #else
        button
        #endif
    }

    private func subtitleText(_ text: String) -> some View {
        Text(text)
            .font(.title3)
            .foregroundStyle(.secondary)
            .lineLimit(2)
    }

    private var metaLine: String {
        var parts: [String] = []
        if let year = headerItem.productionYear { parts.append(String(year)) }
        let count = tracks.isEmpty ? headerItem.childCount : tracks.count
        parts.append(Format.songCount(count))
        let total = tracks.compactMap(\.runtimeSeconds).reduce(0, +)
        if total > 0 { parts.append(Format.duration(total)) }
        if downloaded {
            // How much space this collection's files take up on disk — a
            // downloaded collection's detail is where its own size shows.
            let bytes = downloads.byteCount(for: headerItem)
            if bytes > 0 { parts.append(Format.byteCount(bytes)) }
        }
        return parts.joined(separator: " • ")
    }

    /// Whether the header should warn that a downloaded playlist's songs are
    /// not all on disk; see ``DownloadStore/isPlaylistIncomplete(_:)``.
    private var showsIncompleteWarning: Bool {
        downloaded && headerItem.itemType == .playlist && downloads.isPlaylistIncomplete(headerItem)
    }

    // MARK: - Loading

    /// Playlists are the only collection whose order the user owns — albums
    /// are disc/track sorted, and downloaded collections are offline copies
    /// whose order no server call would change. Only an editable,
    /// server-backed playlist gets drag reordering and batch removal; row
    /// selection itself exists on every collection.
    private var isEditablePlaylist: Bool {
        !downloaded && !session.isBrowseOnly && playlistStore.editAccess(for: headerItem) == .editable
    }

    private func removeFromPlaylist(_ track: BaseItemDto) {
        removeEntries([track])
    }

    /// Removes the entries the selection menu acts on — the whole selection
    /// on macOS, and on iOS also the single row a long-press targeted.
    private func removeEntries(_ tracks: [BaseItemDto]) {
        removeEntryIds(tracks.compactMap(\.playlistItemID))
    }

    private func removeEntryIds(_ entryIds: [String]) {
        guard isEditablePlaylist, !entryIds.isEmpty else { return }
        Task {
            // Failed removes surface as the tracks simply surviving the
            // reload; no separate error UI.
            try? await playlistStore.removeFromPlaylist(playlistId: headerItem.id, entryIds: entryIds)
            await reload()
        }
    }

    /// Adds the songs a drop or paste resolved to, then reloads to show them.
    /// The store judges edit permission and records the outcome; a read-only
    /// playlist or a failed write lands in the root-hosted alert.
    private func addPastedTracks(_ tracks: [BaseItemDto]) {
        let itemIds = tracks.compactMap(\.id)
        guard !itemIds.isEmpty else { return }
        Task {
            do {
                try await playlistStore.add(itemIds: itemIds, toPlaylistWithId: headerItem.id)
                await reload()
            } catch where !error.isCancellation {
                playlistStore.presentActionError(error.userFacingMessage)
            } catch {}
        }
    }

    private func reload() async {
        // A downloaded collection reads the manifest. There is nothing to fetch,
        // and fetching is exactly what made a downloaded playlist unloadable
        // offline.
        guard !downloaded else { return }
        await loader.load { try await session.library.tracks(for: headerItem) }
    }

    /// The ids the track rows are keyed by, in list order — what
    /// shift-arrow's range spans. Playlists key rows by playlist entry id;
    /// every other collection by track id.
    private var rowIds: [String] {
        trackEntries.map(\.id)
    }

    /// The selected tracks in list order — what selection actions act on.
    private var selectedTracks: [BaseItemDto] {
        trackEntries.filter { selection.contains($0.id) }.map(\.item)
    }

    // MARK: - Playlist editing

    /// Commits a reorder — a drag on macOS (`onMove`) or a drop on iOS (the
    /// reordering API) — by applying it locally first, so the drag feels
    /// instant, then replaying it on the server, which only understands one
    /// entry move per request (``movePlan(from:to:)``).
    private func commitReorder(to reordered: [BaseItemDto]) {
        // A drag racing the previous drag's still-in-flight replay would
        // interleave two POST sequences and corrupt the order, so drags that
        // arrive before the server has settled are refused — their rows snap
        // back to the settled arrangement.
        guard isEditablePlaylist, !isReplayingMoves else { return }
        isReplayingMoves = true
        let before = tracks
        loader.mutate { $0 = reordered }
        let after = tracks
        Task {
            await replay(Self.movePlan(from: before, to: after))
            // The optimistic move is already on screen, so success and
            // failure share one outcome — the reload shows the server's
            // arrangement, which confirms the drag or snaps the list back if
            // a move was rejected. No separate error UI for either.
            await reload()
            isReplayingMoves = false
        }
    }

    #if os(macOS)
    /// `onMove`'s drag. The offsets index the playlist's entries; a
    /// multi-row drag arrives as one source set — dragging any selected row
    /// drags the whole selection.
    private func move(from source: IndexSet, to destination: Int) {
        var entries = trackEntries
        entries.move(fromOffsets: source, toOffset: destination)
        commitReorder(to: entries.map(\.item))
    }
    #endif

    #if os(iOS)
    /// The reordering API's drop: the dragged entries land before an anchor
    /// entry or at the end of the list.
    private func moveEntries(within difference: ReorderDifference<String, ReorderableSingleCollectionIdentifier>) {
        let position: PlaylistDropPosition
        switch difference.destination.position {
        case .before(let anchor): position = .before(anchor)
        case .end: position = .end
        }
        commitReorder(to: Self.reordered(trackEntries, moving: difference.sources, to: position).map(\.item))
    }
    #endif

    /// Performs the plan's moves in order, stopping at the first failure:
    /// every move is issued against the arrangement the previous one left
    /// behind, so nothing after a failure is meaningful.
    private func replay(_ ops: [PlaylistMoveOp]) async {
        for op in ops {
            do {
                try await playlistStore.moveInPlaylist(
                    playlistId: headerItem.id,
                    entryId: op.entryId,
                    to: op.index
                )
            } catch {
                return
            }
        }
    }

    /// Removes every selected entry in one request, then refreshes.
    private func removeSelectedTracks() {
        guard isEditablePlaylist else { return }
        let entryIds = trackEntries
            .filter { selection.contains($0.id) }
            .compactMap(\.item.playlistItemID)
        guard !entryIds.isEmpty else { return }
        selection = []
        removePresses += 1
        removeEntryIds(entryIds)
    }

    /// One single-entry move the server must perform to replay a drag.
    struct PlaylistMoveOp: Equatable {
        let entryId: String
        let index: Int
    }

    /// The single-entry moves that turn `before` into `after`.
    ///
    /// A multi-row drag — possible whenever selection is active — cannot be
    /// expressed as one Jellyfin request, so the general strategy walks target
    /// positions front to back and moves the entry that belongs at each
    /// position into place: every step leaves the positions before `target`
    /// final, and inserting at `target` never disturbs them again. That is also
    /// why indices can't be precomputed from `after` alone — each move is
    /// issued against the arrangement the previous move left behind.
    ///
    /// A single-row drag (the overwhelmingly common case) is detected up front
    /// and collapses to one request; without that, dragging a song from the
    /// top of a long playlist to the bottom would issue a move for every row
    /// it passed.
    ///
    /// Entries without a `playlistItemID` — servers predating playlist entries
    /// — contribute no move; the next reload re-synchronizes those lists.
    static func movePlan(from before: [BaseItemDto], to after: [BaseItemDto]) -> [PlaylistMoveOp] {
        guard before.count == after.count, !before.isEmpty else { return [] }
        if let single = Self.singleEntryMove(from: before, to: after) {
            return [single]
        }

        var simulation = before
        var ops: [PlaylistMoveOp] = []
        for target in simulation.indices {
            guard simulation[target].playlistEntryKey != after[target].playlistEntryKey,
                  let current = simulation.firstIndex(where: { $0.playlistEntryKey == after[target].playlistEntryKey })
            else { continue }
            let entry = simulation.remove(at: current)
            simulation.insert(entry, at: target)
            if let entryId = entry.playlistItemID {
                ops.append(PlaylistMoveOp(entryId: entryId, index: target))
            }
        }
        return ops
    }

    /// The single move that turns `before` into `after`, when `after` is
    /// exactly `before` with one row removed and reinserted; nil otherwise.
    private static func singleEntryMove(from before: [BaseItemDto], to after: [BaseItemDto]) -> PlaylistMoveOp? {
        // The moved row starts or ends inside the window where the two orders
        // disagree, so only rows there can be candidates.
        for index in before.indices where before[index].playlistEntryKey != after[index].playlistEntryKey {
            let entry = before[index]
            guard let target = after.firstIndex(where: { $0.playlistEntryKey == entry.playlistEntryKey }),
                  let entryId = entry.playlistItemID
            else { continue }
            var candidate = before
            candidate.remove(at: index)
            candidate.insert(entry, at: target)
            if candidate.map(\.playlistEntryKey) == after.map(\.playlistEntryKey) {
                return PlaylistMoveOp(entryId: entryId, index: target)
            }
        }
        return nil
    }

    /// Where a reorder drop lands, in the vocabulary of the entries list.
    enum PlaylistDropPosition: Equatable {
        /// Immediately before the entry with this id.
        case before(String)
        /// At the end of the list.
        case end
    }

    /// The entry list after a reorder drop: the dragged entries leave their
    /// positions and reinsert — in drag order — before the anchor entry, or
    /// at the end. Every other entry keeps both its order and its position
    /// relative to them.
    static func reordered(
        _ entries: [TrackEntry],
        moving sources: [String],
        to position: PlaylistDropPosition
    ) -> [TrackEntry] {
        // A repeated source id would otherwise duplicate the entry.
        var seen = Set<String>()
        let dragged = sources.filter { seen.insert($0).inserted }
        let moving = Set(dragged)
        let moved = dragged.compactMap { id in entries.first { $0.id == id } }
        var result = entries.filter { !moving.contains($0.id) }
        switch position {
        case .end:
            result.append(contentsOf: moved)
        case .before(let anchor):
            if let index = result.firstIndex(where: { $0.id == anchor }) {
                result.insert(contentsOf: moved, at: index)
            } else {
                // The anchor is gone (a concurrent edit); keeping the dragged
                // entries in the list matters more than where exactly.
                result.append(contentsOf: moved)
            }
        }
        return result
    }
}

/// One row of a track list: the track plus the non-optional id the row is
/// keyed by within its list — the Jellyfin playlist entry id in playlists,
/// where ordering, selection, removal and the move endpoint all operate on
/// entries (so the same song twice is two distinct rows), and the track id
/// everywhere else. A List binds selection by row id, and Jellyfin's ids are
/// optional, so track rows carry their id here: a String?-keyed row never
/// matches a `Set<String>` selection.
struct TrackEntry: Identifiable, Hashable {
    let id: String
    let item: BaseItemDto

    init?(id: String?, item: BaseItemDto) {
        guard let id else { return nil }
        self.id = id
        self.item = item
    }

    /// Tracks as rows keyed by track id, for lists that are not playlists.
    static func rows(_ tracks: [BaseItemDto]) -> [TrackEntry] {
        tracks.compactMap { TrackEntry(id: $0.id, item: $0) }
    }

    static func == (lhs: TrackEntry, rhs: TrackEntry) -> Bool { lhs.id == rhs.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

extension BaseItemDto {
    /// A playlist row's identity: the playlist entry id when the item came
    /// from a playlist (unique even when the same song is in the playlist
    /// twice), otherwise the item id.
    var playlistEntryKey: String? { playlistItemID ?? id }
}

extension Array where Element == BaseItemDto {
    /// Tracks in the order an album lists them: disc, then track number, then
    /// name, with missing numbers sinking to the end. Shared between the album
    /// detail's rows and the downloaded-album queue menu, so what gets queued
    /// plays in the order the screen showed.
    func inAlbumOrder() -> [BaseItemDto] {
        sorted {
            ($0.parentIndexNumber ?? .max, $0.indexNumber ?? .max, $0.sortName ?? "")
                < ($1.parentIndexNumber ?? .max, $1.indexNumber ?? .max, $1.sortName ?? "")
        }
    }

    /// Tracks ordered the way the server orders them for the same sort: the
    /// field first, then `SortName` as the final tiebreak. For track lists
    /// that are already on disk and sorted where they are shown, like the
    /// Downloads songs list.
    func sorted(by field: SortBy, order: SortOrder) -> [BaseItemDto] {
        let ascending = order == .ascending
        return sorted { lhs, rhs in
            ascending ? Self.precedes(lhs, rhs, by: field) : Self.precedes(rhs, lhs, by: field)
        }
    }

    /// One comparison for ``sorted(by:order:)``: the field's own order, with
    /// `SortName` as the final tiebreak (omitting the server's intermediate
    /// `PremiereDate` tiebreak on `albumArtist` and `productionYear`). A field
    /// the track lacks counts as empty or oldest, so it keeps its place
    /// whichever side it is on. `random` scrambles by id hash instead: a
    /// stable shuffle that re-rolls each launch. Shared with the Downloads
    /// grids, which run it over each derived group's stand-in item.
    static func precedes(_ lhs: BaseItemDto, _ rhs: BaseItemDto, by field: SortBy) -> Bool {
        func tiebreak() -> Bool {
            (lhs.sortName ?? lhs.name ?? "") < (rhs.sortName ?? rhs.name ?? "")
        }
        func compare<T: Comparable>(_ a: T, _ b: T) -> Bool {
            a == b ? tiebreak() : a < b
        }
        switch field {
        case .random:
            return (lhs.id ?? "").hashValue < (rhs.id ?? "").hashValue
        case .sortName:
            return tiebreak()
        case .artist:
            return compare(lhs.artists?.first ?? "", rhs.artists?.first ?? "")
        case .albumArtist:
            return compare(lhs.albumArtist ?? "", rhs.albumArtist ?? "")
        case .albumArtistTrackOrder:
            return compare(lhs.albumArtistSort, rhs.albumArtistSort)
        case .albumTrackOrder:
            // The server's Album,ParentIndexNumber,IndexNumber,SortName:
            // album by album, each album's tracks in disc/track order.
            let lhsKey = (lhs.album ?? "", lhs.parentIndexNumber ?? .max, lhs.indexNumber ?? .max)
            let rhsKey = (rhs.album ?? "", rhs.parentIndexNumber ?? .max, rhs.indexNumber ?? .max)
            return lhsKey == rhsKey ? tiebreak() : lhsKey < rhsKey
        case .album:
            return compare(lhs.album ?? "", rhs.album ?? "")
        case .dateCreated:
            return compare(lhs.dateCreated ?? .distantPast, rhs.dateCreated ?? .distantPast)
        case .premiereDate:
            return compare(lhs.premiereDate ?? .distantPast, rhs.premiereDate ?? .distantPast)
        case .datePlayed:
            return compare(lhs.userData?.lastPlayedDate ?? .distantPast, rhs.userData?.lastPlayedDate ?? .distantPast)
        case .playCount:
            return compare(lhs.userData?.playCount ?? 0, rhs.userData?.playCount ?? 0)
        case .productionYear:
            return compare(lhs.productionYear ?? 0, rhs.productionYear ?? 0)
        case .communityRating:
            return compare(lhs.communityRating ?? 0, rhs.communityRating ?? 0)
        case .runtime:
            return compare(lhs.runTimeTicks ?? 0, rhs.runTimeTicks ?? 0)
        case .discAndTrack:
            let lhsDisc = (lhs.parentIndexNumber ?? .max, lhs.indexNumber ?? .max)
            let rhsDisc = (rhs.parentIndexNumber ?? .max, rhs.indexNumber ?? .max)
            return lhsDisc == rhsDisc ? tiebreak() : lhsDisc < rhsDisc
        }
    }
}
