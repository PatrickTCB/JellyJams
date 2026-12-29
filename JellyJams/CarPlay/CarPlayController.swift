#if os(iOS)
import CarPlay
import Observation
import UIKit

/// Builds and drives the CarPlay interface.
///
/// A single shared instance is configured from the SwiftUI app — which owns the
/// service objects — and connected from ``CarPlaySceneDelegate`` when CarPlay
/// attaches. The root is a ``CPTabBarTemplate`` with Home (the default tab,
/// the user's pinned items), Favourites, Downloads and Library. Each tab is a
/// ``CPListTemplate`` whose rows push item lists; selecting a track starts
/// playback and presents the system Now Playing template.
@MainActor
final class CarPlayController: NSObject {
    static let shared = CarPlayController()

    private weak var interfaceController: CPInterfaceController?

    private var session: SessionStore?
    private var player: PlayerController?
    private var downloads: DownloadStore?
    private var pinnedItems: PinnedItemsStore?
    private weak var handover: HandoverService?
    private var favourites: FavouriteStore?
    private var bans: BanStore?

    /// The custom buttons currently installed on the system Now Playing
    /// template. Strong references keep the buttons alive for as long as the
    /// template displays them; cleared on disconnect along with the
    /// template's button array.
    private var nowPlayingBanButton: CPNowPlayingImageButton?
    private var nowPlayingFavouriteButton: CPNowPlayingImageButton?

    /// The Home tab's list and the observations that keep it current. All
    /// belong to one CarPlay connection: the template is rebuilt on every
    /// connect, and the observations end on disconnect so a detached template
    /// is never updated and a reconnect starts observing afresh.
    private var homeTemplate: CPListTemplate?
    private var connectionObservations: [Task<Void, Never>] = []
    /// A pin refresh in flight, so a second trigger landing mid-request does
    /// not start another one.
    private var isRefreshingPins = false
    /// The alert on screen and those waiting behind it; CarPlay shows one
    /// modal template at a time.
    private var presentedAlert: CPAlertTemplate?
    private var pendingAlerts: [CPAlertTemplate] = []

    private override init() {
        super.init()
    }

    /// Captures the app's service objects. Called from the SwiftUI app; the
    /// references are read lazily by the handlers, so a template can be built
    /// before or after this runs.
    func configure(session: SessionStore, player: PlayerController, downloads: DownloadStore, pinnedItems: PinnedItemsStore, handover: HandoverService, favourites: FavouriteStore, bans: BanStore) {
        self.session = session
        self.player = player
        self.downloads = downloads
        self.pinnedItems = pinnedItems
        self.handover = handover
        self.favourites = favourites
        self.bans = bans
        // Sign-in can happen while the car is attached. Rebuild the tabs
        // with this account's permissions, just as on a fresh connection.
        installRootTemplate()
    }

    func connect(_ interfaceController: CPInterfaceController) {
        self.interfaceController = interfaceController
        // The car is where the listener is now: every CarPlay template drives
        // this phone's own player, so attaching steers back to local control
        // — the same end of monitoring as the handover menu's own-device row.
        // A no-op when nothing remote is being controlled.
        handover?.returnToLocal()
        installRootTemplate()
    }

    private func installRootTemplate() {
        guard let interfaceController else { return }
        connectionObservations.forEach { $0.cancel() }
        connectionObservations = []
        interfaceController.setRootTemplate(rootTemplate(), animated: false, completion: nil)
        observePinnedItems()
        installNowPlayingButtons()
        if let player {
            connectionObservations.append(Task { [weak self] in
                for await message in Observations({ player.errorMessage }) {
                    if let message, !player.canRetryPlayback { self?.showAlert(message) }
                }
            })
        }
    }

    func disconnect(_ interfaceController: CPInterfaceController) {
        if self.interfaceController === interfaceController {
            self.interfaceController = nil
            homeTemplate = nil
            connectionObservations.forEach { $0.cancel() }
            connectionObservations = []
            presentedAlert = nil
            pendingAlerts = []
            nowPlayingBanButton = nil
            nowPlayingFavouriteButton = nil
            CPNowPlayingTemplate.shared.updateNowPlayingButtons([])
        }
    }

    // MARK: - Root

    private func rootTemplate() -> CPTabBarTemplate {
        let home = makeHomeTemplate()

        let favourites = CPListTemplate(title: "Favourites", sections: [
            CPListSection(items: [
                shuffleItem("Shuffle Favourite Songs") { [weak self] in
                    self?.shuffleOnline(.favouriteSongs)
                },
            ]),
            CPListSection(items: [
                navItem("Albums", systemImage: "record.circle") { [weak self] in
                    self?.pushOnlineList(title: "Favourite Albums", query: LibraryQuery(list: .favouriteAlbums))
                },
                navItem("Artists", systemImage: "music.mic") { [weak self] in
                    self?.pushOnlineList(title: "Favourite Artists", query: LibraryQuery(list: .favouriteArtists))
                },
                navItem("Playlists", systemImage: "music.note.list") { [weak self] in
                    self?.pushOnlineList(title: "Favourite Playlists", query: LibraryQuery(list: .favouritePlaylists))
                },
            ]),
        ])

        let downloads = CPListTemplate(title: "Downloads", sections: [
            CPListSection(items: [
                shuffleItem("Shuffle All Downloads") { [weak self] in
                    self?.shuffleDownloads()
                },
            ]),
            CPListSection(items: [
                navItem("Albums", systemImage: "record.circle") { [weak self] in
                    self?.pushDownloadedGroups(kind: .album, title: "Albums")
                },
                navItem("Artists", systemImage: "music.mic") { [weak self] in
                    self?.pushDownloadedGroups(kind: .artist, title: "Artists")
                },
                navItem("Playlists", systemImage: "music.note.list") { [weak self] in
                    self?.pushDownloadedGroups(kind: .playlist, title: "Playlists")
                },
            ]),
        ])
        if let message = session?.currentUser?.downloadsDisabledMessage {
            downloads.updateSections([])
            downloads.emptyViewTitleVariants = ["Downloads Disabled"]
            downloads.emptyViewSubtitleVariants = [message]
        }

        let library = CPListTemplate(title: "Library", sections: [
            CPListSection(items: [
                shuffleItem("Shuffle Songs") { [weak self] in
                    self?.shuffleOnline(.songs)
                },
            ]),
            CPListSection(items: [
                navItem("Playlists", systemImage: "music.note.list") { [weak self] in
                    self?.pushOnlineList(title: "Playlists", query: LibraryQuery(list: .playlists))
                },
                navItem("Albums", systemImage: "record.circle") { [weak self] in
                    self?.pushOnlineList(title: "Albums", query: LibraryQuery(list: .albums))
                },
                navItem("Artists", systemImage: "music.mic") { [weak self] in
                    self?.pushOnlineList(title: "Artists", query: LibraryQuery(list: .artists))
                },
                navItem("Songs", systemImage: "music.note") { [weak self] in
                    self?.pushOnlineSongs()
                },
            ]),
        ])

        let tabBar = CPTabBarTemplate(templates: [home, favourites, downloads, library])
        tabBar.delegate = self
        return tabBar
    }

    // MARK: - Home (pinned items)

    private func makeHomeTemplate() -> CPListTemplate {
        let template = CPListTemplate(title: "Home", sections: [])
        template.emptyViewTitleVariants = ["Nothing pinned"]
        homeTemplate = template
        return template
    }

    /// Mirrors the store onto the Home tab. Runs once the store and the
    /// template are both in place — whichever of `configure` and `connect`
    /// lands second — and each observation's first value covers the state
    /// that is already current: rows from the entries as they stand, a
    /// resolve for the pins as they stand. From then on the store drives
    /// both, so pins made, removed or resolved on the phone while CarPlay is
    /// connected update the car's rows live — including a sign-in that
    /// happens after the car is already showing Home.
    private func observePinnedItems() {
        guard let pinnedItems, let homeTemplate else { return }
        connectionObservations.append(Task { [weak self] in
            for await entries in Observations({ pinnedItems.entries }) {
                guard let self else { return }
                homeTemplate.updateSections([CPListSection(items: entries.map { self.pinnedRow($0) })])
            }
        })
        // The pin set itself changing — a sign-in restoring pins, a pin made
        // or removed anywhere in the app — is the resolve trigger. Refresh
        // only ever rewrites entries, so this cannot feed itself.
        connectionObservations.append(Task { [weak self] in
            for await pins in Observations({ pinnedItems.pins }) {
                guard !pins.isEmpty else { continue }
                self?.refreshPins()
            }
        })
    }

    /// Resolves the pins against the server the way the phone's Home does on
    /// appear: whenever the pin set changes and whenever the Home tab is
    /// selected.
    private func refreshPins() {
        guard !isRefreshingPins, let pinnedItems, let session else { return }
        isRefreshingPins = true
        Task {
            await pinnedItems.refresh(using: session.library)
            self.isRefreshingPins = false
        }
    }

    /// A row for one pin. A resolved pin browses like any other collection
    /// row; an unresolved or missing one is shown from its stored name under a
    /// kind placeholder — the car's take on the phone's `UnresolvedPinTile` —
    /// and a tap asks the server about it now.
    private func pinnedRow(_ entry: PinnedItemsStore.Entry) -> CPListItem {
        switch entry.state {
        case .resolved(let item):
            return collectionItem(item) { [weak self] in
                self?.pushOnlineCollection(item)
            }
        case .unresolved:
            return unresolvedPinnedRow(entry, isMissing: false)
        case .missing:
            return unresolvedPinnedRow(entry, isMissing: true)
        }
    }

    private func unresolvedPinnedRow(_ entry: PinnedItemsStore.Entry, isMissing: Bool) -> CPListItem {
        let item = CPListItem(
            text: entry.pin.name,
            detailText: isMissing ? "Unavailable" : nil,
            image: UIImage(systemName: placeholderSystemImage(for: entry.pin.kind))
        )
        item.accessoryType = .disclosureIndicator
        item.handler = { [weak self] _, completion in
            self?.usePinned(entry)
            completion()
        }
        return item
    }

    /// The same placeholders the phone's unresolved pin tiles use.
    private func placeholderSystemImage(for kind: PinnedItemsStore.Kind) -> String {
        switch kind {
        case .album: "record.circle.fill"
        case .artist: "music.mic"
        case .playlist: "music.note.list"
        }
    }

    /// A tap on a pin the server has not currently resolved: ask about it
    /// now. Answered present, the item opens; answered gone, the removal of
    /// the pin is offered — the same conversation the phone's pinned row has,
    /// with the confirmation dialog replaced by an alert because action
    /// sheets are unavailable while driving.
    private func usePinned(_ entry: PinnedItemsStore.Entry) {
        guard let pinnedItems, let session else { return }
        Task {
            switch await pinnedItems.use(entry, using: session.library) {
            case .resolved(let item):
                pushOnlineCollection(item)
            case .missing:
                offerPinRemoval(entry.pin)
            case .unavailable(let message):
                showAlert(message)
            case .cancelled:
                break
            }
        }
    }

    private func offerPinRemoval(_ pin: PinnedItemsStore.PinnedItem) {
        guard interfaceController != nil else { return }
        let alert = CPAlertTemplate(
            titleVariants: ["“\(pin.name)” no longer exists on your server."],
            actions: [
                CPAlertAction(title: "Remove Pin", style: .destructive) { [weak self] _ in
                    self?.pinnedItems?.unpin(pin)
                    self?.dismissAlert()
                },
                CPAlertAction(title: "Keep Pin", style: .cancel) { [weak self] _ in
                    self?.dismissAlert()
                },
            ]
        )
        enqueue(alert)
    }

    /// A one-button alert, for a failure with nowhere else to surface in the
    /// car — the phone presents these through the root-hosted action alert.
    private func showAlert(_ message: String) {
        guard interfaceController != nil else { return }
        let alert = CPAlertTemplate(
            titleVariants: [message],
            actions: [
                CPAlertAction(title: "OK", style: .cancel) { [weak self] _ in
                    self?.dismissAlert()
                },
            ]
        )
        enqueue(alert)
    }

    /// CarPlay allows only one modal template at a time and raises an
    /// exception if another is presented on top, so alerts wait their turn.
    /// An alert matching one already showing or waiting is dropped, so a
    /// flapping connection doesn't stack up identical failures.
    private func enqueue(_ alert: CPAlertTemplate) {
        let isDuplicate = ([presentedAlert].compactMap { $0 } + pendingAlerts)
            .contains { $0.titleVariants == alert.titleVariants }
        guard !isDuplicate else { return }
        pendingAlerts.append(alert)
        presentNextAlert()
    }

    private func presentNextAlert() {
        guard presentedAlert == nil, let interfaceController, !pendingAlerts.isEmpty else { return }
        let alert = pendingAlerts.removeFirst()
        presentedAlert = alert
        interfaceController.presentTemplate(alert, animated: true) { [weak self] success, _ in
            Task { @MainActor in
                guard let self, !success, self.presentedAlert === alert else { return }
                self.presentedAlert = nil
                self.presentNextAlert()
            }
        }
    }

    private func dismissAlert() {
        guard let interfaceController else { return }
        interfaceController.dismissTemplate(animated: true) { [weak self] _, _ in
            Task { @MainActor in
                self?.presentedAlert = nil
                self?.presentNextAlert()
            }
        }
    }

    // MARK: - Row builders

    /// A "Shuffle" row shown at the top of the Favourites, Downloads, and
    /// Library tabs, above the navigation rows.
    private func shuffleItem(_ title: String, action: @escaping () -> Void) -> CPListItem {
        let item = CPListItem(text: title, detailText: nil, image: UIImage(systemName: "shuffle"))
        item.isEnabled = session?.isBrowseOnly != true
        item.handler = { _, completion in
            action()
            completion()
        }
        return item
    }

    /// A row that pushes another list template when tapped.
    private func navItem(_ title: String, systemImage: String, action: @escaping () -> Void) -> CPListItem {
        let item = CPListItem(text: title, detailText: nil, image: UIImage(systemName: systemImage))
        item.accessoryType = .disclosureIndicator
        item.handler = { _, completion in
            action()
            completion()
        }
        return item
    }

    /// A collection row (album/artist/playlist) with artwork and a detail push.
    private func collectionItem(_ item: BaseItemDto, onTap: @escaping () -> Void) -> CPListItem {
        let listItem = CPListItem(text: item.displayName, detailText: detailText(for: item))
        listItem.accessoryType = .disclosureIndicator
        listItem.handler = { _, completion in
            onTap()
            completion()
        }
        loadArtwork(item, into: listItem)
        return listItem
    }

    /// Rows for a track list: tapping a row plays the list from that index.
    private func trackItems(_ tracks: [BaseItemDto]) -> [CPListItem] {
        tracks.enumerated().map { index, track in
            let item = CPListItem(text: track.displayName, detailText: track.subtitleArtist)
            item.isEnabled = session?.isBrowseOnly != true
            item.handler = { [weak self] _, completion in
                self?.play(tracks, startAt: index)
                completion()
            }
            return item
        }
    }

    private func detailText(for item: BaseItemDto) -> String? {
        switch item.itemType {
        case .musicAlbum: return item.subtitleAlbumArtist
        default: return nil
        }
    }

    // MARK: - Online (favourites & library)

    private func pushOnlineList(title: String, query: LibraryQuery) {
        guard let session else { return }
        let model = PagedItems(list: query.list, pageSize: CarPlayPagedList.pageSize)
        model.sortBy = query.sortBy
        model.sortOrder = query.sortOrder
        let template = pushLoadingTemplate(title: title)
        let list = CarPlayPagedList(
            model: model,
            template: template,
            repository: session.library,
            emptyTitle: "Nothing here",
            makeRow: { item, _ in
                self.collectionItem(item) { self.pushOnlineCollection(item) }
            },
            showError: { self.showAlert($0) }
        )
        list.start()
    }

    private func pushOnlineSongs() {
        guard let session else { return }
        let model = PagedItems(list: .songs, pageSize: CarPlayPagedList.pageSize)
        let template = pushLoadingTemplate(title: "Songs")
        let list = CarPlayPagedList(
            model: model,
            template: template,
            repository: session.library,
            emptyTitle: "No songs",
            makeRow: { track, index in
                let item = CPListItem(text: track.displayName, detailText: track.subtitleArtist)
                item.isEnabled = self.session?.isBrowseOnly != true
                item.handler = { _, completion in
                    // Read the model's items at tap time so playing a row queues
                    // every page loaded so far, not just the batch it came from.
                    self.play(model.items, startAt: index)
                    completion()
                }
                return item
            },
            showError: { self.showAlert($0) }
        )
        list.start()
    }

    private func pushOnlineCollection(_ item: BaseItemDto) {
        if item.itemType == .musicArtist {
            pushOnlineAlbums(for: item)
        } else {
            pushOnlineTracks(for: item)
        }
    }

    private func pushOnlineTracks(for item: BaseItemDto) {
        guard let session else { return }
        let template = pushLoadingTemplate(title: item.displayName)
        Task {
            do {
                let tracks = try await session.library.tracks(for: item)
                template.updateSections([CPListSection(items: trackItems(tracks))])
                template.emptyViewTitleVariants = ["No songs"]
            } catch {
                template.emptyViewTitleVariants = ["Couldn’t load songs"]
            }
        }
    }

    private func pushOnlineAlbums(for artist: BaseItemDto) {
        guard let session, let artistId = artist.id else { return }
        let template = pushLoadingTemplate(title: artist.displayName)
        Task {
            do {
                let albums = try await session.client?.albums(forArtistId: artistId) ?? []
                template.updateSections([CPListSection(items: albums.map { album in
                    self.collectionItem(album) {
                        self.pushOnlineTracks(for: album)
                    }
                })])
                template.emptyViewTitleVariants = ["No albums"]
            } catch {
                template.emptyViewTitleVariants = ["Couldn’t load albums"]
            }
        }
    }

    /// Plays a random sample of the list. The server picks the sample
    /// (`sortBy: .random`), so a huge library is never paged through, and
    /// playback starts with shuffle on because the row says "Shuffle".
    private func shuffleOnline(_ list: LibraryList) {
        guard let player, let session, !session.isBrowseOnly else { return }
        Task {
            guard let songs = try? await session.library.shuffleSample(for: list),
                  !songs.isEmpty else { return }
            player.play(songs, shuffled: true)
            pushNowPlaying()
        }
    }

    // MARK: - Downloads

    /// A downloaded group row. Everything about it comes from the manifest and
    /// the saved artwork file: browsing downloads in CarPlay issues no request
    /// either, so a missing cover stays a missing cover rather than a fetch.
    private func downloadedItem(_ group: DownloadStore.DownloadGroup, onTap: @escaping () -> Void) -> CPListItem {
        let listItem = CPListItem(text: group.title, detailText: downloadedDetail(for: group))
        listItem.accessoryType = .disclosureIndicator
        listItem.handler = { _, completion in
            onTap()
            completion()
        }
        if let url = downloads?.localArtworkURL(for: group), let image = CarPlayArtwork.image(fileAt: url) {
            listItem.setImage(image)
        }
        return listItem
    }

    private func downloadedDetail(for group: DownloadStore.DownloadGroup) -> String? {
        switch group.kind {
        case .artist:
            return Format.albumCount(downloads?.downloadedAlbums(forArtistID: group.id).count ?? 0)
        case .album, .playlist, .genre:
            guard let total = group.totalSongs, total > group.downloadedSongs else {
                return Format.songCount(group.downloadedSongs)
            }
            return "\(Format.songCount(group.downloadedSongs)) of \(total)"
        }
    }

    private func pushDownloadedGroups(kind: DownloadStore.GroupKind, title: String) {
        guard let downloads else { return }
        let groups = downloads.groups(kind: kind)
        let template = CPListTemplate(title: title, sections: [
            CPListSection(items: groups.map { group in
                self.downloadedItem(group) {
                    self.pushDownloadedGroup(group)
                }
            }),
        ])
        template.emptyViewTitleVariants = ["Nothing downloaded"]
        interfaceController?.pushTemplate(template, animated: true, completion: nil)
    }

    private func pushDownloadedGroup(_ group: DownloadStore.DownloadGroup) {
        switch group.kind {
        case .artist:
            pushDownloadedAlbums(for: group)
        case .album, .playlist, .genre:
            pushDownloadedTracks(for: group)
        }
    }

    private func pushDownloadedAlbums(for artist: DownloadStore.DownloadGroup) {
        guard let downloads else { return }
        let albums = downloads.downloadedAlbums(forArtistID: artist.id)
        let template = CPListTemplate(title: artist.title, sections: [
            CPListSection(items: albums.map { album in
                self.downloadedItem(album) {
                    self.pushDownloadedTracks(for: album)
                }
            }),
        ])
        template.emptyViewTitleVariants = ["No albums"]
        interfaceController?.pushTemplate(template, animated: true, completion: nil)
    }

    private func pushDownloadedTracks(for group: DownloadStore.DownloadGroup) {
        guard let downloads else { return }
        // The store lists an album's songs in the order they were downloaded;
        // they play — and list — in the order the album runs, as on the phone.
        let saved = downloads.tracks(in: group)
        let tracks = group.kind == .album ? saved.inAlbumOrder() : saved
        let template = CPListTemplate(title: group.title, sections: [
            CPListSection(items: trackItems(tracks)),
        ])
        template.emptyViewTitleVariants = ["No songs"]
        interfaceController?.pushTemplate(template, animated: true, completion: nil)
    }

    private func shuffleDownloads() {
        guard let player, let downloads, session?.canDownload == true else { return }
        let songs = downloads.downloadedSongs()
        guard !songs.isEmpty else { return }
        player.play(songs, shuffled: true)
        pushNowPlaying()
    }

    // MARK: - Playback

    private func play(_ tracks: [BaseItemDto], startAt index: Int) {
        guard let player, session?.isBrowseOnly != true else { return }
        player.play(tracks, startAt: index)
        pushNowPlaying()
    }

    /// Presents the system Now Playing template (also reached via the top-right
    /// Now Playing button CarPlay shows automatically for audio apps).
    private func pushNowPlaying() {
        guard let interfaceController else { return }
        let nowPlaying = CPNowPlayingTemplate.shared
        if interfaceController.topTemplate !== nowPlaying {
            interfaceController.pushTemplate(nowPlaying, animated: true, completion: nil)
        }
    }

    // MARK: - Now Playing buttons

    /// Installs the Ban and Favourite buttons on the system Now Playing
    /// template. The buttons live on the shared template, so they appear
    /// whenever CarPlay shows Now Playing — whether pushed from a row tap or
    /// opened via the system's own Now Playing button.
    ///
    /// Ban sends the current song's id straight to the backend — no submenu,
    /// since a car screen mid-drive is no place for a dropdown. Favourite
    /// flips the current track's heart through the player, the same path the
    /// lock-screen heart takes. Both stand down when there is no current
    /// track, and Ban additionally stands down when the backend cannot take
    /// bans (``BanStore/canBan``).
    ///
    /// The button image is set at creation and cannot be changed afterwards,
    /// so ``updateNowPlayingButtons()`` rebuilds both buttons whenever the
    /// favourite state, current track, or ban availability changes — the
    /// heart icon swaps between `heart` and `heart.fill` to match the rest
    /// of the app.
    private func installNowPlayingButtons() {
        guard let player, let bans, interfaceController != nil else { return }

        updateNowPlayingButtons()

        connectionObservations.append(Task { [weak self] in
            for await _ in Observations({ player.isCurrentItemFavourite }) {
                self?.updateNowPlayingButtons()
            }
        })
        connectionObservations.append(Task { [weak self] in
            for await _ in Observations({ player.currentItem?.id }) {
                self?.updateNowPlayingButtons()
            }
        })
        connectionObservations.append(Task { [weak self] in
            for await _ in Observations({ bans.canBan }) {
                self?.updateNowPlayingButtons()
            }
        })
    }

    /// Rebuilds the Now Playing buttons from the current player and backend
    /// state and installs them on the shared template. Called on install and
    /// again whenever an observed state changes, since a button's image is
    /// fixed at creation.
    private func updateNowPlayingButtons() {
        guard let player, let bans else { return }

        let banButton = CPNowPlayingImageButton(image: UIImage(systemName: "nosign") ?? UIImage()) { [weak self] _ in
            self?.banCurrentSong()
        }
        banButton.isEnabled = bans.canBan && player.currentItem != nil

        let heartImage = player.isCurrentItemFavourite ? "heart.fill" : "heart"
        let favouriteButton = CPNowPlayingImageButton(image: UIImage(systemName: heartImage) ?? UIImage()) { [weak self] _ in
            self?.player?.toggleFavourite()
        }
        favouriteButton.isEnabled = player.currentItem != nil

        nowPlayingBanButton = banButton
        nowPlayingFavouriteButton = favouriteButton
        CPNowPlayingTemplate.shared.updateNowPlayingButtons([banButton, favouriteButton])
    }

    /// Bans the currently playing song — the "Ban song" option from the
    /// phone's Ban submenu, collapsed to a single tap. The backend matches
    /// the id against candidate songs when generating playlists; the current
    /// queue is untouched, exactly as when the ban comes from the phone.
    private func banCurrentSong() {
        guard let player, let bans, let item = player.currentItem, let itemID = item.id else { return }
        Task {
            do {
                try await bans.ban(itemIds: [itemID])
                bans.presentBanOutcome(succeeded: true)
            } catch where !error.isCancellation {
                bans.presentBanOutcome(succeeded: false)
                showAlert(error.userFacingMessage)
            } catch {}
        }
    }

    // MARK: - Helpers

    /// Pushes an empty template with a "Loading…" empty view; callers fill in
    /// its sections when their data arrives.
    private func pushLoadingTemplate(title: String) -> CPListTemplate {
        let template = CPListTemplate(title: title, sections: [])
        template.emptyViewTitleVariants = ["Loading…"]
        interfaceController?.pushTemplate(template, animated: true, completion: nil)
        return template
    }

    private func loadArtwork(_ item: BaseItemDto, into listItem: CPListItem) {
        // The saved file is authoritative, mirroring ``ArtworkImage``:
        // downloaded artwork comes from disk and is never requested from the
        // server, so having one ends the lookup — even when it cannot be
        // decoded, where no image is the honest answer.
        if let localURL = downloads?.localArtworkURL(for: item) {
            if let image = CarPlayArtwork.image(fileAt: localURL) {
                listItem.setImage(image)
            }
            return
        }
        guard let url = session?.library.artworkURL(for: item, size: 200) else { return }
        Task {
            if let image = await CarPlayArtwork.image(from: url) {
                listItem.setImage(image)
            }
        }
    }
}

extension CarPlayController: CPTabBarTemplateDelegate {
    /// Re-resolves the pins when their tab is chosen, the way the phone's
    /// Home re-resolves whenever it appears.
    func tabBarTemplate(_ tabBarTemplate: CPTabBarTemplate, didSelect selectedTemplate: CPTemplate) {
        if selectedTemplate === homeTemplate {
            refreshPins()
        }
    }
}

/// Loads artwork for CarPlay rows, reusing the app's memory cache.
enum CarPlayArtwork {
    /// A saved artwork file, for rows that must not ask the server — a
    /// downloaded group's cover is on disk or absent.
    static func image(fileAt url: URL) -> UIImage? {
        if let cached = ImageCache.shared.image(for: url) { return cached }
        guard let image = UIImage(contentsOfFile: url.path) else { return nil }
        ImageCache.shared.set(image, for: url)
        return image
    }

    static func image(from url: URL) async -> UIImage? {
        if let cached = ImageCache.shared.image(for: url) { return cached }
        do {
            let (data, response) = try await ArtworkLoader.session.data(from: url)
            try Task.checkCancellation()
            guard let response = response as? HTTPURLResponse,
                  (200..<300).contains(response.statusCode),
                  let image = UIImage(data: data)
            else { return nil }
            ImageCache.shared.set(image, for: url)
            return image
        } catch {
            return nil
        }
    }
}

/// Drives one paged CarPlay list.
///
/// CarPlay templates expose no scroll position, so there is no "reached the
/// bottom" signal to hook — pagination is an explicit **Load more** row instead.
/// It fetches through the same ``PagedItems`` the phone's lists use, so cursor
/// advancement, de-duplication and end detection behave identically.
///
/// A template only displays its first ``CPListTemplate/maximumItemCount`` rows
/// and trims the rest, so pages *replace* the displayed rows rather than
/// accumulate in them: each page is one slot short of the cap, leaving the last
/// slot for the Load more row. The model still accumulates every page, and rows
/// carry their index in that full list, so a track tap queues everything loaded
/// so far rather than just the visible page.
@MainActor
final class CarPlayPagedList {
    /// One slot short of the template's display cap: the Load more row takes
    /// the last slot. A full page plus the row would exceed the cap, and
    /// CarPlay trims the overflow — the row first of all.
    static let pageSize = CPListTemplate.maximumItemCount - 1

    private let model: PagedItems
    /// Weak: the pushed template is owned by CarPlay, and its Load more row
    /// owns this pager — a strong reference back would form a retain cycle.
    private weak var template: CPListTemplate?
    private let repository: LibraryRepository
    private let emptyTitle: String
    private let makeRow: (BaseItemDto, Int) -> CPListItem
    private let showError: (String) -> Void
    /// Where the displayed page begins in the model's accumulated items.
    private var windowStart = 0

    init(
        model: PagedItems,
        template: CPListTemplate,
        repository: LibraryRepository,
        emptyTitle: String,
        makeRow: @escaping (BaseItemDto, Int) -> CPListItem,
        showError: @escaping (String) -> Void
    ) {
        self.model = model
        self.template = template
        self.repository = repository
        self.emptyTitle = emptyTitle
        self.makeRow = makeRow
        self.showError = showError
    }

    func start() {
        Task {
            await model.load(from: repository)
            rebuild()
            reportError()
        }
    }

    private func loadMore() {
        guard !model.isLoading else { return }
        let previousCount = model.items.count
        Task {
            await model.loadNextPage()
            // Advance the window only when a page actually arrived: a failed
            // load keeps the current page on screen alongside the error alert.
            let advanced = model.items.count > previousCount
            if advanced {
                windowStart = previousCount
            }
            rebuild(resettingScroll: advanced)
            reportError()
        }
    }

    private func reportError() {
        if let message = model.errorMessage { showError(message) }
    }

    private func rebuild(resettingScroll: Bool = false) {
        guard let template else { return }
        // Only the current page is displayed — the template trims anything
        // beyond its item cap — but rows keep their index in the model's full
        // list, so a track tap plays from the right place in the whole queue.
        let window = model.items.dropFirst(windowStart)
        var rows = window.enumerated().map { makeRow($0.element, windowStart + $0.offset) }
        if model.canLoadMore && !window.isEmpty {
            rows.append(loadMoreRow())
        }
        if resettingScroll {
            // A section update keeps the list's scroll offset, so the new page
            // would appear where the Load more row was tapped — at the bottom.
            // Emptying first clamps the offset back to the top; the rows go
            // straight back in, in the same update cycle.
            template.updateSections([])
        }
        template.updateSections([CPListSection(items: rows)])
        if window.isEmpty {
            if model.errorMessage != nil {
                template.emptyViewTitleVariants = ["Couldn’t load"]
            } else if model.hasLoadedOnce {
                template.emptyViewTitleVariants = [emptyTitle]
            } else {
                template.emptyViewTitleVariants = ["Loading…"]
            }
        } else {
            template.emptyViewTitleVariants = []
        }
    }

    private func loadMoreRow() -> CPListItem {
        let item = CPListItem(text: "Load more", detailText: nil, image: UIImage(systemName: "ellipsis.circle"))
        // Strong self: the row, retained by the pushed template, keeps this
        // pager alive for as long as there is another page to ask for.
        item.handler = { listItem, completion in
            listItem.isEnabled = false
            self.loadMore()
            completion()
        }
        return item
    }
}
#endif
