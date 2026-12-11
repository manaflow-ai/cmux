#if DEBUG || CMUX_BENCH_HOOKS
public import AppKit
import CmuxNextPages
public import WebKit

/// `debug.agent_pane click` and `hover` (DEBUG builds), on whichever host shows the chat: the
/// pane's own WebKit view, or the shared page host (`agent.pageHost`) in WebKit or Chromium. The
/// pane's own `webView` holds no document on the page host, so these read and press the page the
/// chat shows.
extension AgentPaneView {
    /// Finds the element, scrolls it into view and returns its center in CSS pixels.
    private static let locateScript = """
        // A control the last lookup revealed inline (below) goes back to its own style.
        window.__cmuxDebugReveal?.();
        const visible = (el) => { const r = el.getBoundingClientRect(); return r.width > 0 && r.height > 0; };
        let target = null;
        if (selector) {
            target = [...document.querySelectorAll(selector)].find(visible) ?? null;
        } else {
            const want = text.trim();
            let area = Infinity;
            for (const el of document.querySelectorAll('body *')) {
                if (!(el instanceof HTMLElement) || !visible(el)) continue;
                const label = (el.innerText || el.getAttribute('aria-label') || '').trim();
                if (label !== want) continue;
                const r = el.getBoundingClientRect();
                if (r.width * r.height < area) { area = r.width * r.height; target = el; }
            }
        }
        if (!target) return JSON.stringify({ error: 'no visible element matches' });
        // What the page sees of the click (`page_events` in the result).
        // `__cmuxDebugClickButtons`: each pointer and mouse event's `buttons` (`pointerdown:1`), as the page read them.
        const seen = [], buttons = [];
        window.__cmuxDebugClick = seen;
        window.__cmuxDebugClickButtons = buttons;
        for (const type of ['pointerdown', 'mousedown', 'pointerup', 'mouseup', 'click']) {
            window.addEventListener(type, function note(e) {
                if (window.__cmuxDebugClick !== seen) return window.removeEventListener(type, note, true);
                if (type !== 'click') buttons.push(type + ':' + e.buttons);
                if (type !== 'pointerup') seen.push(type + (e.isTrusted ? '' : '?'));
            }, true);
        }
        target.scrollIntoView({ block: 'nearest', inline: 'nearest' });
        // A control shown only while its block is hovered (a reply table's Open and Copy) takes no
        // pointer until then, and a capture slot's window is never key, so WebKit gives the page no
        // hover there: the native click would fall through to what lies under it. Focusing it first
        // reveals it the way a keyboard user's Tab does (`:focus-within`), so the click lands on it.
        // WebKit matches `:focus-within` only in a focused, active frame, which a capture slot's never-key
        // window is not: there the control still takes no pointer, so it takes it inline until the next
        // click or lookup.
        let focused = false;
        if (getComputedStyle(target).pointerEvents === 'none') {
            const control = target.closest('button, a[href], input, select, textarea, [tabindex]');
            if (control instanceof HTMLElement) {
                control.focus({ preventScroll: true });
                focused = document.activeElement === control;
                if (getComputedStyle(control).pointerEvents === 'none') {
                    const value = control.style.getPropertyValue('pointer-events');
                    const priority = control.style.getPropertyPriority('pointer-events');
                    control.style.setProperty('pointer-events', 'auto', 'important');
                    const restore = () => {
                        if (window.__cmuxDebugReveal !== restore) return;
                        window.__cmuxDebugReveal = null;
                        if (value) control.style.setProperty('pointer-events', value, priority);
                        else control.style.removeProperty('pointer-events');
                    };
                    window.__cmuxDebugReveal = restore;
                    window.addEventListener('click', restore, { capture: true, once: true });
                }
            }
        }
        const r = target.getBoundingClientRect();
        return JSON.stringify({ x: r.left + r.width / 2, y: r.top + r.height / 2, tag: target.tagName.toLowerCase(), focused });
        """

    /// The element of the chat's page matching `selector` (CSS), or by `text` (its visible text or
    /// accessible name; the smallest element that matches): `{x, y, tag}` in CSS pixels, or `{error}`.
    public func debugLocate(selector: String, text: String) async -> [String: Any] {
        do {
            let result = try await callPageScript(Self.locateScript, arguments: ["selector": selector, "text": text])
            guard let json = result as? String,
                  let object = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any] else {
                return ["error": "the page returned no JSON"]
            }
            return object
        } catch {
            return ["error": String(describing: error)]
        }
    }

    /// Whether the chat shows in Chromium (its clicks go through DevTools, ``debugPress(x:y:)``).
    public var debugShowsChromium: Bool { page?.showsChromium == true }
    /// Whether this pane has the native keyboard: its window is key with the first responder in this pane, or a chat
    /// shown in Chromium has the keys (its own key child window).
    public var debugHoldsKeyboard: Bool {
        if chromiumPage?.hasKeys == true { return true }
        return window?.isKeyWindow == true && (window?.firstResponder as? NSView)?.isDescendant(of: self) == true
    }

    /// Whether the chat is to show in Chromium but Chromium has not attached yet: the page shows
    /// nothing until it does, or until it falls back to WebKit.
    public var debugChromiumStarting: Bool { pageDrawsOverCovers && !debugShowsChromium }

    /// Whether the document has painted, independently of the loading cover's give-up deadline.
    public var debugPageHasPainted: Bool { model.hasPainted && (page?.hasPainted ?? true) }

    /// Whether the page's own pixels are on screen: it painted, it is in a window, no view over it keeps it hidden or
    /// clear (the loading state, a move cover), and a Chromium page lies in its window's content (not held away until
    /// it drew there). A Chromium page's own alpha does not hide its window (``PageWebView/setChromiumVisibility(_:)``).
    public var debugPageOnScreen: Bool {
        guard debugPageHasPainted, let content = window?.contentView, !pageContent.isHiddenOrHasHiddenAncestor,
              !sequence(first: pageContent, next: \.superview).dropFirst(pageDrawsOverCovers ? 1 : 0).contains(where: { $0.alphaValue < 0.01 })
        else { return false }
        return !pageDrawsOverCovers || debugShowsChromium && pageContent.convert(pageContent.bounds, to: nil).intersects(content.convert(content.bounds, to: nil))
    }

    /// Whether the chat's Chromium page is one a window snapshot draws: in this window, not parked,
    /// hidden or under a clear (alpha 0) ancestor, and with a size.
    public var debugChromiumPageShown: Bool {
        guard let page, let window = page.window else { return false }
        return PageRegistry.shownChromiumPages(in: window).contains { $0.page === page }
    }

    /// The paint and engine state a scene capture must wait for before drawing the agent pane.
    public var debugCaptureState: AgentPaneCaptureState {
        let attached = page.map { $0.window != nil } ?? (webKitViewIfLoaded?.window != nil)
        let loading = webKitViewIfLoaded?.isLoading ?? false
        return AgentPaneCaptureState(attached: attached, loading: loading,
                                     chromium: debugShowsChromium, chromiumStarting: debugChromiumStarting,
                                     chromiumShown: debugChromiumPageShown, painted: debugPageHasPainted)
    }

    /// The zoom the chat shows at: view points per page CSS pixel.
    public var debugPageZoom: Double {
        guard let page else { return webView.pageZoom * webView.magnification }
        return page.showsChromium || page.webKitViewIfLoaded == nil
            ? page.debugPageZoom
            : (page.webKitViewIfLoaded.map { $0.pageZoom * $0.magnification } ?? page.debugPageZoom)
    }

    /// The WebKit view that shows the chat (the page host's or the pane's own), which AppKit
    /// clicks go to; nil when the chat shows in Chromium.
    public var debugPageWebView: WKWebView? {
        guard let page else { return webView }
        return page.showsChromium ? nil : page.webKitViewIfLoaded
    }

    /// A trusted DevTools left click at `x`,`y` (CSS pixels) on a chat shown in Chromium; false
    /// otherwise (``PageWebView/debugPress(x:y:)``).
    public func debugPress(x: Double, y: Double, beforeRelease: (() -> Void)? = nil) async -> Bool {
        await page?.debugPress(x: x, y: y, beforeRelease: beforeRelease) ?? false
    }

    /// Trusted DevTools key events into the chat shown in Chromium (``PageWebView/debugDevToolsKeys(_:)``); false otherwise.
    /// - Parameter events: Each `Input.dispatchKeyEvent` call's parameters, in order.
    public func debugDevToolsKeys(_ events: [[String: any Sendable]]) async -> Bool {
        await page?.debugDevToolsKeys(events) ?? false
    }

    /// The chat's file input `selector` takes the files at `paths`, as a pick in Chromium's open panel
    /// (``PageWebView/debugSetFiles(selector:paths:)``); nil when it did, else why not. On WebKit the next
    /// file input the page opens (a click on + then Attach files) takes them instead of the panel.
    /// The pick is the person's, as one in the open panel is (the pane's `onFilesChosen`): its
    /// gesture, which `chat.upload.begin` spends, and where the files are, so a chat on this Mac
    /// links them in place. Neither scripted path passes the panel, so without this every
    /// scripted pick's upload was refused for want of a gesture.
    public func debugSetFiles(selector: String, paths: [String]) async -> String? {
        let files = paths.map { URL(fileURLWithPath: $0) }
        model.transport.gestures.record()
        model.droppedPaths.stash(files, kind: .choose)
        model.droppedPaths.stashSource(files, items: files.count, claimed: nil, kind: .choose)
        if let page, page.showsChromium { return await page.debugSetFiles(selector: selector, paths: paths) }
        fileChooser?.debugAnswer = files
        page?.debugQueueFiles(files)
        return nil
    }

    /// The screen point of `x`,`y` (CSS pixels) on the chat's Chromium page, nil on WebKit. Chromium draws the
    /// page in its own child window over ``chromiumPage``'s container view (which stays in the pane's window):
    /// `debug.agent_pane click` turns the point into that window's mouse down for ``judge(_:eventWindow:)``,
    /// the host's half of a person's click there. The DevTools press (``debugPress(x:y:)``) is the page's half
    /// and is never seen by the gesture monitor, so without it a click on a Chromium chat records no gesture and
    /// the answer it picks is refused (`transport.gesture_required`).
    public func debugChromiumScreenPoint(x: Double, y: Double) -> NSPoint? {
        guard let content = chromiumPage?.contentView, let window = content.window else { return nil }
        let zoom = max(debugPageZoom, 0.01)
        let local = NSPoint(x: x * zoom, y: content.isFlipped ? y * zoom : content.bounds.height - y * zoom)
        return window.convertPoint(toScreen: content.convert(local, to: nil))
    }

    /// The host's half of a person's click at `x`,`y` (CSS pixels) on the chat's Chromium page: a native mouse down in the
    /// visible page window under the point that ``chromiumAgentPane(under:in:)`` names this chat's (else `fallback`),
    /// judged as the gesture monitor judges a real one (``judge(_:eventWindow:)``). The topmost page window at the pane's
    /// center may be another page there (a parked or outgoing one), whose press the monitor ignores, and a link click then
    /// had no gesture to open with. Nil when the press left its gesture, else why not.
    public func debugJudgeChromiumPress(x: Double, y: Double, fallback: () -> NSWindow?) -> String? {
        guard let window, let screen = debugChromiumScreenPoint(x: x, y: y) else { return "no Chromium page point" }
        // In-tree or layer hosted (the default since fork API 39): the page draws in this pane's own window and no
        // page window lies over it, so a person's click on it is an event of this window, which ``judge(_:eventWindow:)``
        // takes in its in-window branch (the same `drawsInOwnWindow` test picks the shown view there).
        if page?.drawsInOwnWindow == false, chromiumPage?.contentView.window === window {
            return debugJudgedPress(at: screen, in: window) ? nil : "not judged in the chat's own window (in-tree page)"
        }
        let own = (window.childWindows ?? []).last { $0.isVisible && $0.frame.contains(screen) && Self.chromiumAgentPane(under: $0, in: window) === self }
        guard let page = own ?? fallback() else { return "no page window" }
        if debugJudgedPress(at: screen, in: page) { return nil }
        return own == nil ? "not judged: no page window under the point is this chat's" : "not judged by the chat's page window"
    }

    /// A native mouse down at `screen` in `eventWindow`, judged as the gesture monitor judges a real one: whether it left
    /// this press's gesture (not an older one).
    private func debugJudgedPress(at screen: NSPoint, in eventWindow: NSWindow) -> Bool {
        guard let down = NSEvent.mouseEvent(with: .leftMouseDown, location: eventWindow.convertPoint(fromScreen: screen), modifierFlags: [],
                                            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: eventWindow.windowNumber,
                                            context: nil, eventNumber: 0, clickCount: 1, pressure: 1) else { return false }
        judge(down, eventWindow: eventWindow)
        return model.transport.gestures.debugState.ageSeconds.map { $0 < 1 } == true
    }
}
#endif
