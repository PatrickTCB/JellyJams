import SwiftUI

/// "Similar Albums" / "Similar Artists" as a sheet, opened from a button on
/// the hosting screen rather than rendered inline like ``SimilarItemsSection``.
///
/// The album screen hosts its lookup this way because its track `List` carries
/// a selection context menu (``TrackListContextMenu``) that acts on the whole
/// list: right-clicking an inline tile selects the row and raises that menu
/// instead of the tile's own ``ItemContextMenu`` — a `List`-level menu wins
/// over inner views' menus, and no row modifier changes that. A sheet sits
/// outside the `List`, so every tile's own menu works. It also has room for a
/// much larger sample than an inline row's three to five tiles.
///
/// Each presentation fetches afresh: the lookup may be served by Jellyfin's
/// similar endpoints, which return a new random sample per call, and opening
/// the sheet is an explicit "show me" action, so a fresh sample is the point
/// rather than a bug.
///
/// The suggestions come from the Jelly Jams Backend's `/similar` endpoint
/// when a valid connection exists, falling back to Jellyfin's own similar
/// endpoints when there is none or the backend cannot answer — the same
/// arrangement ``SimilarItemsSection`` has.
struct SimilarItemsSheet: View {
    let kind: LibraryRepository.SimilarKind
    let item: BaseItemDto

    /// How many suggestions to ask the server for — far more than the inline
    /// row's 3–5, since the sheet scrolls.
    private static let fetchLimit = 20

    @Environment(SessionStore.self) private var session
    @Environment(PreferencesStore.self) private var preferences
    @Environment(LibraryNavigator.self) private var navigator
    @Environment(\.dismiss) private var dismiss
    @State private var loader = LoadableModel<[BaseItemDto]>([])

    private var suggestions: [BaseItemDto] { loader.value }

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

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVGrid(
                    columns: [GridItem(.adaptive(minimum: 160 * ArtworkImage.sizeMultiplier), spacing: 16)],
                    spacing: 20
                ) {
                    ForEach(suggestions) { suggestion in
                        Button { navigator.open(suggestion) } label: {
                            ItemGridCell(item: suggestion)
                        }
                        .buttonStyle(.plain)
                        .itemContextMenu(for: suggestion)
                    }
                }
                .padding()
            }
            .navigationTitle(kind.title)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .overlay {
                if let errorMessage = loader.errorMessage, suggestions.isEmpty {
                    LoadFailureOverlay(message: errorMessage) {
                        await load()
                        return loader.errorMessage == nil
                    }
                } else if loader.isPending, suggestions.isEmpty {
                    ProgressView()
                } else if suggestions.isEmpty, loader.hasLoadedOnce {
                    ContentUnavailableView {
                        Label("No \(kind.title)", systemImage: "rectangle.on.rectangle")
                    } description: {
                        Text("Nothing similar to “\(item.displayName)” was found.")
                    }
                }
            }
            .task { await load() }
        }
        // Any push this sheet stages — a tile tap, or a context menu's "View
        // Artist" — closes the sheet so the destination appended to the stack
        // beneath is revealed. The sheet is modal while it is up, so it is the
        // only thing that can reach this navigator.
        .onChange(of: navigator.path.count) { _, _ in dismiss() }
        #if os(macOS)
        .frame(minWidth: 480, minHeight: 360)
        #elseif os(iOS)
        .presentationDetents([.large])
        #else
        .frame(minWidth: 1280, idealWidth: 1920, minHeight: 720, idealHeight: 1080)
        #endif
        .remotePlayPause()
    }

    private func load() async {
        await loader.load {
            try await session.library.similarItems(kind, to: item, limit: Self.fetchLimit, backend: backendDestination)
        }
    }
}
