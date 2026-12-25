import SwiftUI

/// The two views reached from Now Playing, whether in a sheet or alongside
/// the library.
enum PlaybackPanel: String, Identifiable {
    case queue, lyrics

    var id: Self { self }

    @MainActor @ViewBuilder
    func content(inInspector: Bool) -> some View {
        switch self {
        case .queue: QueueView(inInspector: inInspector)
        case .lyrics: LyricsView(inInspector: inInspector)
        }
    }
}

#if !os(tvOS)
extension EnvironmentValues {
    /// The mini player can toggle its window's inspector even when the tab
    /// bar accessory is recreated.
    @Entry var playbackInspectorPresented: Binding<Bool>?
    /// Which panel the inspector shows. The player writes here when the
    /// listener taps Lyrics or Queue, opening the inspector alongside the
    /// pushed player rather than dismissing it first.
    @Entry var playbackInspectorPanel: Binding<PlaybackPanel>?
    /// On compact iOS, where panels present as sheets rather than an
    /// inspector, the mini player raises the sheet through this binding.
    @Entry var playbackPanelSheet: Binding<PlaybackPanel?>?
}

struct PlaybackInspector: View {
    @Binding var selection: PlaybackPanel
    @Environment(\.playbackInspectorPresented) private var inspectorPresented

    var body: some View {
        // SwiftUI can keep a collapsed column mounted. Only follow the queue
        // or fetch lyrics while the listener has the inspector open.
        if let inspectorPresented, inspectorPresented.wrappedValue {
            VStack(spacing: 0) {
                HStack {
                    Picker("Playback", selection: $selection) {
                        Text("Queue").tag(PlaybackPanel.queue)
                        Text("Lyrics").tag(PlaybackPanel.lyrics)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()

                    #if os(iOS)
                    Button("Close", systemImage: "xmark", role: .close) {
                        inspectorPresented.wrappedValue = false
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.glass)
                    .buttonBorderShape(.circle)
                    #endif
                }
                .padding(.horizontal)
                .padding(.vertical, 8)

                selection.content(inInspector: true)
            }
        }
    }
}
#endif
