import SwiftUI

/// The current playback queue: reorderable, removable, and tap-to-jump. Only
/// the two most recently played tracks are shown above the current one.
/// Songs, albums, artists and playlists can be dropped or pasted in to append
/// their songs (macOS and iOS).
///
/// Editing follows each platform's own idiom. iOS touches rows directly —
/// long-press to drag, swipe to delete — so it needs no edit mode. macOS has
/// no edit mode at all (`EditButton` and the `editMode` environment value are
/// unavailable there), so the queue behaves like the library's track lists:
/// a click selects, a drag reorders, a double-click plays, and the delete key
/// or the "Remove" button takes out the selection.
struct QueueView: View {
    var inInspector = false

    @Environment(PlaybackRouter.self) private var playbackRouter
    @Environment(\.dismiss) private var dismiss

    /// The queue being shown: this device's own, or the monitored session's.
    /// A remote queue is editable through `POST /control` — jump, remove and
    /// clear all command the source; only drag-to-reorder stays local.
    private var surface: any PlaybackSurface { playbackRouter.surface }

    /// A press event for the Clear button's haptic. The queue's emptiness is
    /// not the action: it also changes on loads, adds and removals, and Clear
    /// itself usually keeps the current track, so emptiness rarely flips.
    @State private var clearPresses = 0

    #if os(macOS)
    /// The selected rows, keyed by queue-entry id so the same song twice in
    /// the queue stays two distinct selections.
    @State private var selection: Set<UUID> = []
    /// A press event for the Remove button's haptic — Clear's arrangement.
    @State private var removePresses = 0
    #endif

    var body: some View {
        Group {
            if inInspector {
                // Keep the actions in the column so they never take over the
                // toolbar of the album or playlist being browsed.
                VStack(spacing: 0) {
                    queue.listStyle(.plain)
                    Divider()
                    HStack {
                        #if os(macOS)
                        removeButton
                        #endif
                        Spacer()
                        clearButton
                    }
                    .padding()
                }
            } else {
                sheet
            }
        }
        // Both actions can remove their own buttons before the feedback fires.
        .sensoryFeedback(.success, trigger: clearPresses)
        #if os(macOS)
        .sensoryFeedback(.success, trigger: removePresses)
        #endif
        .remotePlayPause()
    }

    private var sheet: some View {
        NavigationStack {
            queue
                .navigationTitle("Queue")
                #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
                #endif
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Done") { dismiss() }
                    }
                    ToolbarItem(placement: .destructiveAction) { clearButton }
                    #if os(macOS)
                    ToolbarItemGroup { removeButton }
                    #endif
                }
        }
        #if os(tvOS)
        .frame(minWidth:1280, idealWidth: 1920, minHeight: 720, idealHeight: 1080)
        #else
        .frame(minWidth: 360, minHeight: 420)
        #endif
    }

    private var clearButton: some View {
        Button(role: .destructive) {
            surface.clearUpcoming()
            clearPresses += 1
            if !inInspector && surface.queue.isEmpty { dismiss() }
        } label: {
            Label("Clear", systemImage: "trash")
        }
        .disabled(surface.queue.isEmpty)
    }

    #if os(macOS)
    @ViewBuilder private var removeButton: some View {
        let count = selectedQueueOffsets.count
        if count > 0 {
            Button(role: .destructive) {
                surface.removeFromQueue(atOffsets: selectedQueueOffsets)
                selection = []
                removePresses += 1
            } label: {
                Label("Remove \(count)", systemImage: "minus.circle")
            }
        }
    }
    #endif

    private var queue: some View {
        ScrollViewReader { proxy in
            // Playing another album can replace the current entry at the
            // same index. Follow its identity and cancel a pending scroll
            // when the listener switches panels.
            let id = currentEntryID
            queueList
                .task(id: id) {
                    guard let id else { return }
                    // Let the List lay out its rows before scrolling.
                    try? await Task.sleep(for: .milliseconds(50))
                    guard !Task.isCancelled else { return }
                    proxy.scrollTo(id, anchor: .center)
                }
        }
        .overlay {
            if surface.queue.isEmpty {
                ContentUnavailableView("Queue is empty", systemImage: "music.note.list")
            }
        }
        #if !os(tvOS)
        // Songs, albums, artists and playlists dropped or pasted here append
        // their songs to the queue — the destination resolves collections to
        // tracks, from disk when they are downloaded.
        .libraryItemDestination { tracks in
            surface.addToQueue(tracks)
        }
        #endif
    }

    /// Only the last few played tracks are shown; rows map their slice
    /// offsets back to full-queue indices.
    @ViewBuilder
    private var queueList: some View {
        let start = surface.visibleQueueStartIndex
        let entries = surface.queue[start...]
        #if !os(macOS)
        List {
            queueRows(start: start, entries: entries)
        }
        #else
        List(selection: $selection) {
            queueRows(start: start, entries: entries)
        }
        #endif
    }

    @ViewBuilder
    private func queueRows(start: Int, entries: ArraySlice<QueueEntry>) -> some View {
        ForEach(Array(zip(entries.indices, entries)), id: \.1.id) { index, entry in
            QueueRow(
                item: entry.item,
                isCurrent: index == surface.currentIndex,
                isPlaying: surface.isPlaying,
                isInteractive: true
            ) {
                surface.play(atQueueIndex: index)
            }
        }
        // Remove commands the source too; only drag-to-reorder stays local
        // (a nil onMove removes the affordance entirely).
        .onDelete { offsets in
            surface.removeFromQueue(atOffsets: IndexSet(offsets.map { $0 + start }))
            #if os(macOS)
            selection = []
            #endif
        }
        .onMove(perform: surface.isRemote ? nil : { offsets, destination in
            surface.moveQueue(
                fromOffsets: IndexSet(offsets.map { $0 + start }),
                toOffset: destination + start
            )
        })
    }

    #if os(macOS)
    /// The selection's full-queue indices, computed against the live queue so
    /// an id whose entry has since gone contributes nothing.
    private var selectedQueueOffsets: IndexSet {
        guard !selection.isEmpty else { return [] }
        let entries = surface.queue
        return IndexSet(entries.indices.filter { selection.contains(entries[$0].id) })
    }
    #endif

    private var currentEntryID: UUID? {
        guard let index = surface.currentIndex, surface.queue.indices.contains(index) else { return nil }
        return surface.queue[index].id
    }
}

/// One queue row. Its inputs are plain values rather than the player itself,
/// so player state the row never reads cannot re-render it; the parent hands
/// down only the highlight the row shows.
private struct QueueRow: View {
    let item: BaseItemDto
    let isCurrent: Bool
    let isPlaying: Bool
    /// Whether tapping the row plays it.
    let isInteractive: Bool
    let onPlay: () -> Void

    @Environment(SessionStore.self) private var session
    @Environment(DownloadStore.self) private var downloads

    /// A downloaded track's cover comes from disk, never from the server.
    private var localArtworkURL: URL? { downloads.localArtworkURL(for: item) }

    var body: some View {
        #if !os(macOS)
        Button(action: onPlay) { rowLabel }
            .buttonStyle(.plain)
            .disabled(!isInteractive)
        #else
        // The single click belongs to the list's selection — macOS has no
        // edit mode — and playback is the deliberate second gesture. A
        // whole-row button would swallow the press and block the row's
        // drag-to-reorder, the same reason the library's rows stay bare.
        rowLabel
            .onTapGesture(count: 2) {
                if isInteractive { onPlay() }
            }
        #endif
    }

    private var rowLabel: some View {
        HStack(spacing: 12) {
            ArtworkImage(url: session.library.artworkURL(for: item, size: 96), localURL: localArtworkURL)
                .frame(width: 40, height: 40)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.displayName)
                    .lineLimit(1)
                    .foregroundStyle(isCurrent ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
                if let artist = item.subtitleArtist {
                    Text(artist).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer(minLength: 0)
            if isCurrent {
                Image(systemName: isPlaying ? "speaker.wave.2.fill" : "pause.fill")
                    .font(.caption)
                    .foregroundStyle(.tint)
            }
        }
        .contentShape(Rectangle())
    }
}
