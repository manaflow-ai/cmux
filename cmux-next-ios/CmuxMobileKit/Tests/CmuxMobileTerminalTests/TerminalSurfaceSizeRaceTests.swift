#if os(iOS)
import CmuxMobileDesign
import CoreImage
import Foundation
import GhosttyNextKit
import IOSurface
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
///
/// Both resizes wait for the terminal's lock, which Ghostty's renderer holds while it copies a
/// frame and the output queue while it parses. Here another thread keeps it busy with a parse
/// throughout, so the two resizes wait for it together and take it in the lock's order, not
/// the order they were made in.
@MainActor
@Suite(.serialized) struct TerminalSurfaceSizeRaceTests {
    static let pageFrame = CGRect(x: 0, y: 0, width: 428, height: 880)
    static let looks: [String: CmuxMobileMacAppearance] = [
        "dark": CmuxMobileMacAppearance(
            theme: .init(background: "#1e1e1e", foreground: "#d4d4d4", palette: (0..<8).map { _ in "#808080" }),
            terminal: ["background = #1e1e1e", "foreground = #d4d4d4", "palette = 1=#ff6b81", "palette = 8=#7f7f7f"]),
        "light": CmuxMobileMacAppearance(
            theme: .init(background: "#fdf6e3", foreground: "#586e75", palette: (0..<8).map { _ in "#808080" }),
            terminal: ["background = #fdf6e3", "foreground = #586e75", "palette = 1=#dc322f", "palette = 8=#93a1a1"]),
    ]

    /// Keeps the terminal's lock busy the way a parse does: another thread parses a run of
    /// screens (each 64 KiB slice under the lock, as the output queue's batches and the renderer's
    /// frame copies take it). The screens only repaint in place: nothing scrolls, sets a title or
    /// rings, so the parse never waits for the main thread.
    final class LockHolder: @unchecked Sendable {
        static let screens: Data = {
            var screen = "\u{1B}[H"
            for row in 0..<10 { screen += "\u{1B}[3\(row % 8)m" + String(repeating: "x", count: 30) + "\u{1B}[0m\r\n" }
            return Data(String(repeating: screen, count: 2_000).utf8)
        }()
        private let done = DispatchSemaphore(value: 0)

        init(_ surface: ghostty_surface_t) {
            let surface = SurfaceRef(surface)
            let thread = Thread { [done] in
                Self.screens.withUnsafeBytes { raw in
                    guard let base = raw.baseAddress?.assumingMemoryBound(to: CChar.self) else { return }
                    ghostty_surface_process_output(surface.surface, base, UInt(raw.count))
                }
                done.signal()
            }
            thread.qualityOfService = .userInteractive
            thread.start()
        }

        func stop() { done.wait() }
    }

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

    /// Claude Code's idle full-screen view laid out at `columns` (the Mac's terminal is at the
    /// phone's width): transcript lines, a rule, the prompt, a rule, the mode line.
    static func agentFrame(columns: Int) -> String {
        let rule = String(repeating: "─", count: columns)
        var text = "\u{1B}[?1049h\u{1B}[H\u{1B}[2J"
        text += "  The terminal renders on the phone with Ghostty, which keeps the\r\n"
        text += "  phone's memory and CPU.\r\n"
        text += String(repeating: " ", count: max(0, (columns - 24) / 2)) + "\u{1B}[7m Jump to bottom (click) ↓ \u{1B}[0m\r\n\r\n"
        text += "\u{1B}[90m" + rule + "\u{1B}[0m\r\n"
        text += "\u{1B}[1m❯\u{1B}[0m \r\n"
        text += "\u{1B}[90m" + rule + "\u{1B}[0m\r\n"
        text += "  \u{1B}[31m⏵⏵ bypass permissions on\u{1B}[0m\u{1B}[90m (shift+tab to cycle)\u{1B}[0m"
        return text
    }

    /// A shell's output: the prompt, a listing and a line as long as the grid is wide.
    static func shellFrame(columns: Int) -> String {
        var text = "\u{1B}[?1049l\u{1B}[H\u{1B}[2J"
        text += "~/project $ ls\r\n"
        text += "Sources  Tests  Package.swift  README.md  build.sh  scripts\r\n"
        text += "~/project $ printf '%\(columns)s\\n' | tr ' ' '='\r\n"
        text += String(repeating: "=", count: columns) + "\r\n"
        text += "~/project $ "
        return text
    }

    /// The frame on screen as a PNG.
    static func framePNG(_ surface: TerminalSurfaceView) -> Data? {
        guard let contents = surface.layer.sublayers?.first?.contents else { return nil }
        let frame = unsafeBitCast(contents as AnyObject, to: IOSurfaceRef.self)
        guard CFGetTypeID(frame) == IOSurfaceGetTypeID() else { return nil }
        let image = CIImage(ioSurface: frame)
        guard let cg = CIContext().createCGImage(image, from: image.extent) else { return nil }
        return UIImage(cgImage: cg).pngData()
    }

    /// Feeds the agent's frame and then the shell's at the width the page gave the surface, and
    /// keeps a picture of each (the PR's pictures).
    static func picture(_ surface: TerminalSurfaceView, _ name: String) async {
        for (kind, text) in [("agent", agentFrame(columns: surface.grid.columns)), ("shell", shellFrame(columns: surface.grid.columns))] {
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                surface.feed(Data(text.utf8), completion: { done.resume() })
            }
            surface.drawNow()
            try? await Task.sleep(for: .milliseconds(250))
            surface.drawNow()
            if let png = framePNG(surface) { Attachment.record(png, named: "\(name)-\(kind).png") }
        }
    }

    /// The page's own order, many times over: the surface made in a window at no size with its
    /// Mac's theme, then sized by a layout pass a moment later, the moment swept across the time
    /// the theme takes to apply. The terminal's own grid is the grid of the size it was given,
    /// every time.
    @Test(arguments: ["dark", "light"])
    func aPageSizedAsItsThemeAppliesParsesAtItsSize(look: String) async throws {
        let macID = "mac-size-race-\(UUID().uuidString)"
        CmuxMobileTerminalThemes.shared.apply(try #require(Self.looks[look]), macID: macID)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 440, height: 956))
        window.isHidden = false
        func make() throws -> TerminalSurfaceView {
            let surface = TerminalSurfaceView(frame: .zero)
            surface.themeMacID = macID
            window.addSubview(surface)
            try #require(surface.surface != nil)
            return surface
        }
        // How long a new surface's theme takes to apply (it runs before the drain's empty feed),
        // and how long the other thread's parse holds the terminal.
        func seconds(since start: UInt64) -> Double { Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9 }
        var spans: [Double] = []
        var parses: [Double] = []
        for _ in 0..<5 {
            let surface = try make()
            var start = DispatchTime.now().uptimeNanoseconds
            await Self.drain(surface)
            spans.append(seconds(since: start))
            start = DispatchTime.now().uptimeNanoseconds
            LockHolder(try #require(surface.surface)).stop()
            parses.append(seconds(since: start))
            surface.removeFromSuperview()
        }
        let span = min(max(spans.sorted()[2], 0.0005), 0.05)
        let parse = min(max(parses.sorted()[2], 0.001), 0.1)
        var stuck: [String] = []
        var pictured: TerminalSurfaceView?
        let attempts = 240
        for attempt in 0..<attempts {
            let surface = try make()
            let holder = LockHolder(try #require(surface.surface))
            // The layout pass that sizes the page, from at once to past the theme's time and the
            // other thread's parse.
            let delay = (span + parse) * Double(attempt % 30) / 29
            if delay > 0 { usleep(UInt32(delay * 1_000_000)) }
            surface.frame = Self.pageFrame
            surface.layoutIfNeeded()
            holder.stop()
            await Self.drain(surface)
            await Self.drain(surface)
            if let line = Self.stuck(surface, "#\(attempt) sized after \(Int(delay * 1_000_000)) us") {
                stuck.append(line)
                if pictured == nil { pictured = surface; continue }
            }
            surface.removeFromSuperview()
        }
        // A picture of the first page that kept a grid it was not given, else of a page made now.
        let shown: TerminalSurfaceView
        if let pictured {
            shown = pictured
        } else {
            shown = try make()
            shown.frame = Self.pageFrame
            shown.layoutIfNeeded()
        }
        await Self.drain(shown)
        await Self.picture(shown, "\(look)-\(pictured == nil ? "sized" : "stuck")-\(shown.terminalGrid.columns)x\(shown.terminalGrid.rows)")
        shown.removeFromSuperview()
        #expect(stuck.isEmpty, "the terminal kept a grid it was not given in \(stuck.count) of \(attempts) pages (theme \(Int(span * 1_000_000)) us, parse \(Int(parse * 1_000_000)) us): \(stuck.prefix(5).joined(separator: "; "))")
    }

    /// An open terminal whose Mac's theme arrives while its page changes size several times in a
    /// row (the keyboard's animation, a zoom back from the tab overview, a rotation): every resize
    /// takes the terminal's lock again, so a config change that read the size before one of them
    /// waits behind it. The terminal ends at the page's last size, never at one the theme read.
    @Test func aThemeArrivingDuringResizesEndsAtTheLastSize() async throws {
        let macID = "mac-size-race-\(UUID().uuidString)"
        CmuxMobileTerminalThemes.shared.apply(try #require(Self.looks["dark"]), macID: macID)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 440, height: 956))
        window.isHidden = false
        let surface = TerminalSurfaceView(frame: Self.pageFrame)
        surface.themeMacID = macID
        window.addSubview(surface)
        try #require(surface.surface != nil)
        await Self.drain(surface)
        // A full screen of the agent's frame, so each resize has rows to move.
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            surface.feed(Data(Self.agentFrame(columns: surface.grid.columns).utf8), completion: { done.resume() })
        }
        let widths: [CGFloat] = [428, 300, 380, 260, 428]
        var stuck: [String] = []
        let attempts = 120
        for attempt in 0..<attempts {
            let look = try #require(Self.looks[attempt.isMultiple(of: 2) ? "light" : "dark"])
            CmuxMobileTerminalThemes.shared.apply(look, macID: macID)
            // The page's sizes during the theme's apply, each drawn, ending at the page's size.
            for step in 0..<(8 + attempt % 24) {
                surface.frame.size.width = widths[step % widths.count]
                surface.layoutIfNeeded()
            }
            surface.frame.size.width = widths[attempt % widths.count]
            surface.layoutIfNeeded()
            await Self.drain(surface)
            await Self.drain(surface)
            if let line = Self.stuck(surface, "#\(attempt)") { stuck.append(line) }
        }
        if !stuck.isEmpty { await Self.picture(surface, "resizes-stuck-\(surface.terminalGrid.columns)x\(surface.terminalGrid.rows)") }
        surface.removeFromSuperview()
        #expect(stuck.isEmpty, "the terminal kept a grid it was not given in \(stuck.count) of \(attempts) theme changes: \(stuck.prefix(5).joined(separator: "; "))")
    }
}
#endif
