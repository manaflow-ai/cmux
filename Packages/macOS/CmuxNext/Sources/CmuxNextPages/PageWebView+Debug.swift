#if DEBUG || CMUX_BENCH_HOOKS
public import CmuxNextSettings
import CmuxNextCompat
import CmuxNextDesign
public import Foundation
import AppKit
import ObjectiveC
public import WebKit

/// The generic page debug verb (`debug.page {page, state | snapshot}`): what any page shows, read
/// from the DOM, and the page as WebKit rendered it. Absorbed from the Settings lead's
/// `debug.settings_web` (branch feat-cmux-next-settings-react).
extension PageWebView {
    /// URL fragment, visible text (first 400 characters), control count, the computed html and
    /// body backgrounds (the one-backdrop check), the focused element with its value (typing
    /// checks) and `<html>`'s `data-*` attributes (pages publish their own probes there, such as the
    /// diff page's highlight worker counters).
    public func debugState() async -> JSONValue {
        let script = """
        return JSON.stringify({
          page: document.documentElement.dataset.cmuxPage || null,
          hash: location.hash,
          lang: document.documentElement.lang,
          text: (document.body && document.body.innerText || '').slice(0, 400),
          controls: document.querySelectorAll('input,select,button,[role=switch],[role=radio],[role=option]').length,
          html: getComputedStyle(document.documentElement).backgroundColor,
          body: document.body ? getComputedStyle(document.body).backgroundColor : null,
          painted_ms: document.documentElement.dataset.cmuxPainted ? Number(document.documentElement.dataset.cmuxPainted) : null,
          device_pixel_ratio: window.devicePixelRatio,
          active: document.activeElement && document.activeElement !== document.body
            ? { tag: document.activeElement.tagName.toLowerCase(), value: 'value' in document.activeElement ? String(document.activeElement.value) : null }
            : null,
          data: Object.assign({}, document.documentElement.dataset)
        });
        """
        // Whether a first click in an inactive window reaches this page (the view's own answer).
        let firstMouse = JSONValue.bool(webViewIfLoaded?.acceptsFirstMouse(for: nil) ?? (descriptor.acceptsFirstMouse || engineOptions.acceptsFirstMouse))
        guard let text = await callPageFunction(script) as? String,
              case .object(var members)? = try? JSONValue.parse(Data(text.utf8)) else {
            return ["error": "page not loaded", "accepts_first_mouse": firstMouse]
        }
        members["accepts_first_mouse"] = firstMouse
        // Which engine shows the page, and why when it is WebKit (``PageEnginePolicy``).
        members["engine"] = .string(chromiumSession != nil ? "chromium" : "webkit")
        members["webkit_reason"] = chromiumSession != nil ? .null : engineDecision.webKitReason.map { .string($0.rawValue) } ?? .null
        if let pushes = chromiumSession?.bridge.pushes {
            members["pushes"] = ["scripts": .number(Double(pushes.scripts)), "batches": .number(Double(pushes.batches)),
                                 "bytes": .number(Double(pushes.bytes))]
        }
        return .object(members)
    }

    /// SCROLLBARS-THIN audit: the page's `data-scrollers` and every element that would show
    /// a scroller at rest under "Always" (its overflow is auto or scroll on an axis whose content is
    /// larger than its box), with the overflow in CSS pixels. An overflow of a few pixels is a
    /// layout bug that "Always" makes visible.
    public func debugScrollers() async -> JSONValue {
        let script = """
        const out = [];
        const name = (el) => {
          let s = el.tagName.toLowerCase();
          if (el.id) s += '#' + el.id;
          const cls = typeof el.className === 'string' ? el.className.trim().split(/\\s+/).slice(0, 3).join('.') : '';
          if (cls) s += '.' + cls;
          return s;
        };
        const path = (el) => {
          const parts = [];
          for (let e = el; e && e.nodeType === 1 && parts.length < 4; e = e.parentElement) parts.unshift(name(e));
          return parts.join(' > ');
        };
        const scrolls = (v) => v === 'auto' || v === 'scroll' || v === 'overlay';
        const visit = (root) => {
          for (const el of root.querySelectorAll('*')) {
            if (el.shadowRoot) visit(el.shadowRoot);
            const cs = getComputedStyle(el);
            if (cs.display === 'none' || cs.visibility === 'hidden') continue;
            const isRoot = el === document.scrollingElement;
            const y = el.scrollHeight - el.clientHeight;
            const x = el.scrollWidth - el.clientWidth;
            const rootY = isRoot && cs.overflowY !== 'hidden' && getComputedStyle(document.body || el).overflowY !== 'hidden';
            const rootX = isRoot && cs.overflowX !== 'hidden' && getComputedStyle(document.body || el).overflowX !== 'hidden';
            if (y > 0 && (scrolls(cs.overflowY) || rootY)) out.push({ element: path(el), axis: 'y', overflow: y, box: el.clientHeight });
            if (x > 0 && (scrolls(cs.overflowX) || rootX)) out.push({ element: path(el), axis: 'x', overflow: x, box: el.clientWidth });
          }
        };
        visit(document);
        return JSON.stringify({ scrollers: document.documentElement.getAttribute('data-scrollers'), overflowing: out });
        """
        guard let text = await callPageFunction(script) as? String,
              let value = try? JSONValue.parse(Data(text.utf8)) else { return ["error": "page not loaded"] }
        return value
    }

    /// Clicks the first element that matches the CSS `selector` (live GUI proofs drive a page
    /// control with no pointer). Returns whether an element matched.
    /// Ends this page's WebContent process (WebKit's `_killWebContentProcess`), so a live check can
    /// prove what the host does when the page crashes. False when WebKit has no such call. DEBUG
    /// verb only.
    public func debugKillWebContent() -> Bool { killWebContentProcess() }

    /// Whether a real AppKit key or mouse event reached the page in the last second: the same
    /// `PageCallContext.userGesture` a page call gets. DEBUG verb only.
    public var debugHasRecentUserGesture: Bool { recentUserGestureEvent() != nil }

    /// Clicks the first element matching `selector` from page script (not a user gesture);
    /// `metaKey` makes it a Cmd-click (a markdown link follows on Cmd-click while editing).
    /// `contextMenu`: a right-click (`contextmenu` at the element's top-left inset) instead of a click.
    public func debugClick(_ selector: String, metaKey: Bool = false, contextMenu: Bool = false) async -> Bool {
        let script = """
        const el = document.querySelector(selector); if (!el) { return false; }
        if (contextMenu) {
          const r = el.getBoundingClientRect();
          el.dispatchEvent(new MouseEvent('contextmenu', { bubbles: true, cancelable: true, clientX: r.left + 4, clientY: r.top + 4, view: window }));
          return true;
        }
        if (!metaKey) { el.click(); return true; }
        for (const type of ['mousedown', 'mouseup', 'click']) {
          el.dispatchEvent(new MouseEvent(type, { bubbles: true, cancelable: true, metaKey: true, view: window }));
        }
        return true;
        """
        let clicked = await callPageFunction(script, arguments: ["selector": selector, "metaKey": metaKey, "contextMenu": contextMenu])
        return clicked as? Bool == true
    }

    /// Moves the mouse onto the center of the first element matching `selector` (scrolled into
    /// view), so the page gets hover with no AppKit pointer: a capture slot's window never
    /// activates, and macOS sends an inactive window no mouse moves. Chromium gets a trusted
    /// DevTools `mouseMoved` (real `:hover`, `mouseenter`); WebKit gets page-script `mouseover`,
    /// `mouseenter` and `mousemove` (React's `onMouseEnter` listens to `mouseover`, so it runs, but
    /// `:hover` styles do not apply). Scrolling the element into view also scrolls its scrollers.
    /// `{hovered, native, x, y, width, height}` in CSS pixels; `{hovered: false}` when nothing matches or another
    /// element (an overlay, a clipping scroller) is at the element's center.
    public func debugHover(_ selector: String) async -> JSONValue {
        let script = """
        const el = document.querySelector(selector); if (!el) { return null; }
        el.scrollIntoView({ block: 'nearest', inline: 'nearest', behavior: 'instant' });
        const r = el.getBoundingClientRect();
        const x = r.left + r.width / 2, y = r.top + r.height / 2;
        const hit = el.contains(document.elementFromPoint(x, y));
        if (hit && !native) {
          for (const type of ['mouseover', 'mouseenter', 'mousemove']) {
            el.dispatchEvent(new MouseEvent(type, { bubbles: type !== 'mouseenter', clientX: x, clientY: y, view: window }));
          }
        }
        return JSON.stringify({ x, y, w: r.width, h: r.height, hit });
        """
        let page = chromiumSession?.page
        let native = page != nil
        guard let text = await callPageFunction(script, arguments: ["selector": selector, "native": native]) as? String,
              case .object(let point)? = try? JSONValue.parse(Data(text.utf8)),
              case .number(let x)? = point["x"], case .number(let y)? = point["y"] else { return ["hovered": false] }
        guard point["hit"] == true else { return ["hovered": false, "error": "another element is at its center"] }
        if let page {
            // DevTools input is in the viewport's CSS pixels, as `getBoundingClientRect` gives them:
            // Chromium scales it by the browser zoom, the embedding frame's CSS zoom and the pinch
            // scale itself (`InputHandler::ScaleFactor`). scripts/cmux-next/page-hover-zoom-live.py checks it at
            // UI scales 0.85 to 1.5.
            guard (try? await page.devTools("Input.dispatchMouseEvent", params: [
                "type": "mouseMoved", "x": x, "y": y, "button": "none", "buttons": 0, "modifiers": 0,
            ])) != nil else { return ["hovered": false, "error": "mouse move failed"] }
            // Only a hover the page now reports counts, so a move that missed never reads as one.
            let check = "const el = document.querySelector(selector); return !!el && el.matches(':hover');"
            guard await callPageFunction(check, arguments: ["selector": selector]) as? Bool == true else {
                return ["hovered": false, "error": "the element is not hovered after the move"]
            }
        }
        var hovered: [String: JSONValue] = ["hovered": true, "native": .bool(native), "x": .number(x), "y": .number(y)]
        // The element's size, for a caller checking the point against it; it never decides the hover.
        if case .number(let width)? = point["w"], case .number(let height)? = point["h"] {
            hovered["width"] = .number(width)
            hovered["height"] = .number(height)
        }
        return .object(hovered)
    }

    /// Scrolls the first drawn element matching `selector` (a layout box, and neither it nor an
    /// ancestor hidden or fully transparent: a match under `display: none` is skipped) into view at
    /// `block` (`start`, `center`, `end` or `nearest`), at once (`behavior: instant`), scrolling every scroller that holds it, so a capture can show
    /// content below the fold (Settings > Accounts' lower cards) with no wheel or key event, which a
    /// capture slot's never-active window does not get. `{scrolled: true, top, height, viewport}` in
    /// CSS pixels when the element's box is in the viewport after the scroll (`top` is its top in the
    /// viewport); else `{scrolled: false, reason}`: `no match`, `not rendered` (every match has no
    /// box), or `not in view` (a clipping scroller or overlay kept it out).
    public func debugScroll(_ selector: String, block: String = "start") async -> JSONValue {
        let script = """
        const all = [...document.querySelectorAll(selector)];
        if (!all.length) { return JSON.stringify({ reason: 'no match' }); }
        // Drawn: a layout box, and neither it nor an ancestor hidden or fully transparent.
        const drawn = (e) => {
          if (!e.getClientRects().length) { return false; }
          for (let a = e; a && a.nodeType === 1; a = a.parentElement) {
            const cs = getComputedStyle(a);
            if (cs.visibility === 'hidden' || Number(cs.opacity) === 0) { return false; }
          }
          return true;
        };
        const el = all.find(drawn);
        if (!el) { return JSON.stringify({ reason: 'not rendered' }); }
        el.scrollIntoView({ block, inline: 'nearest', behavior: 'instant' });
        const r = el.getBoundingClientRect();
        // The part of its box that shows: inside the viewport and every clipping ancestor (a nested
        // scroller). Its middle, or its content's middle, must hit the element, so a sheet over all
        // of it fails; a sticky header over its top edge does not. (An overlay with pointer-events:
        // none is not seen.)
        let top = Math.max(r.top, 0), bottom = Math.min(r.bottom, window.innerHeight);
        let left = Math.max(r.left, 0), right = Math.min(r.right, window.innerWidth);
        for (let a = el.parentElement; a && a !== document.documentElement; a = a.parentElement) {
          const cs = getComputedStyle(a);
          const clipsX = cs.overflowX !== 'visible', clipsY = cs.overflowY !== 'visible';
          if (!clipsX && !clipsY) { continue; }
          const c = a.getBoundingClientRect();
          if (clipsY) { top = Math.max(top, c.top); bottom = Math.min(bottom, c.bottom); }
          if (clipsX) { left = Math.max(left, c.left); right = Math.min(right, c.right); }
        }
        // Its own content counts too: a short heading keeps room after its word, where a hover pill
        // (a chat table's Open and Copy) can sit over the box's middle while the word shows.
        const hits = (x, y) => x >= left && x < right && y >= top && y < bottom && el.contains(document.elementFromPoint(x, y));
        const content = document.createRange();
        content.selectNodeContents(el);
        const words = content.getBoundingClientRect();
        const shown = bottom > top && right > left
          && (hits((left + right) / 2, (top + bottom) / 2)
            || (words.width > 0 && hits(words.left + words.width / 2, words.top + words.height / 2)));
        if (!shown) { return JSON.stringify({ reason: 'not in view' }); }
        return JSON.stringify({ top: r.top, height: r.height, viewport: window.innerHeight });
        """
        guard let text = await callPageFunction(script, arguments: ["selector": selector, "block": block]) as? String,
              case .object(var members)? = try? JSONValue.parse(Data(text.utf8)) else {
            return ["scrolled": false, "reason": "page not loaded"]
        }
        guard members["reason"] == nil else {
            members["scrolled"] = false
            return .object(members)
        }
        members["scrolled"] = true
        return .object(members)
    }

    /// The zoom the page shows at in either engine (UI scale times the page's own zoom): page
    /// CSS pixels are view points divided by it.
    public var debugPageZoom: Double { pageZoom }

    /// A left click at `x`,`y` in CSS pixels. Chromium receives trusted DevTools
    /// input; WebKit receives native AppKit mouse events in its own view, including
    /// in a non-key capture window. No router gesture is granted directly.
    /// `beforeRelease` runs right before the release goes in (the instant the page's click fires: a bench's input time).
    public func debugPress(x: Double, y: Double, native: Bool = false, beforeRelease: (() -> Void)? = nil) async -> Bool {
        if native, let page = chromiumSession?.page {
            guard x.isFinite, y.isFinite else { return false }
            let zoom = max(pageZoom, 0.01)
            return page.debugPress(at: NSPoint(x: x * zoom, y: y * zoom))
        }
        guard x.isFinite, y.isFinite else { return false }
        guard let page = chromiumSession?.page else {
            guard let window = webView.window, !webView.isHiddenOrHasHiddenAncestor else { return false }
            let zoom = max(pageZoom, 0.01)
            let viewPoint = NSPoint(x: x * zoom, y: webView.isFlipped ? y * zoom : webView.bounds.height - y * zoom)
            guard webView.bounds.contains(viewPoint) else { return false }
            let point = webView.convert(viewPoint, to: nil)
            let now = ProcessInfo.processInfo.systemUptime
            guard let down = NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: [], timestamp: now,
                                                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1),
                  let up = NSEvent.mouseEvent(with: .leftMouseUp, location: point, modifierFlags: [], timestamp: now + 0.001,
                                              windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 0) else { return false }
            // The view's ordinary overrides record input before WebKit handles it.
            // Direct native delivery is needed when a capture window never becomes key.
            SyntheticInput.click(webView, down: down, up: up)
            return true
        }
        for type in ["mousePressed", "mouseReleased"] {
            if type == "mouseReleased" { beforeRelease?() }
            guard (try? await page.devTools("Input.dispatchMouseEvent", params: [
                "type": type, "x": x, "y": y, "button": "left", "buttons": type == "mousePressed" ? 1 : 0,
                "clickCount": 1, "modifiers": 0,
            ])) != nil else { return false }
        }
        return true
    }

    /// Waits for one rendered DOM state, with no polling timer. Every observer and
    /// deadline is released on match, timeout, document exit or call cancellation.
    public func debugWait(selector: String, timeoutMilliseconds: Int) async -> JSONValue {
        let id = UUID().uuidString
        let timeout = min(max(timeoutMilliseconds, 1), 90_000)
        let script = """
        const waits = window.__cmuxDebugDOMWaits ??= new Map();
        return await new Promise((resolve) => {
          let observer, timer, finished = false;
          const finish = (value) => {
            if (finished) return;
            finished = true;
            observer?.disconnect(); clearTimeout(timer);
            window.removeEventListener('pagehide', leave);
            waits.delete(id);
            resolve(JSON.stringify(value));
          };
          const leave = () => finish({matched:false, error:'page left'});
          const check = () => {
            try {
              const element = [...document.querySelectorAll(selector)].find(element => {
                if (!element.getClientRects().length) return false;
                for (let parent = element; parent; parent = parent.parentElement) {
                  const style = getComputedStyle(parent);
                  if (style.visibility === 'hidden' || Number(style.opacity) === 0) return false;
                }
                return true;
              });
              if (element) finish({matched:true, text:(element.innerText || '').slice(0,400)});
            } catch (error) { finish({matched:false, error:String(error)}); }
          };
          waits.set(id, () => finish({matched:false, error:'cancelled'}));
          window.addEventListener('pagehide', leave, {once:true});
          observer = new MutationObserver(check);
          observer.observe(document.documentElement, {subtree:true, childList:true, attributes:true, characterData:true});
          timer = setTimeout(() => finish({matched:false, error:'timeout'}), timeout);
          check();
        });
        """
        return await withTaskCancellationHandler {
            guard !Task.isCancelled,
                  let text = await callPageFunction(script, arguments: ["id": id, "selector": selector, "timeout": timeout],
                                                    timeout: .milliseconds(timeout + 1_000)) as? String,
                  let result = try? JSONValue.parse(Data(text.utf8)) else {
                return ["matched": false, "error": "page wait cancelled or unavailable"]
            }
            return result
        } onCancel: { [weak self] in
            // task-owner: one cancellation cleanup message; no repeated work
            Task { @MainActor [weak self] in
                _ = await self?.callPageFunction("window.__cmuxDebugDOMWaits?.get(id)?.();", arguments: ["id": id])
            }
        }
    }

    /// The next file input this page opens in WebKit takes `files` instead of showing the panel.
    public func debugQueueFiles(_ files: [URL]) { fileChooser?.debugAnswer = files }

    /// Gives the file input `selector` matches on a Chromium page the files at `paths`, as a person's pick in
    /// Chromium's own open panel does (DevTools `DOM.setFileInputFiles`: the page gets `input` and `change`).
    /// Nil when it took them, else why not; a WebKit page answers its file input with ``PageOpenPanel``.
    public func debugSetFiles(selector: String, paths: [String]) async -> String? {
        guard let page = chromiumSession?.page else { return "the page does not show in Chromium" }
        guard let selectorJSON = String(data: (try? JSONSerialization.data(withJSONObject: selector, options: [.fragmentsAllowed])) ?? Data(), encoding: .utf8),
              let json = try? await page.devTools("Runtime.evaluate", params: ["expression": "document.querySelector(\(selectorJSON))"]),
              let object = ChromiumPageHostWire.object(json), let id = (object["result"] as? [String: Any])?["objectId"] as? String else {
            return "no element matches \(selector)"
        }
        return (try? await page.devTools("DOM.setFileInputFiles", params: ["files": paths, "objectId": id])) == nil ? "DevTools refused the files" : nil
    }

    /// A left-button drag on the page, in CSS pixels: press at `from`, `steps` moves to `to`, then the
    /// release unless `release` is false (a release the page never hears: let go over another
    /// window), then a move to each point of `after` with no button down. On Chromium every event is
    /// trusted DevTools input, each sent once Chromium answered the one before: the page's pointer
    /// handlers (capture, a reorder's drop) see a person's drag, and the release counts as the
    /// person's input as a real one does; a capture slot's window never activates, so no AppKit event
    /// reaches it. On WebKit the events go to the web view as AppKit mouse events. False when DevTools
    /// refuses an event, or the WebKit view is not shown.
    public func debugDrag(from: CGPoint, to: CGPoint, steps: Int = 16, release: Bool = true, after: [CGPoint] = []) async -> Bool {
        let count = max(1, steps)
        let path = (1...count).map { step in
            let t = Double(step) / Double(count)
            return CGPoint(x: from.x + (to.x - from.x) * t, y: from.y + (to.y - from.y) * t)
        }
        guard let page = chromiumSession?.page else {
            return webKitDebugDrag(from: from, path: path, release: release, after: after)
        }
        func send(_ type: String, _ point: CGPoint, buttons: Int) async -> Bool {
            (try? await page.devTools("Input.dispatchMouseEvent", params: [
                "type": type, "x": point.x, "y": point.y, "button": buttons == 0 && type == "mouseMoved" ? "none" : "left",
                "buttons": buttons, "clickCount": type == "mouseMoved" ? 0 : 1, "modifiers": 0,
            ])) != nil
        }
        guard await send("mousePressed", from, buttons: 1) else { return false }
        for point in path {
            guard await send("mouseMoved", point, buttons: 1) else { return false }
        }
        if release {
            // The host counts a real release on a Chromium page as the person's input
            // (`CEFLinkClickTracker`); DevTools input never passes AppKit, so the release is noted here,
            // and only the release: a drag's save then rests on the release alone.
            chromiumUserInput(at: ProcessInfo.processInfo.systemUptime)
            guard await send("mouseReleased", to, buttons: 0) else { return false }
        }
        for point in after {
            guard await send("mouseMoved", point, buttons: 0) else { return false }
        }
        return true
    }

    /// `debug.page {action: "drag"}`: `x1`,`y1` to `x2`,`y2` in CSS pixels over `steps` moves; `release: false` leaves the
    /// release unheard; `moves: [[x, y], ...]` moves with no button down once the drag ends (`after` is the control
    /// protocol's own parameter).
    public func debugDrag(_ params: [String: JSONValue]) async -> JSONValue {
        let numbers = ["x1", "y1", "x2", "y2"].compactMap { params[$0]?.doubleValue }
        guard numbers.count == 4 else { return ["error": "x1, y1, x2, y2 (CSS pixels) are required"] }
        let after = (params["moves"]?.arrayValue ?? []).compactMap { point -> CGPoint? in
            guard let xy = point.arrayValue, xy.count == 2, let x = xy[0].doubleValue, let y = xy[1].doubleValue else { return nil }
            return CGPoint(x: x, y: y)
        }
        let dragged = await debugDrag(from: CGPoint(x: numbers[0], y: numbers[1]), to: CGPoint(x: numbers[2], y: numbers[3]),
                                      steps: params["steps"]?.intValue ?? 16, release: params["release"]?.boolValue ?? true, after: after)
        return dragged ? ["dragged": .bool(true)] : ["error": "the drag did not reach the page: DevTools refused an event, or its WebKit view is not shown"]
    }

    /// ``debugDrag(from:to:steps:release:after:)`` on WebKit: AppKit mouse events straight to the web
    /// view, which takes them in a window that is not key (a no-activate run). WebKit reads the
    /// buttons from the hardware (`NSEvent.pressedMouseButtons`), so the page sees these moves with
    /// no button down, as a person's moves after a release; a window that is not key gets no
    /// `mouseMoved`, so the moves of `after` are dragged events after the release.
    private func webKitDebugDrag(from: CGPoint, path: [CGPoint], release: Bool, after: [CGPoint]) -> Bool {
        guard let window = webView.window, !webView.isHiddenOrHasHiddenAncestor else { return false }
        let zoom = max(pageZoom, 0.01)
        func event(_ type: NSEvent.EventType, _ point: CGPoint) -> NSEvent? {
            let viewPoint = NSPoint(x: point.x * zoom, y: webView.isFlipped ? point.y * zoom : webView.bounds.height - point.y * zoom)
            return NSEvent.mouseEvent(with: type, location: webView.convert(viewPoint, to: nil), modifierFlags: [],
                                      timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                                      eventNumber: 0, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1)
        }
        guard let down = event(.leftMouseDown, from) else { return false }
        webView.mouseDown(with: down)
        for point in path { if let drag = event(.leftMouseDragged, point) { webView.mouseDragged(with: drag) } }
        if release, let up = event(.leftMouseUp, path.last ?? from) { webView.mouseUp(with: up) }
        for point in after { if let move = event(.leftMouseDragged, point) { webView.mouseDragged(with: move) } }
        return true
    }

    /// A trusted Cmd-V on a Chromium page through DevTools, with Chromium's own Paste command: the
    /// page reads the system pasteboard as a person's Cmd-V does (Blink's paste, the browser's
    /// clipboard read), in a window that is never key. As a person's Cmd-V into a cmux page does,
    /// a picture the pasteboard holds as TIFF only first gets its PNG (``PastedImagePNGHold``):
    /// `png_ms` is how long that took. The host's paste record runs next (``chromiumPasted()``).
    /// Trusted DevTools key events into the page Chromium shows: each `Input.dispatchKeyEvent` call's parameters, in
    /// order. A page window that is not key takes no AppKit key, as it takes no AppKit click (``debugPress(x:y:native:beforeRelease:)``).
    /// - Parameter events: The calls' parameters (`DebugKeyDevToolsEvents` builds a key's).
    /// - Returns: false on WebKit, or when DevTools refused a call.
    public func debugDevToolsKeys(_ events: [[String: any Sendable]]) async -> Bool {
        guard let page = chromiumSession?.page else { return false }
        for params in events where (try? await page.devTools("Input.dispatchKeyEvent", params: params)) == nil { return false }
        return true
    }

    public func debugPaste() async -> JSONValue {
        guard let page = chromiumSession?.page else { return ["error": "not a Chromium page"] }
        chromiumUserInput(at: ProcessInfo.processInfo.systemUptime)
        let started = ProcessInfo.processInfo.systemUptime
        var result: [String: JSONValue] = [:]
        let added: Bool? = await withCheckedContinuation { done in
            if !PastedImagePNGHold().hold(resume: { done.resume(returning: $0) }) { done.resume(returning: nil) }
        }
        if let added {
            result["png_added"] = .bool(added)
            result["png_ms"] = .number(((ProcessInfo.processInfo.systemUptime - started) * 1000).rounded())
        }
        chromiumPasted()
        let key: [String: any Sendable] = ["key": "v", "code": "KeyV", "windowsVirtualKeyCode": 86,
                                           "nativeVirtualKeyCode": 9, "modifiers": 4]
        guard (try? await page.devTools("Input.dispatchKeyEvent", params: key.merging(["type": "rawKeyDown", "commands": ["paste"]]) { $1 })) != nil,
              (try? await page.devTools("Input.dispatchKeyEvent", params: key.merging(["type": "keyUp"]) { $1 })) != nil
        else { return ["error": "the paste did not reach the page"] }
        result["pasted"] = .bool(true)
        return .object(result)
    }

    /// Every element matching `selector` in document order: its `data-*` attributes, classes, first
    /// 120 characters of text (a list's order and row state as the page draws it), and its `role` and
    /// accessible `label` when it has them (PageDebugQuery).
    public func debugQuery(_ selector: String) async -> JSONValue {
        PageDebugQuery.answer(await callPageFunction(PageDebugQuery.script, arguments: ["selector": selector]))
    }

    /// Focuses the first element matching `selector` (or keeps the focused one) and inserts `text`
    /// there as typed input (`insertText`), so live proofs can edit a page whose host has no
    /// Accessibility grant for real keystrokes. DEBUG verb only.
    public func debugInsertText(_ text: String, selector: String?) async -> Bool {
        let script = """
        const el = selector ? document.querySelector(selector) : document.activeElement;
        if (!el) { return false; }
        el.focus();
        return document.execCommand('insertText', false, text);
        """
        let inserted = await callPageFunction(script, arguments: ["selector": selector ?? NSNull(), "text": text])
        return inserted as? Bool == true
    }

    /// debug.page `select` (`selector`?, `from`, `to`?) and `blur` (`selector`?, `clear`?): `debugSelect`
    /// and `debugBlur` with the call's parameters.
    public func debugEdit(_ params: [String: JSONValue]) async -> JSONValue {
        let selector = params["selector"]?.stringValue
        if params["action"]?.stringValue == "blur" {
            return ["blurred": .bool(await debugBlur(selector: selector, clear: params["clear"]?.boolValue == true))]
        }
        return await debugSelect(selector: selector, from: params["from"]?.intValue ?? 0, to: params["to"]?.intValue)
    }

    /// Focuses the first element matching `selector` (or the focused one) and selects characters
    /// `from` to `to` of its text (`from == to`: the caret there; `to` nil: the end): an input's or
    /// textarea's selection range, else a range over a contenteditable's text, so a capture shows a
    /// field's caret and selection. DEBUG verb only.
    public func debugSelect(selector: String?, from: Int, to: Int?) async -> JSONValue {
        let script = """
        const el = selector ? document.querySelector(selector) : document.activeElement;
        if (!el) { return JSON.stringify({ error: 'no element matches ' + selector }); }
        el.focus();
        if (typeof el.setSelectionRange === 'function') {
          const length = el.value.length;
          const end = to === null ? length : Math.min(to, length);
          el.setSelectionRange(Math.min(from, end), end);
          return JSON.stringify({ selected: el.value.slice(Math.min(from, end), end), length });
        }
        const walker = document.createTreeWalker(el, NodeFilter.SHOW_TEXT);
        const range = document.createRange();
        let seen = 0, start = null, last = null;
        for (let node = walker.nextNode(); node; node = walker.nextNode()) {
          last = node;
          if (start === null && from <= seen + node.data.length) { range.setStart(node, from - seen); start = node; }
          if (start !== null && to !== null && to <= seen + node.data.length) { range.setEnd(node, to - seen); break; }
          seen += node.data.length;
        }
        if (start === null) { range.selectNodeContents(el); range.collapse(false); }
        else if (to === null && last) { range.setEnd(last, last.data.length); }
        const selection = document.getSelection();
        selection.removeAllRanges();
        selection.addRange(range);
        return JSON.stringify({ selected: selection.toString() });
        """
        guard let text = await callPageFunction(script, arguments: ["selector": selector ?? NSNull(), "from": from, "to": to ?? NSNull()]) as? String,
              let reply = try? JSONValue.parse(Data(text.utf8)) else { return ["error": "page not loaded"] }
        return reply
    }

    /// Takes the keyboard focus from the first element matching `selector` (or the focused one), first
    /// deleting its text as typed input when `clear`. DEBUG verb only.
    public func debugBlur(selector: String?, clear: Bool = false) async -> Bool {
        let script = """
        const el = selector ? document.querySelector(selector) : document.activeElement;
        if (!el || typeof el.blur !== 'function') { return false; }
        if (clear) {
          el.focus();
          if (typeof el.select === 'function') { el.select(); } else { document.execCommand('selectAll'); }
          document.execCommand('delete');
        }
        el.blur();
        document.getSelection()?.removeAllRanges();
        return true;
        """
        return await callPageFunction(script, arguments: ["selector": selector ?? NSNull(), "clear": clear]) as? Bool == true
    }

    /// Writes the page as WebKit rendered it to `url` as PNG.
    public func debugSnapshot(to url: URL) async -> Bool {
        if let page = chromiumSession?.page {
            guard let json = try? await page.devTools("Page.captureScreenshot", params: ["format": "png"]),
                  let object = ChromiumPageHostWire.object(json), let base64 = object["data"] as? String,
                  let png = Data(base64Encoded: base64) else { return false }
            return await Task.detached(priority: .utility) { (try? png.blockingWrite(to: url)) != nil }.value
        }
        keepRenderingWhenCovered()
        let image: NSImage? = await withCheckedContinuation { continuation in
            webView.takeSnapshot(with: nil) { image, _ in continuation.resume(returning: image) }
        }
        guard let image, let tiff = image.tiffRepresentation, let bitmap = NSBitmapImageRep(data: tiff),
              let png = bitmap.representation(using: .png, properties: [:]) else { return false }
        return await Task.detached(priority: .utility) { (try? png.blockingWrite(to: url)) != nil }.value
    }

    /// Whether pages keep drawing in an occluded window: automation launches only
    /// (`CMUX_NEXT_NO_ACTIVATE=1` or `CMUX_NEXT_SOCKET_MODE=automation`).
    /// `CMUX_NEXT_PAGES_WEBKIT_OCCLUSION=1` keeps WebKit's own throttling in an automation launch,
    /// so a live check can prove the user path (a covered window that comes back redraws).
    nonisolated public static func rendersWhenCovered(_ environment: [String: String]) -> Bool {
        guard environment["CMUX_NEXT_PAGES_WEBKIT_OCCLUSION"] != "1" else { return false }
        // The one automation rule for every window surface (terminals, pages).
        return WindowDrawPolicy.isAutomationLaunch(environment)
    }

    /// `-[WKWebView _setWindowOcclusionDetectionEnabled:]`, when this WebKit has it, so a tagged
    /// build behind other windows still renders.
    func keepRenderingWhenCovered() {
        Self.keepRenderingWhenCovered(webView)
    }

    /// The same for a web view no `PageWebView` owns (the agent pane's own, cx-zjtn.6).
    public static func keepRenderingWhenCovered(_ webView: WKWebView) {
        let selector = NSSelectorFromString("_setWindowOcclusionDetectionEnabled:")
        guard let method = class_getInstanceMethod(WKWebView.self, selector) else { return }
        typealias SetEnabled = @convention(c) (AnyObject, Selector, Bool) -> Void
        unsafeBitCast(method_getImplementation(method), to: SetEnabled.self)(webView, selector, false)
    }
}
#endif
