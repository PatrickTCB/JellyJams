import JellyfinAPI

/// The part of Jellyfin's user policy the app uses. Missing fields (including
/// accounts saved before policy was recorded) keep the previous behaviour.
struct UserMediaPolicy: Codable, Hashable, Sendable {
    var enableMediaPlayback: Bool?
    var enableContentDownloading: Bool?
    var enableAudioPlaybackTranscoding: Bool?
    var remoteClientBitrateLimit: Int?
    var enableLyricManagement: Bool?

    var isBrowseOnly: Bool { enableMediaPlayback == false }
    var canDownload: Bool { !isBrowseOnly && enableContentDownloading != false }

    /// Jellyfin only transcodes audio on request when this permission is
    /// granted, so an explicit `false` is the native-only setting.
    var requiresNativePlayback: Bool { enableAudioPlaybackTranscoding == false }

    /// Jellyfin reports bits per second, with zero meaning unlimited.
    var remoteBitrateLimit: Int? {
        guard let remoteClientBitrateLimit, remoteClientBitrateLimit > 0 else { return nil }
        return remoteClientBitrateLimit
    }
}

extension UserMediaPolicy {
    init(_ policy: JellyfinAPI.UserPolicy) {
        enableMediaPlayback = policy.enableMediaPlayback
        enableContentDownloading = policy.enableContentDownloading
        enableAudioPlaybackTranscoding = policy.enableAudioPlaybackTranscoding
        remoteClientBitrateLimit = policy.remoteClientBitrateLimit
        enableLyricManagement = policy.enableLyricManagement
    }
}
