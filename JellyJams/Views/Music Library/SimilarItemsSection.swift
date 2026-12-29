import SwiftUI

/// "Similar Albums" / "Similar Artists" at the foot of a detail screen: one row
/// of tiles picked as close to what you are looking at — by the Jelly Jams
/// Backend's similarity engine when a valid connection exists, by Jellyfin
/// itself otherwise, and again whenever the backend cannot answer.
///
/// The row is sized to the space it is given rather than to the device, so a
/// narrow Split View column gets the iPhone treatment instead of the iPad one.
/// That count is what is asked of Jellyfin, not a trim applied to the response,
/// so nothing is fetched that cannot be shown.
///
/// Renders nothing when the lookup is switched off, when it found nothing, or
/// while it is still running — a suggestion row is not worth a spinner, and an
/// empty one is worse than none. Callers can include it unconditionally, the
/// way ``GenreChips`` is included.
///
/// The album screen offers the same lookup as ``SimilarItemsSheet`` instead:
/// its track `List` carries a selection context menu that acts on the whole
/// list, and right-clicking an inline tile raises that menu rather than the
/// tile's own — a `List`-level menu wins over inner views' menus, and no row
/// modifier changes that. There the suggestions sit behind a button that opens
/// a sheet, outside the `List` entirely.
struct SimilarItemsSection: View {
    let kind: LibraryRepository.SimilarKind
    let item: BaseItemDto
    /// Width of the screen hosting this row, measured by the parent.
    let availableWidth: CGFloat
    /// Upper bound on a tile's width — the artwork fills its column, so this
    /// caps the artwork. Nil leaves the tiles sharing the row's full width.
    var maxTileWidth: CGFloat? = nil
    /// Padding for the row itself. A `List` row has to inset its own content —
    /// insets applied by the caller would also pad the invisible placeholder
    /// this shows while it has nothing, leaving a gap under the track list.
    var contentInsets = EdgeInsets()
    /// Reports whether the row has tiles to show, so the hosting page knows
    /// what its bottom-most focus section is — this row loads its own
    /// contents, and a page that assumed it always rendered would aim the
    /// remote's focus wrap at a section that isn't there.
    var onHasContentChange: ((Bool) -> Void)?
    /// The remote's wrap-to-top action, attached to each tile while this is
    /// the hosting page's bottom-most section; nil leaves them plain.
    var onWrapDown: (() -> Void)?

    /// Enough width for five tiles to stay legible — five at roughly 125pt plus
    /// the gaps between them. A full-width iPad clears this in either
    /// orientation; an iPhone and a narrow Split View column do not.
    private static let wideLayoutMinimumWidth: CGFloat = 700
    private static let wideCount = 5
    private static let narrowCount = 3

    @Environment(SessionStore.self) private var session
    @Environment(PreferencesStore.self) private var preferences
    @Environment(LibraryNavigator.self) private var navigator
    @State private var loader = LoadableModel<[BaseItemDto]>([])
    /// The `item`+`count`+source the current suggestions were fetched for.
    /// Jellyfin's "similar" endpoint returns a fresh random sample on every
    /// call, so re-running the load when nothing has actually changed — which
    /// `task` does each time this row scrolls back on screen — would swap the
    /// tiles out from under the user (and cancel a tap that was landing on one).
    @State private var loadedKey: LoadKey?

    private var similar: [BaseItemDto] { loader.value }

    /// `nil` until the parent has measured itself. Loading waits for that, so
    /// the first request already asks for the right number instead of fetching
    /// three and immediately throwing them away for five.
    private var count: Int? {
        guard availableWidth > 0 else { return nil }
        return availableWidth >= Self.wideLayoutMinimumWidth ? Self.wideCount : Self.narrowCount
    }

    var body: some View {
        // The preference is checked here rather than at the call sites so that
        // switching it off takes the `task` below out of the view tree with the
        // rest of the body. There is no request to cancel because none is made.
        if preferences.showsSimilarItems {
            content
        }
    }

    @ViewBuilder private var content: some View {
        // The group keeps the content report alive across the branches below,
        // so a load that answers "nothing" is reported too.
        Group {
            if !similar.isEmpty {
                VStack(alignment: .leading, spacing: 12) {
                    Text(kind.title)
                        .font(.title2.bold())
                    LazyVGrid(columns: columns, alignment: .leading, spacing: 16) {
                        ForEach(similar) { suggestion in
                            // A plain Button pushing through ``LibraryNavigator``:
                            // the push is an imperative append to the stack's
                            // path, which survives this row reloading its
                            // contents mid-tap.
                            Button {
                                navigator.open(suggestion)
                            } label: {
                                ItemGridCell(item: suggestion)
                            }
                            .buttonStyle(.plain)
                            .itemContextMenu(for: suggestion)
                            .remoteFocusWrapItem(onWrapDown)
                            .focusable()
                        }
                    }
                }
                .padding(contentInsets)
                .frame(maxWidth: .infinity, alignment: .leading)
                .task(id: loadKey) { await load() }
            } else if !loader.hasLoadedOnce {
                // Something has to stay in the view tree to carry the task, but only
                // until it answers. Once the server has said "nothing", this leaves
                // entirely rather than lingering as an empty row: a zero-height view
                // still costs a list row's separator or a stack's spacing.
                Color.clear
                    .frame(height: 0)
                    .accessibilityHidden(true)
                    .task(id: loadKey) { await load() }
            }
        }
        .onChange(of: similar.isEmpty, initial: true) { _, empty in
            onHasContentChange?(!empty)
        }
    }

    /// Fixed rather than adaptive columns: the request already asked for the
    /// number that fits, so the row should lay out as that many tiles even when
    /// the server returns fewer. The flexible maximum clamps how far a tile
    /// grows on a wide host; leftover width stays at the row's trailing edge.
    private var columns: [GridItem] {
        Array(
            repeating: GridItem(.flexible(maximum: maxTileWidth ?? .infinity), spacing: 16, alignment: .top),
            count: count ?? Self.narrowCount
        )
    }

    /// Reloading is driven by the item, the count, and the source asked, so
    /// rotating an iPad from three tiles to five fetches the two that were
    /// never asked for, and a backend registration that arrives or is torn
    /// down re-fetches from the source that now applies.
    private var loadKey: LoadKey { LoadKey(itemId: item.id, count: count, usesBackend: backendDestination != nil) }

    private struct LoadKey: Equatable {
        let itemId: String?
        let count: Int?
        let usesBackend: Bool
    }

    /// The backend to ask for suggestions first — nil unless the connection
    /// is valid (a registration on the books, a signed-in account and a saved
    /// address), which leaves the lookup with Jellyfin alone. A backend that
    /// cannot answer falls back to Jellyfin inside the repository.
    private var backendDestination: BackendDestination? {
        guard preferences.isBackendConfigured else { return nil }
        return BackendDestination(
            address: preferences.jellyJamsBackendAddress,
            deviceInfo: session.deviceInfo,
            userID: session.currentUser?.id
        )
    }

    private func load() async {
        guard let count else { return }
        let key = loadKey
        guard key != loadedKey else { return }
        await loader.load {
            try await session.library.similarItems(kind, to: item, limit: count, backend: backendDestination)
        }
        if !Task.isCancelled {
            loadedKey = key
        }
    }
}

extension LibraryRepository.SimilarKind {
    /// The heading for this lookup — "Similar Albums" / "Similar Artists" —
    /// shared by the inline row (``SimilarItemsSection``) and the sheet
    /// (``SimilarItemsSheet``).
    var title: String {
        switch self {
        case .albums: "Similar Albums"
        case .artists: "Similar Artists"
        }
    }
}
