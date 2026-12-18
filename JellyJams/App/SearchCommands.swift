import SwiftUI

#if !os(tvOS)
/// The Edit menu's Find item (⌘F): switches to the Search tab and focuses
/// its field, through ``SearchPresentation``. macOS gets the menu item;
/// iPadOS hardware keyboards reach the same shortcut through the commands
/// the playback controls already use.
struct SearchCommands: Commands {
    let presentation: SearchPresentation
    let session: SessionStore

    var body: some Commands {
        CommandGroup(after: .pasteboard) {
            Button("Find…") { presentation.requestFocus() }
                .keyboardShortcut("f", modifiers: .command)
                .disabled(!session.isSignedIn)
        }
    }
}
#endif