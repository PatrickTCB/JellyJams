#if !os(tvOS)
import SwiftUI
import UniformTypeIdentifiers
#if os(macOS)
import AppKit
#else
import UIKit
#endif

extension UTType {
    /// The in-app drag-and-paste type for library items. Declared as an
    /// exported type in Info.plist so the pasteboard and drag sessions name
    /// it consistently; other apps don't know it, so a library item pasted
    /// anywhere but a playlist or the queue is simply not accepted — only
    /// the plain-text representation travels outside the app.
    static let jellyJamsLibraryItem = UTType(exportedAs: "net.aseriesoftubes.JellyJams.library-item")
}

/// A song, album, artist or playlist offered to drag sessions and the system
/// Copy command, and accepted by the queue and playlist details through
/// ``libraryItemDestination(isEnabled:perform:)``.
///
/// The payload is the whole item as the list showed it: a dropped song plays
/// without a refetch, and the text another app pastes is built from metadata
/// already in hand, offline included. Collections expand to their songs at
/// the destination, never at the source.
struct LibraryItemTransfer: Codable, Hashable, Sendable, Transferable {
    let item: BaseItemDto

    /// Only songs, albums, artists and playlists travel — genres and the
    /// rest have no place to be pasted, and an item without an id has nothing
    /// to resolve by.
    init?(item: BaseItemDto) {
        guard item.id != nil else { return nil }
        switch item.itemType {
        case .audio, .musicAlbum, .musicArtist, .playlist:
            self.item = item
        default:
            return nil
        }
    }

    /// The text this item pastes as in another app; nil for kinds with no
    /// text form (a playlist pastes into the queue or a playlist, nowhere
    /// else).
    var pasteText: String? { Self.pasteText(for: item) }

    /// A song pastes as "Song by Artist on Album", an album as "Album by
    /// Artist", an artist as its name. Missing metadata drops its clause
    /// rather than leaving a dangling "by" or "on". Kept free of the view so
    /// the mapping can be tested as itself.
    static func pasteText(for item: BaseItemDto) -> String? {
        switch item.itemType {
        case .audio:
            return [
                item.displayName,
                item.subtitleArtist.map { "by \($0)" },
                item.album.nonEmpty.map { "on \($0)" },
            ].compactMap { $0 }.joined(separator: " ")
        case .musicAlbum:
            return [
                item.displayName,
                item.subtitleAlbumArtist.map { "by \($0)" },
            ].compactMap { $0 }.joined(separator: " ")
        case .musicArtist:
            return item.displayName
        default:
            return nil
        }
    }

    /// The selected rows as transfers, in list order — what a track List
    /// offers the Copy command.
    static func selected(_ entries: [TrackEntry], in selection: Set<String>) -> [LibraryItemTransfer] {
        entries.filter { selection.contains($0.id) }.compactMap { LibraryItemTransfer(item: $0.item) }
    }

    /// Writes the transfers to the general pasteboard with the same
    /// representations the system Copy command carries — the in-app library
    /// item type, and text for kinds that have a text form. This is the
    /// documented way to copy from a custom action (a context menu's Copy
    /// item), which cannot issue the system Copy command itself. One
    /// pasteboard item per transfer, so a multi-selection pastes as the whole
    /// selection.
    @MainActor
    static func copyToPasteboard(_ transfers: [LibraryItemTransfer]) {
        guard !transfers.isEmpty else { return }
        #if os(macOS)
        let items: [NSPasteboardItem] = transfers.map { transfer in
            let item = NSPasteboardItem()
            if let data = try? JSONEncoder().encode(transfer) {
                item.setData(data, forType: NSPasteboard.PasteboardType(UTType.jellyJamsLibraryItem.identifier))
            }
            if let text = transfer.pasteText {
                item.setString(text, forType: .string)
            }
            return item
        }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.writeObjects(items)
        #else
        let items: [[String: Any]] = transfers.map { transfer in
            var item: [String: Any] = [:]
            if let data = try? JSONEncoder().encode(transfer) {
                item[UTType.jellyJamsLibraryItem.identifier] = data
            }
            if let text = transfer.pasteText {
                item[UTType.utf8PlainText.identifier] = text
            }
            return item
        }
        UIPasteboard.general.setItems(items)
        #endif
    }

    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: .jellyJamsLibraryItem)
        // Export-only: text from elsewhere is never a library item. A kind
        // with no text form throws its export away, so only the in-app type
        // travels — a paste outside the app finds nothing it accepts.
        ProxyRepresentation { transfer in
            guard let text = transfer.pasteText else { throw TextRepresentationUnavailable() }
            return text
        }
    }

    private struct TextRepresentationUnavailable: Error {}
}

/// Offers a library row or tile to drag sessions and the system Copy command
/// (Edit ▸ Copy, ⌘C). Items the transfer doesn't accept — genres, id-less
/// stubs — are left alone.
struct LibraryItemTransferable: ViewModifier {
    let item: BaseItemDto
    /// Editable playlist rows stand down from dragging: their drag belongs
    /// to reordering, and a payload drag would swallow it. Copy stays.
    var allowsDrag = true

    @ViewBuilder func body(content: Content) -> some View {
        if let transfer = LibraryItemTransfer(item: item) {
            if allowsDrag {
                content
                    .draggable(transfer)
                    .copyable([transfer])
            } else {
                content
                    .copyable([transfer])
            }
        } else {
            content
        }
    }
}

/// Accepts library items dropped or pasted onto a view, resolves them to the
/// songs they stand for, and hands those to the destination's action — the
/// queue appends them, a playlist detail adds them.
///
/// Resolution follows the app's offline rule: a song is itself, a downloaded
/// collection expands from disk, anything else from the server. A failure
/// lands in the root-hosted alert, the same place the context menus' action
/// errors go; a browse-only session accepts nothing, silently.
struct LibraryItemDestination: ViewModifier {
    /// What the destination does with the resolved songs.
    let action: ([BaseItemDto]) -> Void
    /// Whether the destination accepts anything at all — a playlist detail
    /// does, an album or a downloaded collection doesn't.
    var isEnabled = true

    @Environment(SessionStore.self) private var session
    @Environment(DownloadStore.self) private var downloads
    @Environment(PlaylistStore.self) private var playlistStore

    @ViewBuilder func body(content: Content) -> some View {
        if isEnabled {
            content
                .dropDestination(for: LibraryItemTransfer.self) { items, _ in
                    receive(items)
                }
                .pasteDestination(for: LibraryItemTransfer.self) { items in
                    receive(items)
                }
        } else {
            content
        }
    }

    private func receive(_ items: [LibraryItemTransfer]) {
        guard !session.isBrowseOnly, !items.isEmpty else { return }
        Task {
            do {
                let tracks = try await resolve(items)
                guard !tracks.isEmpty else { return }
                action(tracks)
            } catch where !error.isCancellation {
                playlistStore.presentActionError(error.userFacingMessage)
            } catch {}
        }
    }

    /// The songs the transferred items stand for, in transfer order.
    private func resolve(_ items: [LibraryItemTransfer]) async throws -> [BaseItemDto] {
        var tracks: [BaseItemDto] = []
        for transfer in items {
            let item = transfer.item
            if item.itemType == .audio {
                tracks.append(item)
            } else if downloads.isDownloaded(item) {
                let local = downloads.tracks(for: item)
                // Download order is arrival order; an album's songs play in
                // disc/track order, the same re-sort its detail applies.
                tracks.append(contentsOf: item.itemType == .musicAlbum ? local.inAlbumOrder() : local)
            } else {
                tracks.append(contentsOf: try await session.library.tracks(for: item))
            }
        }
        return tracks
    }
}

extension View {
    /// Offers a library row or tile to drag sessions and the Copy command.
    func libraryItemTransferable(_ item: BaseItemDto, allowsDrag: Bool = true) -> some View {
        modifier(LibraryItemTransferable(item: item, allowsDrag: allowsDrag))
    }

    /// Accepts library items dropped or pasted here, resolved to their songs.
    func libraryItemDestination(
        isEnabled: Bool = true,
        perform action: @escaping ([BaseItemDto]) -> Void
    ) -> some View {
        modifier(LibraryItemDestination(action: action, isEnabled: isEnabled))
    }
}
#endif