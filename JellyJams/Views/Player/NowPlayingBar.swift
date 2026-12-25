import SwiftUI

/// The standing mini player above the tab bar / at the bottom of the window.
/// It is permanent chrome: an idle listen reads "Not Playing" exactly like the
/// player's own empty state, and tapping still opens the full player — from
/// there a listener can reach the handover menu and control another device's
/// session even with nothing playing here. Transport buttons never nest in
/// that tap target; the play/skip controls are separate, and stand down
/// (disabled) while nothing is loaded.
struct NowPlayingBar: View {
    /// Where the bar is hosted, which decides how much chrome it draws for
    /// itself and how tightly it lays out.
    enum Presentation {
        /// The default: draws its own progress line (plus separator and bar
        /// background on macOS). The macOS and tvOS shells stack it below the
        /// tab view.
        case docked
        /// The tab bar accessory or iPad safe area bar supplies the glass
        /// background behind it.
        case accessory
        /// Hosted by the iOS 26 tab bar accessory while the tab bar is
        /// minimised, which leaves room for one condensed line of controls.
        case accessoryInline
    }

    var presentation: Presentation = .docked

    @Environment(SessionStore.self) private var session
    @Environment(PlaybackRouter.self) private var playbackRouter
    @Environment(PlayerPresentation.self) private var playerPresentation
    @Environment(DownloadStore.self) private var downloads
    #if !os(tvOS)
    @Environment(\.playbackInspectorPresented) private var inspectorPresented
    @Environment(\.playbackPanelSheet) private var panelSheet
    #endif

    /// The playback being shown: this device's own, or the remote session
    /// being monitored — the dock follows whichever is active.
    private var surface: any PlaybackSurface { playbackRouter.surface }
    private var clock: PlaybackClock { surface.clock }

    private var isDocked: Bool { presentation == .docked }
    private var isInline: Bool { presentation == .accessoryInline }
    

    var body: some View {
        let item = surface.currentItem
        // A downloaded track's cover comes from disk, never from the server.
        let localArtworkURL = item.flatMap { downloads.localArtworkURL(for: $0) }
        VStack(spacing: 0) {
            #if !os(tvOS)
            if isDocked { Divider() }
            #endif
            Group {
                #if os(tvOS)
                // The whole bar is one focus target: a clear-label button
                // behind the row supplies a focus frame the size of the
                // card, so the focus lift wraps the bar itself instead of
                // overshooting a narrower frame into the transport. The
                // metadata visual lets taps fall through to that button;
                // the transport buttons stay live on top of it.
                HStack(spacing: 12) {
                    metadata(item: item, localArtworkURL: localArtworkURL)
                        .allowsHitTesting(false)
                    transportButtons
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 12)
                .background {
                    Button {
                        playerPresentation.isShowingPlayer = true
                    } label: {
                        Color.clear
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Open Now Playing")
                }
                #else
                HStack(spacing: isInline ? 8 : 12) {
                    Button {
                        playerPresentation.isShowingPlayer = true
                    } label: {
                        metadata(item: item, localArtworkURL: localArtworkURL)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Open Now Playing")

                    #if os(macOS)
                    if !surface.isRemote {
                        VolumeSlider()
                            .frame(minWidth: 80, idealWidth: 140, maxWidth: 140)
                            .padding(.trailing, 8)
                    }
                    #endif

                    transportButtons

                    if !isInline {
                        if let inspectorPresented {
                            Toggle(isOn: inspectorPresented) {
                                Label("Queue and Lyrics", systemImage: "sidebar.trailing")
                                    .labelStyle(.iconOnly)
                                    .font(.title3)
                                    .frame(width: 36, height: 36)
                            }
                            .toggleStyle(.button)
                            .buttonStyle(.borderless)
                            .help(inspectorPresented.wrappedValue ? "Hide Queue and Lyrics" : "Show Queue and Lyrics")
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, isInline ? 8 : 12)
                #endif
            }
            .overlay(alignment: .bottom) {
                if isDocked {
                    #if os(tvOS)
                    // Inset past the focus card's rounded corners so the
                    // line stays within the bottom edge's straight run.
                    progressLine.padding(.horizontal, Self.cornerRadius)
                    #else
                    progressLine
                    #endif
                }
            }
        }
        #if !os(tvOS)
        .background { if isDocked { Rectangle().fill(.bar) } }
        #endif
    }

    /// The artwork-and-titles half of the bar. With nothing loaded it reads
    /// the player's own idle words — an artwork placeholder and "Not
    /// Playing" — keeping the row's geometry so the bar does not shift when
    /// a listen starts. On tvOS it is visual only: taps fall through to the
    /// whole-bar button behind the row.
    private func metadata(item: BaseItemDto?, localArtworkURL: URL?) -> some View {
        HStack(spacing: isInline ? 8 : 12) {
            #if os(macOS)
            ArtworkImage(url: item.flatMap { session.library.artworkURL(for: $0, size: 192) }, localURL: localArtworkURL)
                .frame(width: 64, height: 64)
            #else
            ArtworkImage(url: item.flatMap { session.library.artworkURL(for: $0, size: 96) }, localURL: localArtworkURL)
                .frame(width: isInline ? 28 : 40, height: isInline ? 28 : 44)
            #endif
            VStack(alignment: .leading, spacing: 2) {
                Text(item?.displayName ?? "Not Playing").font(.subheadline.weight(.medium)).lineLimit(1)
                if let artist = item?.subtitleArtist, !isInline {
                    Text(artist).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer(minLength: 0)
        }
    }

    /// Horizontal inset matching the tvOS focus card's corner radius so the
    /// progress line ends where the bottom edge's straight run ends.
    private static let cornerRadius: CGFloat = 16

    /// The play and skip controls. They stand down — disabled, not hidden,
    /// so the row keeps its width — while nothing is loaded: the bar is
    /// permanent now, and a transport with no session has nothing to steer.
    /// tvOS's larger title fonts overflow the 36pt frames the other
    /// platforms use, and the focused button lifts
    /// besides, so the pair sits further apart there — the same spacing the
    /// full player's transport uses — and keeps a pinch of room from the
    /// bar's trailing edge. Other platforms keep the spacing and edge the
    /// row has always had.
    private var transportButtons: some View {
        HStack(spacing: transportSpacing) {
            Button { surface.togglePlayPause() } label: {
                Image(systemName: surface.isPlaying ? "pause.fill" : "play.fill")
                    .font(isInline ? .title3 : .title2)
                    .frame(width: isInline ? 28 : 36, height: isInline ? 28 : 36)
            }
            .buttonStyle(.plain)
            .disabled(surface.currentItem == nil)
            if !isInline {
                Button { surface.next() } label: {
                    Image(systemName: "forward.fill")
                        .font(.title3)
                        .frame(width: 36, height: 36)
                }
                .buttonStyle(.plain)
                .disabled(!surface.canGoNext)
            }
        }
        #if os(tvOS)
        .padding(.trailing, 24)
        #endif
    }

    private var transportSpacing: CGFloat {
        #if os(tvOS)
        return 40
        #else
        return isInline ? 8 : 12
        #endif
    }

    private var progressLine: some View {
        GeometryReader { geo in
            let fillPercentage = clock.duration > 0
                ? min(max(clock.currentTime / clock.duration, 0), 1)
                : 0
            ZStack(alignment: .leading) {
                // Background
                RoundedRectangle(cornerRadius: 4)
                    .fill(.gray.opacity(0.3))
                
                // Foreground (animated fill)
                RoundedRectangle(cornerRadius: 4)
                    .fill(.tint)
                    .frame(width: geo.size.width * fillPercentage)
            }
            .animation(.easeInOut(duration: 1.0), value: fillPercentage)
        }
        .frame(height: 2)
    }
}
