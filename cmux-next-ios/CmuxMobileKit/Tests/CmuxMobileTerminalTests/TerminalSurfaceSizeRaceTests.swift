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
/// A terminal page makes its surface at no size (`TerminalViewController`'s
/// `TerminalSurfaceView(frame: .zero)`); the surface gives itself its Mac's terminal theme as it is
/// made, and the page's next layout pass gives it its size. Ghostty applies a config change by
/// setting the cell size again and resizing the terminal to the size it read. When that change
/// runs on another thread than the size, its resize can read the unsized surface and land after
/// the page's size: the terminal goes back to 36 x 12 while the surface reports the page's grid,
/// and every byte after is parsed there.
@MainActor
@Suite(.serialized) struct TerminalSurfaceSizeRaceTests {
    static let appearance = CmuxMobileMacAppearance(
        theme: .init(background: "#1e1e1e", foreground: "#d4d4d4", palette: (0..<8).map { _ in "#808080" }),
        terminal: ["background = #1e1e1e", "foreground = #d4d4d4"])
    static let pageFrame = CGRect(x: 0, y: 0, width: 428, height: 880)

    /// Every byte fed before this was parsed, and every surface call queued before it ran.
    static func drain(_ surface: TerminalSurfaceView) async {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            surface.feed(Data(), completion: { done.resume() })
        }
    }

    static func stuck(_ surface: TerminalSurfaceView, _ label: String) -> String? {
        let given = surface.grid
        let parsed = surface.terminalGrid
        guard given != parsed else { return nil }
        return "\(label): given \(given.columns)x\(given.rows), parsing at \(parsed.columns)x\(parsed.rows)"
    }

    /// The page's own order, many times over: the surface made in a window at no size with its
    /// Mac's theme, then sized by a layout pass a moment later, the moment swept across the time
    /// the theme takes to apply. The terminal's own grid is the grid of the size it was given,
    /// every time.
    @Test func aPageSizedAsItsThemeAppliesParsesAtItsSize() async throws {
        let macID = "mac-size-race-\(UUID().uuidString)"
        CmuxMobileTerminalThemes.shared.apply(Self.appearance, macID: macID)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 440, height: 956))
        window.isHidden = false
        func make() throws -> TerminalSurfaceView {
            let surface = TerminalSurfaceView(frame: .zero)
            surface.themeMacID = macID
            window.addSubview(surface)
            try #require(surface.surface != nil)
            return surface
        }
        // How long a new surface's theme takes to apply (it runs before the drain's empty feed).
        var spans: [Double] = []
        for _ in 0..<5 {
            let surface = try make()
            let start = DispatchTime.now().uptimeNanoseconds
            await Self.drain(surface)
            spans.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9)
            surface.removeFromSuperview()
        }
        let span = min(max(spans.sorted()[2], 0.0005), 0.05)
        var stuck: [String] = []
        let attempts = 240
        for attempt in 0..<attempts {
            let surface = try make()
            // The layout pass that sizes the page, from at once to 1.5 times the theme's time.
            let delay = span * 1.5 * Double(attempt % 30) / 29
            if delay > 0 { usleep(UInt32(delay * 1_000_000)) }
            surface.frame = Self.pageFrame
            surface.layoutIfNeeded()
            await Self.drain(surface)
            try await Task.sleep(for: .milliseconds(5))
            await Self.drain(surface)
            if let line = Self.stuck(surface, "#\(attempt) sized after \(Int(delay * 1_000_000)) us") { stuck.append(line) }
            surface.removeFromSuperview()
        }
        #expect(stuck.isEmpty, "the terminal kept a grid it was not given in \(stuck.count) of \(attempts) pages (theme \(Int(span * 1_000_000)) us): \(stuck.prefix(5).joined(separator: "; "))")
    }

    /// An open terminal whose Mac changes theme while its page changes size: the terminal follows
    /// the page's size, never the size the theme change read.
    @Test func aThemeChangeDuringAResizeKeepsTheNewSize() async throws {
        let macID = "mac-size-race-\(UUID().uuidString)"
        CmuxMobileTerminalThemes.shared.apply(Self.appearance, macID: macID)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 440, height: 956))
        window.isHidden = false
        let surface = TerminalSurfaceView(frame: Self.pageFrame)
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
            // The page's resize lands somewhere in the theme's time.
            usleep(UInt32(attempt % 8) * 250)
            surface.frame.size.width = attempt.isMultiple(of: 2) ? 300 : 428
            surface.layoutIfNeeded()
            await Self.drain(surface)
            try await Task.sleep(for: .milliseconds(5))
            await Self.drain(surface)
            if let line = Self.stuck(surface, "#\(attempt)") { stuck.append(line) }
        }
        #expect(stuck.isEmpty, "the terminal kept a grid it was not given: \(stuck.prefix(5).joined(separator: "; ")) (\(stuck.count) of 120)")
    }
}
#endif
