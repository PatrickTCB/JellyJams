import Foundation
import SwiftUI

/// Drives the Jelly Jams Backend settings sheet.
///
/// The sheet's pattern, which every backend setting added later should
/// follow: opening it pings the backend, and the feature settings only take
/// input while that ping answers. The backend lives on a home LAN as often
/// as on the internet, so being unreachable must not hide the settings or
/// reset them — the state the app stored last time is shown, read-only,
/// beside the reason it could not ask better.
@MainActor
@Observable
final class JellyJamsBackendSettingsModel {
    /// Whether the backend can be talked to, and if so whether it knows who
    /// this device is yet. `unreachable` and `needsRegistration` both show
    /// remembered state and allow no edits; the difference is who has work
    /// to do — the network, or the Sign In button above.
    enum Connection: Equatable {
        case checking
        case unreachable(reason: String)
        case needsRegistration
        case online
    }

    private(set) var connection: Connection = .checking
    /// A refused Server Playlist change, shown until the next refresh or retry.
    private(set) var serverPlaylistError: String?
    private(set) var isApplyingServerPlaylistChange = false
    /// A refused limits save, shown until the next refresh or retry. The
    /// typed numbers stay put beside it — the address above keeps a failed
    /// registration's text for the same reason: fixing it should not mean
    /// retyping everything.
    private(set) var limitsError: String?
    private(set) var isApplyingLimitsChange = false

    /// Whether the Server Playlist switch takes input now: the backend is
    /// answering, it knows this account, and no change of its own is
    /// already in flight.
    var canEditServerPlaylist: Bool {
        connection == .online && !isApplyingServerPlaylistChange
    }

    /// Whether the mixtape-limit controls and their Save take input now:
    /// the same gate as the Server Playlist switch, counting the limits' own
    /// change in flight rather than the Server Playlist's.
    var canEditLimits: Bool {
        connection == .online && !isApplyingLimitsChange
    }

    /// The whole open-the-sheet ritual: ask the backend whether it lives,
    /// and when it does, ask it what it thinks of this account. The saved
    /// ``PreferencesStore/serverPlaylistJoined`` and mixtape limits speak
    /// until the answers arrive — they are the app's memory of the last ones.
    ///
    /// `backend` is the client built from the saved address, nil when there
    /// is no address to build one from or the address will not parse;
    /// `addressText` is what the field holds either way, which is all the
    /// model needs to say *why* it is unreachable.
    func refresh(
        backend: JellyJamsBackend?,
        addressText: String,
        userID: String?,
        registered: Bool,
        preferences: PreferencesStore
    ) async {
        serverPlaylistError = nil
        limitsError = nil
        connection = .checking

        guard let backend else {
            let trimmed = addressText.trimmingCharacters(in: .whitespacesAndNewlines)
            connection = .unreachable(reason: trimmed.isEmpty
                ? "No backend address has been saved yet. Add one above and press Verify if another device already set it up, or Sign In to register this one."
                : "The saved backend address is not valid. Correct it above and press Verify, or Sign In to register this one.")
            return
        }
        do {
            try await backend.ping()
        } catch let error where error.isCancellation {
            return
        } catch {
            connection = .unreachable(reason: error.userFacingMessage)
            return
        }

        // The Server Playlist, like every feature setting, belongs to a backend
        // account — and registering is what creates one.
        guard registered, let userID else {
            connection = .needsRegistration
            return
        }

        connection = .online
        await refreshServerPlaylist(backend: backend, userID: userID, preferences: preferences)
        await refreshLimits(backend: backend, userID: userID, preferences: preferences)
    }

    /// Flip the Server Playlist membership. The switch has already moved (this
    /// is a toggle, and toggles should answer immediately), so the saved
    /// state is written first and withdrawn if the backend disagrees — the
    /// backend's own answer, not the tap, is what the memory keeps.
    func setServerPlaylist(
        joined: Bool,
        backend: JellyJamsBackend?,
        userID: String?,
        preferences: PreferencesStore
    ) async {
        guard canEditServerPlaylist, let backend, let userID else { return }

        serverPlaylistError = nil
        isApplyingServerPlaylistChange = true
        preferences.serverPlaylistJoined = joined
        defer { isApplyingServerPlaylistChange = false }

        do {
            let answer = joined
                ? try await backend.joinServerPlaylist(userID: userID)
                : try await backend.leaveServerPlaylist(userID: userID)
            preferences.serverPlaylistJoined = answer.inServerPlaylist
        } catch let error where error.isCancellation {
            preferences.serverPlaylistJoined = !joined
        } catch {
            preferences.serverPlaylistJoined = !joined
            serverPlaylistError = error.userFacingMessage
        }
    }

    /// Asks the backend what it currently thinks of this account, and lets
    /// that answer replace the remembered one. A failure leaves the memory
    /// in place: the settings are still open and editable, and the switch
    /// shows the best truth the app has.
    private func refreshServerPlaylist(
        backend: JellyJamsBackend,
        userID: String,
        preferences: PreferencesStore
    ) async {
        do {
            let answer = try await backend.serverPlaylistStatus(userID: userID)
            preferences.serverPlaylistJoined = answer.inServerPlaylist
        } catch let error where error.isCancellation {
            return
        } catch {
            serverPlaylistError = error.userFacingMessage
        }
    }

    /// Save the mixtape limits the controls settled on. The pair is one
    /// setting — the backend's `/limits` always takes both numbers — so
    /// Save sends both values together. Like the address above, a refused
    /// save keeps the edited numbers where they can be fixed and retried;
    /// the backend's own answer, not the tap, is what the memory keeps, and
    /// the next refresh replaces the draft with it if this save never agreed.
    func setLimits(
        backend: JellyJamsBackend?,
        userID: String?,
        preferences: PreferencesStore
    ) async {
        guard canEditLimits, let backend, let userID else { return }

        limitsError = nil
        isApplyingLimitsChange = true
        defer { isApplyingLimitsChange = false }

        do {
            let answer = try await backend.setLimits(
                userID: userID,
                sameAlbumLimit: preferences.sameAlbumLimit,
                sameArtistLimit: preferences.sameArtistLimit
            )
            preferences.sameAlbumLimit = answer.sameAlbumLimit
            preferences.sameArtistLimit = answer.sameArtistLimit
        } catch let error where error.isCancellation {
            return
        } catch {
            limitsError = error.userFacingMessage
        }
    }

    /// Asks the backend what limits it currently keeps for this account,
    /// and lets that answer replace the remembered one — including for a
    /// draft a refused Save left behind, which this is what corrects. The
    /// same grace as the Server Playlist's refresh: a failure leaves the
    /// memory in place and says why beside the limit controls.
    private func refreshLimits(
        backend: JellyJamsBackend,
        userID: String,
        preferences: PreferencesStore
    ) async {
        do {
            let answer = try await backend.limits(userID: userID)
            preferences.sameAlbumLimit = answer.sameAlbumLimit
            preferences.sameArtistLimit = answer.sameArtistLimit
        } catch let error where error.isCancellation {
            return
        } catch {
            limitsError = error.userFacingMessage
        }
    }
}
