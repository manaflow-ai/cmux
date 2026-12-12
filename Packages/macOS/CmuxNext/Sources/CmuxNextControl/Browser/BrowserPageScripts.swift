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
            const info = (window.__cmuxRefInfo || {})[ref]; return info && info.role ? cmuxByRoleName(info.role, info.name, false) : null; }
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
        wrap(find(selector) + """
        el.scrollIntoView({ block: 'nearest', inline: 'nearest' }); const at = cmuxAt(el);
        if (el.disabled || el.readOnly) { return { error: 'Element takes no text: ' + raw, code: 'not_editable' }; }
        try { el.focus({ preventScroll: true }); } catch (_) { el.focus(); }
        try { if (typeof el.setSelectionRange === 'function' && el.type !== 'number' && el.type !== 'email') { const n = (el.value || '').length; el.setSelectionRange(n, n); }
          else if (el.isContentEditable) { const d = el.ownerDocument, s = d.defaultView.getSelection(), r = d.createRange(); r.selectNodeContents(el); r.collapse(false); s.removeAllRanges(); s.addRange(r); } } catch (_) {}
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
        wrap(find(selector) + "el.setAttribute('data-cmux-secret', '1'); return { value: true };")
    }

    /// Hides what an agent's capture must not show: password, one-time-code and card fields, a field filled
    /// with a stored key, and every frame the page cannot see into (its fields cannot be told apart).
    static let captureMask = wrap("""
        const css = 'input[type=password],input[autocomplete~=one-time-code],input[autocomplete^=cc-],[data-cmux-secret]{visibility:hidden!important}';
        const docs = [document];
        for (let i = 0; i < docs.length && i < 64; i++) { const d = docs[i];
          let s = d.getElementById('cmux-capture-mask'); if (!s) { s = d.createElement('style'); s.id = 'cmux-capture-mask'; (d.head || d.documentElement).appendChild(s); }
          s.textContent = css;
          for (const f of d.querySelectorAll('iframe,frame')) { let inner = null; try { inner = f.contentDocument; } catch (_) {}
            if (inner) { docs.push(inner); } else { f.setAttribute('data-cmux-capture-hidden', f.style.visibility || ' '); f.style.setProperty('visibility', 'hidden', 'important'); } } }
        return true;
        """)

    static let captureUnmask = wrap("""
        const docs = [document];
        for (let i = 0; i < docs.length && i < 64; i++) { const d = docs[i];
          const s = d.getElementById('cmux-capture-mask'); if (s) s.remove();
          for (const f of d.querySelectorAll('iframe,frame')) { let inner = null; try { inner = f.contentDocument; } catch (_) {}
            if (inner) { docs.push(inner); }
            const was = f.getAttribute('data-cmux-capture-hidden'); if (was !== null) { f.removeAttribute('data-cmux-capture-hidden'); if (was.trim()) f.style.visibility = was; else f.style.removeProperty('visibility'); } } }
        return true;
        """)

    static func text(_ selector: String, _ text: String?) -> String {
        wrap(find(selector) + "return { value: el.innerText ?? el.textContent ?? '' };")
    }

    static func value(_ selector: String, _ text: String?) -> String {
        // A password field's value never leaves the page.
        wrap(find(selector) + "return { value: (el.type === 'password') ? null : (el.value ?? null) };")
    }
}
