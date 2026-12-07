import SwiftUI

/// The handover counterpart to the AirPlay picker: a speaker button that
/// raises a picker shaped like the system route picker — what's playing
/// (artwork, song, artist) above a scrollable list of devices, this one
/// first, then the active playback sessions discovered on the LAN.
///
/// Opening the picker is what first starts the browse, so the local-network
/// prompt only ever appears in answer to this tap. Pull to refresh (or the
/// refresh button where there is no pull gesture) starts a new search.
struct HandoverDevicesMenu: View {
    @Environment(HandoverService.self) private var handover
    @State private var isPresented = false

    var body: some View {
        Button {
            handover.requestBrowsing()
            isPresented = true
        } label: {
            Image(systemName: "hifispeaker.2")
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Handover")
        #if os(macOS)
        .popover(isPresented: $isPresented, arrowEdge: .bottom) {
            HandoverDevicesPicker()
                .frame(width: 320, height: 420)
        }
        #else
        .sheet(isPresented: $isPresented) {
            HandoverDevicesPicker()
                #if os(iOS)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
                #endif
        }
        #endif
    }
}

/// The picker's content: a now-playing header over the device list.
struct HandoverDevicesPicker: View {
    @Environment(HandoverService.self) private var handover
    @Environment(PlayerController.self) private var player
    @Environment(PlaybackRouter.self) private var playbackRouter
    @Environment(SessionStore.self) private var session
    @Environment(DownloadStore.self) private var downloads
    @Environment(\.dismiss) private var dismiss

    @State private var isRefreshing = false

    var body: some View {
        VStack(spacing: 0) {
            nowPlaying
                .padding()
            devices
        }
        #if os(tvOS)
        .frame(minWidth: 1280, idealWidth: 1920, minHeight: 720, idealHeight: 1080)
        #endif
        .remotePlayPause()
    }

    // MARK: - Now playing

    private var nowPlaying: some View {
        let item = playbackRouter.surface.currentItem
        return HStack(spacing: 12) {
            ArtworkImage(
                url: item.flatMap { session.library.artworkURL(for: $0, size: 200) },
                localURL: item.flatMap(downloads.localArtworkURL(for:)),
                cornerRadius: 8
            )
            .frame(width: 56, height: 56)
            VStack(alignment: .leading, spacing: 2) {
                Text(item?.displayName ?? "Not Playing")
                    .font(.headline)
                    .lineLimit(1)
                if let artist = item?.subtitleArtist {
                    Text(artist)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 0)

            #if !os(iOS)
            // No pull gesture outside iOS: the same refresh as a button.
            Button {
                Task { await refresh() }
            } label: {
                if isRefreshing {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: "arrow.clockwise")
                }
            }
            .buttonStyle(.borderless)
            .disabled(isRefreshing)
            .accessibilityLabel("Search Again")
            #endif
        }
    }

    // MARK: - Devices

    private var devices: some View {
        List {
            // This device's own session: lit from its local player,
            // which an active monitor has ditched.
            deviceRow(
                name: handover.effectiveDeviceName,
                symbol: HandoverIdentity.symbol(for: HandoverIdentity.deviceClass),
                subtitle: Self.subtitle(title: player.currentItem?.displayName, artist: player.currentItem?.subtitleArtist),
                isCurrent: handover.monitor == nil
            ) {
                handover.returnToLocal()
            }

            ForEach(handover.discoveredDevices) { device in
                deviceRow(
                    name: device.name,
                    symbol: device.symbolName,
                    subtitle: device.previewSubtitle,
                    isCurrent: handover.monitor?.device.id == device.id
                ) {
                    handover.select(device)
                }
            }
        }
        #if os(iOS)
        // Full-width rows with full-width separators, like the system
        // route picker's list.
        .listStyle(.plain)
        #elseif os(macOS)
        .listStyle(.inset)
        #endif
        .refreshable { await refresh() }
    }

    private func deviceRow(
        name: String,
        symbol: String,
        subtitle: String?,
        isCurrent: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button {
            action()
            dismiss()
        } label: {
            HStack(spacing: 12) {
                Image(systemName: symbol)
                    .font(.title3)
                    .frame(width: 28)
                VStack(alignment: .leading, spacing: 2) {
                    Text(name).lineLimit(1)
                    if let subtitle {
                        Text(subtitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
                if isCurrent {
                    Image(systemName: "checkmark")
                        .foregroundStyle(.tint)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isCurrent)
        .accessibilityAddTraits(isCurrent ? .isSelected : [])
    }

    private func refresh() async {
        isRefreshing = true
        await handover.refreshDevices()
        isRefreshing = false
    }

    /// "Song by Artist", or just the song, or nothing when idle.
    private static func subtitle(title: String?, artist: String?) -> String? {
        guard let title else { return nil }
        if let artist, !artist.isEmpty { return "\(title) by \(artist)" }
        return title
    }
}
