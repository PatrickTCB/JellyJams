import SwiftUI

/// The Home tab: pinned items, Mixtapes quick links and recent music.
///
/// Each section hides itself when it has nothing to show, so the page grows by
/// adding a view to the stack here and a fetch to ``HomeModel``.
struct HomeView: View {
    @Environment(SessionStore.self) private var session
    @Environment(LibraryCache.self) private var cache
    @Environment(PreferencesStore.self) private var preferences
    @Environment(PinnedItemsStore.self) private var pinnedItems
    @State private var model = HomeModel()

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 28) {
                TVScrollingBarSlot()
                if !pinnedItems.entries.isEmpty {
                    PinnedItemsSection(entries: pinnedItems.entries)
                }
                if !model.mixtapes.isEmpty {
                    MixtapesQuickLinksSection(mixtapes: model.mixtapes)
                }
                if !model.latest.isEmpty {
                    RecentMusicSection(heading: model.recentHeading, latest: model.latest)
                }
            }
            .padding(.vertical)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .navigationTitle("Home")
        .tvScrollingBar(title: "Home")
        .refreshable { await load() }
        .refreshToolbarItem { await load() }
        // Re-runs on appear and whenever the mixtape rule itself changes, so
        // registering with a backend (or moving to one that names things
        // differently) updates the quick links without leaving the page.
        .task(id: cache.loadKey(preferences.playlistNameFilter(for: .mixtapePlaylists))) { await load() }
        // A reported listen refreshes the page the same way a pull does:
        // every section is fetched again, so nothing shown here stays stale.
        .onChange(of: cache.historyRevision) {
            Task { await load() }
        }
    }

    /// One refresh, every section: the pins, mixtapes, recent and frequently
    /// played albums are all fetched again — concurrently, so one slow
    /// section never holds the others back — and every refresh of this page
    /// leaves all of its data fresh.
    private func load() async {
        async let sections: Void = model.reload(using: session.library, preferences: preferences)
        async let pins: Void = pinnedItems.refresh(using: session.library)
        await sections
        await pins
    }
}
