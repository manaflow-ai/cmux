// Leo's scroll-to-bottom jolt (ask-f2414f5c8e) in a real WKWebView in a shown window, with real AppKit
// input: key events into the composer, trackpad scroll gestures (scroll phase, then momentum phase),
// and a mouse click on Jump to latest. Run by webviews/scripts/agent-pane/jolt-wkwebview.ts, which
// serves the chat and streams the turn's thinking; see there for the command.
//
// Flow: scrollToBottomOnSend off, a tall draft, scroll up about 1200 px, send (prints SENT; the
// orchestrator starts the turn and its thinking), wait past the arrival holds, then back to the end
// by `--by momentum` (gestures until the end, and two more after it) or `--by button`. Every frame of
// the return records scrollTop. Prints `JOLT_WKWEBVIEW {by, maxFall, finalGap, frames, tops}`.
import AppKit
import Foundation
import WebKit

let args = CommandLine.arguments
func opt(_ name: String, _ fallback: String) -> String {
    if let i = args.firstIndex(of: "--\(name)"), i + 1 < args.count { return args[i + 1] }
    return fallback
}
let url = URL(string: opt("url", ""))!
let by = opt("by", "momentum")
let selectors = try! JSONSerialization.jsonObject(with: opt("selectors", "{}").data(using: .utf8)!) as! [String: String]
func say(_ line: String) { print(line); fflush(stdout) }
func fail(_ why: String) -> Never { FileHandle.standardError.write("jolt-wkwebview: \(why)\n".data(using: .utf8)!); exit(2) }

let pageScript = """
(() => {
  window.__frames = (stopWhen) => new Promise((resolve) => {
    let last = ""; let still = 0; let frames = 0;
    const tick = () => {
      frames++;
      const s = document.querySelector(".acpmux-scroll");
      const dock = document.querySelector(\(String(reflecting: selectors["MAIN_DOCK"] ?? "")));
      const now = [s && s.scrollTop, s && s.scrollHeight, dock && dock.getBoundingClientRect().top].join(",");
      const running = document.getAnimations().some((a) => a.playState === "running" && a.effect && a.effect.getComputedTiming().endTime !== Infinity);
      still = now === last && !running ? still + 1 : 0;
      last = now;
      if (still < 12 && frames < 600) requestAnimationFrame(tick); else resolve(frames);
    };
    requestAnimationFrame(tick);
  });
  // The click's receipt (docs/handbook/click-sent-is-not-click-landed.md): where the page saw it, trusted or not, on what.
  window.__clicks = [];
  addEventListener("pointerdown", (e) => window.__clicks.push({ x: e.clientX, y: e.clientY, trusted: e.isTrusted, target: e.target && e.target.closest ? (e.target.closest("button") || e.target).className : "" }), { capture: true });
  window.__fromEnd = () => { const s = document.querySelector(".acpmux-scroll"); return s ? s.scrollHeight - s.clientHeight - s.scrollTop : -1; };
  window.__watch = () => {
    const w = { tops: [], maxes: [], spacer: [], on: true };
    window.__watched = w;
    // The transcript's own offset writes from here on (conversation/scrollController.ts), each with the frame it landed in.
    globalThis.__cmuxScrollTrace = [];
    const tick = () => { const s = document.querySelector(".acpmux-scroll"); if (s) { w.tops.push(Math.round(s.scrollTop * 10) / 10); w.maxes.push(Math.round((s.scrollHeight - s.clientHeight) * 10) / 10); const sp = document.querySelector(".acpmux-spacer"); w.spacer.push(sp ? Math.round(sp.getBoundingClientRect().height * 10) / 10 : -1); } if (w.on) requestAnimationFrame(tick); };
    requestAnimationFrame(tick);
  };
})();
"""

@MainActor func main() async {
    let app = NSApplication.shared
    app.setActivationPolicy(.regular)
    let config = WKWebViewConfiguration()
    config.userContentController.addUserScript(WKUserScript(source: pageScript, injectionTime: .atDocumentStart, forMainFrameOnly: true))
    let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 900, height: 760), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
    let webView = WKWebView(frame: window.contentView!.bounds, configuration: config)
    webView.autoresizingMask = [.width, .height]
    window.contentView = webView
    window.makeKeyAndOrderFront(nil)
    app.activate(ignoringOtherApps: true)
    webView.load(URLRequest(url: url))

    func js(_ body: String) async -> Any? {
        do { return try await webView.callAsyncJavaScript(body, arguments: [:], in: nil, contentWorld: .page) }
        catch { FileHandle.standardError.write("js error: \(error) in \(body.prefix(80))\n".data(using: .utf8)!); return nil }
    }
    func settle() async { _ = await js("return await window.__frames()") }
    func fromEnd() async -> Double { (await js("return window.__fromEnd()") as? Double) ?? -1 }
    func pause(_ ms: Int) async { try? await Task.sleep(for: .milliseconds(ms)) }
    var ready = false
    for _ in 0..<1200 {
        await pause(100)
        if (await js("return !!document.body && document.body.innerText.includes('Answer 40:')")) as? Bool == true { ready = true; break }
    }
    if !ready { fail("the chat never showed Answer 40") }
    await settle()

    let center = NSPoint(x: webView.bounds.midX, y: webView.bounds.height - 150)
    func key(_ chars: String, _ code: UInt16, _ flags: NSEvent.ModifierFlags = []) {
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            let e = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                                     windowNumber: window.windowNumber, context: nil, characters: chars,
                                     charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code)!
            window.sendEvent(e)
        }
    }
    // One trackpad gesture: `steps` scroll-phase deltas, then a decaying momentum tail (dy > 0 moves toward the end).
    func gesture(_ dy: Double, steps: Int = 8, momentum: Bool = true) async {
        let screenH = NSScreen.screens.first?.frame.height ?? 1000
        let inWin = webView.convert(center, to: nil)
        let onScreen = window.convertPoint(toScreen: inWin)
        func post(_ delta: Double, scroll: Int64, momentumPhase: Int64) {
            let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: Int32(-delta.rounded()), wheel2: 0, wheel3: 0)!
            cg.location = CGPoint(x: onScreen.x, y: screenH - onScreen.y)
            cg.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
            cg.setIntegerValueField(.scrollWheelEventScrollPhase, value: scroll)
            cg.setIntegerValueField(.scrollWheelEventMomentumPhase, value: momentumPhase)
            cg.setDoubleValueField(.scrollWheelEventPointDeltaAxis1, value: -delta)
            cg.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: -delta)
            if let e = NSEvent(cgEvent: cg) { window.sendEvent(e) }
        }
        post(0, scroll: 128, momentumPhase: 0) // mayBegin
        post(dy, scroll: 1, momentumPhase: 0) // began
        for _ in 0..<steps { await pause(16); post(dy, scroll: 2, momentumPhase: 0) }
        await pause(16); post(0, scroll: 4, momentumPhase: 0) // ended
        guard momentum else { return }
        var v = dy
        await pause(16); post(v, scroll: 0, momentumPhase: 1)
        while v > 1 { await pause(16); v *= 0.9; post(v, scroll: 0, momentumPhase: 2) }
        await pause(16); post(0, scroll: 0, momentumPhase: 3)
    }

    _ = await js("window.cmuxAcpmuxComposer?.({ scrollToBottomOnSend: false })")
    await settle()
    let editor = String(reflecting: selectors["COMPOSER_EDITOR"]!)
    _ = await js("document.querySelector(\(editor)).focus()")
    window.makeFirstResponder(webView)
    for line in 0..<7 {
        _ = await js("document.execCommand('insertText', false, 'A long prompt, line \(line + 1)')")
        key("\r", 36, .shift)
        await pause(30)
    }
    _ = await js("document.execCommand('insertText', false, 'and its last line')")
    await settle()
    // Up about 1200 px with real gestures, no momentum.
    for _ in 0..<5 { await gesture(-30, steps: 8, momentum: false) }
    await settle()
    let up = await fromEnd()
    if up < 400 { fail("scrolled up only \(up) px from the end") }
    _ = await js("document.querySelector(\(editor)).focus()")
    key("\r", 36)
    say("SENT")
    await settle()
    await pause(1200) // past the page's arrival holds (FLOOR_HOLD_MS 1000 ms)
    await settle()
    let beforeReturn = await fromEnd()

    _ = await js("window.__watch()")
    var reached = false
    var clickedBy = by == "button" ? "AppKit mouse event" : ""
    var clickReceipt: [String: Any] = [:]
    if by == "button" {
        let jump = String(reflecting: selectors["JUMP_LATEST_SHOWN"]!)
        let rect = await js("const r = document.querySelector(\(jump))?.getBoundingClientRect(); return r ? [r.x + r.width / 2, r.y + r.height / 2] : null") as? [Double]
        guard let rect else { fail("no Jump to latest shown, \(beforeReturn) px from the end") }
        let point = webView.convert(NSPoint(x: rect[0], y: webView.isFlipped ? rect[1] : webView.bounds.height - rect[1]), to: nil)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let e = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                       windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
            window.sendEvent(e)
            await pause(40)
        }
        for _ in 0..<40 where !reached { await pause(50); reached = await fromEnd() <= 0.5 }
        clickReceipt = ["aimed": rect, "seen": await js("return window.__clicks") ?? [], "landed": reached]
        // A synthetic AppKit click that missed (the window not key on a headless session): press it from the page.
        if !reached {
            FileHandle.standardError.write("jolt-wkwebview: the AppKit click did not move the view; element.click()\n".data(using: .utf8)!)
            clickedBy = "element.click() fallback"
            _ = await js("document.querySelector(\(jump))?.click()")
            for _ in 0..<120 where !reached { await pause(50); reached = await fromEnd() <= 0.5 }
        }
    } else {
        var pastEnd = 0
        for _ in 0..<60 where pastEnd < 2 {
            await gesture(30)
            if await fromEnd() <= 0.5 { reached = true; pastEnd += 1 }
        }
    }
    await settle()
    await pause(1200) // past FLOOR_HOLD_MS, so a room cut late would show
    await settle()
    let gap = await fromEnd()
    let tops = (await js("window.__watched.on = false; return window.__watched.tops") as? [Double]) ?? []
    let maxes = (await js("return window.__watched.maxes") as? [Double]) ?? []
    let spacer = (await js("return window.__watched.spacer") as? [Double]) ?? []
    // Which writer moved the offset, and from where: a "follow" write from past the end is the spring back cut.
    let writes = (await js("return (globalThis.__cmuxScrollTrace || []).map((w) => ({ writer: w.writer, from: Math.round(w.from * 10) / 10, to: Math.round(w.to * 10) / 10 }))") as? [[String: Any]]) ?? []
    let cutWrites = writes.filter { w in ((w["from"] as? Double) ?? 0) > ((w["to"] as? Double) ?? 0) + 0.5 && (w["writer"] as? String) == "follow" }.count
    // A fall where the scroll range also shrank is the room under the rows cut (the jolt); a fall with the
    // range unchanged is the reader's own motion (a momentum tail settling).
    var cutFall = 0.0
    for i in tops.indices.dropFirst() where i < maxes.count && maxes[i] < maxes[i - 1] { cutFall = max(cutFall, tops[i - 1] - tops[i]) }
    var maxFall = 0.0
    for i in tops.indices.dropFirst() { maxFall = max(maxFall, tops[i - 1] - tops[i]) }
    let result: [String: Any] = ["by": by, "stream": opt("stream", "on"), "clickedBy": clickedBy, "click": clickReceipt, "spacer": spacer, "reached": reached, "upBeforeSend": up, "beforeReturn": beforeReturn,
                                 "maxFall": maxFall, "cutFall": cutFall, "writes": writes, "followWritesUp": cutWrites, "finalGap": gap, "maxes": maxes, "frames": tops.count, "tops": tops]
    let json = try! JSONSerialization.data(withJSONObject: result, options: [.sortedKeys])
    say("JOLT_WKWEBVIEW " + String(decoding: json, as: UTF8.self))
    exit(0)
}
Task { @MainActor in await main() }
NSApplication.shared.run()
