#if os(iOS)
import CmuxMobileDesign
import CoreImage
import Foundation
import IOSurface
import Testing
import UIKit
@testable import CmuxMobileTerminal

/// Aziz, 2026-12-05: "why is the terminal so clipped like this". Claude Code's full-screen view
/// filled a 36 x 12 block at the top left of its terminal page and wrapped there, the rest of the
/// page empty, while the Mac's terminal stayed at the phone's 58 columns.
///
/// 36 x 12 is the grid of a Ghostty surface that was never given a size (800 x 600 pixels at the
/// phone's cell). A terminal page makes its surface at no size; Ghostty's surface is made when the
/// view enters a window, and the page's layout gives it its size. Output that reached the surface
/// before that (the attach's replay of the Mac's screen) was parsed at 36 x 12. The page's size
/// then resized the terminal, and a mirror's resize keeps the rows as they are (the Mac's
/// terminal reflows, not the phone's), so the screen stayed wrapped in that block until the app
/// drew its screen again, which an idle agent does not do.
///
/// The surface's Mac theme was a second way back to that grid: its config change ran on the
/// output queue and resized the terminal to the size it read, which could be the unsized one
/// read just before the page's first size and applied just after it. It runs on the main thread
/// now, in order with the size (`aThemeArrivingDuringResizesEndsAtTheLastSize` guards it; that
/// interleaving never showed in a simulator).
@MainActor
@Suite(.serialized) struct TerminalSurfaceFirstSizeTests {
    static let pageFrame = CGRect(x: 0, y: 0, width: 428, height: 880)
    static let looks: [String: CmuxMobileMacAppearance] = [
        "dark": CmuxMobileMacAppearance(
            theme: .init(background: "#1e1e1e", foreground: "#d4d4d4", palette: (0..<8).map { _ in "#808080" }),
            terminal: ["background = #1e1e1e", "foreground = #d4d4d4", "palette = 1=#ff6b81", "palette = 8=#7f7f7f"]),
        "light": CmuxMobileMacAppearance(
            theme: .init(background: "#fdf6e3", foreground: "#586e75", palette: (0..<8).map { _ in "#808080" }),
            terminal: ["background = #fdf6e3", "foreground = #586e75", "palette = 1=#dc322f", "palette = 8=#93a1a1"]),
    ]

    /// Every byte fed before this was parsed.
    static func drain(_ surface: TerminalSurfaceView) async {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            surface.feed(Data(), completion: { done.resume() })
        }
    }

    /// The page's grid: what a surface sized to the page has.
    static func pageColumns(in window: UIWindow) throws -> Int {
        let probe = TerminalSurfaceView(frame: pageFrame)
        window.addSubview(probe)
        defer { probe.removeFromSuperview() }
        try #require(probe.surface != nil)
        return probe.grid.columns
    }

    /// Claude Code's idle full-screen view laid out at `columns` (the Mac's terminal is at the
    /// phone's width): transcript lines, a rule, the prompt, a rule, the mode line.
    static func agentFrame(columns: Int) -> String {
        let rule = String(repeating: "─", count: columns)
        var text = "\u{1B}[?1049h\u{1B}[H\u{1B}[2J"
        text += "  The terminal renders on the phone with Ghostty, which keeps the\r\n"
        text += "  phone's memory and CPU.\r\n"
        text += String(repeating: " ", count: max(0, (columns - 26) / 2)) + "\u{1B}[7m Jump to bottom (click) ↓ \u{1B}[0m\r\n\r\n"
        text += "\u{1B}[90m" + rule + "\u{1B}[0m\r\n"
        text += "\u{1B}[1m❯\u{1B}[0m \r\n"
        text += "\u{1B}[90m" + rule + "\u{1B}[0m\r\n"
        text += "  \u{1B}[31m⏵⏵ bypass permissions on\u{1B}[0m\u{1B}[90m (shift+tab to cycle)\u{1B}[0m"
        return text
    }

    /// A shell's screen: a prompt, a listing and a line as wide as the grid.
    static func shellFrame(columns: Int) -> String {
        var text = "\u{1B}[H\u{1B}[2J~/project $ ls\r\n"
        text += "Sources  Tests  Package.swift  README.md  build.sh  scripts\r\n"
        text += "~/project $ printf '=%.0s' $(seq \(columns))\r\n"
        text += String(repeating: "=", count: columns) + "\r\n"
        text += "~/project $ "
        return text
    }

    /// The length of each run of `mark` on the screen, row by row (a rule or a full-width line
    /// that wrapped shows as two runs on two rows).
    static func runs(of mark: Character, _ surface: TerminalSurfaceView) -> [Int] {
        surface.debugActiveRows().map { $0.filter { $0 == mark }.count }.filter { $0 > 0 }
    }

    /// The frame on screen, kept as a test attachment (the PR's pictures).
    static func keepFrame(_ surface: TerminalSurfaceView, _ name: String) async {
        surface.drawNow()
        try? await Task.sleep(for: .milliseconds(250))
        surface.drawNow()
        guard let contents = surface.layer.sublayers?.first?.contents else { return }
        let frame = unsafeBitCast(contents as AnyObject, to: IOSurfaceRef.self)
        guard CFGetTypeID(frame) == IOSurfaceGetTypeID() else { return }
        let image = CIImage(ioSurface: frame)
        guard let cg = CIContext().createCGImage(image, from: image.extent), let png = UIImage(cgImage: cg).pngData() else { return }
        Attachment.record(png, named: "\(name).png")
    }

    /// Feeds `text` and waits until it was parsed.
    static func feed(_ surface: TerminalSurfaceView, _ text: String) async {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            surface.feed(Data(text.utf8), completion: { done.resume() })
        }
    }

    /// The Mac's screen arrives before the page is in a window (the attach answered while the
    /// tab was being opened): the page shows it at its own width, not wrapped at 36 columns.
    @Test(arguments: ["dark", "light"])
    func outputBeforeThePageIsShownIsParsedAtThePagesSize(look: String) async throws {
        let macID = "mac-first-size-\(UUID().uuidString)"
        CmuxMobileTerminalThemes.shared.apply(try #require(Self.looks[look]), macID: macID)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 440, height: 956))
        window.isHidden = false
        let columns = try Self.pageColumns(in: window)
        let surface = TerminalSurfaceView(frame: .zero)
        surface.themeMacID = macID
        surface.feed(Data(Self.agentFrame(columns: columns).utf8))
        window.addSubview(surface)
        try #require(surface.surface != nil)
        // The page's first layout comes a moment later (the next turn of the main thread).
        await Self.drain(surface)
        surface.frame = Self.pageFrame
        surface.layoutIfNeeded()
        await Self.drain(surface)
        let agent = Self.runs(of: "─", surface)
        await Self.keepFrame(surface, "\(look)-agent-\(surface.terminalGrid.columns)x\(surface.terminalGrid.rows)-rules-\(agent.map(String.init).joined(separator: "+"))")
        #expect(agent == [columns, columns], "the agent's two rules, \(columns) columns each, are \(agent) (grid \(surface.grid.columns)x\(surface.grid.rows), parsed at \(surface.terminalGrid.columns)x\(surface.terminalGrid.rows)): \(surface.debugActiveRows().prefix(14))")
        surface.removeFromSuperview()
    }

    /// The Mac's screen arrives after the page entered its window and before its first layout
    /// (the same turn, or the next): also parsed at the page's width. A shell's full-width line
    /// stays one row.
    @Test(arguments: ["dark", "light"])
    func outputBeforeTheFirstLayoutIsParsedAtThePagesSize(look: String) async throws {
        let macID = "mac-first-size-\(UUID().uuidString)"
        CmuxMobileTerminalThemes.shared.apply(try #require(Self.looks[look]), macID: macID)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 440, height: 956))
        window.isHidden = false
        let columns = try Self.pageColumns(in: window)
        let surface = TerminalSurfaceView(frame: .zero)
        surface.themeMacID = macID
        window.addSubview(surface)
        try #require(surface.surface != nil)
        surface.feed(Data(Self.shellFrame(columns: columns).utf8))
        // The page's first layout comes a moment later (the next turn of the main thread).
        await Self.drain(surface)
        surface.frame = Self.pageFrame
        surface.layoutIfNeeded()
        await Self.drain(surface)
        let shell = Self.runs(of: "=", surface).filter { $0 > 2 }
        await Self.keepFrame(surface, "\(look)-shell-\(surface.terminalGrid.columns)x\(surface.terminalGrid.rows)-line-\(shell.map(String.init).joined(separator: "+"))")
        #expect(shell == [columns], "the shell's \(columns)-column line is \(shell) (grid \(surface.grid.columns)x\(surface.grid.rows)): \(surface.debugActiveRows().prefix(8))")
        surface.removeFromSuperview()
    }

    /// An open terminal whose Mac's theme arrives while its page changes size several times in
    /// a row (the keyboard's animation, a rotation): the terminal ends at the page's last size.
    @Test func aThemeArrivingDuringResizesEndsAtTheLastSize() async throws {
        let macID = "mac-first-size-\(UUID().uuidString)"
        CmuxMobileTerminalThemes.shared.apply(try #require(Self.looks["dark"]), macID: macID)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 440, height: 956))
        window.isHidden = false
        let surface = TerminalSurfaceView(frame: Self.pageFrame)
        surface.themeMacID = macID
        window.addSubview(surface)
        try #require(surface.surface != nil)
        await Self.feed(surface, Self.agentFrame(columns: surface.grid.columns))
        let widths: [CGFloat] = [428, 300, 380, 260, 428]
        var stuck: [String] = []
        for attempt in 0..<60 {
            CmuxMobileTerminalThemes.shared.apply(try #require(Self.looks[attempt.isMultiple(of: 2) ? "light" : "dark"]), macID: macID)
            for step in 0..<(4 + attempt % 12) {
                surface.frame.size.width = widths[step % widths.count]
                surface.layoutIfNeeded()
            }
            await Self.drain(surface)
            let given = surface.grid, parsed = surface.terminalGrid
            if given != parsed { stuck.append("#\(attempt): given \(given.columns)x\(given.rows), parsing at \(parsed.columns)x\(parsed.rows)") }
        }
        surface.removeFromSuperview()
        #expect(stuck.isEmpty, "the terminal kept a grid it was not given: \(stuck.prefix(5).joined(separator: "; "))")
    }
}
#endif
