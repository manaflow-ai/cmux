//! The Dock icon's badge (CmuxNextDesign/DockBadge.swift, DockBadgeTile.swift): which labels the
//! app writes to its tile. Writing the label it already shows writes nothing; when the icon comes
//! back to the Dock (activation policy `regular`, after `accessory` or `prohibited` hid it) the
//! Dock forgot the badge, so a shown label is written again: nil first, then the label, because
//! the Dock skips a write of the label it thinks it has.
//!
//! Stays in Swift: `NSDockTile` (`AppDockTile`) and the KVO stream of
//! `NSRunningApplication.activationPolicy` (`activationPolicies(of:)`); the app feeds each policy
//! it reads to `follow`.

use serde::{Deserialize, Serialize};

/// `NSApplication.ActivationPolicy`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum ActivationPolicy {
    /// In the Dock.
    Regular,
    /// No Dock icon; may show windows.
    Accessory,
    /// No Dock icon, no windows.
    Prohibited,
}

/// The badge's state: the label it shows (`DockBadge.label`).
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct DockBadge {
    /// The label the tile shows; none for no badge.
    pub label: Option<String>,
}

/// What the app asks of the badge.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "camelCase", rename_all_fields = "camelCase")]
pub enum BadgeEvent {
    /// `show(_:)`: this label, or none.
    Show {
        #[serde(default)]
        label: Option<String>,
    },
    /// One activation policy read by `follow(_:)`.
    Policy { policy: ActivationPolicy },
}

/// One write of `tile.badgeLabel`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct BadgeWrite {
    /// The label written; none clears the badge.
    pub label: Option<String>,
}

impl DockBadge {
    /// `show(_:)`: the writes it makes (none when the label is the one shown).
    pub fn show(&mut self, label: Option<String>, writes: &mut Vec<BadgeWrite>) {
        if label == self.label {
            return;
        }
        self.label.clone_from(&label);
        writes.push(BadgeWrite { label });
    }

    /// One policy from `follow(_:)`: `regular` with a label shown writes nil, then the label.
    pub fn policy(&self, policy: ActivationPolicy, writes: &mut Vec<BadgeWrite>) {
        if policy != ActivationPolicy::Regular {
            return;
        }
        let Some(label) = &self.label else { return };
        writes.push(BadgeWrite { label: None });
        writes.push(BadgeWrite { label: Some(label.clone()) });
    }

    /// Applies one event.
    pub fn apply(&mut self, event: BadgeEvent, writes: &mut Vec<BadgeWrite>) {
        match event {
            BadgeEvent::Show { label } => self.show(label, writes),
            BadgeEvent::Policy { policy } => self.policy(policy, writes),
        }
    }
}

/// The label the notification center shows for `count` unread
/// (CmuxNextApp/Notifications/NotificationCenterService+Lookup.swift:82): the count when the
/// `notifications.dockBadge` setting is on and the count is above 0, else none.
pub fn unread_label(enabled: bool, count: i64) -> Option<String> {
    (enabled && count > 0).then(|| count.to_string())
}
