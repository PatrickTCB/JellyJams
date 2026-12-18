import SwiftUI

/// A pending request to jump to Search and focus its field — what ⌘F
/// (``SearchCommands``) raises.
///
/// The flag lives outside the view tree because the two halves of the answer
/// sit in different places: ``MainShellView`` owns the tab selection, while
/// the field itself belongs to ``SearchView``, which may not be on screen
/// when the shortcut arrives. The shell switches to the search tab without
/// consuming the request; ``SearchView`` takes it — on appear or on change —
/// once its field exists to focus.
@MainActor
@Observable
final class SearchPresentation {
    var isFocusRequested = false

    func requestFocus() {
        isFocusRequested = true
    }
}