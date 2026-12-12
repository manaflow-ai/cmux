import Foundation

/// Page scripts for browser snapshot and element actions. Each returns a
/// JSON-compatible object; element actions return `{error}` when the
/// selector or ref matches nothing. `snapshot` tags elements with
/// `data-cmux-ref="eN"` so later actions can address `eN` / `@eN`.
enum BrowserPageScripts {
    static func literal(_ text: String) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: [text], options: [.fragmentsAllowed])) ?? Data("[\"\"]".utf8)
        let array = String(decoding: data, as: UTF8.self)
        return String(array.dropFirst().dropLast())
    }

    /// Resolves `sel` (CSS selector, `eN`, or `@eN`) to an element as `el`:
    /// the document first, then inside open shadow roots and same-origin
    /// frames (browser use: an agent's selector reaches a web component or
    /// an embedded form as Playwright's does).
    static func find(_ selector: String) -> String {
        """
        const raw = \(literal(selector));
        const ref = raw.replace(/^@/, '');
        \(deepQuery)
        \(locators)
        const el = cmuxResolve(raw, ref);
        if (!el) { return { error: 'Element not found: ' + raw + '. A selector is CSS, text=Label, role=button[name="Save"], or an eN ref from `cmux browser TAB snapshot` (a ref follows its element across DOM changes, then re-resolves by role and name).' }; }
        \(measure)
        """
    }

    /// Playwright-style locators beside CSS: `text=Label` (substring, case-insensitive; `text="Label"` exact),
    /// `role=button[name="Save"]` (name substring; `name="Save" exact` for the whole name), and an `eN` ref that,
    /// once its element left the DOM, re-resolves from the role and name the snapshot recorded
    /// (`window.__cmuxRefInfo`). A visible match wins; for text, the deepest element wins.
    static let locators = #"""
        const cmuxAll = (root, out, depth) => { if (depth > 8) return out; for (const n of root.querySelectorAll('*')) { out.push(n);
          if (n.shadowRoot) cmuxAll(n.shadowRoot, out, depth + 1);
          if (n.tagName === 'IFRAME' || n.tagName === 'FRAME') { let d = null; try { d = n.contentDocument; } catch (_) {} if (d) cmuxAll(d, out, depth + 1); } } return out; };
        const cmuxSq = (s) => String(s == null ? '' : s).replace(/\s+/g, ' ').trim();
        const cmuxShown = (e) => { try { const r = e.getBoundingClientRect(); if (!r.width && !r.height) return false; const s = e.ownerDocument.defaultView.getComputedStyle(e); return s.visibility !== 'hidden' && s.display !== 'none'; } catch (_) { return false; } };
        const cmuxPick = (list) => list.find(cmuxShown) || list[0] || null;
        const cmuxHas = (hay, needle, exact) => exact ? hay === needle : hay.toLowerCase().includes(needle.toLowerCase());
        const cmuxRoleOf = (e) => { const r = e.getAttribute('role'); if (r) return r.split(/\s+/)[0]; const t = e.tagName;
          if (t === 'INPUT') { const ty = (e.type || 'text').toLowerCase(); return ty === 'checkbox' ? 'checkbox' : ty === 'radio' ? 'radio' : (ty === 'button' || ty === 'submit' || ty === 'reset' || ty === 'image') ? 'button' : ty === 'search' ? 'searchbox' : ty === 'range' ? 'slider' : ty === 'number' ? 'spinbutton' : 'textbox'; }
          return ({ A: 'link', BUTTON: 'button', TEXTAREA: 'textbox', SELECT: 'combobox', IMG: 'img', SUMMARY: 'button', OPTION: 'option', H1: 'heading', H2: 'heading', H3: 'heading', H4: 'heading', H5: 'heading', H6: 'heading', LI: 'listitem' })[t] || (e.isContentEditable ? 'textbox' : ''); };
        const cmuxNameOf = (e) => { const lb = e.getAttribute('aria-labelledby'); if (lb) { const s = lb.split(/\s+/).map((id) => { const n = e.ownerDocument.getElementById(id); return n ? n.textContent : ''; }).join(' '); if (cmuxSq(s)) return cmuxSq(s); }
          const al = cmuxSq(e.getAttribute('aria-label')); if (al) return al;
          if (e.labels && e.labels.length) { const s = cmuxSq(Array.from(e.labels).map((l) => l.textContent).join(' ')); if (s) return s; }
          if (e.tagName === 'INPUT' && /^(button|submit|reset)$/i.test(e.type)) return cmuxSq(e.value);
          if (e.tagName === 'IMG') return cmuxSq(e.getAttribute('alt'));
          const tx = cmuxSq(e.textContent); if (tx && tx.length <= 200) return tx;
          return cmuxSq(e.getAttribute('title') || e.getAttribute('placeholder')); };
        const cmuxByText = (arg) => { const q = /^"([\s\S]*)"$/.exec(arg) || /^'([\s\S]*)'$/.exec(arg); const needle = cmuxSq(q ? q[1] : arg); if (!needle) return null;
          const hits = cmuxAll(document, [], 0).filter((e) => !/^(SCRIPT|STYLE|NOSCRIPT|TEMPLATE|HEAD|META|LINK|TITLE)$/.test(e.tagName) && cmuxHas(cmuxSq(e.textContent), needle, !!q));
          return cmuxPick(hits.filter((e) => !hits.some((o) => o !== e && e.contains(o)))); };
        const cmuxByRoleName = (role, name, exact) => cmuxPick(cmuxAll(document, [], 0).filter((e) => cmuxRoleOf(e) === role && (!name || cmuxHas(cmuxNameOf(e), name, exact))));
        const cmuxByRole = (arg) => { const m = /^([A-Za-z-]+)(?:\[name=(?:"((?:[^"\\]|\\.)*)"|'([^']*)'|([^\]\s]*))\s*(exact)?\])?$/.exec(cmuxSq(arg)); if (!m) return null;
          const name = m[2] != null ? m[2].replace(/\\(.)/g, '$1') : (m[3] != null ? m[3] : (m[4] || '')); return cmuxByRoleName(m[1].toLowerCase(), cmuxSq(name), !!m[5]); };
        const cmuxResolve = (raw, ref) => {
          if (/^e\d+$/.test(ref)) { const hit = cmuxDeep(document, '[data-cmux-ref="' + ref + '"]', 0); if (hit) return hit;
            const info = (window.__cmuxRefInfo || {})[ref]; if (!info || !info.role || !info.name) return null;
            const same = cmuxAll(document, [], 0).filter((e) => cmuxRoleOf(e) === info.role && cmuxNameOf(e) === info.name); return same.length === 1 ? same[0] : null; }
          let m;
          if ((m = /^text=([\s\S]*)$/.exec(raw))) return cmuxByText(m[1]);
          if ((m = /^role=([\s\S]*)$/.exec(raw))) return cmuxByRole(m[1]);
          return document.querySelector(raw) || cmuxDeep(document, raw, 0); };
        """#

    /// `cmuxDeep(root, sel, depth)`: the first match in `root`, then in open
    /// shadow roots and same-origin frames below it. A snapshot ref inside a
    /// web component or an embedded frame resolves the same way.
    static let deepQuery = """
        const cmuxDeep = (root, sel, depth) => { if (depth > 8) return null; let hit = null; try { hit = root.querySelector(sel); } catch (_) { return null; } if (hit) return hit; \
        for (const n of root.querySelectorAll('*')) { if (n.shadowRoot) { const h = cmuxDeep(n.shadowRoot, sel, depth + 1); if (h) return h; } \
        if (n.tagName === 'IFRAME' || n.tagName === 'FRAME') { let d = null; try { d = n.contentDocument; } catch (_) {} if (d) { const h = cmuxDeep(d, sel, depth + 1); if (h) return h; } } } return null; };
        """

    /// `cmuxAt(el)`: an element's rect in viewport CSS px and whether it
    /// hides its text, for the agent cursor (`BrowserPageAgentInput`).
    static let measure = """
        const cmuxAt = (e) => { try { const r0 = e.getBoundingClientRect(); let ox = 0, oy = 0; \
        try { let w = e.ownerDocument.defaultView; while (w && w !== window && w.frameElement) { const f = w.frameElement; const fr = f.getBoundingClientRect(); ox += fr.left + f.clientLeft; oy += fr.top + f.clientTop; w = w.parent; } } catch (_) {} \
        const r = { left: r0.left + ox, top: r0.top + oy, width: r0.width, height: r0.height }; const auto = String((e.getAttribute && e.getAttribute('autocomplete')) || '').toLowerCase(); \
        let css = 'none'; try { css = getComputedStyle(e).webkitTextSecurity || 'none'; } catch (_) {} \
        return { x: r.left, y: r.top, w: r.width, h: r.height, secret: String(e.type || '').toLowerCase() === 'password' || /password|one-time-code|cc-number|cc-csc/.test(auto) || css !== 'none' }; } catch (_) { return null; } };
        """

    static func wrap(_ body: String) -> String { "(() => {\n\(body)\n})()" }

    /// Evaluates `script` as an expression and returns a JSON-safe copy
    /// (`toJSON()` when present, else a structured clone through JSON). An
    /// exception it throws comes back as `{thrownKey: message}`, so only a
    /// wrapper that failed to parse throws.
    static func jsonSafe(_ script: String) -> String {
        "(() => { try { const v = (\n\(script)\n); if (v === undefined || v === null || typeof v !== 'object') return v; "
            + "if (typeof v.toJSON === 'function') return v.toJSON(); try { return JSON.parse(JSON.stringify(v)); } catch (e) { return String(v); } } "
            + "catch (e) { let m; try { m = String(e); } catch (_) { m = 'Uncaught exception'; } return { \(thrownKey): m }; } })()"
    }

    /// The key `jsonSafe` reports a thrown exception under.
    static let thrownKey = "__cmuxEvalError"

    static func click(_ selector: String, _ text: String?) -> String {
        // Press, focus, release, click: a widget that opens on mousedown or closes on blur sees the order a
        // person's click makes, and the focus stays on the clicked field for the `type` that follows.
        wrap(inputHelpers + find(selector) + """
        el.scrollIntoView({ block: 'center' }); const at = cmuxAt(el); const c = center(el);
        pointer(el, 'pointerdown', c, 1); mouse(el, 'mousedown', c, 1, 1);
        try { (el.closest('input,textarea,select,button,a,[tabindex],[contenteditable]') || el).focus({ preventScroll: true }); } catch (_) {}
        pointer(el, 'pointerup', c, 0); mouse(el, 'mouseup', c, 0, 1);
        el.click(); return { value: true, at };
        """)
    }

    static func focus(_ selector: String, _ text: String?) -> String {
        wrap(find(selector) + "el.focus(); return { value: true, at: cmuxAt(el) };")
    }

    static func fill(_ selector: String, _ text: String?) -> String {
        setValue(selector, text ?? "", append: false)
    }

    static func type(_ selector: String, _ text: String?) -> String {
        setValue(selector, text ?? "", append: true)
    }

    static func setValue(_ selector: String, _ text: String, append: Bool) -> String {
        wrap(find(selector) + """
        el.focus();
        const next = \(append ? "(el.isContentEditable ? (el.textContent || '') : (el.value || '')) + " : "")\(literal(text));
        const W = (el.ownerDocument && el.ownerDocument.defaultView) || window;
        const proto = el instanceof W.HTMLTextAreaElement ? W.HTMLTextAreaElement.prototype : W.HTMLInputElement.prototype;
        const setter = Object.getOwnPropertyDescriptor(proto, 'value');
        if (setter && setter.set && (el instanceof W.HTMLInputElement || el instanceof W.HTMLTextAreaElement)) { setter.set.call(el, next); }
        else if (el.isContentEditable) { el.textContent = next; } else { el.value = next; }
        el.dispatchEvent(new Event('input', { bubbles: true }));
        el.dispatchEvent(new Event('change', { bubbles: true }));
        return { value: true, at: cmuxAt(el) };
        """)
    }

    /// Focuses the element and puts the caret at its end; answers its rect. What a keyed `type` starts from.
    static func focusForTyping(_ selector: String) -> String {
        wrap(find(selector) + editableCheck + """
        const editable = cmuxEditable;
        let target = el;
        if (!editable(target)) { const inner = cmuxAll(target.shadowRoot || target, [], 0).find(editable); if (inner) target = inner; }
        if (!editable(target)) { return { error: 'Element takes no text: ' + raw + ' (it is not an input, textarea or editable area; click it, snapshot, and type into the field that opens)', code: 'not_editable' }; }
        target.scrollIntoView({ block: 'nearest', inline: 'nearest' }); const at = cmuxAt(target);
        try { target.focus({ preventScroll: true }); } catch (_) { target.focus(); }
        let act = target.ownerDocument.activeElement; while (act && act.shadowRoot && act.shadowRoot.activeElement) act = act.shadowRoot.activeElement;
        if (act !== target && !target.contains(act)) { return { error: 'The element did not take focus: ' + raw, code: 'not_editable' }; }
        try { if (typeof target.setSelectionRange === 'function' && target.type !== 'number' && target.type !== 'email') { const n = (target.value || '').length; target.setSelectionRange(n, n); }
          else if (target.isContentEditable) { const d = target.ownerDocument, sel = d.defaultView.getSelection(), r = d.createRange(); r.selectNodeContents(target); r.collapse(false); sel.removeAllRanges(); sel.addRange(r); } } catch (_) {}
        return { value: true, at };
        """)
    }

    /// The page-event fallback of a keyed `type` (a tab with no window, so no native input): per character
    /// keydown, keypress, beforeinput, the edit, input, keyup on the focused element.
    static func typeEvents(_ text: String) -> String {
        wrap("""
        let el = document.activeElement; while (el && el.shadowRoot && el.shadowRoot.activeElement) el = el.shadowRoot.activeElement;
        while (el && el.tagName === 'IFRAME') { let d = null; try { d = el.contentDocument; } catch (_) {} if (!d || !d.activeElement) break; el = d.activeElement; }
        if (!el || el === document.body) { return { error: 'No focused element to type into', code: 'not_editable' }; }
        const W = (el.ownerDocument && el.ownerDocument.defaultView) || window;
        const proto = el instanceof W.HTMLTextAreaElement ? W.HTMLTextAreaElement.prototype : W.HTMLInputElement.prototype;
        const setter = Object.getOwnPropertyDescriptor(proto, 'value');
        for (const ch of Array.from(\(literal(text)))) {
          const key = ch === '\\n' ? 'Enter' : ch;
          const init = { key, bubbles: true, cancelable: true, composed: true, view: W };
          if (!el.dispatchEvent(new KeyboardEvent('keydown', init))) { el.dispatchEvent(new KeyboardEvent('keyup', init)); continue; }
          el.dispatchEvent(new KeyboardEvent('keypress', init));
          if (ch !== '\\n') {
            if (!el.dispatchEvent(new InputEvent('beforeinput', { data: ch, inputType: 'insertText', bubbles: true, cancelable: true, composed: true }))) { el.dispatchEvent(new KeyboardEvent('keyup', init)); continue; }
            if (el.isContentEditable) { el.ownerDocument.execCommand('insertText', false, ch); }
            else if (setter && setter.set && (el instanceof W.HTMLInputElement || el instanceof W.HTMLTextAreaElement)) { setter.set.call(el, (el.value || '') + ch); }
            else { el.value = (el.value || '') + ch; }
            el.dispatchEvent(new InputEvent('input', { data: ch, inputType: 'insertText', bubbles: true, composed: true }));
          }
          el.dispatchEvent(new KeyboardEvent('keyup', init));
        }
        el.dispatchEvent(new Event('change', { bubbles: true }));
        return { value: true };
        """)
    }

    /// Marks a field filled with a stored key, so a page capture hides it.
    static func markSecret(_ selector: String) -> String {
        wrap(find(selector) + """
        el.setAttribute('data-cmux-secret', '1');
        const list = window.__cmuxSecretSel = window.__cmuxSecretSel || []; if (list.indexOf(raw) < 0 && list.length < 64) list.push(raw);
        return { value: true };
        """)
    }

    /// Hides what an agent's capture must not show, element by element (a page style rule is dropped by a
    /// strict CSP and stops at shadow roots): password, one-time-code, new/current-password and card
    /// (`cc-`) fields, a field once a password, a field filled with a stored key (looked up again by its
    /// selector after a re-render), and every frame the page cannot see into. A watcher masks what the page
    /// adds meanwhile; masks are counted so two shots cannot unmask each other. Every masked element is
    /// checked in its computed style; a failure unmasks and answers an error, and the shot is refused.
    static func captureMask(again: Bool = false) -> String {
        wrap(deepQuery + locators + """
        const again = \(again);
        const st = window.__cmuxMask = window.__cmuxMask || { n: 0, saved: new Map(), seen: new WeakSet(), obs: [] };
        const sensitive = (e) => { if (st.seen.has(e)) return true; if (e.hasAttribute && e.hasAttribute('data-cmux-secret')) return true;
          if (e.tagName !== 'INPUT' && e.tagName !== 'TEXTAREA') return false;
          if ((e.type || '').toLowerCase() === 'password') return true;
          return (e.getAttribute('autocomplete') || '').toLowerCase().split(/\\s+/).some((t) => t === 'one-time-code' || t === 'new-password' || t === 'current-password' || t.indexOf('cc-') >= 0); };
        const hide = (e) => { if (!st.saved.has(e)) { st.saved.set(e, [e.style.getPropertyValue('visibility'), e.style.getPropertyPriority('visibility')]); }
          e.style.setProperty('visibility', 'hidden', 'important'); };
        let tooMany = false;
        const pass = () => { const all = cmuxAll(document, [], 0); const frames = all.filter((e) => e.tagName === 'IFRAME' || e.tagName === 'FRAME');
          if (frames.length > 64) { tooMany = true; return; }
          for (const e of all) { if (sensitive(e)) { st.seen.add(e); hide(e); } }
          for (const f of frames) { let d = null; try { d = f.contentDocument; } catch (_) {} if (!d) hide(f); }
          for (const sel of (window.__cmuxSecretSel || [])) { try { const e = cmuxResolve(sel, sel); if (e) { st.seen.add(e); hide(e); } } catch (_) {} } };
        const watch = () => { const roots = [document]; for (const e of cmuxAll(document, [], 0)) { if (e.shadowRoot) roots.push(e.shadowRoot); if (e.tagName === 'IFRAME' || e.tagName === 'FRAME') { try { if (e.contentDocument) roots.push(e.contentDocument); } catch (_) {} } }
          for (const r of roots) { if (r.__cmuxMaskWatched) continue; r.__cmuxMaskWatched = true; const o = new MutationObserver(() => { if (st.n > 0) pass(); });
            o.observe(r, { subtree: true, childList: true, attributes: true, attributeFilter: ['type', 'autocomplete', 'data-cmux-secret', 'style'] }); st.obs.push([o, r]); } };
        const undo = () => { for (const [o, r] of st.obs) { o.disconnect(); r.__cmuxMaskWatched = false; } st.obs = [];
          for (const [e, was] of st.saved) { if (was[0]) e.style.setProperty('visibility', was[0], was[1]); else e.style.removeProperty('visibility'); } st.saved = new Map(); };
        const token = location.href + '|' + performance.timeOrigin;
        if (again) { if (st.n < 1) { return { error: 'Screenshot refused: the mask is gone', code: 'capture_unmasked' }; } pass(); watch(); }
        else { st.n++; if (st.n === 1) { pass(); watch(); } }
        let bad = tooMany ? 'more than 64 frames' : '';
        if (!bad) { for (const [e] of st.saved) { let v = ''; try { v = e.ownerDocument.defaultView.getComputedStyle(e).visibility; } catch (_) {} if (v !== 'hidden') { bad = 'a masked field is still visible'; break; } } }
        if (bad) { return { error: 'Screenshot refused: ' + bad, code: 'capture_unmasked' }; }
        return { value: true, token };
        """)
    }

    static let captureUnmask = wrap("""
        const token = location.href + '|' + performance.timeOrigin;
        const st = window.__cmuxMask; if (!st || st.n === 0) { return { value: true, token }; }
        st.n--; if (st.n > 0) { return { value: true, token }; }
        for (const [o, r] of st.obs) { o.disconnect(); r.__cmuxMaskWatched = false; } st.obs = [];
        for (const [e, was] of st.saved) { if (was[0]) e.style.setProperty('visibility', was[0], was[1]); else e.style.removeProperty('visibility'); } st.saved = new Map();
        return { value: true, token };
        """)

    /// Before each native key of a keyed `type`: the focused element must still take text, or a key could
    /// reach a page shortcut (a field that closed or lost focus mid-word).
    static let typeGuard = wrap(editableCheck + """
        let el = document.activeElement; while (el && el.shadowRoot && el.shadowRoot.activeElement) el = el.shadowRoot.activeElement;
        while (el && el.tagName === 'IFRAME') { let d = null; try { d = el.contentDocument; } catch (_) {} if (!d || !d.activeElement) break; el = d.activeElement; }
        if (!cmuxEditable(el)) { return { error: 'The field stopped taking text, so typing stopped', code: 'not_editable' }; }
        return { value: true };
        """)

    static let editableCheck = """
        const cmuxEditable = (e) => !!e && !e.disabled && !e.readOnly && (e.isContentEditable || e.tagName === 'TEXTAREA' || (e.tagName === 'INPUT' && !/^(button|submit|reset|checkbox|radio|image|file|range|color|hidden)$/i.test(e.type || 'text')));

        """

    static func text(_ selector: String, _ text: String?) -> String {
        wrap(find(selector) + "return { value: el.innerText ?? el.textContent ?? '' };")
    }

    static func value(_ selector: String, _ text: String?) -> String {
        // A password field's value never leaves the page.
        wrap(find(selector) + "return { value: (el.type === 'password') ? null : (el.value ?? null) };")
    }
}
