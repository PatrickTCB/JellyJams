import SwiftUI
#if os(tvOS)
import UIKit
#endif

/// A song's lyrics, read along with it: one line per row, with the line being
/// sung highlighted and kept in view.
///
/// Now Playing and the inspector follow the player as tracks change. A song's
/// context menu opens a sheet pinned to that song; its lines are read along
/// only while that song is the one playing.
struct LyricsView: View {
    /// The song to show, or nil to follow the player.
    var track: BaseItemDto?
    var inInspector = false

    @Environment(SessionStore.self) private var session
    @Environment(PlaybackRouter.self) private var playbackRouter
    @Environment(\.dismiss) private var dismiss

    @State private var loader = LoadableModel(LyricTimeline())

    private var timeline: LyricTimeline { loader.value }

    /// The playback being followed — local, or the monitored session, whose
    /// lyrics resolve against this device's server like any other item's.
    private var surface: any PlaybackSurface { playbackRouter.surface }

    /// The song whose lyrics are on screen.
    private var item: BaseItemDto? { track ?? surface.currentItem }

    /// Whether the song on screen is the one playing — the only song the
    /// clock is timing, so the only one with a line being sung.
    private var isCurrent: Bool {
        guard let id = item?.id else { return false }
        return id == surface.currentItem?.id
    }

    private var lyrics: some View {
        LyricLines(timeline: timeline, isCurrent: isCurrent, clock: surface.clock)
            // Start each new track at the top.
            .id(item?.id)
            // An empty scroll view otherwise sizes itself to its padding,
            // leaving the status message only a few characters wide.
            .frame(maxWidth: .infinity)
            .overlay { overlay }
    }

    private var sheet: some View {
        NavigationStack {
            lyrics
                .navigationTitle("Lyrics")
                // On iOS and macOS, the song on screen needn't be the one
                // playing, so the sheet names it — falling back the way the
                // now playing screen does (tvOS has no navigationSubtitle).
                #if !os(tvOS)
                .navigationSubtitle(item?.displayName ?? "Not Playing")
                #endif
                #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
                #endif
                #if os(tvOS)
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Done") { dismiss() }
                    }
                }
                #else
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Done") { dismiss() }
                    }
                }
                .padding()
                #endif
        }
        #if os(tvOS)
        .frame(minWidth:1280, idealWidth: 1920, minHeight: 720, idealHeight: 1080)
        // The sheet's own backdrop is translucent on tvOS, letting the player
        // show through the lines. An opaque surface following the TV's
        // light/dark appearance stands in for it — tvOS has no
        // UIColor.systemBackground, so the dynamic provider fills in, the same
        // arrangement the full-screen player uses.
        .background(
            Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? .black : .white })
                .ignoresSafeArea()
        )
        #else
        .frame(minWidth: 360, minHeight: 420)
        #endif
    }

    var body: some View {
        Group {
            if inInspector {
                VStack(spacing: 0) {
                    Text(item?.displayName ?? "Not Playing")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .padding(.horizontal)
                    lyrics
                }
            } else {
                sheet
            }
        }
        .task(id: item?.id) {
            // Kept while the new track's load runs, the last track's lines
            // would be read against the new track's clock.
            loader.reset()
            await load()
        }
        .remotePlayPause()
        #if os(tvOS)
        // The lines are read from across the room with the remote put down,
        // so the screen saver must not cover them: hold the idle timer off
        // while the sheet is up and hand it back on dismiss. Everywhere else
        // the idle timer is left to the system, so the listener's own
        // "Start After" setting decides when the screen saver starts. The
        // player's own sleep prevention is opted out once at creation (see
        // ``PlayerController``) rather than toggled here — tvOS 26 has been
        // reported to ignore flips of that property back to true.
        .onAppear { UIApplication.shared.isIdleTimerDisabled = true }
        .onDisappear { UIApplication.shared.isIdleTimerDisabled = false }
        #endif
    }

    @ViewBuilder private var overlay: some View {
        if let errorMessage = loader.errorMessage, timeline.isEmpty {
            LoadFailureOverlay(title: "Couldn’t Load Lyrics", message: errorMessage) {
                await load()
                return loader.errorMessage == nil
            }
        } else if timeline.isEmpty, loader.isPending {
            if session.serverReachable {
                ProgressView()
            } else {
                // Offline, the request waits up to a minute for the connection
                // to come back rather than failing, so say why nothing has
                // arrived instead of spinning.
                OfflineView {
                    await load()
                    return loader.errorMessage == nil
                }
            }
        } else if timeline.isEmpty {
            ContentUnavailableView("No Lyrics", systemImage: "quote.bubble")
        }
    }

    private func load() async {
        let item = self.item
        await loader.load {
            guard let item else { return LyricTimeline() }
            return try await session.library.lyrics(for: item)
        }
    }
}

/// The lines themselves, with the one being sung highlighted and scrolled to
/// the middle of the view.
///
/// The only part of the view that observes the ``PlaybackClock``, which
/// ticks every half second: the current line is worked out here, once per
/// tick, and handed to each row as a plain flag. The clock arrives from the
/// playback surface — the local player's, or the monitored session's.
private struct LyricLines: View {
    let timeline: LyricTimeline
    /// Whether the song is the one playing. The clock times only that one,
    /// so any other song's lines are shown with none of them current.
    let isCurrent: Bool
    let clock: PlaybackClock
    @State private var position = ScrollPosition(idType: Int.self)
    /// Set while the listener scrolls the lines by hand, so following the
    /// song doesn't drag them back mid-gesture. Following picks up again at
    /// the next line once they let go.
    @State private var isBrowsing = false

    var body: some View {
        let currentIndex = isCurrent ? timeline.currentLineIndex(at: clock.currentTime) : nil
        ScrollView {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(timeline.lines.indices, id: \.self) { index in
                    LyricRow(text: timeline.lines[index], isCurrent: index == currentIndex)
                }
            }
            .scrollTargetLayout()
            .padding()
        }
        .scrollPosition($position, anchor: .center)
        .onScrollPhaseChange { _, phase in
            switch phase {
            case .tracking, .interacting, .decelerating: isBrowsing = true
            case .idle: isBrowsing = false
            // `.animating` is the automatic scroll to the current line.
            default: break
            }
        }
        .onChange(of: currentIndex) { _, index in
            guard let index, !isBrowsing else { return }
            withAnimation { position.scrollTo(id: index, anchor: .center) }
        }
    }
}

/// One lyric line. Its inputs are plain values rather than the clock — the
/// queue's rows follow the same rule — so a tick that leaves the highlight
/// where it was doesn't re-render the row.
private struct LyricRow: View {
    let text: String
    let isCurrent: Bool

    var body: some View {
        Text(text)
            .frame(maxWidth: .infinity, alignment: .leading)
            .foregroundStyle(isCurrent ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
    }
}
