import AppKit
import Carbon.HIToolbox
import CmuxRemoteSession
import Testing

#if canImport(cmux_DEV)
@testable import cmux_DEV
#elseif canImport(cmux)
@testable import cmux
#endif

/// The find-window shortcut while an input method is composing text.
@MainActor
@Suite(.serialized) struct AppDelegateFindTmuxWindowShortcutTests {
    @Test func aShortcutWithoutCommandWaitsForTheInputMethodToFinish() throws {
        let appDelegate = try #require(AppDelegate.shared)
        let windowId = appDelegate.createMainWindow()
        let window = try #require(NSApp.windows.first { $0.identifier?.rawValue == "cmux.main.\(windowId.uuidString)" })
        defer {
            window.performClose(nil)
        }
        let manager = try #require(appDelegate.tabManagerFor(windowId: windowId))
        let mirror = try mirrorOnePane(into: manager, controller: appDelegate.remoteTmuxController)
        defer { mirror.close(appDelegate.remoteTmuxController) }
        #expect(appDelegate.hasRemoteTmuxFindWindowCandidates)

        // A text field in the middle of composing ㄉㄚˋ.
        let field = NSTextField(frame: NSRect(x: 8, y: 8, width: 240, height: 24))
        (window.contentView?.superview ?? window.contentView)?.addSubview(field)
        defer { field.removeFromSuperview() }
        #expect(window.makeFirstResponder(field))
        let editor = try #require(field.currentEditor() as? NSTextView)
        editor.setMarkedText(
            "ㄉㄚˋ",
            selectedRange: NSRange(location: 3, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )
        #expect(editor.hasMarkedText())

        var requests = 0
        let token = NotificationCenter.default.addObserver(
            forName: .findTmuxWindowRequested,
            object: nil,
            queue: nil
        ) { _ in requests += 1 }
        defer { NotificationCenter.default.removeObserver(token) }

        let original = KeyboardShortcutSettings.shortcut(for: .findTmuxWindow)
        let hadPersisted = UserDefaults.standard.object(forKey: KeyboardShortcutSettings.Action.findTmuxWindow.defaultsKey) != nil
        defer {
            if hadPersisted {
                KeyboardShortcutSettings.setShortcut(original, for: .findTmuxWindow)
            } else {
                KeyboardShortcutSettings.resetShortcut(for: .findTmuxWindow)
            }
        }

        // Control-F belongs to the input method while it composes.
        KeyboardShortcutSettings.setShortcut(
            StoredShortcut(key: "f", command: false, shift: false, option: false, control: true),
            for: .findTmuxWindow
        )
        let controlF = try #require(keyDown("f", control: true, command: false, window: window))
        #expect(!appDelegate.debugHandleCustomShortcut(event: controlF))
        #expect(requests == 0)

        // Command is not part of an input sequence, so a Command binding still opens find-window.
        KeyboardShortcutSettings.setShortcut(
            StoredShortcut(key: "f", command: true, shift: true, option: false, control: true),
            for: .findTmuxWindow
        )
        let commandF = try #require(keyDown("f", control: true, command: true, shift: true, window: window))
        #expect(appDelegate.debugHandleCustomShortcut(event: commandF))
        #expect(requests == 1)
    }

    private func keyDown(
        _ key: String,
        control: Bool,
        command: Bool,
        shift: Bool = false,
        window: NSWindow
    ) -> NSEvent? {
        var flags: NSEvent.ModifierFlags = []
        if control { flags.insert(.control) }
        if command { flags.insert(.command) }
        if shift { flags.insert(.shift) }
        let characters = control ? String(UnicodeScalar(UInt8(6))) : key
        return NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: flags,
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber,
            context: nil,
            characters: characters,
            charactersIgnoringModifiers: shift ? key.uppercased() : key,
            isARepeat: false,
            keyCode: UInt16(kVK_ANSI_F)
        )
    }

    /// A mirrored tmux session with one pane, so find-window has something to search.
    private func mirrorOnePane(into manager: TabManager, controller: RemoteTmuxController) throws -> Mirror {
        let host = RemoteTmuxHost(destination: "find-window-shortcut.test")
        let connection = RemoteTmuxControlConnection(host: host, sessionName: "work")
        let pipe = Pipe()
        let writer = RemoteTmuxControlPipeWriter(
            handle: pipe.fileHandleForWriting,
            label: "remote-tmux-find-window-shortcut-test",
            maxPendingBytes: 1 << 16,
            onFailure: {}
        )
        connection.installStdinWriterForTesting(writer)
        connection.handleMessageForTesting(.enter)
        connection.handleMessageForTesting(.commandResult(commandNumber: 0, lines: [], isError: false))
        connection.pendingAttachRedrawKick = false
        connection.windowsByID = [
            3: RemoteTmuxWindow(
                id: 3,
                width: 80,
                height: 24,
                layout: RemoteTmuxLayoutNode(width: 80, height: 24, x: 0, y: 0, content: .pane(7))
            ),
        ]
        connection.windowOrder = [3]
        connection.publishedWindowIdByPane = [7: 3]
        controller.cacheConnection(connection)
        #expect(try controller.mirrorSession(host: host, sessionName: "work", into: manager))
        return Mirror(host: host, connection: connection, writer: writer, pipe: pipe)
    }

    private struct Mirror {
        let host: RemoteTmuxHost
        let connection: RemoteTmuxControlConnection
        let writer: RemoteTmuxControlPipeWriter
        let pipe: Pipe

        @MainActor func close(_ controller: RemoteTmuxController) {
            controller.detach(host: host, sessionName: "work")
            connection.stop()
            writer.close()
            try? pipe.fileHandleForReading.close()
        }
    }
}
