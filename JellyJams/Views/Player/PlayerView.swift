import SwiftUI
import MediaPlayer
import AVKit
#if os(iOS) || os(tvOS)
import UIKit
#endif

/// The full-screen "Now Playing" view: large artwork, favourite/ban actions,
/// scrubber, transport, secondary controls (AirPlay, handover, lyrics,
/// shuffle, repeat, Infinite Queue, queue), and macOS volume control.
struct PlayerView: View {
    @Environment(SessionStore.self) private var session
    @Environment(PlaybackRouter.self) private var playbackRouter
    @Environment(HandoverService.self) private var handover
    @Environment(DownloadStore.self) private var downloads
    @Environment(LinkRouter.self) private var linkRouter
    @Environment(PlayerPresentation.self) private var playerPresentation
    @Environment(\.dismiss) private var dismiss
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    #endif
    #if !os(tvOS)
    @Environment(\.playbackInspectorPresented) private var inspectorPresented
    @Environment(\.playbackInspectorPanel) private var inspectorPanel
    #endif

    /// The playback being rendered: this device's own, or the remote session
    /// being monitored. The clock comes from the same surface, so the
    /// scrubber and readouts tick whichever listen is on screen.
    private var surface: any PlaybackSurface { playbackRouter.surface }
    private var clock: PlaybackClock { surface.clock }

    @State private var isScrubbing = false
    @State private var scrubTime: Double = 0
    /// The panel presented as a sheet directly from the player — tvOS, and
    /// iOS at compact width where there is no inspector.
    @State private var sheetPanel: PlaybackPanel?
    /// Set when the player is pushed onto a navigation stack (macOS, iOS at
    /// regular width): pops the player route. Nil when presented as a sheet
    /// or full-screen cover (compact iOS, tvOS).
    var onNavigateDismiss: (() -> Void)?
    #if os(tvOS)
    /// Whether the scrubber row holds the remote's focus, so it can show a
    /// highlight and so leaving the row mid-scrub commits the pending seek.
    @FocusState private var isScrubberFocused: Bool
    /// How far each left/right press moves the playhead while the scrubber
    /// holds focus.
    private static let remoteSeekStep: Double = 10
    #endif

    /// The panel presented as a sheet from the player, if any. Inspector
    /// panels are hosted by the shell and don't cover the player.
    private var activePanel: PlaybackPanel? { sheetPanel }

    /// Whether the player is pushed onto a navigation stack rather than
    /// presented as a sheet or cover.
    private var isPushed: Bool { onNavigateDismiss != nil }

    #if os(iOS)
    /// Regular-width, compact-height layouts use the two-column player on
    /// iPadOS. iPhones also use it with compact height, covering landscape
    /// models whose width is compact as well as regular.
    private var usesLandscapeLayout: Bool {
        let compactHeight = verticalSizeClass == .compact
        return (horizontalSizeClass == .regular && compactHeight)
            || (UIDevice.current.userInterfaceIdiom == .phone && compactHeight)
    }
    #endif

    var body: some View {
        playerContent
            .playbackProblemAlert(isActive: activePanel == nil)
            #if !os(macOS)
            // On macOS the inspector flow always handles panel requests, so
            // sheetPanel never fires there.
            .sheet(item: $sheetPanel) { panel in
                panel.content(inInspector: false).playbackProblemAlert()
            }
            #endif
            .onDisappear {
                // A system back swipe pops a pushed player without going
                // through our own dismiss action; sync the presentation flag.
                if isPushed {
                    playerPresentation.isShowingPlayer = false
                }
            }
    }

    /// Dismisses the player: pops the navigation route when pushed, or
    /// dismisses the sheet/cover otherwise.
    private func dismissPlayer() {
        if let onNavigateDismiss {
            onNavigateDismiss()
            playerPresentation.isShowingPlayer = false
        } else {
            dismiss()
        }
    }

    private func show(_ panel: PlaybackPanel) {
        #if os(tvOS)
        sheetPanel = panel
        #else
        if let inspectorPresented, let inspectorPanel {
            // Inspector flow: open the inspector alongside the pushed player.
            inspectorPanel.wrappedValue = panel
            inspectorPresented.wrappedValue = true
        } else {
            // Sheet flow (compact iOS): present the panel from the player.
            sheetPanel = panel
        }
        #endif
    }

    @ViewBuilder private var playerContent: some View {
        #if os(tvOS)
        HStack(spacing: 24) {
            Spacer(minLength: 0)

            artwork(for: surface.currentItem)
                .frame(maxWidth: 720, maxHeight: 720)
                .shadow(color: .black.opacity(0.25), radius: 16, y: 8)
                .padding(.horizontal)

            VStack(spacing: 6) {
                handle
                Text(surface.currentItem?.displayName ?? "Not Playing")
                    .font(.title2.bold())
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                artistCredit(for: surface.currentItem)
                if surface.isRemote, let device = handover.monitor?.device {
                    Text("Playing on \(device.name)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                scrubber
                transport
                secondaryControls
            }
            .padding(.horizontal)

            Spacer(minLength: 0)
        }
        // The cover's own backdrop is translucent on tvOS; an opaque surface
        // filling the whole screen keeps the shell from showing through the
        // player. tvOS has no UIColor.systemBackground, so the dynamic
        // provider stands in for it — following the TV's light/dark appearance.
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(
            Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? .black : .white })
                .ignoresSafeArea()
        )
        .remotePlayPause()
        #elseif os(iOS)
        if usesLandscapeLayout {
            landscapePlayerContent
        } else {
            portraitPlayerContent
        }
        #else
        portraitPlayerContent
        #endif
    }

    #if !os(tvOS)
    /// The item metadata shared by the non-tvOS portrait and landscape layouts.
    @ViewBuilder private var trackMetadata: some View {
        VStack(spacing: 6) {
            Text(surface.currentItem?.displayName ?? "Not Playing")
                .font(.title2.bold())
                .lineLimit(2)
                .multilineTextAlignment(.center)
            artistCredit(for: surface.currentItem)
            if surface.isRemote, let device = handover.monitor?.device {
                Text("Playing on \(device.name)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal)
    }

    private var portraitPlayerContent: some View {
        VStack(spacing: 24) {
            handle
            Spacer(minLength: 0)

            artwork(for: surface.currentItem)
                .frame(maxWidth: 420, maxHeight: 420)
                .shadow(color: .black.opacity(0.25), radius: 16, y: 8)
                .padding(.horizontal)

            trackMetadata

            scrubber
            transport
            secondaryControls

            Spacer(minLength: 0)
        }
        .padding()
        .frame(minWidth: 360, minHeight: 520)
        .clearsInitialKeyboardFocus()
    }
    #endif

    #if os(iOS)
    /// Size classes select this layout; geometry only divides the space it receives.
    private var landscapePlayerContent: some View {
        GeometryReader { geometry in
            let horizontalPadding = 16.0
            let columnSpacing = 24.0
            let columnWidth = max(0, (geometry.size.width - (2 * horizontalPadding) - columnSpacing) / 2)
            let columnHeight = max(0, geometry.size.height - (2 * horizontalPadding))

            HStack(spacing: columnSpacing) {
                VStack(spacing: 12) {
                    Spacer(minLength: 0)

                    artwork(for: surface.currentItem)
                        .frame(maxWidth: min(420, columnWidth), maxHeight: min(420, columnHeight))
                        .shadow(color: .black.opacity(0.25), radius: 16, y: 8)
                        .padding(.horizontal)

                    // Preserve the text's height and let the artwork yield on short screens.
                    trackMetadata
                        .layoutPriority(1)

                    Spacer(minLength: 0)
                }
                .frame(width: columnWidth, height: columnHeight)

                VStack(spacing: 24) {
                    handle
                    Spacer(minLength: 0)

                    scrubber
                    transport
                    secondaryControls

                    Spacer(minLength: 0)
                }
                .frame(width: columnWidth, height: columnHeight)
            }
            .padding(horizontalPadding)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clearsInitialKeyboardFocus()
    }
    #endif

    /// The cover, tappable when the track belongs to an album: it opens that
    /// album's page — even when the queue came from a playlist or a mix —
    /// through ``open(_:)``. A track with no album leaves the cover plain.
    @ViewBuilder private func artwork(for item: BaseItemDto?) -> some View {
        // A downloaded track's cover comes from disk, never from the server.
        let localArtworkURL = item.flatMap(downloads.localArtworkURL(for:))
        let image = ArtworkImage(url: item.flatMap { session.library.artworkURL(for: $0, size: 800) }, localURL: localArtworkURL, cornerRadius: 12)
        if let album = item?.albumNavigationItem {
            Button { open(album) } label: { image }
                .buttonStyle(.plain)
        } else {
            image
        }
    }

    /// The artist credit, tappable when the track names an artist with an id
    /// to route on: it opens that artist's page — the first credited artist
    /// when there are several (see ``BaseItemDto/artistNavigationItem``).
    @ViewBuilder private func artistCredit(for item: BaseItemDto?) -> some View {
        if let artist = item?.subtitleArtist {
            let label = Text(artist).font(.title3).foregroundStyle(.secondary).lineLimit(1)
            if let artistItem = item?.artistNavigationItem {
                Button { open(artistItem) } label: { label }
                    .buttonStyle(.plain)
            } else {
                label
            }
        }
    }

    /// Stages the push through the link router — the shell switches to the
    /// tab hosting the item's section and that tab's stack pushes it — then
    /// dismisses the player so the page is what's left on screen.
    private func open(_ item: BaseItemDto) {
        linkRouter.navigate(to: item)
        dismissPlayer()
    }

    private var handle: some View {
        HStack {
            if !isPushed {
                Button { dismissPlayer() } label: {
                    Image(systemName: "chevron.down")
                        .font(.headline)
                }.buttonStyle(.glassProminent)
            }
            Spacer()
            if let item = surface.currentItem {
                // The same submenu the song's context menu offers — the song,
                // its album, its artists — shown icon-only, and nothing at
                // all when the backend can't take bans.
                BanMenu(item: item)
                    .labelStyle(.iconOnly)
                    .foregroundStyle(Color.secondary)
                FavouriteButton(item: item, size: .title3)
            }
        }
        // One focus row: up/down leaves it through its full-width frame, so
        // the remote reaches the scrubber below even though no control sits
        // directly beneath the edge-pinned Dismiss and Favourite buttons.
        .remoteFocusSection()
    }

    @ViewBuilder private var scrubber: some View {
        if surface.isRemote {
            remoteScrubber
        } else {
            localScrubber
        }
    }

    /// Monitoring another device: the position is theirs to seek, so the bar
    /// is greyed out and the one action offered is moving the listen here —
    /// and only when the session belongs to this account: the handover stays
    /// same-user even while the source has opened control to the network, so
    /// another user's device shows no move button at all.
    /// tvOS gets a focusable button in the scrub row's place — its idiom for
    /// a control the remote can reach — with the position shown above it.
    @ViewBuilder private var remoteScrubber: some View {
        #if os(tvOS)
        VStack(spacing: 8) {
            ProgressView(value: clock.currentTime, total: max(clock.duration, 0.1))
                .frame(maxWidth: .infinity)
            scrubberTimes
            if handover.canMovePlaybackHere {
                Button("Move playback session here") { handover.movePlaybackHere() }
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(.horizontal)
        .remoteFocusSection()
        #else
        VStack(spacing: 4) {
            Slider(value: .constant(clock.currentTime), in: 0...max(clock.duration, 0.1))
                .disabled(true)
            scrubberTimes
            if handover.canMovePlaybackHere {
                Button("Move playback session here") { handover.movePlaybackHere() }
                    .buttonStyle(.glass)
            }
        }
        .padding(.horizontal)
        .remoteFocusSection()
        #endif
    }

    private var localScrubber: some View {
        #if os(tvOS)
        // tvOS has no Slider, so the bar is a focusable button that stands in
        // for one: select grabs the playhead (scrub mode), left/right moves it,
        // and select again releases it into a seek — the remote's analogue of
        // dragging the iOS slider. Outside scrub mode, left/right is a quick
        // skip. The system Now Playing overlay still offers its own scrubbing.
        Button {
            if isScrubbing {
                surface.seek(to: scrubTime)
                isScrubbing = false
            } else {
                scrubTime = clock.currentTime
                isScrubbing = true
            }
        } label: {
            VStack(spacing: 4) {
                ProgressView(value: isScrubbing ? scrubTime : clock.currentTime, total: max(clock.duration, 0.1))
                    .frame(maxWidth: .infinity)
                    .tint(isScrubbing ? Color.white : Color.accentColor)
                scrubberTimes
            }
            .padding(.horizontal)
        }
        .buttonStyle(.plain)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(.quaternary)
                .opacity(isScrubberFocused ? 1 : 0)
        )
        .focused($isScrubberFocused)
        .onMoveCommand { direction in
            switch direction {
            case .left: moveScrubber(by: -Self.remoteSeekStep)
            case .right: moveScrubber(by: Self.remoteSeekStep)
            default: break
            }
        }
        // Leaving the row mid-scrub commits the pending position, like letting
        // go of the slider.
        .onChange(of: isScrubberFocused) { _, focused in
            if !focused, isScrubbing {
                surface.seek(to: scrubTime)
                isScrubbing = false
            }
        }
        .remoteFocusSection()
        #else
        VStack(spacing: 4) {
            Slider(
                value: Binding(
                    get: { isScrubbing ? scrubTime : clock.currentTime },
                    set: { scrubTime = $0 }
                ),
                in: 0...max(clock.duration, 0.1),
                onEditingChanged: { editing in
                    if editing {
                        isScrubbing = true
                        scrubTime = clock.currentTime
                    } else {
                        surface.seek(to: scrubTime)
                        isScrubbing = false
                    }
                }
            )
            scrubberTimes
        }
        .padding(.horizontal)
        .remoteFocusSection()
        #endif
    }

    /// The elapsed/total readout under the bar. While scrubbing it names the
    /// pending position, not the clock's.
    private var scrubberTimes: some View {
        HStack {
            Text(Format.duration(isScrubbing ? scrubTime : clock.currentTime))
            Spacer()
            Text(Format.duration(clock.duration))
        }
        .font(.caption.monospacedDigit())
        .foregroundStyle(.secondary)
    }

    #if os(tvOS)
    /// A left/right press on the focused scrubber: while scrubbing it moves the
    /// pending playhead (committed on release); otherwise it seeks at once.
    private func moveScrubber(by delta: Double) {
        if isScrubbing {
            scrubTime = max(0, min(scrubTime + delta, clock.duration))
        } else {
            surface.seek(to: clock.currentTime + delta)
        }
    }
    #endif

    private var transport: some View {
        HStack(spacing: 40) {
            Button { surface.previous() } label: {
                Image(systemName: "backward.fill").font(.title)
            }
            .buttonStyle(.plain)

            // The start/stop haptic answers the player's state, not this
            // press — see the feedback on the transport below.
            Button { surface.togglePlayPause() } label: {
                Image(systemName: surface.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                    .font(.system(size: 64))
            }
            .buttonStyle(.plain)
            #if !os(tvOS)
            .keyboardShortcut(.space, modifiers: [])
            #endif

            Button { surface.next() } label: {
                Image(systemName: "forward.fill").font(.title)
            }
            .buttonStyle(.plain)
            .disabled(!surface.canGoNext)
        }
        .remoteFocusSection()
        // While the player is up it is the active presentation, so the
        // play/pause feeling answers from here — a heavy impact on any start
        // or stop, triggered by the player's state rather than the press. The
        // root hosts the same feeling for every other source and stands down
        // while the player is showing, so the two never double-fire (see
        // ``RootContainerView``).
        .sensoryFeedback(trigger: surface.isPlaying) { _, _ in
            .impact(weight: .heavy, intensity: 1)
        }
    }

    @ViewBuilder private var secondaryControls: some View {
        #if os(macOS)
        // Equal-width flexible sides keep the buttons centred under the
        // transport while the volume slider sits at the trailing edge.
        HStack(spacing: 16) {
            Color.clear.frame(maxWidth: .infinity, maxHeight: 0)
            secondaryButtons.fixedSize()
            if surface.isRemote {
                // The volume belongs to the device actually playing; the
                // space stays so the buttons keep their centring.
                Color.clear
                    .frame(minWidth: 80, maxWidth: 160, maxHeight: 0)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            } else {
                VolumeSlider()
                    .frame(minWidth: 80, maxWidth: 160)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
        .padding(.horizontal)
        #else
        secondaryButtons
        #endif
    }

    private var secondaryButtonsSpacing: CGFloat {
        #if os(iOS)
        return usesLandscapeLayout ? 12 : 24
        #else
        return 24
        #endif
    }

    private var secondaryButtons: some View {
        HStack(spacing: secondaryButtonsSpacing) {
            #if os(iOS)
            // AirPlay routes this device's own audio session, so the picker
            // is mobile-only; it stands up whether or not something is playing.
            if !surface.isRemote {
                AirPlayPicker()
            }
            #endif

            // Handover: always shown, since this device is always listed.
            // Opening it starts the browse, which raises the local-network
            // prompt on first use.
            HandoverDevicesMenu()

            // The current track's lyrics. Always in the row, so the controls
            // don't shift as tracks change, and disabled when there are none
            // to show: nothing playing, or a track the server has no lyrics
            // for. The tint in this row marks the modes that are on.
            Button("Lyrics", systemImage: "quote.bubble") { show(.lyrics) }
                .labelStyle(.iconOnly)
                .buttonStyle(.plain)
                .disabled(!(surface.currentItem?.supportsLyrics ?? false))
                .sensoryFeedback(trigger: sheetPanel) { _, panel in
                    panel == .lyrics ? .selection : nil
                }

            Button { surface.toggleShuffle() } label: {
                Image(systemName: "shuffle")
                    .foregroundStyle(surface.isShuffled ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
            }
            .buttonStyle(.plain)
            .sensoryFeedback(.selection, trigger: surface.isShuffled)

            Button { surface.cycleRepeatMode() } label: {
                Image(systemName: surface.repeatMode.systemImage)
                    .foregroundStyle(surface.repeatMode == .repeatNone ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tint))
            }
            .buttonStyle(.plain)
            .sensoryFeedback(.selection, trigger: surface.repeatMode)

            // The same preference the backend settings sheet's toggle edits —
            // Infinite Queue is one switch with two handles. Lit while on;
            // when the backend cannot be reached it simply does nothing rather
            // than refusing the tap. With no backend configured there is
            // nothing to switch at all, so the button stands down on the one
            // common state every backend behaviour shares
            // (``PreferencesStore/isBackendConfigured``) — and the surface
            // says which state that is: this device's own choice locally, the
            // source's as its snapshots publish it while monitoring, nil when
            // the source has no backend to extend with. A tap on a monitored
            // session is a `/control` command the playing device applies to
            // its own queue.
            if surface.infiniteQueueEnabled != nil {
                Button { surface.toggleInfiniteQueue() } label: {
                    Image(systemName: "infinity")
                        .foregroundStyle(surface.infiniteQueueEnabled == true ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                }
                .buttonStyle(.plain)
                .sensoryFeedback(.selection, trigger: surface.infiniteQueueEnabled)
            }

            Button("Queue", systemImage: "list.bullet") { show(.queue) }
                .labelStyle(.iconOnly)
                .buttonStyle(.plain)
        }
        .font(.title3)
        .remoteFocusSection()
    }
}
