import SwiftUI
#if os(iOS)
import UIKit
#endif

/// The signed-in app shell.
///
/// - Phones at any width or orientation, and any compact-width scene, use a
///   Library tab to group the library sections (``tabLayout``).
/// - iPad at regular width, macOS and tvOS give each section its own tab in
///   a sidebar-adaptable `TabView` (``sidebarLayout``).
///
/// The tab view hosts the mini player on iOS and iPadOS. On macOS
/// and tvOS it sits below the tab view.
struct MainShellView: View {
    #if os(macOS)
    static let minimumWidth: CGFloat = 400
    #endif

    @State private var selection: LibrarySection = .home
    /// The back stacks the tabs push onto, owned here so a link's push
    /// survives the tab content being built or rebuilt around it.
    @State private var navigators = ShellNavigators()
    /// Raised by the Home toolbar's sparkles button; the sheet itself is
    /// hosted above the tabs in ``body``, like the player and settings ones.
    @State private var isPresentingTextToTunes = false
    @Environment(SessionStore.self) private var session
    @Environment(JellyfinUpdates.self) private var updates
    @Environment(PlaybackRouter.self) private var playbackRouter
    @Environment(PlayerPresentation.self) private var playerPresentation
    @Environment(LinkRouter.self) private var linkRouter
    @Environment(SearchPresentation.self) private var searchPresentation
    #if !os(tvOS)
    @Environment(DownloadStore.self) private var downloads
    @State private var showingInspector = false
    /// On iOS at compact width, panels present as sheets rather than an
    /// inspector. The mini player raises the sheet through this state.
    @State private var compactPanel: PlaybackPanel?
    @SceneStorage("playbackInspectorPanel") private var inspectorPanel: PlaybackPanel = .queue
    /// Tracks the navigator the player was pushed onto, and the path count
    /// before the push, so a system back-swipe that already popped the player
    /// doesn't cause a double-pop when `isShowingPlayer` resets.
    @State private var playerRouteNavigator: LibraryNavigator?
    @State private var pathCountBeforePlayer = 0
    #endif
    @Environment(PreferencesStore.self) private var preferences
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    /// Whether the shell shows the tab bar with the collapsed Library hub
    /// rather than the sidebar-adaptable tabs with each section exposed.
    ///
    /// Every phone uses the hub, at any width or orientation — compact
    /// widths (all iPhones in portrait) and regular widths alike (iPhone
    /// Plus/Max landscape, the unfolded Duo's inner screen). Only iPad at
    /// regular width gets the sidebar's expanded sections. This matches
    /// ``NowPlayingDock``, which already treats every phone as a
    /// bottom-tab-bar device.
    private var usesLibraryHub: Bool {
        horizontalSizeClass == .compact || UIDevice.current.userInterfaceIdiom == .phone
    }
    #endif
    #if !os(macOS)
    @Environment(SettingsPresentation.self) private var settingsPresentation
    #endif

    /// The library sections the sidebar offers, Mixtapes among them only while
    /// the app is registered with a backend.
    private var librarySections: [LibrarySection] {
        LibrarySection.libraryGroup(showingMixtapes: preferences.isBackendConfigured)
    }

    /// The tab that hosts a section: the iPhone Library hub groups every
    /// library section under one tab, whose stack then pushes the section
    /// beneath the item; everywhere else each section has its own tab. The
    /// platform split lives here rather than at the call site, so no platform
    /// sees a constant-folded dead branch.
    private func tabHosting(_ section: LibrarySection) -> LibrarySection {
        #if os(iOS)
        if usesLibraryHub && librarySections.contains(section) { return .albums }
        #endif
        return section
    }

    var body: some View {
        playbackHost
            #if !os(tvOS)
            // Set at the body level rather than inside `playbackHost` so the
            // values survive `playbackHost` restructuring when the size class
            // changes — the mini player deep inside the dock modifiers must
            // keep seeing them across a resize.
            .environment(\.playbackInspectorPresented, usesPlaybackInspector
                ? (session.isBrowseOnly ? .constant(false) : $showingInspector)
                : nil)
            .environment(\.playbackInspectorPanel, usesPlaybackInspector ? $inspectorPanel : nil)
            #endif
            // Hosted here rather than by the toolbar button that raises it,
            // for the settings sheet's own reason: a sheet owned by a
            // toolbar item dies with the tab bar teardown on iOS.
            .sheet(isPresented: $isPresentingTextToTunes) { TextToTunesSheet() }
            #if !os(tvOS)
            // Stay on the current page for a restart. A shutdown or network
            // outage goes to Downloads on devices and accounts that have it.
            .onChange(of: shouldOpenDownloads, initial: true) { _, open in
                if open { selection = .downloads }
            }
            #endif
            // ⌘F (``SearchCommands``) asks for the search field: switch to
            // the tab that hosts it. The focus request itself is taken by
            // ``SearchView`` once its field is up — it may not exist yet.
            .onChange(of: searchPresentation.isFocusRequested) { _, requested in
                if requested { selection = .search }
            }
            // Losing the registration removes Mixtapes from under the
            // selection; left alone the shell would be showing a destination
            // that no longer exists.
            .onChange(of: preferences.isBackendConfigured) { _, active in
                if !active, selection == .mixtapes { selection = .albums }
            }
            // A link or Spotlight result stages a navigation request; the
            // shell's half of the hand-off is the tab switch. The push is the
            // stack's half (see LibraryNavigationStack): it happens there,
            // once the stack is on screen, because a path appended before its
            // stack exists can be ignored by NavigationStack — which is why
            // link opens used to land on the section root. The two halves
            // consume separate signals (navigationRequest here,
            // pendingNavigation in the stack), each cleared by its own
            // consumer, so a push can never clear the signal the shell is
            // still waiting on, or vice versa.
            .onChange(of: linkRouter.navigationRequest, initial: true) { _, request in
                guard let request else { return }
                selection = tabHosting(request.section)
                linkRouter.completeNavigationRequest()
            }
            #if os(iOS)
            // Swapping between the hub and the sidebar destroys the tab
            // content; drop the back stacks with it, as the stack-owned
            // navigators used to be destroyed too.
            .onChange(of: usesLibraryHub) { _, _ in navigators.reset() }
            // A foldable device (or a Plus/Max phone rotating) can swap the
            // horizontal size class mid-session. The player and inspector
            // present differently at compact vs regular width, so tear down
            // whatever is up rather than leaving an unreachable presentation.
            .onChange(of: usesPlaybackInspector) { wasUsing, isUsing in
                dismissForSizeClassChange(leavingInspectorMode: wasUsing && !isUsing)
            }
            #endif
            #if !os(tvOS)
            // On inspector platforms the player is pushed onto the current
            // tab's navigation stack rather than presented as a sheet.
            .onChange(of: playerPresentation.isShowingPlayer) { _, isShowing in
                syncPlayerRoute(isShowing: isShowing)
            }
            #endif
            #if os(tvOS)
            // A playback session starting from nothing opens the player —
            // including a handover session selected while this device is
            // idle, since the surface is the playback the UI follows. One
            // starting while a session is already running keeps the current
            // screen — the listener is already listening. Track changes and
            // queue swaps never cross this transition, so they never
            // interrupt whatever is on screen.
            .onChange(of: playbackRouter.surface.currentItem == nil) { wasEmpty, isEmpty in
                if wasEmpty && !isEmpty {
                    playerPresentation.isShowingPlayer = true
                }
            }
            #endif
            #if !os(macOS)
            // Asked here, once someone is signed in: Siri permission is only
            // worth granting when there is a library for Siri to play from.
            // tvOS needs it as much as iOS — the SiriKit Media domain is the
            // only playback path there.
            .task {
                if !session.isBrowseOnly { MediaIntentHandler.requestAuthorizationIfNeeded() }
            }
            #endif
    }

    #if !os(tvOS)
    /// Whether panels present in an inspector column rather than as sheets.
    /// macOS always has room for the column; iOS only at regular width.
    private var usesPlaybackInspector: Bool {
        #if os(iOS)
        horizontalSizeClass == .regular
        #else
        true
        #endif
    }
    #endif

    /// Keep one inspector above all the tabs and their navigation stacks.
    /// SwiftUI restores the column; the scene remembers which panel it held.
    @ViewBuilder private var playbackHost: some View {
        let shell = settingsHost.safeAreaInset(edge: .top, spacing: 0) { serverStatus }
        #if os(tvOS)
        // The remote's Menu button dismisses the full-screen player.
        shell
            .fullScreenCover(isPresented: Bindable(playerPresentation).isShowingPlayer) { PlayerView() }
            .playbackProblemAlert(isActive: !playerPresentation.isShowingPlayer)
        #else
        if usesPlaybackInspector {
            let inspector: Binding<Bool> = session.isBrowseOnly ? .constant(false) : $showingInspector
            shell
                .inspector(isPresented: inspector) {
                    PlaybackInspector(selection: $inspectorPanel)
                        .inspectorColumnWidth(min: 280, ideal: 340, max: 480)
                }
                // The player is pushed onto the current tab's navigation
                // stack (see the isShowingPlayer handler in `body`), so the
                // inspector overlays it from this shell level rather than
                // being trapped behind a sheet. The inspector environment
                // values are set at the `body` level so they survive this
                // branch restructuring on a size-class change.
                .playbackProblemAlert(isActive: !playerPresentation.isShowingPlayer)
        } else {
            // Compact iOS: panels are sheets. The player presents its own
            // from within; the mini player raises one through compactPanel.
            shell
                .sheet(item: $compactPanel) { panel in
                    panel.content(inInspector: false)
                        .playbackProblemAlert(isActive: !playerPresentation.isShowingPlayer)
                }
                .environment(\.playbackPanelSheet, $compactPanel)
                .sheet(isPresented: Bindable(playerPresentation).isShowingPlayer) {
                    PlayerView()
                }
                .playbackProblemAlert(isActive: !playerPresentation.isShowingPlayer)
        }
        #endif
    }

    #if !os(tvOS)
    /// Pushes or pops the player route on the current tab's navigation stack
    /// as `isShowingPlayer` changes. On inspector platforms the player is a
    /// pushed view, not a sheet; compact iOS keeps the sheet hosted in
    /// ``playbackHost`` and never reaches this.
    private func syncPlayerRoute(isShowing: Bool) {
        guard usesPlaybackInspector else { return }
        if isShowing {
            guard playerRouteNavigator == nil else { return }
            let navigator = navigators.navigator(for: tabHosting(selection))
            pathCountBeforePlayer = navigator.path.count
            navigator.path.append(PlayerRoute())
            playerRouteNavigator = navigator
        } else if let navigator = playerRouteNavigator {
            // Only pop if the player is still on the stack — a system back
            // swipe pops it first, and `onDisappear` resets the flag.
            if navigator.path.count > pathCountBeforePlayer {
                navigator.path.removeLast()
            }
            playerRouteNavigator = nil
        }
    }
    #endif

    #if os(iOS)
    /// Tears down the player and inspector when the horizontal size class
    /// swaps between compact and regular. The pushed-player route belongs to
    /// the old class's presentation, so pop it explicitly rather than
    /// waiting for `syncPlayerRoute` — which now guards on the new class.
    ///
    /// The inspector is only closed when *leaving* regular width; entering
    /// regular width from compact has no inspector to dismiss, and tearing
    /// down state on that transition used to leave the mini player's
    /// inspector toggle unreachable.
    private func dismissForSizeClassChange(leavingInspectorMode: Bool) {
        if let navigator = playerRouteNavigator {
            if navigator.path.count > pathCountBeforePlayer {
                navigator.path.removeLast()
            }
            playerRouteNavigator = nil
        }
        playerPresentation.isShowingPlayer = false
        compactPanel = nil
        if leavingInspectorMode {
            showingInspector = false
        }
    }
    #endif

    @ViewBuilder private var serverStatus: some View {
        if let interruption = session.serverInterruption {
            HStack {
                if interruption == .restarting {
                    ProgressView().controlSize(.small)
                    Text("Jellyfin is restarting. Reconnecting…")
                } else {
                    Label("Jellyfin is offline", systemImage: "wifi.slash")
                }
            }
            .font(.callout)
            .padding(8)
            .frame(maxWidth: .infinity)
            .background(.regularMaterial)
        } else if !updates.musicRefreshes.isEmpty {
            VStack {
                ForEach(updates.musicRefreshes) { refresh in
                    ProgressView(value: refresh.percent, total: 100) {
                        Text("Refreshing \(refresh.name)…")
                    } currentValueLabel: {
                        Text((refresh.percent / 100).formatted(.percent.precision(.fractionLength(0))))
                    }
                }
            }
            .padding(.horizontal)
            .padding(.vertical, 8)
            .background(.regularMaterial)
        }
    }

    /// iOS and tvOS reach settings through a sheet rather than a scene. It is
    /// hosted here, above the tabs, so that it survives the tab bar teardown
    /// that dismisses sheets owned by toolbar items, and so every tab's
    /// ``AccountMenu`` raises the same one.
    @ViewBuilder private var settingsHost: some View {
        #if !os(macOS)
        layout
            .sheet(isPresented: Bindable(settingsPresentation).isShowingSettings) { SettingsView() }
        #else
        layout
        #endif
    }

    @ViewBuilder private var layout: some View {
        #if os(iOS)
        Group {
            if usesLibraryHub {
                tabLayout
            } else {
                // iPad at regular width: the sidebar's expanded sections.
                sidebarLayout()
            }
        }
        .nowPlayingDock()
        #else
        VStack(spacing: 0) {
            sidebarLayout()
            // On macOS the player is pushed onto the tab's navigation stack,
            // so the mini player hides while it's up — it would otherwise
            // float above the pushed player.
            if !session.isBrowseOnly && !playerPresentation.isShowingPlayer {
                NowPlayingBar()
            }
        }
        #if os(macOS)
        .frame(minWidth: Self.minimumWidth)
        #endif
        #endif
    }

    // MARK: - Compact tabs

    #if os(iOS)
    /// The tab bar hosts the mini player as a bottom accessory, floating it
    /// above the bar instead of covering it.
    private var tabLayout: some View {
        TabView(selection: $selection) {
            Tab(LibrarySection.home.title, systemImage: LibrarySection.home.systemImage, value: LibrarySection.home) {
                LibraryNavigationStack(navigator: navigators.navigator(for: .home)) {
                    HomeView()
                        .toolbar {
                            // Text to Tunes rides the backend's registration, so
                            // it is offered only while one is standing — the same
                            // flag that hides the Mixtapes tab and raises the
                            // sheet.
                            if canUseTextToTunes {
                                ToolbarItem(placement: .primaryAction) { textToTunesButton }
                            }
                            ToolbarItem(placement: .primaryAction) { AccountMenu() }
                        }
                }
            }

            Tab("Library", systemImage: "square.stack", value: LibrarySection.albums) {
                LibraryNavigationStack(hostedSections: librarySections, navigator: navigators.navigator(for: .albums)) {
                    LibraryHubView()
                        .toolbar { ToolbarItem(placement: .primaryAction) { AccountMenu() } }
                }
            }

            // The search role opts into the system's dedicated search tab:
            // selecting it activates the `.searchable` field in its content.
            Tab("Search", systemImage: "magnifyingglass", value: LibrarySection.search, role: .search) {
                LibraryNavigationStack(navigator: navigators.navigator(for: .search)) {
                    SectionRootView(section: .search)
                }
            }

            Tab("Favourites", systemImage: "heart", value: LibrarySection.favorites) {
                LibraryNavigationStack(navigator: navigators.navigator(for: .favorites)) {
                    SectionRootView(section: .favorites)
                }
            }

            Tab(value: LibrarySection.downloads) {
                LibraryNavigationStack(hostedSections: [.downloads], navigator: navigators.navigator(for: .downloads)) {
                    DownloadsView()
                }
                .id(session.canDownload)
            } label: {
                tabLabel(.downloads)
            }
            .badge(downloads.remainingDownloadCount)
        }
    }
    #endif

    // MARK: - Sidebar-adaptable tabs (iPad regular width + macOS + tvOS)

    private func sidebarLayout() -> some View {
        func tab(_ section: LibrarySection, role: TabRole? = nil) -> some TabContent<LibrarySection> {
            Tab(value: section, role: role) {
                sectionTab(section)
            } label: {
                tabLabel(section)
            }
        }

        return TabView(selection: $selection) {
            tab(.home)
            TabSection("Library") {
                ForEach(librarySections) { section in tab(section) }
            }
            tab(.favorites)
            #if !os(tvOS)
            // No Downloads section on tvOS: the system can delete anything the
            // user downloads without warning and without recourse, so the
            // feature is not offered there at all.
            Tab(value: LibrarySection.downloads) {
                LibraryNavigationStack(hostedSections: [.downloads], navigator: navigators.navigator(for: .downloads)) {
                    DownloadsView()
                }
                .id(session.canDownload)
            } label: {
                tabLabel(.downloads)
            }
            .badge(downloads.remainingDownloadCount)
            #endif
            tab(.search, role: .search)
        }
        .tabViewStyle(.sidebarAdaptable)
    }

    private func tabLabel(_ section: LibrarySection) -> some View {
        Label(section.title, systemImage: tabSymbol(for: section))
            .accessibilityLabel(section.title)
    }

    private func tabSymbol(for section: LibrarySection) -> String {
        #if !os(tvOS)
        if section == .downloads, !downloads.batches.isEmpty { return "arrow.down.circle.dotted" }
        #endif
        return section.systemImage
    }

    /// One sidebar tab: the section's root wrapped in its own navigation stack.
    /// The shell hosts the mini player once for all tabs.
    ///
    /// On tvOS the system bar is hidden once, statically — toggling it from
    /// scroll geometry deadlocks the focus-driven scroll engine — and the
    /// section's scrolling bar (``TVScrollingBarSlot``) carries its contents
    /// instead. The shell's own actions ride the environment channel into it.
    @ViewBuilder private func sectionTab(_ section: LibrarySection) -> some View {
        let content = LibraryNavigationStack(hostedSections: [section], navigator: navigators.navigator(for: section)) {
            SectionRootView(section: section)
                .toolbar {
                    // Text to Tunes is a Home-screen feature, so its button is
                    // offered there alone — declared first, which is the slot
                    // to the left of the account menu — and only while a
                    // backend is registered to serve it.
                    if section == .home, canUseTextToTunes {
                        ToolbarItem(placement: .primaryAction) { textToTunesButton }
                    }
                    ToolbarItem(placement: .primaryAction) { AccountMenu() }
                }
        }
        #if os(tvOS)
        content
            // Search keeps its bar: the .searchable field lives in it.
            .toolbarVisibility(section == .search ? .visible : .hidden, for: .navigationBar)
            .environment(\.tvShellBarActions, AnyView(shellBarActions(for: section)))
        #else
        content
        #endif
    }

    #if os(tvOS)
    @ViewBuilder private func shellBarActions(for section: LibrarySection) -> some View {
        if section == .home, canUseTextToTunes {
            textToTunesButton
        }
        AccountMenu()
    }
    #endif

    private var canUseTextToTunes: Bool { preferences.isBackendConfigured && !session.isBrowseOnly }

    /// The Home toolbar's Text to Tunes button: it raises the sheet hosted
    /// above the tabs rather than owning one itself.
    private var textToTunesButton: some View {
        Button {
            isPresentingTextToTunes = true
        } label: {
            Label("Text to Tunes", systemImage: "sparkles.2")
        }
    }

    #if !os(tvOS)
    private var shouldOpenDownloads: Bool {
        !session.serverReachable && session.serverInterruption != .restarting && session.canDownload
    }
    #endif
}
