//! Asks find the person where they are (CMUX-2252, PROTOCOL.md "Quiet asks while the person is at the Mac").
//!
//! With many agents at work the phone rang for every question and permission even while the person sat at
//! the Mac, where the same ask already showed. hostd reads whether the person is at this Mac itself, in
//! process and only when an ask needs it: away while the screen is locked or no input came for
//! [`IDLE_LIMIT`] (the window server's `CGSSessionScreenIsLocked` and seconds since the last input event,
//! the same reads as acpmux's `mac_lock.rs` and computer use's idle clock), and as the Mac goes to sleep
//! (the app's `going_offline` `sleep`). The app sends only the person's `mobile.phoneAlerts`
//! (`{"type":"phone_alerts","phone_alerts":"when_away"|"always"}` on stdin). Each ask's push says how the
//! phone shows it:
//!
//! - `alert: "quiet"` while the person is at the Mac: the phone keeps the ask in Notification Center and its
//!   Needs-you list, with no sound and no banner (`interruption-level: passive`);
//! - `alert: "ring"` while away, or with `phone_alerts: "always"`: today's time-sensitive alert.
//!
//! While an ask that went out quiet is still open, the push watch keeps one deadline at the moment the last
//! input would be [`IDLE_LIMIT`] old ([`until_away`]), never a poll: when the person has left by then, every
//! open quiet ask rings once (`Classifier::ring_open`), so a question asked while they sat at the Mac and left
//! unanswered reaches them. Off macOS nothing says the person is here: every ask rings, as before. A Worker
//! from before 0.21 ignores the field and rings.

use std::sync::OnceLock;
use std::time::Duration;

use serde::Deserialize;
use tokio::sync::watch;

/// No input for this long and the person is away.
pub const IDLE_LIMIT: Duration = Duration::from_secs(120);

/// The person's `mobile.phoneAlerts` setting.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum PhoneAlerts {
    /// The phone rings for an ask only while the person is away from this Mac (the default).
    #[default]
    WhenAway,
    /// The phone rings for every ask, as before 0.21.
    Always,
}

/// Where the person is, as hostd last read it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Presence {
    pub away: bool,
    pub phone_alerts: PhoneAlerts,
}

impl Default for Presence {
    /// Nothing read yet: away, so every ask rings as before.
    fn default() -> Self {
        Self { away: true, phone_alerts: PhoneAlerts::WhenAway }
    }
}

/// The `alert` an ask's push carries while the person is at the Mac.
pub const QUIET: &str = "quiet";
/// The `alert` an ask's push carries while the person is away.
pub const RING: &str = "ring";

impl Presence {
    /// How an ask's push shows on the phone now.
    pub fn alert(self) -> &'static str {
        if self.away || self.phone_alerts == PhoneAlerts::Always { RING } else { QUIET }
    }

    /// Whether going from `before` to this rings the asks that went out quiet.
    pub fn rings_after(self, before: Presence) -> bool {
        self.alert() == RING && before.alert() == QUIET
    }
}

static PRESENCE: OnceLock<watch::Sender<Presence>> = OnceLock::new();

fn sender() -> &'static watch::Sender<Presence> {
    PRESENCE.get_or_init(|| watch::channel(Presence::default()).0)
}

fn update(change: impl FnOnce(&mut Presence)) -> Presence {
    let mut now = Presence::default();
    sender().send_if_modified(|current| {
        let before = *current;
        change(current);
        now = *current;
        before != *current
    });
    now
}

/// The app's `phone_alerts` line.
pub fn set_phone_alerts(phone_alerts: PhoneAlerts) {
    update(|presence| presence.phone_alerts = phone_alerts);
}

/// The Mac is going to sleep (the app's `going_offline` `sleep`): the person is away from it.
pub fn went_to_sleep() {
    update(|presence| presence.away = true);
}

/// Where the person is now, read afresh; a change reaches [`subscribe`].
pub fn sense() -> Presence {
    let away = mac::away();
    update(|presence| presence.away = away)
}

/// How long until the person counts as away if no input comes: none when they are away already, or off macOS.
pub fn until_away() -> Option<Duration> {
    mac::idle().filter(|idle| *idle < IDLE_LIMIT).filter(|_| !mac::locked()).map(|idle| IDLE_LIMIT - idle)
}

/// Each change of where the person is.
pub fn subscribe() -> watch::Receiver<Presence> {
    sender().subscribe()
}

/// Whether a push of `kind` is an ask the person answers (a question or a permission).
pub fn is_ask(kind: &str) -> bool {
    matches!(kind, "question" | "permission")
}

#[cfg(target_os = "macos")]
mod mac {
    use std::ffi::{CString, c_char, c_void};
    use std::time::Duration;

    type CFTypeRef = *const c_void;
    const UTF8: u32 = 0x0800_0100;
    /// `kCGEventSourceStateHIDSystemState`: input from every app and the login window.
    const HID_SYSTEM_STATE: i32 = 1;
    /// `kCGAnyInputEventType`.
    const ANY_INPUT: u32 = u32::MAX;

    #[link(name = "CoreFoundation", kind = "framework")]
    unsafe extern "C" {
        fn CFStringCreateWithCString(alloc: CFTypeRef, text: *const c_char, encoding: u32) -> CFTypeRef;
        fn CFDictionaryGetValue(dict: CFTypeRef, key: CFTypeRef) -> CFTypeRef;
        fn CFGetTypeID(value: CFTypeRef) -> usize;
        fn CFBooleanGetTypeID() -> usize;
        fn CFBooleanGetValue(value: CFTypeRef) -> u8;
        fn CFRelease(value: CFTypeRef);
    }

    #[link(name = "CoreGraphics", kind = "framework")]
    unsafe extern "C" {
        fn CGSessionCopyCurrentDictionary() -> CFTypeRef;
        fn CGEventSourceSecondsSinceLastEventType(state: i32, event_type: u32) -> f64;
    }

    /// Whether the person is away now: the screen locked, or no input for [`super::IDLE_LIMIT`].
    pub(super) fn away() -> bool {
        locked() || idle().is_none_or(|idle| idle >= super::IDLE_LIMIT)
    }

    /// How long since the last input event of any kind; none when the reading is not a time.
    pub(super) fn idle() -> Option<Duration> {
        // SAFETY: plain values in, a double out; no pointers.
        let seconds = unsafe { CGEventSourceSecondsSinceLastEventType(HID_SYSTEM_STATE, ANY_INPUT) };
        (seconds.is_finite() && seconds >= 0.0).then(|| Duration::from_secs_f64(seconds))
    }

    /// Whether this login's screen is locked; false when the window server does not say.
    pub(super) fn locked() -> bool {
        let Ok(text) = CString::new("CGSSessionScreenIsLocked") else { return false };
        // SAFETY: `text` is a valid NUL-terminated UTF-8 string; a null allocator is the default one.
        let key = unsafe { CFStringCreateWithCString(std::ptr::null(), text.as_ptr(), UTF8) };
        if key.is_null() {
            return false;
        }
        // SAFETY: no arguments; the result is owned (Copy rule) or null.
        let session = unsafe { CGSessionCopyCurrentDictionary() };
        // SAFETY: `session` (when not null) is a valid CFDictionary and `key` a valid CFString; the value is
        // borrowed from the dictionary and read before it is released; both owned objects are released once.
        unsafe {
            let locked = !session.is_null() && {
                let value = CFDictionaryGetValue(session, key);
                !value.is_null()
                    && CFGetTypeID(value) == CFBooleanGetTypeID()
                    && CFBooleanGetValue(value) != 0
            };
            if !session.is_null() {
                CFRelease(session);
            }
            CFRelease(key);
            locked
        }
    }
}

#[cfg(not(target_os = "macos"))]
mod mac {
    use std::time::Duration;

    /// No Mac to be at: away, so every ask rings.
    pub(super) fn away() -> bool {
        true
    }

    pub(super) fn idle() -> Option<Duration> {
        None
    }

    pub(super) fn locked() -> bool {
        false
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn an_ask_is_quiet_only_while_the_person_is_at_the_mac_and_alerts_follow_presence() {
        let at = |phone_alerts| Presence { away: false, phone_alerts };
        let away = |phone_alerts| Presence { away: true, phone_alerts };
        assert_eq!(at(PhoneAlerts::WhenAway).alert(), QUIET);
        assert_eq!(away(PhoneAlerts::WhenAway).alert(), RING);
        assert_eq!(at(PhoneAlerts::Always).alert(), RING);
        assert_eq!(away(PhoneAlerts::Always).alert(), RING);
        // No word from the app: every ask rings, as before.
        assert_eq!(Presence::default().alert(), RING);
    }

    #[test]
    fn leaving_the_mac_rings_the_quiet_asks_once_and_nothing_else_does() {
        let at = Presence { away: false, phone_alerts: PhoneAlerts::WhenAway };
        let away = Presence { away: true, phone_alerts: PhoneAlerts::WhenAway };
        let always = Presence { away: false, phone_alerts: PhoneAlerts::Always };
        assert!(away.rings_after(at));
        assert!(always.rings_after(at), "turning always on rings what went out quiet");
        assert!(!at.rings_after(away), "coming back rings nothing");
        assert!(!away.rings_after(away));
        assert!(!at.rings_after(at));
    }

    #[test]
    fn the_apps_line_carries_the_setting_only() {
        match crate::control::Inbound::parse(r#"{"type":"phone_alerts","phone_alerts":"always"}"#) {
            Some(crate::control::Inbound::PhoneAlerts { phone_alerts }) => {
                assert_eq!(phone_alerts, PhoneAlerts::Always);
            }
            other => panic!("not a phone_alerts line: {other:?}"),
        }
        match crate::control::Inbound::parse(r#"{"type":"phone_alerts"}"#) {
            Some(crate::control::Inbound::PhoneAlerts { phone_alerts }) => {
                assert_eq!(phone_alerts, PhoneAlerts::WhenAway);
            }
            other => panic!("not a phone_alerts line: {other:?}"),
        }
    }

    #[test]
    fn off_a_mac_the_person_is_never_here_and_no_deadline_is_kept() {
        if cfg!(target_os = "macos") {
            return;
        }
        assert!(sense().away, "every ask rings, as before");
        assert_eq!(until_away(), None);
    }
}
