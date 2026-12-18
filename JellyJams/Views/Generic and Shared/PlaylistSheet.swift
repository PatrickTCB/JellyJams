import SwiftUI

/// The sheet belongs to the row, toolbar or list, which outlives the
/// dismissing menu; the action fires once the menu has left the screen.
struct AddToPlaylistButton: View {
    var action: () -> Void
    @Environment(SessionStore.self) private var session

    var body: some View {
        Button {
            Task {
                try? await Task.sleep(for: .milliseconds(300))
                action()
            }
        } label: {
            Label("Add to Playlist…", systemImage: "text.badge.plus")
        }
        .disabled(!session.serverReachable)
    }
}

/// Unlike a menu, a List can check permissions as destinations scroll into
/// view. The toolbar goes straight to the same form with no seed songs.
struct PlaylistSheet: View {
    enum Source {
        case empty
        case tracks([BaseItemDto])
        case collection(BaseItemDto)

        var collection: BaseItemDto? {
            if case .collection(let item) = self { return item }
            return nil
        }

        var message: String? {
            switch self {
            case .empty: nil
            case .collection(let item): "Create a playlist from the songs in “\(item.displayName)”."
            case .tracks(let tracks) where tracks.count == 1: "Create a playlist containing “\(tracks[0].displayName)”."
            case .tracks(let tracks): "Create a playlist containing \(Format.songCount(tracks.count))."
            }
        }

        /// Don't expand a collection unless the user actually chooses a destination.
        func itemIds(in library: LibraryRepository) async throws -> [String] {
            let tracks: [BaseItemDto]
            switch self {
            case .empty: return []
            case .tracks(let selection): tracks = selection
            case .collection(let item):
                tracks = try await library.tracks(for: item)
                guard !tracks.isEmpty else { throw JellyfinError.emptyCollection(item.displayName) }
            }
            let ids = tracks.compactMap(\.id)
            guard !ids.isEmpty else { throw JellyfinError.missingItemIdentifier }
            return ids
        }
    }

    private enum Destination {
        case existing(String)
        case new(name: String, isPublic: Bool)
    }

    let source: Source
    var onCreated: (() async -> Void)?

    @Environment(SessionStore.self) private var session
    @Environment(PlaylistStore.self) private var playlistStore
    @Environment(\.dismiss) private var dismiss
    @State private var isSaving = false
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            if case .empty = source {
                newPlaylist
            } else {
                destinations
            }
        }
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 300)
        #elseif os(iOS)
        .presentationDetents([.medium, .large])
        #else
        .frame(minWidth: 1280, idealWidth: 1920, minHeight: 720, idealHeight: 1080)
        #endif
        .disabled(isSaving || session.isBrowseOnly)
        .interactiveDismissDisabled(isSaving)
        .overlay { if isSaving { ProgressView() } }
        .alert("Playlist Problem", isPresented: Binding(
            get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } }
        )) {
            Button("OK", role: .cancel) { }
        } message: {
            Text(errorMessage ?? "")
        }
        .remotePlayPause()
    }

    private var destinations: some View {
        List {
            NavigationLink { newPlaylist } label: {
                Label("New Playlist…", systemImage: "plus")
            }
            if playlistStore.isLoading {
                ProgressView()
            } else if let error = playlistStore.errorMessage {
                Text(error).foregroundStyle(.secondary)
                Button("Retry") { playlistStore.refresh() }
            }
            // A playlist can't be added to itself.
            let sourceId = source.collection?.id?.jellyfinID
            ForEach(playlistStore.playlists.filter { $0.id?.jellyfinID != sourceId }) { playlist in
                PlaylistDestinationRow(playlist: playlist) { save(to: .existing($0)) }
            }
        }
        .navigationTitle("Add to Playlist")
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel", role: .cancel) { dismiss() } }
        }
        .onAppear { playlistStore.refreshIfNeeded() }
    }

    private var newPlaylist: some View {
        NewPlaylistForm(name: source.collection?.displayName ?? "", message: source.message) { name, isPublic in
            save(to: .new(name: name, isPublic: isPublic))
        }
    }

    private func save(to destination: Destination) {
        guard !isSaving else { return }
        isSaving = true
        let library = session.library
        Task {
            defer { isSaving = false }
            do {
                let ids = try await source.itemIds(in: library)
                guard session.client === library.client else { return }
                switch destination {
                case .existing(let id):
                    try await playlistStore.add(itemIds: ids, toPlaylistWithId: id)
                case .new(let name, let isPublic):
                    try await playlistStore.createPlaylist(named: name, itemIds: ids, isPublic: isPublic)
                }
                dismiss()
                if case .new = destination { await onCreated?() }
            } catch where !error.isCancellation {
                errorMessage = error.userFacingMessage
            } catch {}
        }
    }
}

private struct PlaylistDestinationRow: View {
    let playlist: BaseItemDto
    let select: (String) -> Void
    @Environment(PlaylistStore.self) private var playlistStore

    var body: some View {
        let access = playlistStore.editAccess(for: playlist)
        Button {
            if let id = playlist.id { select(id) }
        } label: {
            HStack {
                Text(playlist.displayName)
                Spacer()
                if access == .readOnly { Text("Read Only") }
                if access == .unavailable { Text("Unavailable") }
                if access == nil { ProgressView().controlSize(.small) }
            }
            .contentShape(Rectangle())
        }
        #if os(macOS)
        .buttonStyle(.plain)
        #endif
        .disabled(access != .editable)
        #if os(tvOS)
        // The remote still needs to scroll past a screen of read-only rows.
        .focusable(access != .editable)
        #endif
        .loadPlaylistAccess(for: playlist)
    }
}

/// Keep visibility local to a single draft. Even after creating a public
/// playlist, the next one starts private.
private struct NewPlaylistForm: View {
    @State var name: String
    let message: String?
    let create: (String, Bool) -> Void
    @State private var isPublic = false
    @Environment(\.dismiss) private var dismiss
    @FocusState private var isNameFocused: Bool

    var body: some View {
        Form {
            Section {
                TextField("Name", text: $name)
                    .focused($isNameFocused)
            } footer: {
                if let message { Text(message) }
            }
            Section {
                Toggle("Public", isOn: $isPublic)
            } footer: {
                Text("Anyone on this Jellyfin server can view a public playlist.")
            }
            #if os(tvOS)
            createButton
            Button("Cancel", role: .cancel) { dismiss() }
            #endif
        }
        .navigationTitle("New Playlist")
        #if os(macOS)
        .formStyle(.grouped)
        #elseif os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        #if !os(tvOS)
        .defaultFocus($isNameFocused, true)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel", role: .cancel) { dismiss() }
            }
            ToolbarItem(placement: .confirmationAction) {
                createButton.keyboardShortcut(.defaultAction)
            }
        }
        #endif
    }

    private var createButton: some View {
        Button("Create") { create(name, isPublic) }
            .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }
}

private struct LoadPlaylistAccess: ViewModifier {
    let id: String
    @Environment(SessionStore.self) private var session
    @Environment(PlaylistStore.self) private var playlistStore

    func body(content: Content) -> some View {
        let key = session.isBrowseOnly ? nil : LibraryLoadKey(value: id, revision: playlistStore.accessRevision)
        content.task(id: key) {
            guard key != nil, !Task.isCancelled else { return }
            playlistStore.refreshIfNeeded()
            _ = try? await playlistStore.checkEditPermission(id: id)
        }
    }
}

extension View {
    @ViewBuilder
    func loadPlaylistAccess(for playlist: BaseItemDto?) -> some View {
        if playlist?.itemType == .playlist, let id = playlist?.id {
            modifier(LoadPlaylistAccess(id: id))
        } else {
            self
        }
    }
}
