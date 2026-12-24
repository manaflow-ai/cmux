import AppKit
@testable import CmuxNextBrowser
import CmuxNextTestSupport
import Foundation
import QuartzCore
import Testing

/// Throwaway measurement (never merged): what a paste of a long address costs the address bar's main thread.
@MainActor
@Suite(.closesItsWindows, .serialized)
struct LongAddressPasteProbeTests {
    private func ms(_ body: () -> Void) -> Double {
        let start = CACurrentMediaTime()
        body()
        return ((CACurrentMediaTime() - start) * 100_000).rounded() / 100
    }

    private func draw(_ window: NSWindow) {
        window.contentView?.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        CATransaction.flush()
    }

    @Test func measure() async throws {
        for count in [1_000, 1_000, 4_000, 16_000, 40_000] {
            let bar = AddressBarView()
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 80), styleMask: [.titled], backing: .buffered, defer: false)
            let content = try #require(window.contentView)
            content.wantsLayer = true
            content.addSubview(bar)
            NSLayoutConstraint.activate([
                bar.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 10),
                bar.widthAnchor.constraint(equalToConstant: 520),
                bar.topAnchor.constraint(equalTo: content.topAnchor, constant: 20),
            ])
            bar.update(url: URL(string: "https://example.com/"), security: .secure)
            content.layoutSubtreeIfNeeded()
            window.orderBack(nil)
            bar.focus()
            draw(window)
            let editor = try #require(bar.fieldEditor)
            let board = NSPasteboard(name: NSPasteboard.Name("cmux-long-address-probe"))
            board.clearContents()
            let address = "https://example.com/?q=" + String(repeating: "a", count: count)
            let wrote = board.setString(address, forType: .string)
            editor.pasteboard = board
            print("PASTEPROBE board n=\(count) wrote=\(wrote) reads=\(board.string(forType: .string)?.count ?? -1) editable=\(editor.isEditable) before=\(editor.string.count)")
            // What `pasteSanitized` does after it reads the clipboard, so a Mac with no clipboard service measures it too.
            let paste = ms {
                let cleaned = OmnibarRules.sanitizedForPaste(address)
                editor.isPasting = true
                editor.insertText(cleaned, replacementRange: NSRange(location: NSNotFound, length: 0))
                editor.isPasting = false
            }
            let pasteDraw = ms { draw(window) }
            let landed = editor.string == address
            let rowsStart = CACurrentMediaTime()
            await bar.controller.pendingQuery?.value
            let rows = ((CACurrentMediaTime() - rowsStart) * 100_000).rounded() / 100
            let rowsDraw = ms { draw(window) }
            let type = ms { editor.insertText("x", replacementRange: NSRange(location: NSNotFound, length: 0)) }
            let typeDraw = ms { draw(window) }
            await bar.controller.pendingQuery?.value
            draw(window)
            let left = ms { editor.moveLeft(nil) }
            let leftDraw = ms { draw(window) }
            let height = editor.layoutManager == nil ? -1 : editor.frame.height
            var lines = 0
            if let manager = editor.layoutManager {
                manager.enumerateLineFragments(forGlyphRange: NSRange(location: 0, length: manager.numberOfGlyphs)) { _, _, _, _, _ in lines += 1 }
            }
            print("PASTEPROBE n=\(count) landed=\(landed) paste=\(paste) draw=\(pasteDraw) rows=\(rows) rowsDraw=\(rowsDraw) type=\(type) typeDraw=\(typeDraw) left=\(left) leftDraw=\(leftDraw) lines=\(lines) width=\(editor.frame.width) height=\(height) container=\(editor.textContainer?.size.width ?? -1)")
            #expect(landed)
            window.closeAfterTest()
        }
        for count in [500, 1_000, 2_000] {
            let bar = AddressBarView()
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 80), styleMask: [.titled], backing: .buffered, defer: false)
            let content = try #require(window.contentView)
            content.addSubview(bar)
            NSLayoutConstraint.activate([
                bar.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 10),
                bar.widthAnchor.constraint(equalToConstant: 520),
                bar.topAnchor.constraint(equalTo: content.topAnchor, constant: 20),
            ])
            content.layoutSubtreeIfNeeded()
            let typed = ms { bar.debugType(String(repeating: "a", count: count)) }
            print("PASTEPROBE debugType n=\(count) total=\(typed) perKey=\(typed / Double(count))")
            window.closeAfterTest()
        }
    }
}
