import SwiftUI
#if os(iOS)
import UIKit
#endif

/// The signed-in app shell.
///
/// - Compact widths use a Library tab to group the library sections (``tabLayout``).
/// - Regular widths, macOS and tvOS give each section its own tab in a
///   sidebar-adaptable `TabView` (``sidebarLayout``).
///
/// The tab view hosts the mini player on iOS and iPadOS. On macOS
/// and tvOS it sits below the tab view.
struct MainShellView: View {
    #if os(macOS)
    static let minimumWidth: CGFloat = 400
    #endif

    @State private var selection: LibrarySection = .home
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
    @State private var requestedPanel: PlaybackPanel?
    @SceneStorage("playbackInspectorPanel") private var inspectorPanel: PlaybackPanel = .queue
    #endif
    @Environment(PreferencesStore.self) private var preferences
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif
    #if !os(macOS)
    @Environment(SettingsPresentation.self) private var settingsPresentation
    #endif

    /// The library sections the sidebar offers, Mixtapes among them only while
    /// the app is registered with a backend.
    private var librarySections: [LibrarySection] {
        LibrarySection.libraryGroup(showingMixtapes: preferences.isBackendConfigured)
    }

    var body: some View {
        playbackHost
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
            // At compact width the Library hub hosts several sections.
            // Downloads has its own tab at either width.
            .onChange(of: linkRouter.pendingNavigation, initial: true) { _, pending in
                guard let pending else { return }
                #if os(iOS)
                let inHub = horizontalSizeClass == .compact && librarySections.contains(pending.section)
                selection = inHub ? .albums : pending.section
                #else
                selection = pending.section
                #endif
            }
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

    /// Keep one inspector above all the tabs and their navigation stacks.
    /// SwiftUI restores the column; the scene remembers which panel it held.
    private var playbackHost: some View {
        let shell = settingsHost.safeAreaInset(edge: .top, spacing: 0) { serverStatus }
        #if os(tvOS)
        // The remote's Menu button dismisses the full-screen player.
        return shell
            .fullScreenCover(isPresented: Bindable(playerPresentation).isShowingPlayer) { PlayerView() }
            .playbackProblemAlert(isActive: !playerPresentation.isShowingPlayer)
        #else
        let inspector: Binding<Bool> = session.isBrowseOnly ? .constant(false) : $showingInspector
        #if os(iOS)
        let inspectorSheet = horizontalSizeClass == .compact && inspector.wrappedValue
        #else
        let inspectorSheet = false
        #endif
        return shell
            .inspector(isPresented: inspector) {
                PlaybackInspector(selection: $inspectorPanel)
                    .inspectorColumnWidth(min: 280, ideal: 340, max: 480)
                    #if os(iOS)
                    .playbackProblemAlert(isActive: inspectorSheet && !playerPresentation.isShowingPlayer)
                    #endif
            }
            .environment(\.playbackInspectorPresented, inspector)
            .sheet(isPresented: Bindable(playerPresentation).isShowingPlayer, onDismiss: showRequestedPanel) {
                PlayerView(requestedPanel: $requestedPanel)
            }
            .playbackProblemAlert(isActive: !playerPresentation.isShowingPlayer && !inspectorSheet)
        #endif
    }

    #if !os(tvOS)
    /// In compact windows the inspector is itself a sheet, so wait until
    /// Now Playing has finished dismissing before presenting it.
    private func showRequestedPanel() {
        guard let panel = requestedPanel else { return }
        requestedPanel = nil
        guard !session.isBrowseOnly else { return }
        inspectorPanel = panel
        showingInspector = true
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
            if horizontalSizeClass == .compact {
                tabLayout
            } else if UIDevice.current.userInterfaceIdiom == .phone {
                // The unfolded Duo has regular width in both orientations.
                // Keep titles in landscape for the vertical bar's More list.
                GeometryReader { geometry in
                    // Showing the keyboard must not change the tab labels.
                    let insets = geometry.safeAreaInsets
                    let height = geometry.size.height + insets.top + insets.bottom
                    let width = geometry.size.width + insets.leading + insets.trailing
                    sidebarLayout(iconsOnly: height > width)
                }
            } else {
                sidebarLayout()
            }
        }
        .nowPlayingDock()
        #else
        VStack(spacing: 0) {
            sidebarLayout()
            if !session.isBrowseOnly { NowPlayingBar() }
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
                LibraryNavigationStack {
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
                LibraryNavigationStack(hostedSections: librarySections) {
                    LibraryHubView()
                        .toolbar { ToolbarItem(placement: .primaryAction) { AccountMenu() } }
                }
            }

            // The search role opts into the system's dedicated search tab:
            // selecting it activates the `.searchable` field in its content.
            Tab("Search", systemImage: "magnifyingglass", value: LibrarySection.search, role: .search) {
                LibraryNavigationStack {
                    SectionRootView(section: .search)
                }
            }

            Tab("Favourites", systemImage: "heart", value: LibrarySection.favorites) {
                LibraryNavigationStack {
                    SectionRootView(section: .favorites)
                }
            }

            Tab(value: LibrarySection.downloads) {
                LibraryNavigationStack(hostedSections: [.downloads]) {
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

    // MARK: - Sidebar-adaptable tabs (regular width + macOS + tvOS)

    private func sidebarLayout(iconsOnly: Bool = false) -> some View {
        func tab(_ section: LibrarySection, role: TabRole? = nil) -> some TabContent<LibrarySection> {
            Tab(value: section, role: role) {
                sectionTab(section)
            } label: {
                tabLabel(section, iconsOnly: iconsOnly)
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
                LibraryNavigationStack(hostedSections: [.downloads]) {
                    DownloadsView()
                }
                .id(session.canDownload)
            } label: {
                tabLabel(.downloads, iconsOnly: iconsOnly)
            }
            .badge(downloads.remainingDownloadCount)
            #endif
            tab(.search, role: .search)
        }
        .tabViewStyle(.sidebarAdaptable)
    }

    /// SwiftUI keeps the last visible title when a tab switches to `.iconOnly`
    /// on rotation. Clear it explicitly and keep the full accessibility label.
    private func tabLabel(_ section: LibrarySection, iconsOnly: Bool = false) -> some View {
        Label(iconsOnly ? "" : section.title, systemImage: tabSymbol(for: section))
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
        let content = LibraryNavigationStack(hostedSections: [section]) {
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
