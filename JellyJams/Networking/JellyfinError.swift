import Foundation

enum JellyfinError: LocalizedError, Sendable, Equatable {
    case invalidServerURL
    case notAuthenticated
    case incompleteAuthenticationResponse
    case quickConnectNotEnabled
    case quickConnectExpired
    case incompleteQuickConnectResponse
    case missingItemIdentifier
    case invalidMediaURL
    case playbackDisabled
    case downloadsDisabled
    case missingDownloadedFile
    case transcodingDisabled
    case remoteBitrateExceeded
    case emptyPlaylistName
    case playlistReadOnly
    case emptyCollection(String)
    case emptyInstantMix(String)
    case downloadFailed(reason: String)

    var errorDescription: String? {
        switch self {
        case .invalidServerURL:
            return "The server address is not valid."
        case .notAuthenticated:
            return "You are not signed in."
        case .incompleteAuthenticationResponse:
            return "The server accepted the sign-in but did not return a complete user session."
        case .quickConnectNotEnabled:
            return "This server has Quick Connect turned off. Sign in with a username and password instead."
        case .quickConnectExpired:
            return "The Quick Connect code expired before it was approved. Start again to get a fresh code."
        case .incompleteQuickConnectResponse:
            return "The server started Quick Connect but did not return a code to show."
        case .missingItemIdentifier:
            return "The server returned a media item without an identifier."
        case .invalidMediaURL:
            return "The SDK could not create a valid media URL."
        case .playbackDisabled:
            return "You can browse the library, but playback is disabled for your account. Contact your Jellyfin server admin to enable playback."
        case .downloadsDisabled:
            return "Downloads are disabled for your Jellyfin account."
        case .missingDownloadedFile:
            return "The downloaded file for this track is missing. Try re-downloading it."
        case .transcodingDisabled:
            return "This song cannot be played natively and cannot be transcoded due to a policy set by your Jellyfin server admin"
        case .remoteBitrateExceeded:
            return "This song exceeds the remote streaming bitrate limit set by your Jellyfin server admin."
        case .emptyPlaylistName:
            return "A playlist needs a name."
        case .playlistReadOnly:
            return "You don’t have permission to edit this playlist."
        case .emptyCollection(let name):
            return "“\(name)” doesn’t contain any songs."
        case .emptyInstantMix(let name):
            return "The server couldn’t make an instant mix from “\(name)”."
        case .downloadFailed(let reason):
            return "The server couldn’t send the file (\(reason))."
        }
    }
}

extension Error {
    var userFacingMessage: String {
        (self as? LocalizedError)?.errorDescription ?? localizedDescription
    }

    /// Whether this error just means "the work was cancelled" rather than
    /// something the user needs to know about.
    ///
    /// A cancelled request surfaces as `URLError.cancelled` once it has been
    /// through `URLSession`, and only as `CancellationError` when the task was
    /// cancelled before it got that far. Both happen routinely in normal use —
    /// a `.task(id:)` re-running, a view going away, a search term changing —
    /// so both must be treated as "no result", never as a failure to report.
    var isCancellation: Bool {
        if self is CancellationError { return true }
        if let urlError = self as? URLError, urlError.code == .cancelled { return true }
        return false
    }
}
