import Foundation

/// The page side of the system one-time code list (macOS's codes from Messages and Mail under a
/// page's code field, `SystemOneTimeCodeList`): a focus watcher in the verification world
/// (``VerificationPageScripts/world``), top frame only, so a page cannot call the channel or fake a
/// report. It says when the person focuses a one-time-code field and where that field is, and when
/// the field is left; it reports geometry only, never page text or a value.
///
/// A field is a code field when its `autocomplete` holds `one-time-code`, when it is one of a row
/// of 4 to 8 one-character boxes, or when its name, id, placeholder, label or ARIA label says
/// "code", "one-time", "OTP", "2FA" and similar (and not "promo code", "zip code" and the like) and
/// its length fits a code: Safari's rule, since most sign-in pages never set `autocomplete`. Email,
/// password and search fields never are.
package nonisolated struct OneTimeCodeFieldScript {
    package nonisolated init() {}

    /// The watcher's hook, in its world: it reports the focused field again. A channel that exists
    /// only after the page's first focus (CEF's binding) calls it once ready (`CEFVerificationBridge`).
    package static let readyHook = "__cmuxCodeFieldReady"

    /// The watcher. `post` sends `report` (an object) to Swift; `ready` is true once the channel
    /// exists (CEF adds its binding after the world exists). Listeners only: no timer, no observer.
    package static func watcherScript(post: String, ready: String = "true") -> String {
        """
        (() => {
          if (window !== window.top) return;
          const hint = /(one[-_ ]?time|\\botp\\b|2fa|\\bmfa\\b|totp|passcode|verification|verify|two[-_ ]?factor|security[-_ ]?code|auth(entication)?[-_ ]?code|sms[-_ ]?code|log[-_ ]?in[-_ ]?code|sign[-_ ]?in[-_ ]?code|confirm(ation)?[-_ ]?code|access[-_ ]?code|\\bcode\\b)/i;
          // Codes that are no sign-in code: promo, gift, postal, country codes and the like.
          const other = /(promo|coupon|discount|gift|voucher|redeem|referral|invit|zip|postal|post[-_ ]?code|country|area|dial|currency|lang|source|qr|bar[-_ ]?code|color|colour)/i;
          const kinds = ['text', 'tel', 'number', ''];
          const usable = (el) => el instanceof HTMLInputElement && !el.disabled && !el.readOnly
            && kinds.includes((el.getAttribute('type') || '').toLowerCase());
          const shows = (el) => el.offsetParent !== null;
          // The row of one-character boxes `el` is in: 4 to 8 of them in its form or its parent's parent,
          // on its line (a middle-initial box elsewhere on the page is no part of it).
          const row = (el) => {
            const scope = el.form || (el.parentElement && el.parentElement.parentElement) || document;
            const at = el.getBoundingClientRect(), middle = (r) => r.top + r.height / 2;
            const boxes = Array.from(scope.querySelectorAll('input')).filter((b) => b.maxLength === 1 && usable(b) && shows(b)
              && Math.abs(middle(b.getBoundingClientRect()) - middle(at)) < Math.max(at.height / 2, 1));
            return boxes.length >= 4 && boxes.length <= 8 && boxes.includes(el) ? boxes : null;
          };
          // Its name, id, placeholder and labels as words: `otpCode`, `mfa_code` read "otp Code", "mfa code".
          const words = (el) => {
            const labels = el.labels ? Array.from(el.labels).map((l) => l.textContent || '') : [];
            return [el.name, el.id, el.getAttribute('placeholder'), el.getAttribute('aria-label'), ...labels].join(' ').slice(0, 400)
              .replace(/([a-z0-9])([A-Z])/g, '$1 $2').replace(/[_.:\\[\\]-]+/g, ' ');
          };
          // The field (or row of boxes) `el` is, when it takes a one-time code; else null.
          const codeField = (el) => {
            if (!usable(el) || !shows(el)) return null;
            const autocomplete = (el.getAttribute('autocomplete') || '').toLowerCase();
            if (/(^|\\s)one-time-code(\\s|$)/.test(autocomplete)) return [el];
            if (el.maxLength === 1) return row(el);
            if (autocomplete && !/^(on|off)$/.test(autocomplete)) return null;
            const fits = el.maxLength < 0 || (el.maxLength >= 4 && el.maxLength <= 12);
            const text = words(el);
            return fits && hint.test(text) && !other.test(text) ? [el] : null;
          };
          const same = (a, b) => !!a && !!b && a.length === b.length && a.every((el, i) => el === b[i]);
          const place = (fields) => {
            const first = fields[0].getBoundingClientRect(), last = fields[fields.length - 1].getBoundingClientRect();
            const top = Math.min(first.top, last.top);
            return { x: first.left, y: top, width: last.right - first.left, height: Math.max(first.bottom, last.bottom) - top };
          };
          // The fields the list shows under, and where they were then.
          let shown = null, shownAt = null;
          // Fields the person typed in (no list again until focus leaves them), and fields a scroll moved
          // (the list comes back where they are once the scroll ends).
          let typed = null, moved = null;
          const send = (report) => {
            if (!(\(ready))) return false;
            \(post);
            return true;
          };
          const report = (fields) => {
            if (!fields) {
              if (shown) { shown = null; shownAt = null; send({ codeField: null }); }
              return;
            }
            if (same(shown, fields) || (typed && fields.every((el) => typed.includes(el)))) return;
            const rect = place(fields);
            const vw = window.innerWidth, vh = window.innerHeight;
            if (!(rect.width > 0) || !(rect.height > 0) || !(vw > 0) || !(vh > 0) || rect.y + rect.height < 0 || rect.y > vh) {
              report(null);
              return;
            }
            // Shown only once the report left: a field focused before CEF's binding exists reports at the ready hook.
            if (send({ codeField: { x: rect.x, y: rect.y, width: rect.width, height: rect.height, viewportWidth: vw, viewportHeight: vh } })) {
              shown = fields;
              shownAt = rect;
            }
          };
          // The focused field (the app shows the list only in a visible window of the active app).
          const focused = () => document.activeElement ? codeField(document.activeElement) : null;
          document.addEventListener('focusin', (event) => { moved = null; report(codeField(event.target)); }, true);
          document.addEventListener('focusout', (event) => {
            if (typed && typed.includes(event.target) && !typed.includes(event.relatedTarget)) typed = null;
            if (shown && shown.includes(event.target) && !shown.includes(event.relatedTarget)) report(null);
          }, true);
          // Typing in the field ends the list until focus leaves the field or its row (Safari's rule).
          document.addEventListener('input', (event) => {
            if (shown && shown.includes(event.target) && event.target.value) { typed = shown; report(null); }
          }, true);
          // A scroll that moves the field hides the list; it comes back under the field when the scroll ends
          // (the browser's own scroll of a newly focused field into view, too).
          window.addEventListener('scroll', () => {
            if (!shown) return;
            const now = place(shown);
            if (Math.abs(now.x - shownAt.x) < 1 && Math.abs(now.y - shownAt.y) < 1) return;
            moved = shown;
            report(null);
          }, { capture: true, passive: true });
          window.addEventListener('scrollend', () => {
            const fields = moved;
            moved = null;
            if (fields && fields.includes(document.activeElement)) report(fields);
          }, { capture: true, passive: true });
          window.\(readyHook) = () => report(focused());
          // A field focused before the watcher ran (`autofocus`).
          report(focused());
        })();
        """
    }
}

/// A focus watcher report (``OneTimeCodeFieldScript``): the person focused a code field at
/// `anchor`, or left it. Untrusted page data: only the geometry is read.
public nonisolated enum OneTimeCodeFieldReport: Sendable, Hashable {
    /// A code field has focus; it sits at the anchor.
    case focused(VerificationFieldAnchor)
    /// The code field lost focus, took typing or scrolled.
    case left

    /// Reads `body` (a WebKit message body, or a CEF payload decoded from JSON); nil when it is no
    /// watcher report (the email detector's `{waiting: true}`, anything else).
    /// - Parameter body: The message as it arrived.
    public init?(body: Any) {
        if let text = body as? String {
            guard let data = text.data(using: .utf8), let object = try? JSONSerialization.jsonObject(with: data) else { return nil }
            self.init(body: object)
            return
        }
        guard let object = body as? [String: Any], let field = object["codeField"] else { return nil }
        if field is NSNull {
            self = .left
        } else if let geometry = field as? [String: Any], let anchor = VerificationFieldAnchor(geometry: geometry) {
            self = .focused(anchor)
        } else {
            return nil
        }
    }
}
