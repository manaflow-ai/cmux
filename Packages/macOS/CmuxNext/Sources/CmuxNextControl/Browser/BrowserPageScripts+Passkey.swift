import Foundation

/// The passkey button finder for `cmux browser <tab|right> passkey` with no
/// selector (Leo, 2026-11-30: "you should be able to just request that"): the
/// agent no longer hunts for the site's "Sign in with a passkey" control; cmux
/// finds it. The finder is cmux's own script, never an agent's: it reads the
/// page when the request is raised (to tell the agent what it found) and clicks
/// only inside the request's trigger, after the person's click brought the tab
/// forward (plans/cmux-next/agent-browser-passkey-DESIGN.md 3.2).
extension BrowserPageScripts {
    /// `cmuxPasskeyScore(label)`: how surely a control's label starts a passkey
    /// sign-in. 0 is no: a control that makes, adds, manages or explains
    /// passkeys, or names none of them. 3 names a passkey, 2 a security key or
    /// a platform authenticator, 1 only a WebAuthn hook in its id or class.
    static let passkeyScore = """
        const cmuxPasskeyScore = (label) => { const t = String(label || '').toLowerCase().replace(/\\s+/g, ' ').trim(); if (!t || t.length > 120) return 0; \
        if (/\\b(create|add|register|set ?up|manage|learn|what (is|are)|delete|remove|rename|about|help|more info)\\b/.test(t)) return 0; \
        if (/pass ?keys?\\b/.test(t)) return 3; \
        if (/security key|touch ?id|face ?id|windows hello|biometric|fingerprint|use your device|this device/.test(t)) return 2; \
        if (/webauthn|fido/.test(t)) return 1; return 0; };
        """

    /// The page's best passkey control as `{value: {label, at}}`, or
    /// `{value: null}` when it has none (the page then waits by itself, as with
    /// WebAuthn conditional UI). `click` clicks it too. Looks in the document,
    /// open shadow roots and same-origin frames; only visible, enabled controls.
    static func passkeyButton(click: Bool) -> String {
        wrap(passkeyScore + measure + """
        const seen = []; const walk = (root, depth) => { if (depth > 8) return; let all = []; try { all = root.querySelectorAll('*'); } catch (_) { return; } \
        for (const n of all) { if (n.matches && n.matches('button, a[href], [role=button], [role=link], input[type=button], input[type=submit]')) seen.push(n); \
        if (n.shadowRoot) walk(n.shadowRoot, depth + 1); \
        if (n.tagName === 'IFRAME' || n.tagName === 'FRAME') { let d = null; try { d = n.contentDocument; } catch (_) {} if (d) walk(d, depth + 1); } } };
        walk(document, 0);
        let best = null, bestScore = 0;
        for (const el of seen) {
          if (el.disabled || el.getAttribute('aria-disabled') === 'true' || !el.getClientRects().length) continue;
          const label = (el.getAttribute('aria-label') || el.innerText || el.value || el.title || '').trim();
          let score = cmuxPasskeyScore(label);
          if (!score) score = cmuxPasskeyScore([el.id, el.className && String(el.className), el.getAttribute('data-testid'), el.getAttribute('name')].join(' '));
          if (score > bestScore) { best = el; bestScore = score; }
        }
        if (!best) return { value: null };
        const label = (best.getAttribute('aria-label') || best.innerText || best.value || best.title || '').trim().slice(0, 80);
        best.scrollIntoView({block: 'center'}); const at = cmuxAt(best);
        \(click ? "best.click();" : "")
        return { value: { label, at } };
        """)
    }
}
