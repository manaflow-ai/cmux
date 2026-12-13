import Foundation

/// `passkeyControl`: what `cmux browser <tab|right> passkey` with no selector
/// clicks to start the page's WebAuthn sign-in. Leo (2026-11-30): the passkey
/// verb should work with no selector, finding the page's passkey control itself.
extension BrowserPageScripts {
    /// Finds and starts the page's passkey step: the best visible button or
    /// link whose text, label or id names a passkey, a security key, Touch ID,
    /// Face ID, Windows Hello or WebAuthn ("Sign in with a passkey" first, then
    /// any other naming), searching open shadow roots and same-origin frames;
    /// else the field that asks for a passkey from autofill
    /// (`autocomplete="… webauthn"`), focused and clicked so the browser offers
    /// its passkeys. Help, setup and removal links ("Learn more about passkeys",
    /// "Manage passkeys") are never picked. Returns `{value: true, control:
    /// "button" | "autofill", label, at}` for what it started, `{value: false,
    /// control: "none"}` when the page has no such control (it asks by itself).
    static func passkeyControl() -> String {
        wrap(measure + """
        const NAME = /pass\\s?-?keys?|security\\s?keys?|touch\\s?id|face\\s?id|windows\\s?hello|webauthn|fido2?|biometric/i;
        const SIGN_IN = /(sign|log)\\s?(in|on)\\s+(with|using)\\s+(a\\s+|your\\s+)?(pass\\s?-?key|security\\s?key|touch\\s?id|face\\s?id)|(use|continue\\s+with|try)\\s+(a\\s+|your\\s+)?(pass\\s?-?key|security\\s?key|touch\\s?id|face\\s?id)|^\\s*(pass\\s?-?key|security\\s?key)\\s*$/i;
        const SKIP = /learn|what\\s+(is|are)|help|about|manage|remove|delete|forgot|lost|settings|privacy|terms/i;
        const CONTROLS = 'button, a:is([href]), [role="button"], [role="link"], [role="menuitem"], input:is([type="button"], [type="submit"], [type="image"]), summary';
        const all = [];
        const walk = (root, depth) => { if (depth > 8) return; let found = []; try { found = root.querySelectorAll('*'); } catch (_) { return; }
          for (const n of found) { all.push(n); if (n.shadowRoot) walk(n.shadowRoot, depth + 1);
            if (n.tagName === 'IFRAME' || n.tagName === 'FRAME') { let d = null; try { d = n.contentDocument; } catch (_) {} if (d) walk(d, depth + 1); } } };
        walk(document, 0);
        const shown = (e) => { try { if (e.disabled || e.getAttribute('aria-disabled') === 'true') return false; const r = e.getBoundingClientRect(); if (r.width < 1 || r.height < 1) return false;
          const s = (e.ownerDocument.defaultView || window).getComputedStyle(e); return s.visibility !== 'hidden' && s.display !== 'none' && Number(s.opacity) !== 0; } catch (_) { return false; } };
        const said = (e) => [e.innerText || e.textContent || '', e.value || '', e.getAttribute('aria-label') || '', e.getAttribute('title') || '', e.getAttribute('alt') || ''].join(' ').replace(/\\s+/g, ' ').trim();
        const named = (e) => [e.id || '', e.getAttribute('name') || '', e.getAttribute('data-testid') || '', e.getAttribute('data-test') || '', String(e.className && e.className.baseVal !== undefined ? e.className.baseVal : (e.className || ''))].join(' ');
        let best = null, bestScore = 0;
        for (const e of all) {
          if (!e.matches || !e.matches(CONTROLS) || !shown(e)) continue;
          const text = said(e);
          if (SKIP.test(text)) continue;
          const score = SIGN_IN.test(text) ? 3 : NAME.test(text) ? 2 : NAME.test(named(e)) ? 1 : 0;
          if (score > bestScore) { best = e; bestScore = score; }
        }
        if (best) { best.scrollIntoView({block: 'center'}); const at = cmuxAt(best); best.click(); return { value: true, control: 'button', label: said(best).slice(0, 120), at }; }
        const field = all.find((e) => (e.tagName === 'INPUT' || e.tagName === 'TEXTAREA') && /\\bwebauthn\\b/i.test(e.getAttribute('autocomplete') || '') && shown(e));
        if (field) { field.scrollIntoView({block: 'center'}); field.focus(); const at = cmuxAt(field); field.click(); return { value: true, control: 'autofill', label: (field.getAttribute('aria-label') || field.getAttribute('name') || field.id || '').slice(0, 120), at }; }
        return { value: false, control: 'none' };
        """)
    }
}
