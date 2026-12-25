import Foundation

/// Page scripts for `browser.page.wait` and element screenshots.
extension BrowserPageScripts {
    /// One wait condition, as the old `cmux browser wait` chose it: a
    /// selector wins, then `url_contains`, `text_contains`, `load_state`,
    /// `function`; with none, the document has finished loading.
    enum WaitCondition: Sendable, Equatable {
        case selector(String)
        case urlContains(String)
        case textContains(String)
        /// `interactive` also accepts `complete`.
        case loadState(String)
        /// A JavaScript expression; the wait ends when it is truthy.
        case function(String)

        /// The JavaScript expression that is truthy once the condition holds.
        var expression: String { BrowserPageWaitScript.expression(for: self) }

        /// Script state and `history.pushState` change without a DOM
        /// mutation or event, so these also recheck on a page timer.
        var rechecksOnTimer: Bool {
            switch self {
            case .function, .urlContains: true
            default: false
            }
        }
    }

    /// The body of an async function that resolves to `{met, error}`: `met`
    /// once `condition` holds, or false after `timeoutMs`. It rechecks on
    /// DOM mutations (including open shadow roots and same-origin iframes)
    /// and load/navigation events, and for script state and URLs on a 100 ms
    /// page timer (in the page; the app never wakes). An exception in the
    /// condition counts as not met (`error` keeps the last).
    static func waitScript(_ condition: WaitCondition, timeoutMs: Int) -> String {
        BrowserPageWaitScript.script(condition, timeoutMs: timeoutMs)
    }

    /// Scrolls the element into view unless it is fully visible, then
    /// returns its visible viewport rectangle and the viewport size (CSS px).
    static func elementClip(_ selector: String) -> String {
        wrap(find(selector) + """
        const vw = window.innerWidth, vh = window.innerHeight;
        if (!(vw > 0 && vh > 0)) { return { error: 'The page has no viewport' }; }
        const before = el.getBoundingClientRect();
        if (before.top < 0 || before.left < 0 || before.bottom > vh || before.right > vw) {
          el.scrollIntoView({ block: 'center', inline: 'center', behavior: 'instant' });
        }
        const r = el.getBoundingClientRect();
        const x = Math.max(0, r.left), y = Math.max(0, r.top);
        const width = Math.min(vw, r.right) - x, height = Math.min(vh, r.bottom) - y;
        if (!(width > 0 && height > 0)) { return { error: 'Element has no visible area: ' + raw }; }
        return { value: { x, y, width, height, viewport_width: vw, viewport_height: vh } };
        """)
    }
}

/// Builds the page wait condition and deep-DOM observer script for `browser.page.wait`.
private enum BrowserPageWaitScript {
    static func expression(for condition: BrowserPageScripts.WaitCondition) -> String {
        switch condition {
        case .selector(let selector):
            "(() => { \(BrowserPageScripts.deepQuery) const raw = \(BrowserPageScripts.literal(selector)); const ref = raw.replace(/^@/, ''); "
                + "return /^e\\d+$/.test(ref) ? cmuxDeep(document, '[data-cmux-ref=\"' + ref + '\"]', 0) : (document.querySelector(raw) || cmuxDeep(document, raw, 0)); })()"
        case .urlContains(let text):
            "String(location.href || '').includes(\(BrowserPageScripts.literal(text)))"
        case .textContains(let text):
            "(() => { const needle = \(BrowserPageScripts.literal(text)); "
                + "if ((document.body ? document.body.innerText : '').includes(needle)) return true; "
                + "const skip = /^(STYLE|SCRIPT|TEMPLATE|NOSCRIPT)$/; "
                + "const rootText = (r) => { if (r.body) return r.body.innerText || ''; let s = ''; "
                + "for (const c of r.childNodes) { if (c.nodeType === 3) s += c.nodeValue || ''; "
                + "else if (c.nodeType === 1 && !skip.test(c.tagName)) s += c.innerText || c.textContent || ''; } return s; }; "
                + "const cmuxDeepText = (r, d) => { if (d > 8 || !r) return false; "
                + "if (r !== document && rootText(r).includes(needle)) return true; "
                + "for (const n of r.querySelectorAll('*')) { "
                + "if (n.shadowRoot && cmuxDeepText(n.shadowRoot, d + 1)) return true; "
                + "if (n.tagName === 'IFRAME' || n.tagName === 'FRAME') { let doc = null; try { doc = n.contentDocument; } catch (_) {} if (doc && cmuxDeepText(doc, d + 1)) return true; } "
                + "} return false; }; return cmuxDeepText(document, 0); })()"
        case .loadState(let state) where state == "interactive":
            "(document.readyState === 'interactive' || document.readyState === 'complete')"
        case .loadState(let state):
            "document.readyState === \(BrowserPageScripts.literal(state))"
        case .function(let expression):
            "(() => { return (\n\(expression)\n); })()"
        }
    }

    static func script(_ condition: BrowserPageScripts.WaitCondition, timeoutMs: Int) -> String {
        """
        let lastError = null;
        const check = () => { try { return !!(\(condition.expression)); } catch (e) { lastError = String(e); return false; } };
        if (check()) { return { met: true, error: null }; }
        return await new Promise((resolve) => {
          const events = ['load', 'pageshow', 'hashchange', 'popstate'];
          let done = false;
          const observers = [];
          const observed = new WeakSet();
          const frames = [];
          let timer = null;
          let recheck = null;
          const finish = (met) => {
            if (done) { return; }
            done = true;
            for (const o of observers) { o.disconnect(); }
            for (const f of frames) { try { f.removeEventListener('load', onFrameLoad, true); } catch (_) {} }
            for (const name of events) { window.removeEventListener(name, onEvent, true); }
            document.removeEventListener('readystatechange', onEvent, true);
            clearTimeout(timer);
            clearInterval(recheck);
            resolve({ met, error: lastError });
          };
          const onEvent = () => { if (check()) { finish(true); } };
          const onFrameLoad = (e) => {
            if (done) { return; }
            let d = null;
            try { d = e.currentTarget && e.currentTarget.contentDocument; } catch (_) {}
            if (d) { observeTree(d, 0); }
            if (check()) { finish(true); }
          };
          const onMutate = (records) => {
            if (done) { return; }
            if (check()) { finish(true); return; }
            for (const rec of records) {
              for (const node of rec.addedNodes) {
                if (node && node.nodeType === 1) { observeSubtree(node, 0); }
              }
            }
          };
          const observeRoot = (root) => {
            if (!root || observed.has(root)) { return; }
            observed.add(root);
            try {
              const o = new MutationObserver(onMutate);
              o.observe(root, { childList: true, subtree: true, attributes: true, characterData: true });
              observers.push(o);
            } catch (_) {}
          };
          const observeElement = (n, depth) => {
            if (n.shadowRoot) { observeTree(n.shadowRoot, depth + 1); }
            if (n.tagName === 'IFRAME' || n.tagName === 'FRAME') {
              if (!observed.has(n)) {
                observed.add(n);
                try { n.addEventListener('load', onFrameLoad, true); frames.push(n); } catch (_) {}
              }
              let d = null;
              try { d = n.contentDocument; } catch (_) {}
              if (d) { observeTree(d, depth + 1); }
            }
          };
          const observeSubtree = (el, depth) => {
            if (depth > 8 || !el) { return; }
            observeElement(el, depth);
            let all = null;
            try { all = el.querySelectorAll('*'); } catch (_) {}
            if (!all) { return; }
            for (const n of all) { observeElement(n, depth); }
          };
          const observeTree = (root, depth) => {
            if (depth > 8 || !root) { return; }
            observeRoot(root);
            let all = null;
            try { all = root.querySelectorAll('*'); } catch (_) {}
            if (!all) { return; }
            for (const n of all) { observeElement(n, depth); }
          };
          observeTree(document, 0);
          for (const name of events) { window.addEventListener(name, onEvent, true); }
          document.addEventListener('readystatechange', onEvent, true);
          timer = setTimeout(() => finish(check()), \(max(0, timeoutMs)));
          \(condition.rechecksOnTimer ? "recheck = setInterval(onEvent, 100);" : "")
        });
        """
    }
}
