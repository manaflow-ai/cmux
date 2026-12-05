//! Asks find the person where they are (CMUX-2252, PROTOCOL.md "Push notifications (API 0.14.0)").
//!
//! With many agents at work the phone rang for every question and permission even while the person sat at
//! the Mac, where the same ask already showed. The app tells hostd whether the person is at this Mac
//! (`{"type":"presence","away":bool,"phone_alerts":"when_away"|"always"}` on stdin; `AskPresence` in the
//! app: away when the screen is locked or asleep, the Mac sleeps, or no input came for two minutes), and
//! each ask's push says how the phone shows it:
//!
//! - `alert: "quiet"` while the person is at the Mac: the phone keeps the ask in Notification Center and its
//!   Needs-you list, with no sound and no banner (`interruption-level: passive`);
//! - `alert: "ring"` while away, or with `phone_alerts: "always"`: today's time-sensitive alert.
//!
//! When the person goes away, every ask still open that went out quiet rings once (`Classifier::ring_open`),
//! so a question asked while they sat at the Mac and left unanswered reaches them. An app that never sends
//! the line (an older app, a hostd started by hand) is away: every ask rings, as before. A Worker from
//! before 0.14 ignores the field and rings.

use std::sync::OnceLock;

use serde::Deserialize;
use tokio::sync::watch;

/// The person's `mobile.phoneAlerts` setting.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum PhoneAlerts {
    /// The phone rings for an ask only while the person is away from this Mac (the default).
    #[default]
    WhenAway,
    /// The phone rings for every ask, as before 0.14.
    Always,
}

/// Where the person is, as the app last said.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Presence {
    pub away: bool,
    pub phone_alerts: PhoneAlerts,
}

impl Default for Presence {
    /// No word from the app: away, so every ask rings as before.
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

/// The app's latest `presence` line.
pub fn set(presence: Presence) {
    sender().send_if_modified(|current| {
        let changed = *current != presence;
        *current = presence;
        changed
    });
}

/// Where the person is now.
pub fn current() -> Presence {
    *sender().borrow()
}

/// Each change of where the person is.
pub fn subscribe() -> watch::Receiver<Presence> {
    sender().subscribe()
}

/// Whether a push of `kind` is an ask the person answers (a question or a permission).
pub fn is_ask(kind: &str) -> bool {
    matches!(kind, "question" | "permission")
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
    fn the_apps_line_reads_with_or_without_the_setting() {
        let line = r#"{"type":"presence","away":false,"phone_alerts":"always"}"#;
        match crate::control::Inbound::parse(line) {
            Some(crate::control::Inbound::Presence { away, phone_alerts }) => {
                assert!(!away);
                assert_eq!(phone_alerts, PhoneAlerts::Always);
            }
            other => panic!("not a presence line: {other:?}"),
        }
        match crate::control::Inbound::parse(r#"{"type":"presence","away":true}"#) {
            Some(crate::control::Inbound::Presence { phone_alerts, .. }) => {
                assert_eq!(phone_alerts, PhoneAlerts::WhenAway);
            }
            other => panic!("not a presence line: {other:?}"),
        }
    }
}
