import SwiftUI

/// The handover counterpart to the AirPlay picker: a headphones button whose
/// menu lists this device first, then the active playback sessions discovered
/// on the LAN — device icon, device name, and what's playing — in the AirPlay
/// menu's shape. Picking a session monitors it; the device already being
/// monitored stands down. Picking this device while a remote session is up
/// returns here: the followed listen ends and this device sits at its own
/// (empty) player until a local listen starts or another session is picked.
struct HandoverDevicesMenu: View {
    /// How many characters of the "name - title by artist" line to show
    /// before truncating with an ellipsis. Tweak freely.
    static let labelCharacterLimit = 25

    @Environment(HandoverService.self) private var handover
    @Environment(PlayerController.self) private var player

    var body: some View {
        Menu {
            // This device's own session: lit from its local player, which
            // an active monitor has ditched. Disabled whenever this device
            // is already where the player is looking.
            Button {
                handover.returnToLocal()
            } label: {
                Label {
                    Text(Self.label(
                        name: handover.effectiveDeviceName,
                        title: player.currentItem?.displayName,
                        artist: player.currentItem?.subtitleArtist
                    ))
                    .lineLimit(1)
                } icon: {
                    Image(systemName: HandoverIdentity.symbol(for: HandoverIdentity.deviceClass))
                }
            }
            .disabled(handover.monitor == nil)
            // Menu content appears as the menu opens: the user asked for
            // other devices, so browse now (and prompt on first use).
            .onAppear { handover.browseNow() }

            Divider()

            ForEach(handover.discoveredDevices) { device in
                Button {
                    handover.select(device)
                } label: {
                    Label {
                        Text(Self.label(for: device))
                            .lineLimit(1)
                    } icon: {
                        Image(systemName: device.symbolName)
                    }
                }
                .disabled(handover.monitor?.device.id == device.id)
            }
        } label: {
            Image(systemName: "hifispeaker.2")
        }
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .accessibilityLabel("Handover")
    }

    /// One line: "14 - Song Name by Artist Name", capped at
    /// ``labelCharacterLimit`` characters.
    static func label(for device: HandoverDevice) -> String {
        label(name: device.name, title: device.previewTitle, artist: device.previewArtist)
    }

    /// The same line from its parts, so this device can be named from its
    /// own player's state rather than a discovered record.
    private static func label(name: String, title: String?, artist: String?) -> String {
        var text = name
        if let title {
            text += " - \(title)"
            if let artist, !artist.isEmpty {
                text += " by \(artist)"
            }
        }
        if text.count > labelCharacterLimit {
            text = String(text.prefix(labelCharacterLimit)) + "…"
        }
        return text
    }
}
