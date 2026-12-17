import SwiftUI

/// The signed-in app shell.
///
/// - iPhone (compact width) uses a tab bar (``tabLayout``).
/// - iPad (regular width), macOS and tvOS use a sidebar-adaptable `TabView`
///   (``sidebarLayout``): a sidebar in landscape, on macOS and on tvOS, a top
///   tab bar in portrait on iPad.
///
/// The persistent ``NowPlayingBar`` is hosted as an iOS 26 tab bar accessory
/// on iOS and docked below the tab view on macOS and tvOS.
struct MainShellView: View {
    @State private var selection: LibrarySection = .home
    /// Raised by the Home toolbar's sparkles button; the sheet itself is
    /// hosted above the tabs in ``body``, like the player and settings ones.
    @State private var isPresentingTextToTunes = false
    @Environment(SessionStore.self) private var session
    @Environment(JellyfinUpdates.self) private var updates
    @Environment(PlaybackRouter.self) private var playbackRouter
    @Environment(PlayerPresentation.self) private var playerPresentation
    @Environment(LinkRouter.self) private var linkRouter
    #if !os(tvOS)
    @Environment(DownloadStore.self) private var downloads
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
        settingsHost
            .safeAreaInset(edge: .top, spacing: 0) { serverStatus }
            #if os(tvOS)
            // The player owns the whole screen on TV, like the Music app's
            // Now Playing screen — a sheet would leave it a card over the
            // shell. The remote's Menu button dismisses the cover.
            .fullScreenCover(isPresented: Bindable(playerPresentation).isShowingPlayer) { PlayerView() }
            #else
            .sheet(isPresented: Bindable(playerPresentation).isShowingPlayer) { PlayerView() }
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
            // Losing the registration removes Mixtapes from under the
            // selection; left alone the shell would be showing a destination
            // that no longer exists.
            .onChange(of: preferences.isBackendConfigured) { _, active in
                if !active, selection == .mixtapes { selection = .albums }
            }
            // A link navigation lands on the tab hosting the item's section:
            // the section's own tab in the sidebar, the Library hub on iPhone
            // (whose stack then pushes the section beneath the item). The
            // stack itself takes the item from the router once it is showing.
            .onChange(of: linkRouter.pendingNavigation, initial: true) { _, pending in
                guard let pending else { return }
                #if os(iOS)
                selection = horizontalSizeClass == .compact ? .albums : pending.section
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
        if horizontalSizeClass == .compact {
            tabLayout
        } else {
            sidebarLayout.nowPlayingTabAccessory()
        }
        #else
        VStack(spacing: 0) {
            sidebarLayout
            if !session.isBrowseOnly { NowPlayingBar() }
        }
        #endif
    }

    // MARK: - iPhone tabs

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

            Tab("Search", systemImage: "magnifyingglass", value: LibrarySection.search) {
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
                LibraryNavigationStack {
                    DownloadsView()
                }
                .id(session.canDownload)
            } label: {
                downloadsLabel
            }
            .badge(downloads.remainingDownloadCount)
        }
        .nowPlayingTabAccessory()
    }
    #endif

    // MARK: - Sidebar-adaptable tabs (iPad regular width + macOS + tvOS)

    private var sidebarLayout: some View {
        TabView(selection: $selection) {
            Tab(LibrarySection.home.title, systemImage: LibrarySection.home.systemImage, value: LibrarySection.home) {
                sectionTab(.home)
            }
            TabSection("Library") {
                ForEach(librarySections) { section in
                    Tab(section.title, systemImage: section.systemImage, value: section) {
                        sectionTab(section)
                    }
                }
            }
            Tab(LibrarySection.favorites.title, systemImage: LibrarySection.favorites.systemImage, value: LibrarySection.favorites) {
                sectionTab(.favorites)
            }
            #if !os(tvOS)
            // No Downloads section on tvOS: the system can delete anything the
            // user downloads without warning and without recourse, so the
            // feature is not offered there at all.
            Tab(value: LibrarySection.downloads) {
                LibraryNavigationStack {
                    DownloadsView()
                }
                .id(session.canDownload)
            } label: {
                downloadsLabel
            }
            .badge(downloads.remainingDownloadCount)
            #endif
            Tab(LibrarySection.search.title, systemImage: LibrarySection.search.systemImage, value: LibrarySection.search) {
                sectionTab(.search)
            }
        }
        .tabViewStyle(.sidebarAdaptable)
    }

    /// One sidebar tab: the section's root wrapped in its own navigation stack.
    /// On iOS the mini player rides the tab bar accessory applied to the whole
    /// layout; on macOS and tvOS the shell docks the bar below the tab view.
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

    /// The Downloads tab icon: a dotted down-arrow while batches run, the
    /// usual down-arrow otherwise.
    private var downloadsLabel: some View {
        Label {
            Text(LibrarySection.downloads.title)
        } icon: {
            if downloads.batches.isEmpty == false {
                Image(systemName: "arrow.down.circle.dotted")
            } else {
                Image(systemName: LibrarySection.downloads.systemImage)
            }
        }
    }
    #endif
}
