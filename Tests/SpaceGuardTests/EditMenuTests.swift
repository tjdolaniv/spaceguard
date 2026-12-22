import AppKit
import XCTest
@testable import SpaceGuard

/// A menu-bar app has no menu bar of its own, so without this menu ⌘C, ⌘V, ⌘X and ⌘A do nothing in its text fields.
@MainActor
final class EditMenuTests: XCTestCase {
    private func editItems() throws -> [NSMenuItem] {
        let menu = EditMenu.mainMenu()
        let edit = try XCTUnwrap(menu.items.first { $0.submenu?.title == "Edit" }?.submenu, "no Edit menu")
        return edit.items
    }

    private func item(_ action: String) throws -> NSMenuItem {
        try XCTUnwrap(try editItems().first { $0.action == NSSelectorFromString(action) }, "no item for \(action)")
    }

    func testStandardEditingShortcuts() throws {
        let expected: [(String, String, NSEvent.ModifierFlags)] = [
            ("undo:", "z", .command), ("redo:", "z", [.command, .shift]),
            ("cut:", "x", .command), ("copy:", "c", .command), ("paste:", "v", .command), ("selectAll:", "a", .command),
        ]
        for (action, key, modifiers) in expected {
            let it = try item(action)
            XCTAssertEqual(it.keyEquivalent, key, action)
            XCTAssertEqual(it.keyEquivalentModifierMask, modifiers, action)
        }
    }

    func testItemsGoToTheFocusedField() throws {
        // A nil target sends the action along the responder chain, to whichever text field has focus.
        for it in try editItems() where !it.isSeparatorItem {
            XCTAssertNil(it.target, it.title)
        }
    }
}
