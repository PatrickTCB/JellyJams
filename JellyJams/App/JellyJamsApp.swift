import SwiftUI
#if os(macOS)
import AppKit
import Sparkle

// This view model class publishes when new updates can be checked by the user
@MainActor
final class CheckForUpdatesViewModel: ObservableObject {
    @Published var canCheckForUpdates = false

    init(updater: SPUUpdater) {
        updater.publisher(for: \.canCheckForUpdates)
            .assign(to: &$canCheckForUpdates)
    }
}

// This is the view for the Check for Updates menu item
// Note: the intermediate view was necessary for the disabled state on the menu
// item to update on pre-Monterey systems — long before this app's deployment
// target — and is kept because Sparkle's own sample ships it this way.
// See https://stackoverflow.com/questions/68553092/menu-not-updating-swiftui-bug for more info
struct CheckForUpdatesView: View {
    @ObservedObject private var checkForUpdatesViewModel: CheckForUpdatesViewModel
    private let updater: SPUUpdater
    
    init(updater: SPUUpdater) {
        self.updater = updater
        self.checkForUpdatesViewModel = CheckForUpdatesViewModel(updater: updater)
    }
    
    var body: some View {
        Button("Check for Updates…", action: updater.checkForUpdates)
            .disabled(!checkForUpdatesViewModel.canCheckForUpdates)
    }
}
#endif

@main
struct JellyJamsApp: App {
    #if os(iOS) || os(tvOS)
    // Routes classic-Siri (SiriKit Media) intents to their in-app handler;
    // on iOS also routes background download events.
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    #elseif os(macOS)
    @NSApplicationDelegateAdaptor(MacAppDelegate.self) private var appDelegate
    #endif
    // The service graph belongs to ``AppServices``, the process-wide owner,
    // so a background launch that never creates a scene — an App Intent —
    // still shares this exact graph. The scenes hand those same instances to
    // the environment; the app itself only holds on to their owner.
    private let services: AppServices
    #if os(macOS)
    private static let helpURL = URL(string: "https://jellyjams.coffey.app/help")!
    private let updaterController: SPUStandardUpdaterController
    #endif
    /// Handover browses for other devices' sessions only while a scene is
    /// foregrounded; the phase is handed to the service as it changes.
    @Environment(\.scenePhase) private var scenePhase

    init() {
        // Referencing `shared` here forces the service graph, its session
        // restore and its wiring to run at process start, even when no scene
        // ever appears.
        services = AppServices.shared
        #if os(macOS)
        // Don't start the updater during test runs: its scheduled checks and
        // installer services have no place in a test host.
        updaterController = SPUStandardUpdaterController(startingUpdater: !AppServices.runningTests, updaterDelegate: nil, userDriverDelegate: nil)
        #endif
    }

    var body: some Scene {
        WindowGroup {
            RootContainerView()
                .environment(services.session)
                .environment(services.updates)
                .environment(services.player)
                .environment(services.player.clock)
                .environment(services.playerPresentation)
                .environment(services.playlistStore)
                .environment(services.libraryCache)
                .environment(services.favourites)
                .environment(services.bans)
                .environment(services.settingsPresentation)
                .environment(services.searchPresentation)
                .environment(services.preferences)
                .environment(services.downloads)
                .environment(services.pinnedItems)
                .environment(services.networkStatus)
                .environment(services.playbackRouter)
                .environment(services.handover)
                .environment(services.linkRouter)
                .onChange(of: scenePhase, initial: true) { previous, phase in
                    services.handover.isForeground = phase == .active
                    if phase == .active, previous != .active {
                        services.updates.retryIfNeeded()
                        #if !os(tvOS)
                        services.spotlight?.refreshIfNeeded()
                        #endif
                    }
                }
        }
        #if !os(tvOS)
        .commands {
            PlaybackCommands(player: services.player)
            SearchCommands(presentation: services.searchPresentation, session: services.session)
            if !services.session.isBrowseOnly {
                InspectorCommands()
            }
            #if os(macOS)
            CommandGroup(after: .appInfo) {
                CheckForUpdatesView(updater: updaterController.updater)
            }
            CommandGroup(replacing: .help) {
                Button("Jelly Jams Help") {
                    NSWorkspace.shared.open(Self.helpURL)
                }
                .keyboardShortcut("?", modifiers: .command)
            }
            #endif
            CommandGroup(replacing: .newItem) { }
            #if os(iOS)
            SettingsCommands(presentation: services.settingsPresentation)
            #endif
        }
        #endif
        #if os(macOS)
        .defaultSize(width: 1100, height: 720)
        #endif

        #if os(macOS)
        Settings {
            // The backend settings sheet browses — the bans screen opens
            // real album and artist pages, whose rows reach every store a
            // library screen uses — so the settings scene carries the
            // library service graph rather than the handful the settings
            // forms once needed alone.
            SettingsView()
                .environment(services.session)
                .environment(services.preferences)
                .environment(services.downloads)
                .environment(services.player)
                .environment(services.player.clock)
                .environment(services.playerPresentation)
                .environment(services.playlistStore)
                .environment(services.libraryCache)
                .environment(services.favourites)
                .environment(services.bans)
                .environment(services.pinnedItems)
                .environment(services.networkStatus)
                .environment(services.playbackRouter)
        }
        // Keeps the minimums the content asks for while `ResizableWindow` in
        // `SettingsView` adds `.resizable` to the hosting window so the user
        // can widen or resize it freely.
        .windowResizability(.contentMinSize)
        .defaultSize(width: 500, height: 920)
        #endif
    }
}
