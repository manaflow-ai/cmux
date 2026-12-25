#if os(iOS) && DEBUG
import Foundation
import Testing
import UIKit
@testable import CmuxMobileTerminal

/// `-cmux-mobile-terminal-text-probe` (`TerminalTextProbe`): the rows a real Ghostty surface shows, read back
/// from the accessibility element a script outside the app reads (pair-e2e's terminal leg). Before it,
/// that leg found no `debug.terminal.screenText` on any build and failed at "the phone shows no screen rows".
@MainActor
@Suite(.serialized) struct TerminalTextProbeTests {
    @MainActor final class Rig {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 900))
        let surface = TerminalSurfaceView(frame: CGRect(x: 0, y: 0, width: 360, height: 800))

        init() {
            window.isHidden = false
            window.addSubview(surface)
        }

        func feed(_ text: String) async {
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                surface.feed(Data(text.utf8), completion: { done.resume() })
            }
        }
    }

    /// What a fake surface answers, and how often it was asked.
    @MainActor final class Source {
        var text = ""
        var asked = 0
        func read() -> String? { asked += 1; return text }
    }

    @Test func withoutTheFlagThereIsNoProbeAndNoElement() {
        let host = UIView()
        let source = Source()
        let probe = TerminalTextProbe.make(host: host, arguments: ["app", "-cmux-mobile-demo", "live-terminal"], read: { source.read() })
        #expect(probe == nil)
        #expect(host.subviews.isEmpty)
        #expect(source.asked == 0)
    }

    @Test func theElementCarriesTheRowsARealSurfaceShows() async throws {
        let rig = Rig()
        try #require(rig.surface.surface != nil)
        let surface = rig.surface
        let made = TerminalTextProbe.make(host: rig.window, arguments: ["app", TerminalTextProbe.flag], read: { surface.activeAreaText() })
        let probe = try #require(made)
        #expect(probe.element.accessibilityIdentifier == "debug.terminal.screenText")
        #expect(probe.element.isAccessibilityElement)
        await rig.feed("\u{1B}c$ echo e2e-42\r\ne2e-42\r\n$ seq 1 3\r\n1\r\n2\r\n3\r\n$ ")
        probe.refresh()
        #expect(probe.element.accessibilityLabel == "$ echo e2e-42\ne2e-42\n$ seq 1 3\n1\n2\n3\n$")
        #expect(probe.element.accessibilityValue == probe.element.accessibilityLabel)
        // A full-screen program's rows replace the shell's, and come back after it.
        await rig.feed("\u{1B}[?1049h\u{1B}[2J\u{1B}[1;1Halt-1\u{1B}[2;1Halt-2")
        probe.refresh()
        #expect(probe.element.accessibilityLabel == "alt-1\nalt-2")
        await rig.feed("\u{1B}[?1049l")
        probe.refresh()
        #expect(probe.element.accessibilityLabel?.contains("e2e-42") == true)
        #expect(probe.element.accessibilityLabel?.contains("alt-1") == false)
    }

    @Test func manyFramesCostOneRead() async throws {
        let host = UIView()
        let source = Source()
        source.text = "first"
        let made = TerminalTextProbe.make(host: host, arguments: [TerminalTextProbe.flag], read: { source.read() })
        let probe = try #require(made)
        for _ in 0..<500 { probe.drawn() }
        #expect(probe.reads == 0, "a frame never reads the surface itself")
        #expect(source.asked == 0)
        source.text = "last"
        try await Task.sleep(for: TerminalTextProbe.interval * 3)
        #expect(probe.reads == 1)
        #expect(probe.element.accessibilityLabel == "last")
        probe.drawn()
        try await Task.sleep(for: TerminalTextProbe.interval * 3)
        #expect(probe.reads == 2)
    }

    @Test func rowsLoseTheirPaddingAndTheBlankRowsAfterTheLast() {
        #expect(TerminalTextProbe.shown("a  \n\n  b \n   \n\n") == "a\n\n  b")
        #expect(TerminalTextProbe.shown("") == "")
        #expect(TerminalTextProbe.shown("\n\n") == "")
    }

    @Test func theE2ERowStartsWithCtrlC() {
        let row = KeyBarLayoutStore.interruptFirst(.standard)
        #expect(row.keys.first == .chord("c"))
        #expect(row.keys.count == KeyBarLayout.standard.keys.count)
        #expect(row.keys.filter { $0 == .chord("c") }.count == 1)
    }
}
#endif
