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

/// A `NavigationStack` bound to its own ``LibraryNavigator`` so every column
/// keeps an independent back stack.
///
/// Detail navigation across the app is value-based (`NavigationLink(value:)`)
/// and resolves through the single destinations registered here, so the whole
/// app pushes onto this one ``LibraryNavigator/path``.
///
/// The navigator is set on the `NavigationStack`, which supplies its root, and
/// handed to every screen the stack pushes by
/// ``View/libraryNavigationDestinations(navigator:)``. The stack alone is not
/// enough: on macOS, inside the sidebar-adaptable `TabView`, environment set
/// on the stack never reaches the pushed screens — the album, playlist, artist
/// and genre pages whose ``SimilarItemsSection``, ``GenreChips`` and row menus
/// push through it.
///
/// `hostedSections` names the library sections whose ``LinkRouter``
/// navigations this stack answers — the shell switches to the tab hosting the
/// section, and the stack declaring it pushes the item. A stack hosting more
/// than one section is the iPhone Library hub, whose root is not itself a
/// section screen, so the section is pushed beneath the item to keep the back
/// stack natural. The default of no sections leaves a stack out of link
/// routing entirely.
struct LibraryNavigationStack<Root: View>: View {
    var hostedSections: [LibrarySection] = []
    @ViewBuilder var root: () -> Root
    @State private var navigator = LibraryNavigator()
    @Environment(LinkRouter.self) private var linkRouter

    var body: some View {
        NavigationStack(path: $navigator.path) {
            root()
                .libraryNavigationDestinations(navigator: navigator)
        }
        .environment(navigator)
        // `initial` covers a tab first built after the shell already
        // switched to it: the pending item is waiting when the stack appears.
        .onChange(of: linkRouter.pendingNavigation, initial: true) { _, pending in
            guard let pending, hostedSections.contains(pending.section) else { return }
            if hostedSections.count > 1 {
                navigator.path.append(pending.section)
            }
            if let download = pending.download {
                navigator.path.append(download)
            } else {
                navigator.open(pending.item)
            }
            linkRouter.completePendingNavigation()
        }
    }
}
