#if !os(tvOS)
import CoreSpotlight
import CryptoKit
import Foundation
import UniformTypeIdentifiers

/// Just the metadata Spotlight needs, plus the `jellyjams://` link that opens
/// the item: a result opens as an ordinary link, the same path a shared link
/// takes, so the URL scheme is the basis of the index. Neither a Jellyfin URL
/// nor the path to an audio file is part of a result.
struct SpotlightItem: Encodable, Equatable, Sendable {
    enum Kind: String, Encodable, Sendable {
        case song, album, artist, playlist

        init?(_ type: ItemType?) {
            switch type {
            case .audio: self = .song
            case .musicAlbum: self = .album
            case .musicArtist: self = .artist
            case .playlist: self = .playlist
            default: return nil
            }
        }

        var contentType: UTType {
            switch self {
            case .song: .audio
            case .playlist: .playlist
            case .album, .artist: .content
            }
        }
    }

    /// A pin, a favourite and a download of the same album are one result.
    /// Downloaded groups can be keyed by name, so the kind matters too.
    struct ID: Encodable, Hashable, Sendable {
        let account: String
        let kind: Kind
        let itemID: String

        static func account(for user: SessionStore.StoredUser) -> String {
            let key = "\(user.serverId.jellyfinID)\u{0}\(user.id.jellyfinID)"
            return Data(SHA256.hash(data: Data(key.utf8))).base64EncodedString()
        }

        init?(item: BaseItemDto, account: String) {
            guard let id = item.id.nonEmpty, let kind = Kind(item.itemType) else { return nil }
            self.account = account
            self.kind = kind
            itemID = id.jellyfinID
        }

        var identifier: String { "\(account):\(kind.rawValue):\(itemID)" }

        init?(identifier: String) {
            let parts = identifier.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
            guard parts.count == 3, !parts[0].isEmpty, let kind = Kind(rawValue: String(parts[1])),
                  !parts[2].isEmpty else { return nil }
            account = String(parts[0])
            self.kind = kind
            itemID = String(parts[2])
        }
    }

    let id: ID
    let title: String
    let artist: String?
    let album: String?
    let genres: [String]
    let year: Int?
    let duration: Double?
    let trackNumber: Int?
    var thumbnailURL: URL?
    /// The link that opens this item. Songs carry `startplayback=true` — they
    /// have no detail page — and everything else opens the item.
    var contentURL: URL?
    var isDownloaded = false
    var isFavourite = false

    init?(_ item: BaseItemDto, account: String) {
        guard let id = ID(item: item, account: account), let name = item.name.nonEmpty else { return nil }
        self.id = id
        title = name
        artist = switch id.kind {
        case .song: item.subtitleArtist
        case .album: item.subtitleAlbumArtist ?? item.artistNameForGroup
        case .artist: name
        case .playlist: nil
        }
        album = id.kind == .album ? name : item.album.nonEmpty
        genres = item.genres ?? []
        year = item.productionYear
        duration = item.runtimeSeconds
        trackNumber = id.kind == .song ? item.indexNumber : nil
    }

    /// A separate subdomain lets an offline launch recognise the favourites
    /// from the last good server response without a second on-disk library.
    static let domain = "net.aseriesoftubes.JellyJams.music"
    static let favouritesDomain = domain + ".favourites"

    /// Compare across launches without retrieving the contents of the index.
    /// During a session the writer can just compare the values directly.
    var version: String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        guard let data = try? encoder.encode(self) else { return nil }
        return Data(SHA256.hash(data: data)).base64EncodedString()
    }

    func searchableItem() -> CSSearchableItem {
        let kind = id.kind.rawValue.capitalized
        let attributes = CSSearchableItemAttributeSet(contentType: id.kind.contentType)
        attributes.title = title
        attributes.displayName = title
        attributes.version = version
        attributes.kind = kind
        attributes.artist = artist
        attributes.album = album
        attributes.musicalGenre = genres.first
        attributes.duration = duration.map(NSNumber.init(value:))
        attributes.audioTrackNumber = trackNumber.map(NSNumber.init(value:))
        attributes.thumbnailURL = thumbnailURL
        attributes.contentURL = contentURL
        attributes.local = NSNumber(value: isDownloaded)
        attributes.userCurated = true
        let details = [kind, artist, album, year.map(String.init)].compactNamed().filter { $0 != title }
        attributes.contentDescription = details.joined(separator: " · ")
        attributes.keywords = details + genres
        let item = CSSearchableItem(
            uniqueIdentifier: id.identifier,
            domainIdentifier: isFavourite ? Self.favouritesDomain : Self.domain,
            attributeSet: attributes
        )
        item.expirationDate = .distantFuture
        return item
    }
}
#endif
