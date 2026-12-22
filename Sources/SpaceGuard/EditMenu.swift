import AppKit

/// SpaceGuard runs without a menu bar, so macOS has nowhere to find ⌘C, ⌘V, ⌘X and ⌘A and they do nothing in
/// text fields. A main menu with a standard Edit menu fixes that; it stays invisible because the app has no menu bar.
@MainActor
enum EditMenu {
    static func mainMenu() -> NSMenu {
        let edit = NSMenu(title: "Edit")
        func add(_ title: String, _ action: String, _ key: String, _ modifiers: NSEvent.ModifierFlags = .command) {
            // No target: the action goes along the responder chain to the focused field.
            let item = NSMenuItem(title: title, action: NSSelectorFromString(action), keyEquivalent: key)
            item.keyEquivalentModifierMask = modifiers
            edit.addItem(item)
        }
        add("Undo", "undo:", "z")
        add("Redo", "redo:", "z", [.command, .shift])
        edit.addItem(.separator())
        add("Cut", "cut:", "x")
        add("Copy", "copy:", "c")
        add("Paste", "paste:", "v")
        add("Select All", "selectAll:", "a")

        let editItem = NSMenuItem(title: "Edit", action: nil, keyEquivalent: "")
        editItem.submenu = edit
        let main = NSMenu(title: "Main")
        main.addItem(editItem)
        return main
    }
}
