// Leo, 2026-12-09, on a reply annotation's numbered marker: "this annotation thing is it possible to make it
// follow hte scroll a little more without regressing perf?" The marker while the chat scrolls, in a real
// WKWebView in a shown window with real trackpad gestures (scroll phase, then momentum), as
// jolt-wkwebview.swift drives one. Run by webviews/scripts/agent-pane/annotation-scroll-wkwebview.ts, which
// serves the chat (and streams a turn's thinking when --stream on); see there for the command.
//
// Flow: the long chat at its middle; a word of a reply selected and added as an annotation (toolbar, then a
// press on the reply keeps it); a red reference dot put inside the reply's row at the words' end, so the
// scroller moves it as it moves the words; then gestures up and down around it. Every frame records the
// frame's interval, the marker's offset from the dot (its drift, 0 when it rides with the words) and the
// marker's restyles. Prints `ANNOTATION_SCROLL {json}`; with --frames DIR it also writes window snapshots.
import AppKit
import Foundation
import WebKit

let args = CommandLine.arguments
func opt(_ name: String, _ fallback: String) -> String {
    if let i = args.firstIndex(of: "--\(name)"), i + 1 < args.count { return args[i + 1] }
    return fallback
}
let url = URL(string: opt("url", ""))!
let framesDir = opt("frames", "")
let gestures = Int(opt("gestures", "12"))!
let lastAnswer = "Answer \(opt("turns", "40")):"
// --target toolbar (Leo, 2026-12-10: "the post-highlight Add to chat thing it needs to also follow"): the
// selection is kept and its Add to chat toolbar sampled in place of the marker.
let target = opt("target", "marker")
let sampled = target == "toolbar" ? ".cv-annotation-toolbar" : ".cv-annotation-marker"
func say(_ line: String) { print(line); fflush(stdout) }
func fail(_ why: String) -> Never { FileHandle.standardError.write("annotation-scroll: \(why)\n".data(using: .utf8)!); exit(2) }

let pageScript = """
(() => {
  const TARGET = "\(sampled)";
  window.__sample = () => {
    const w = { frames: [], on: true, restyles: 0 };
    window.__sampled = w;
    const markers = new MutationObserver((records) => { for (const r of records) if (r.target.closest && (r.target.closest(TARGET) || r.target.closest(".cv-annotation-toolbar-anchor"))) w.restyles++; });
    markers.observe(document.body, { subtree: true, attributes: true, attributeFilter: ["style"] });
    w.stop = () => markers.disconnect();
    let last = performance.now();
    const tick = (now) => {
      const s = document.querySelector(".acpmux-scroll");
      const m = document.querySelector(TARGET);
      const d = document.querySelector("#annotation-scroll-ref");
      const mr = m && m.getBoundingClientRect();
      const dr = d && d.getBoundingClientRect();
      w.frames.push([
        Math.round((now - last) * 100) / 100,
        s ? Math.round(s.scrollTop * 10) / 10 : -1,
        mr ? Math.round((mr.top + mr.height / 2) * 10) / 10 : null,
        dr ? Math.round((dr.top + dr.height / 2) * 10) / 10 : null,
        mr ? Math.round((mr.left + mr.width / 2) * 10) / 10 : null,
        dr ? Math.round((dr.left + dr.width / 2) * 10) / 10 : null,
      ]);
      last = now;
      if (w.on) requestAnimationFrame(tick);
    };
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
        catch { FileHandle.standardError.write("js error: \(error) in \(body.prefix(120))\n".data(using: .utf8)!); return nil }
    }
    func pause(_ ms: Int) async { try? await Task.sleep(nanoseconds: UInt64(ms) * 1_000_000) }
    func settle() async { await pause(400) }

    var ready = false
    for _ in 0..<1200 {
        await pause(100)
        if (await js("return !!document.body && document.body.innerText.includes('\(lastAnswer)')")) as? Bool == true { ready = true; break }
    }
    if !ready { fail("the chat never showed \(lastAnswer)") }
    await settle()

    // The middle of the chat, then a reply's first words near the window's middle annotated.
    _ = await js("const s = document.querySelector('.acpmux-scroll'); s.scrollTop = (s.scrollHeight - s.clientHeight) / 2;")
    await pause(800)
    let made = await js("""
      const s = document.querySelector('.acpmux-scroll');
      const box = s.getBoundingClientRect();
      const mid = box.top + box.height * 0.45;
      const rows = Array.from(document.querySelectorAll('.acpmux-row.acpmux-assistant'));
      const row = rows.find((r) => { const b = r.getBoundingClientRect(); return b.top <= mid && b.bottom >= mid; })
        || rows.sort((a, b) => Math.abs(a.getBoundingClientRect().top - mid) - Math.abs(b.getBoundingClientRect().top - mid))[0];
      if (!row) return 'no assistant row';
      const walker = document.createTreeWalker(row.querySelector('.acpmux-markdown') || row, NodeFilter.SHOW_TEXT);
      let text = walker.nextNode();
      while (text && text.data.trim().length < 12) text = walker.nextNode();
      if (!text) return 'no text';
      const range = document.createRange();
      const start = text.data.search(/\\S/);
      range.setStart(text, start);
      range.setEnd(text, start + 10);
      const sel = document.getSelection();
      sel.removeAllRanges();
      sel.addRange(range);
      document.dispatchEvent(new Event('selectionchange'));
      await new Promise((r) => setTimeout(r, 300));
      const button = document.querySelector('.cv-annotation-toolbar__button');
      if (!button) return 'no toolbar';
      if ("\(target)" === 'toolbar') {
        // The reference dot: in the row, at the toolbar's centre, moved by the scroller as it moves the words.
        const own = document.querySelector('.cv-annotation-toolbar').getBoundingClientRect();
        const rb = row.getBoundingClientRect();
        const dot = document.createElement('div');
        dot.id = 'annotation-scroll-ref';
        Object.assign(dot.style, { position: 'absolute', width: '6px', height: '6px', borderRadius: '3px', background: '#ff2a2a',
          left: (own.left + own.width / 2 - rb.left - 3) + 'px', top: (own.top + own.height / 2 - rb.top - 3) + 'px', zIndex: 9, pointerEvents: 'none' });
        row.appendChild(dot);
        return 'ok';
      }
      button.click();
      await new Promise((r) => setTimeout(r, 300));
      row.dispatchEvent(new PointerEvent('pointerdown', { bubbles: true, button: 0 }));
      await new Promise((r) => setTimeout(r, 300));
      // The reference dot: in the row, at the marker's place, moved by the scroller as it moves the words.
      const rects = Array.from(range.getClientRects()).filter((r) => r.width && r.height);
      const rb = row.getBoundingClientRect();
      const dot = document.createElement('div');
      dot.id = 'annotation-scroll-ref';
      const right = Math.max(...rects.map((r) => r.right));
      const top = Math.min(...rects.map((r) => r.top));
      Object.assign(dot.style, { position: 'absolute', width: '6px', height: '6px', borderRadius: '3px', background: '#ff2a2a',
        left: (right - rb.left - 3) + 'px', top: (top - rb.top - 12.5 - 3) + 'px', zIndex: 9, pointerEvents: 'none' });
      row.appendChild(dot);
      document.getSelection().removeAllRanges();
      return document.querySelector('.cv-annotation-marker') ? 'ok' : 'no marker';
    """) as? String
    if made != "ok" { fail("annotating: \(made ?? "js failed")") }
    await settle()

    let center = NSPoint(x: webView.bounds.midX, y: webView.bounds.height / 2)
    func gesture(_ dy: Double, steps: Int = 8) async {
        let screenH = NSScreen.screens.first?.frame.height ?? 1000
        let onScreen = window.convertPoint(toScreen: webView.convert(center, to: nil))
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
        post(0, scroll: 128, momentumPhase: 0)
        post(dy, scroll: 1, momentumPhase: 0)
        for _ in 0..<steps { await pause(16); post(dy, scroll: 2, momentumPhase: 0) }
        await pause(16); post(0, scroll: 4, momentumPhase: 0)
        var v = dy
        await pause(16); post(v, scroll: 0, momentumPhase: 1)
        while abs(v) > 1 { await pause(16); v *= 0.9; post(v, scroll: 0, momentumPhase: 2) }
        await pause(16); post(0, scroll: 0, momentumPhase: 3)
    }

    var snaps = 0
    let snapping = !framesDir.isEmpty
    if snapping { try? FileManager.default.createDirectory(atPath: framesDir, withIntermediateDirectories: true) }
    let snapTask = Task { @MainActor in
        guard snapping else { return }
        while !Task.isCancelled {
            let image = try? await webView.takeSnapshot(configuration: nil)
            if let image, let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
               let png = rep.representation(using: .png, properties: [:]) {
                try? png.write(to: URL(fileURLWithPath: "\(framesDir)/f\(String(format: "%04d", snaps)).png"))
                snaps += 1
            }
            await pause(33)
        }
    }

    say("ANNOTATED")
    await pause(1500) // a streamed turn under way (--stream on) before the gestures
    _ = await js("window.__sample()")
    for i in 0..<gestures { await gesture(i % 2 == 0 ? -9 : 9) }
    await settle()
    snapTask.cancel()
    let frames = (await js("window.__sampled.on = false; window.__sampled.stop(); return window.__sampled.frames") as? [[Any]]) ?? []
    let restyles = (await js("return window.__sampled.restyles") as? Int) ?? -1
    let result: [String: Any] = ["stream": opt("stream", "off"), "frames": frames, "restyles": restyles, "snapshots": snaps]
    let json = try! JSONSerialization.data(withJSONObject: result, options: [.sortedKeys])
    say("ANNOTATION_SCROLL " + String(decoding: json, as: UTF8.self))
    exit(0)
}
Task { @MainActor in await main() }
NSApplication.shared.run()
