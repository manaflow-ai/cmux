#if os(iOS)
import CmuxMobileDesign
import Foundation
import Testing
import UIKit
@testable import CmuxMobileTerminal

/// Aziz, 2026-12-05: "why is the terminal so clipped like this". Claude Code's full-screen
/// view filled a 36 x 12 block at the top left of the page and wrapped there: the grid of the
/// Ghostty surface before it is ever sized (800 x 600 pixels at the phone's cell), while the Mac's
/// terminal stayed at the phone's 58 columns throughout.
///
/// A surface gives itself its Mac's terminal theme as it is made (on its output queue, in order
/// with the output). Ghostty applies a config change by setting the cell size again and resizing
/// the terminal to the size it had read; the main thread gives the surface its real size at the
/// same moment. When the config change's resize lands last, the terminal goes back to the old
/// size while the surface believes it has the new one, and every byte after is parsed there.
@MainActor
@Suite(.serialized) struct TerminalSurfaceSizeRaceTests {
    static let appearance = CmuxMobileMacAppearance(
        theme: .init(background: "#1e1e1e", foreground: "#d4d4d4", palette: (0..<8).map { _ in "#808080" }),
        terminal: ["background = #1e1e1e", "foreground = #d4d4d4"])

    /// Every bytes fed before this were parsed (the output queue is in order).
    static func drain(_ surface: TerminalSurfaceView) async {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            surface.feed(Data(), completion: { done.resume() })
        }
    }

    /// A terminal page's surface made in a window with its Mac's theme, many times over: the
    /// terminal's own grid is the grid of the size it was given, every time.
    @Test func aNewSurfaceParsesAtTheSizeItWasGiven() async throws {
        let macID = "mac-size-race-\(UUID().uuidString)"
        CmuxMobileTerminalThemes.shared.apply(Self.appearance, macID: macID)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 440, height: 956))
        window.isHidden = false
        var stuck: [String] = []
        for attempt in 0..<120 {
            let surface = TerminalSurfaceView(frame: CGRect(x: 0, y: 0, width: 428, height: 880))
            surface.themeMacID = macID
            window.addSubview(surface)
            try #require(surface.surface != nil)
            await Self.drain(surface)
            // The theme's config change runs on the output queue; give its resize time to land.
            try await Task.sleep(for: .milliseconds(30))
            await Self.drain(surface)
            let given = surface.grid
            let parsed = surface.terminalGrid
            if given != parsed {
                stuck.append("#\(attempt): given \(given.columns)x\(given.rows), parsing at \(parsed.columns)x\(parsed.rows)")
            }
            surface.removeFromSuperview()
        }
        #expect(stuck.isEmpty, "the terminal kept a grid it was not given: \(stuck.prefix(5).joined(separator: "; ")) (\(stuck.count) of 120)")
    }

    /// An open terminal whose Mac changes theme while its page changes size: the terminal follows
    /// the page's size, never the size the theme change read.
    @Test func aThemeChangeDuringAResizeKeepsTheNewSize() async throws {
        let macID = "mac-size-race-\(UUID().uuidString)"
        CmuxMobileTerminalThemes.shared.apply(Self.appearance, macID: macID)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 440, height: 956))
        window.isHidden = false
        let surface = TerminalSurfaceView(frame: CGRect(x: 0, y: 0, width: 428, height: 880))
        surface.themeMacID = macID
        window.addSubview(surface)
        try #require(surface.surface != nil)
        await Self.drain(surface)
        var stuck: [String] = []
        for attempt in 0..<120 {
            let background = attempt.isMultiple(of: 2) ? "#1e1e1e" : "#202020"
            CmuxMobileTerminalThemes.shared.apply(CmuxMobileMacAppearance(
                theme: .init(background: background, foreground: "#d4d4d4", palette: (0..<8).map { _ in "#808080" }),
                terminal: ["background = \(background)", "foreground = #d4d4d4"]), macID: macID)
            surface.frame.size.width = attempt.isMultiple(of: 2) ? 300 : 428
            surface.layoutIfNeeded()
            await Self.drain(surface)
            try await Task.sleep(for: .milliseconds(10))
            await Self.drain(surface)
            let given = surface.grid
            let parsed = surface.terminalGrid
            if given != parsed {
                stuck.append("#\(attempt): given \(given.columns)x\(given.rows), parsing at \(parsed.columns)x\(parsed.rows)")
            }
        }
        #expect(stuck.isEmpty, "the terminal kept a grid it was not given: \(stuck.prefix(5).joined(separator: "; ")) (\(stuck.count) of 120)")
    }
}
#endif
