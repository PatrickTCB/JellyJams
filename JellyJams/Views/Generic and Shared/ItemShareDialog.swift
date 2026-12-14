#if !os(tvOS)
import SwiftUI

/// The choice offered before an item's share sheet: send the Jellyfin web
/// link (``JellyfinWebLink``), which opens in any browser signed in to the
/// server, or the `jellyjams://` link (``ItemLink``), which opens — or plays —
/// the item in Jelly Jams itself. The play flag only means anything to the
/// app link, so its toggle appears with that choice alone.
///
/// Raised from the item context menus: ``ItemContextMenu``, ``TrackRow``
/// and the downloads group menu. tvOS has no system share sheet, so the
/// whole feature is absent there.
struct ItemShareDialog: View {
    let item: BaseItemDto

    @Environment(SessionStore.self) private var session
    @Environment(\.dismiss) private var dismiss

    /// Which link the share sheet carries.
    enum LinkKind: CaseIterable, Identifiable {
        case jellyfin
        case jellyJams

        var id: Self { self }

        var label: String {
            switch self {
            case .jellyfin: "Jellyfin URL"
            case .jellyJams: "Jelly Jams URL"
            }
        }
    }

    @State private var linkKind = LinkKind.jellyfin
    @State private var startPlayback = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Link", selection: $linkKind) {
                        ForEach(LinkKind.allCases) { kind in
                            Text(kind.label).tag(kind)
                        }
                    }
                    .pickerStyle(.inline)

                    if linkKind == .jellyJams {
                        Toggle("Start Playback", isOn: $startPlayback)
                    }
                } footer: {
                    Text(footer)
                }

                if let shareURL {
                    Section("URL") {
                        Text(shareURL.absoluteString)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Share “\(item.displayName)”")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if let shareURL {
                        ShareLink(item: shareURL, subject: Text(item.displayName)) {
                            Text("Share")
                        }
                    }
                }
            }
        }
        #if os(iOS)
        .presentationDetents([.medium])
        .presentationDragIndicator(.visible)
        #else
        .frame(minWidth: 440, minHeight: 300)
        #endif
    }

    private var footer: String {
        switch linkKind {
        case .jellyfin:
            "Opens the item in the Jellyfin web app — works in any browser with access to this server."
        case .jellyJams:
            "Opens the item in Jelly Jams, on devices signed in to this server. Start Playback plays it instead of opening it."
        }
    }

    /// The link the current choices describe. Nil while there is no
    /// signed-in server or the item carries no id — the Share button then
    /// has nothing to send and stays out of the toolbar.
    private var shareURL: URL? {
        guard let user = session.currentUser, let itemId = item.id else { return nil }
        switch linkKind {
        case .jellyfin:
            return JellyfinWebLink.itemURL(
                serverURL: user.serverURL,
                serverId: user.serverId,
                itemId: itemId
            )
        case .jellyJams:
            return ItemLink(serverId: user.serverId, itemId: itemId, startPlayback: startPlayback).url
        }
    }
}
#endif
