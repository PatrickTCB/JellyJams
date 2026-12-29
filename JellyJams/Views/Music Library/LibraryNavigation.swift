import SwiftUI

/// Owns the push stack for one navigation column and opens library items and
/// genres by appending to it.
///
/// The chips in ``GenreChips`` and the suggestion tiles in
/// ``SimilarItemsSection`` and ``SimilarItemsSheet`` open items through this
/// rather than a `NavigationLink`. The chips sit inside a single `List` row on
/// the album screen, where a `List` gives every `NavigationLink` in a row the
/// whole-row treatment — collapsing a flow of them into one tap target and, on
/// iOS, stamping each chip with a disclosure chevron. A plain `Button` calling
/// ``open(_:)`` gets none of that, and because the push is an imperative edit
/// to ``path`` it also survives the content reloading beneath it (which would
/// otherwise cancel a `NavigationLink` mid-tap).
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
/// created here, so the back stack survives the tab content being rebuilt.
///
/// ``hostedSections`` names the library sections whose link navigations this
/// stack answers: the shell switches to the tab hosting the section, and this
/// stack pushes the item. A stack hosting more than one section is the iPhone
/// Library hub, whose root is not itself a section screen, so the section is
/// pushed beneath the item to keep the back stack natural. The default of no
/// sections leaves a stack out of link routing entirely.
///
/// The push happens here, in the stack that renders it, rather than in the
/// shell: a path appended before its stack is on screen can be ignored by
/// `NavigationStack`, which is why link opens used to land on the section
/// root and only a second tap opened the item. `onAppear` covers a request
/// staged before the stack existed, `onChange` one staged while it is live,
/// and the append is deferred a tick so the stack has finished appearing.
///
/// The navigator is set on the `NavigationStack`, which supplies its root, and
/// handed to every screen the stack pushes by
/// ``View/libraryNavigationDestinations(navigator:)``. The stack alone is not
/// enough: on macOS, inside the sidebar-adaptable `TabView`, environment set
/// on the stack never reaches the pushed screens — the album, playlist, artist
/// and genre pages whose ``SimilarItemsSection``, ``SimilarItemsSheet``,
/// ``GenreChips`` and row menus push through it.
struct LibraryNavigationStack<Root: View>: View {
    var hostedSections: [LibrarySection] = []
    @Bindable var navigator: LibraryNavigator
    @ViewBuilder var root: () -> Root
    @Environment(LinkRouter.self) private var linkRouter

    var body: some View {
        NavigationStack(path: $navigator.path) {
            root()
                .libraryNavigationDestinations(navigator: navigator)
        }
        .environment(navigator)
        .onAppear { applyPendingNavigation() }
        .onChange(of: linkRouter.pendingNavigation) { _, _ in applyPendingNavigation() }
    }

    /// Pushes the staged navigation if this stack hosts its section, then
    /// clears it. The append is deferred a tick so the stack has finished
    /// appearing, and the request is re-checked inside the task: another
    /// stack may have consumed it, or a newer one replaced it, meanwhile.
    private func applyPendingNavigation() {
        Task { @MainActor in
            guard let pending = linkRouter.pendingNavigation,
                  hostedSections.contains(pending.section)
            else { return }
            if hostedSections.count > 1 {
                // The hub's root is not a section screen, so the section goes
                // beneath the item to keep the back stack natural.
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
