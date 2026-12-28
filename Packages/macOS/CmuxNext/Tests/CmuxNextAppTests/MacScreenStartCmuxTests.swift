import AppKit
import CmuxNextDesign
@testable import CmuxNextMacScreen
import Testing

/// Every text and button title in `view`.
@MainActor private func texts(under view: NSView) -> [String] {
    let own = (view as? NSTextField)?.stringValue ?? (view as? ChromeLabel)?.stringValue ?? (view as? NSButton)?.attributedTitle.string
    return (own.map { [$0] } ?? []) + view.subviews.flatMap(texts)
}

/// Start cmux on an offline Mac: its button's title and the checklist under the row.
@MainActor
struct MacScreenStartCmuxTests {
    /// The checklist says what a step means. The daemon's own line and fix are behind Details, and only for a warning or
    /// a failure; a step this build does not know says its own line.
    @Test func theChecklistSaysWhatHappenedNotTheLog() throws {
        func shown(_ steps: [MacScreenDeviceStep], details: Bool = false) -> [String] {
            var run = MacScreenDeviceRun(verb: .start, steps: steps)
            run.showsDetails = details
            return texts(under: MacScreenSetupChecklist.make(run, name: "Office", id: "steps", details: {}, done: {}))
        }
        let reached = MacScreenDeviceStep(device: "Office", step: "reach", state: .ok, detail: "office as sam; sam is logged in")
        let failed = MacScreenDeviceStep(device: "Office", step: "reach", state: .fail, detail: "cannot reach office over ssh: timed out", fix: "cmux device add Office")
        #expect(shown([reached]).contains("Connected to Office"))
        #expect(!shown([reached], details: true).contains { $0.contains("sam") || $0 == "Details" })
        let closed = shown([failed]), open = shown([failed], details: true)
        #expect(closed.contains("Can’t connect to Office. Check that Remote Login is on, or add the device again."))
        #expect(closed.contains("Details"))
        #expect(!closed.contains { $0.contains("ssh") || $0.contains("cmux device add") })
        #expect(open.contains("reach · cannot reach office over ssh: timed out\ncmux device add Office"))
        #expect(shown([MacScreenDeviceStep(device: "Office", step: "new-step", state: .ok, detail: "its line")]).contains("new-step · its line"))
        for name in ["app", "daemon", "login-item", "start", "sign-in", "share"] {
            for state in [MacScreenDeviceStep.State.ok, .changed, .warn, .fail, .skip] {
                let words = MacScreenSetupChecklist.words(MacScreenDeviceStep(device: "Office", step: name, state: state, detail: "its line"), name: "Office")
                #expect(words?.contains("its line") != true, "\(name) \(state) says the daemon's line")
                #expect(state == .skip || name == "login-item" || words != nil, "\(name) \(state) says nothing")
            }
        }
    }

    /// While it starts, Start cmux is disabled: AppKit's own disabled ink on the accent fill read as no title at all.
    @Test func aDisabledDefaultButtonKeepsItsTitle() throws {
        #expect(try inkedPixels(enabled: true) > 100)
        #expect(try inkedPixels(enabled: false) > 100)
    }

    /// Pixels of a default button's middle that stand out from its fill.
    private func inkedPixels(enabled: Bool) throws -> Int {
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 240, height: 60))
        host.appearance = NSAppearance(named: .darkAqua)
        let button = MacScreenButton("Start cmux on Office", role: .primary, compact: true) {}
        button.isEnabled = enabled
        // Its own frame: outside a window no layout pass gives the button a size.
        button.translatesAutoresizingMaskIntoConstraints = true
        button.frame = NSRect(origin: .zero, size: button.intrinsicContentSize)
        host.addSubview(button)
        let rep = try #require(button.bitmapImageRepForCachingDisplay(in: button.bounds))
        button.cacheDisplay(in: button.bounds, to: rep)
        func brightness(_ x: Int, _ y: Int) -> CGFloat { rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB)?.brightnessComponent ?? 0 }
        let (wide, high) = (rep.pixelsWide, rep.pixelsHigh)
        let fill = brightness(wide / 40, high / 2)
        return (wide / 20 ..< wide * 19 / 20).reduce(0) { sum, x in
            sum + (high / 4 ..< high * 3 / 4).filter { abs(brightness(x, $0) - fill) > 0.25 }.count
        }
    }
}
