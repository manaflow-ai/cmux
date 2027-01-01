import AppKit
@testable import CmuxNextSidebar
import CmuxNextTestSupport
import Testing

/// Inline rename focus, IME composition, and modified-Return keyboard quirks.
@MainActor @Suite(.serialized, .closesItsWindows) struct SidebarInlineRenameFocusTests {
    @Test func clickingAnotherControlCommitsRenameWithoutStealingFocusBackToList() throws {
        try withWindow { window, list, sibling in
            var endedByKeyboard: [Bool] = []
            var intents: [SidebarIntent] = []
            list.inlineRename.onEnded = { endedByKeyboard.append($0) }
            list.model.onIntent = { intents.append($0) }

            list.inlineRename.begin(.workspace(WorkspaceID("w1")))
            let field = try #require(list.inlineRename.session?.field)
            field.stringValue = "Renamed"

            // Moving focus to another control (like clicking into a terminal or text box)
            // ends editing with NSTextMovement.other; the sidebar must not steal focus back.
            #expect(window.makeFirstResponder(sibling))
            #expect(!list.inlineRename.isActive)
            #expect(endedByKeyboard == [false])
            #expect(intents == [.rename(WorkspaceID("w1"), "Renamed")])
            let responder = window.firstResponder
            #expect(responder === sibling || responder === sibling.currentEditor(),
                    "Click-away rename commit must keep focus on the clicked control, not steal it back to SidebarListView")
        }
    }

    @Test func imeMarkedTextPreventsReturnAndEscapeFromClosingInlineRename() throws {
        try withWindow { _, list, _ in
            list.inlineRename.begin(.workspace(WorkspaceID("w1")))
            let field = try #require(list.inlineRename.session?.field)
            let editor = try #require(field.currentEditor() as? NSTextView)
            editor.setMarkedText("nihon", selectedRange: NSRange(location: 5, length: 0), replacementRange: NSRange(location: 0, length: 0))
            #expect(editor.hasMarkedText())

            #expect(!list.inlineRename.control(field, textView: editor, doCommandBy: #selector(NSResponder.insertNewline(_:))))
            #expect(list.inlineRename.isActive, "Return during IME composition must not commit/close inline rename")
            #expect(!list.inlineRename.control(field, textView: editor, doCommandBy: #selector(NSResponder.cancelOperation(_:))))
            #expect(list.inlineRename.isActive, "Escape during IME composition must not cancel/close inline rename")

            editor.unmarkText()
            #expect(list.inlineRename.control(field, textView: editor, doCommandBy: #selector(NSResponder.cancelOperation(_:))))
            #expect(!list.inlineRename.isActive)
        }
    }

    @Test func modifiedReturnDoesNotStartInlineRenameWhilePlainReturnDoes() throws {
        try withWindow { window, list, _ in
            for flags in [NSEvent.ModifierFlags.command, .option, .shift, .control] {
                let event = try #require(NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                    windowNumber: window.windowNumber, context: nil, characters: "\r",
                    charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36
                ))
                list.keyDown(with: event)
                #expect(!list.inlineRename.isActive, "Modified Return (\(flags.rawValue)) must not start inline rename")
            }

            let plainReturn = try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, characters: "\r",
                charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36
            ))
            list.keyDown(with: plainReturn)
            #expect(list.inlineRename.isActive, "Plain Return should start inline rename on the active workspace")
            list.inlineRename.end(commit: false)
        }
    }

    private func withWindow(_ body: (NSWindow, SidebarListView, NSTextField) throws -> Void) throws {
        _ = NSApplication.shared
        let machine = SidebarMachine(id: .local, name: "This Mac", kind: .local)
        let model = SidebarModel(
            sections: [SidebarSection(kind: .machine(machine), nodes: [
                .workspace(SidebarWorkspace(id: WorkspaceID("w1"), title: "Workspace 1")),
            ])],
            activeWorkspaceID: WorkspaceID("w1")
        )
        let list = SidebarListView(model: model)
        let sibling = NSTextField(string: "Other")
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 500, height: 600))
        list.frame = NSRect(x: 0, y: 0, width: 260, height: 600)
        sibling.frame = NSRect(x: 280, y: 20, width: 180, height: 24)
        container.addSubview(list)
        container.addSubview(sibling)
        let window = NSWindow(
            contentRect: container.frame, styleMask: [.borderless], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = container
        window.orderFrontRegardless()
        defer {
            list.inlineRename.end(commit: false)
            window.closeAfterTest()
        }
        list.reload(animated: false)
        list.layoutSubtreeIfNeeded()
        try body(window, list, sibling)
    }
}
