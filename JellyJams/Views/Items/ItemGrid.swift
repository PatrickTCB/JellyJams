import SwiftUI

/// A paginated, adaptive grid of items (albums, artists, playlists, genres).
/// Each cell navigates directly through ``ItemDetailRouter``.
struct ItemGrid: View {
    let model: PagedItems
    var minCellWidth: CGFloat = 160 * ArtworkImage.sizeMultiplier
    var emptyMessage = "Nothing here yet"
    var emptySystemImage = "music.note"
    /// Replaces navigation as the tap action, for a grid whose items are not
    /// opened but acted on — the Mixtapes grid, whose tiles start playing.
    var onSelect: ((BaseItemDto) -> Void)?
    /// Replaces each cell's title, for a grid that calls its items something
    /// other than what the server named them. See ``ItemGridCell/title``.
    var title: ((BaseItemDto) -> String)?

    /// Bumped by a cell's long press — the gesture that opens its context
    /// menu — so the grid answers the press with a selection tick, the peek
    /// vibration 3D Touch phones gave for free.
    @State private var longPresses = 0

    var body: some View {
        ScrollView {
            TVScrollingBarSlot()
            if let error = model.errorMessage, model.isEmpty {
                LoadFailureOverlay(message: error) {
                    await model.reload()
                    return model.errorMessage == nil
                }
                .padding(.top, 60)
            } else {
                Section {
                    LazyVGrid(
                        columns: [GridItem(.adaptive(minimum: minCellWidth), spacing: 16)],
                        spacing: 20
                    ) {
                        ForEach(model.items) { item in
                            cell(for: item)
                                .buttonStyle(.plain)
                                .itemContextMenu(for: item)
                                .onLongPressGesture { longPresses += 1 }
                                .task(id: model.settledLoads) { await model.loadMoreIfNeeded(item) }
                        }
                    }
                    .padding()
                } header: {
                    Text("\(model.total) items")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                // One focus target for the remote: the section's full-width
                // frame sits below the bar's buttons even when a lone tile
                // hugs the far left, so down from Refresh/Account always
                // enters the grid however few items it holds.
                .remoteFocusSection()
                if model.isLoading {
                    ProgressView().padding(.vertical, 24)
                } else if let error = model.errorMessage, !model.isEmpty {
                    VStack(spacing: 8) {
                        Label("Couldn’t load more items", systemImage: "wifi.exclamationmark")
                        Text(error)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                        Button("Retry") { Task { await model.loadNextPage() } }
                    }
                    .padding()
                }
            }
        }
        .overlay {
            if model.hasLoadedOnce, model.isEmpty, !model.isLoading, model.errorMessage == nil {
                ContentUnavailableView(emptyMessage, systemImage: emptySystemImage)
            }
        }
        .gridRefreshAction { await model.reload() }
        .sensoryFeedback(.selection, trigger: longPresses)
    }

    @ViewBuilder private func cell(for item: BaseItemDto) -> some View {
        if let onSelect {
            Button { onSelect(item) } label: { ItemGridCell(item: item, title: title?(item)) }
        } else {
            NavigationLink(value: item) { ItemGridCell(item: item, title: title?(item)) }
        }
    }
}
