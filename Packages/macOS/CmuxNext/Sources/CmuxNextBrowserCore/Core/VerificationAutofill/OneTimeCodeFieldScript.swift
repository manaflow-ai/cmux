package import Foundation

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

    /// The watcher. `post` sends `report` (an object) to Swift; `ready` is true once the channel
    /// exists (CEF adds its binding after the world exists). Listeners only: no timer, no observer.
    package static func watcherScript(post: String, ready: String = "true") -> String {
        """
        (() => {
          if (window !== window.top) return;
          const hint = /(one[-_ ]?time|\\botp\\b|2fa|\\bmfa\\b|totp|passcode|verification|verify|security[-_ ]?code|auth(entication)?[-_ ]?code|sms[-_ ]?code|log[-_ ]?in[-_ ]?code|sign[-_ ]?in[-_ ]?code|confirm(ation)?[-_ ]?code|access[-_ ]?code|\\bcode\\b)/i;
          // Codes that are no sign-in code: promo, gift, postal, country codes and the like.
          const other = /(promo|coupon|discount|gift|voucher|redeem|referral|invit|zip|postal|post[-_ ]?code|country|area|dial|currency|lang|source|qr|bar[-_ ]?code|color|colour)/i;
          const kinds = ['text', 'tel', 'number', ''];
          const usable = (el) => el instanceof HTMLInputElement && !el.disabled && !el.readOnly
            && kinds.includes((el.getAttribute('type') || '').toLowerCase());
          const shows = (el) => el.offsetParent !== null;
          // The row of one-character boxes `el` is in (4 to 8 of them in its form or its parent's parent).
          const row = (el) => {
            const scope = el.form || (el.parentElement && el.parentElement.parentElement) || document;
            const boxes = Array.from(scope.querySelectorAll('input')).filter((b) => b.maxLength === 1 && usable(b) && shows(b));
            return boxes.length >= 4 && boxes.length <= 8 && boxes.includes(el) ? boxes : null;
          };
          const words = (el) => {
            const labels = el.labels ? Array.from(el.labels).map((l) => l.textContent || '') : [];
            return [el.name, el.id, el.getAttribute('placeholder'), el.getAttribute('aria-label'), ...labels].join(' ').slice(0, 400);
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
          let shown = null;
          const send = (report) => {
            if (!(\(ready))) return;
            \(post);
          };
          const report = (fields) => {
            if (!fields) {
              if (shown) { shown = null; send({ codeField: null }); }
              return;
            }
            if (shown && shown.length === fields.length && shown.every((el, i) => el === fields[i])) return;
            const first = fields[0].getBoundingClientRect(), last = fields[fields.length - 1].getBoundingClientRect();
            const vw = window.innerWidth, vh = window.innerHeight;
            const rect = { x: first.left, y: Math.min(first.top, last.top), width: last.right - first.left,
                           height: Math.max(first.bottom, last.bottom) - Math.min(first.top, last.top) };
            if (!(rect.width > 0) || !(rect.height > 0) || !(vw > 0) || !(vh > 0) || rect.y + rect.height < 0 || rect.y > vh) {
              report(null);
              return;
            }
            shown = fields;
            send({ codeField: { x: rect.x, y: rect.y, width: rect.width, height: rect.height, viewportWidth: vw, viewportHeight: vh } });
          };
          document.addEventListener('focusin', (event) => report(codeField(event.target)), true);
          document.addEventListener('focusout', (event) => {
            if (shown && shown.includes(event.target) && !shown.includes(event.relatedTarget)) report(null);
          }, true);
          // Typing in the field, or a scroll that moves it, ends the list (Safari's rule).
          document.addEventListener('input', (event) => {
            if (shown && shown.includes(event.target) && event.target.value) report(null);
          }, true);
          window.addEventListener('scroll', () => { if (shown) report(null); }, { capture: true, passive: true });
          // A field focused before the watcher ran (`autofocus`).
          if (document.hasFocus() && document.activeElement) report(codeField(document.activeElement));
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
