import SwiftUI

/// Owns the push stack for one navigation column and opens library items and
/// genres by appending to it.
///
/// The suggestion tiles in ``SimilarItemsSection`` and the chips in
/// ``GenreChips`` open items through this rather than a `NavigationLink`. Both
/// sit inside a single `List` row on the album screen, and a
/// `List` gives every `NavigationLink` in a row the whole-row treatment —
/// collapsing a grid of them into one tap target and, on iOS, stamping each
/// tile with a disclosure chevron. A plain `Button` calling ``open(_:)`` gets
/// none of that, and because the push is an imperative edit to ``path`` it also
/// survives the row reloading its contents (which would otherwise cancel a
/// `NavigationLink` mid-tap).
@MainActor
@Observable
final class LibraryNavigator {
    var path = NavigationPath()

    func open(_ item: BaseItemDto) { path.append(item) }
    func open(_ genre: GenreRef) { path.append(genre) }
}

/// The navigators the shell's tabs push onto, keyed by the tab's section.
///
/// The shell owns these rather than the stacks, so a link's push lands on
/// state that outlives the tab content: a tab built after the push — or
/// rebuilt around it — renders the path it finds waiting, where a
/// stack-owned navigator could miss the request or lose the push. One
/// navigator per `LibrarySection` up front keeps the lookup a plain read, so
/// a tab body never has to create one mid-render.
@MainActor
@Observable
final class ShellNavigators {
    private(set) var byTab: [LibrarySection: LibraryNavigator] = Dictionary(
        uniqueKeysWithValues: LibrarySection.allCases.map { ($0, LibraryNavigator()) }
    )

    func navigator(for tab: LibrarySection) -> LibraryNavigator { byTab[tab]! }

    /// Drops every back stack, as destroying the tab content used to do when
    /// the shell swapped layouts.
    func reset() {
        byTab = Dictionary(uniqueKeysWithValues: LibrarySection.allCases.map { ($0, LibraryNavigator()) })
    }
}

/// A `NavigationStack` bound to a ``LibraryNavigator`` so every column keeps
/// an independent back stack.
///
/// Detail navigation across the app is value-based (`NavigationLink(value:)`)
/// and resolves through the single destinations registered here, so the whole
/// app pushes onto the one ``LibraryNavigator/path`` it is handed. The
/// navigator comes from the shell's ``ShellNavigators`` rather than being
/// created here: link and Spotlight opens are pushed onto it by
/// ``MainShellView`` in one step, and a stack that owned its navigator could
/// be created after — or destroyed around — that push and lose it.
///
/// The navigator is set on the `NavigationStack`, which supplies its root, and
/// handed to every screen the stack pushes by
/// ``View/libraryNavigationDestinations(navigator:)``. The stack alone is not
/// enough: on macOS, inside the sidebar-adaptable `TabView`, environment set
/// on the stack never reaches the pushed screens — the album, playlist, artist
/// and genre pages whose ``SimilarItemsSection``, ``GenreChips`` and row menus
/// push through it.
struct LibraryNavigationStack<Root: View>: View {
    @Bindable var navigator: LibraryNavigator
    @ViewBuilder var root: () -> Root

    var body: some View {
        NavigationStack(path: $navigator.path) {
            root()
                .libraryNavigationDestinations(navigator: navigator)
        }
        .environment(navigator)
    }
}
