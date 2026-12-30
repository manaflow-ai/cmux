//! A daemon closed item (`ClosedItemSnapshot`, `closed-history-v2`) as the app decodes it
//! (`CmuxNextDaemon.ClosedItem`, StateResources.swift). The JSON is the daemon's wire shape
//! (`workspace_id`, `pane_id`, `closed_at_ms`, `members`, `agent_session`,
//! `browser_profile_id`), so step B can hand the mirrored item through unchanged.

use serde::{Deserialize, Deserializer, Serialize};

/// What a closed item recreates.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Kind {
    Tab,
    Screen,
    Workspace,
    /// A window the app closed (`window-records-v1`); it has no member.
    Window,
}

impl Kind {
    /// Every kind (`DaemonClosedHistory.allKinds`).
    pub const ALL: [Kind; 4] = [Kind::Tab, Kind::Screen, Kind::Workspace, Kind::Window];

    #[inline]
    pub(crate) const fn bit(self) -> u8 {
        match self {
            Kind::Tab => 1 << 0,
            Kind::Screen => 1 << 1,
            Kind::Workspace => 1 << 2,
            Kind::Window => 1 << 3,
        }
    }

    /// The kind cmux-window-rules' closed rules read.
    pub fn rules_kind(self) -> cmux_window_rules::closed::ItemKind {
        use cmux_window_rules::closed::ItemKind;
        match self {
            Kind::Tab => ItemKind::Tab,
            Kind::Screen => ItemKind::Screen,
            Kind::Workspace => ItemKind::Workspace,
            Kind::Window => ItemKind::Window,
        }
    }
}

/// The safe public identity of a closed agent chat; host and install metadata are never exposed.
#[derive(Clone, Debug, Default, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(default)]
pub struct AgentSession {
    pub session: Option<String>,
    pub harness: Option<String>,
}

/// What reopening recreates for one tab (`ClosedTabRecord`).
#[derive(Clone, Debug, Default, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct Tab {
    /// `terminal`, `browser`, or `conversation` (closed-conversation-tabs-v1). Required.
    pub kind: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cwd: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub url: Option<String>,
    #[serde(
        default,
        rename = "browser_profile_id",
        alias = "browserProfileID",
        skip_serializing_if = "Option::is_none"
    )]
    pub browser_profile_id: Option<String>,
    #[serde(default, deserialize_with = "null_false")]
    pub pinned: bool,
    #[serde(
        default,
        rename = "agent_session",
        alias = "agentSession",
        skip_serializing_if = "Option::is_none"
    )]
    pub agent_session: Option<AgentSession>,
    /// The page a closed page tab showed (`page-tabs-v1`); its `url` is then `about:blank`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub page: Option<String>,
    /// True when the tab would reopen as nothing: an untouched New Tab page or a browser on
    /// `about:blank`. False from a daemon that does not say.
    #[serde(default, deserialize_with = "null_false")]
    pub empty: bool,
}

impl Tab {
    /// A tab of `kind` with every other field unset (tests and fixtures).
    pub fn of(kind: &str) -> Tab {
        Tab { kind: kind.to_owned(), ..Tab::default() }
    }
}

/// One screen of the item (`ClosedScreenRecord`); a closed tab has one screen with one tab.
#[derive(Clone, Debug, Default, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct Screen {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub name: Option<String>,
    pub tabs: Vec<Tab>,
}

/// One member of an item (`ClosedMemberRecord`): one close gesture over several workspaces
/// is one item of several members.
#[derive(Clone, Debug, Default, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct Member {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub screens: Option<Vec<Screen>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub name: Option<String>,
}

/// A deleted personal workspace group (`ClosedWorkspaceGroupRecord`).
#[derive(Clone, Debug, Default, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct Group {
    pub id: String,
    pub name: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub color: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub icon: Option<String>,
}

/// One recently closed tab, screen, workspace or window.
#[derive(Clone, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct ClosedItem {
    /// `closed_…` state id.
    pub id: String,
    pub kind: Kind,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub name: Option<String>,
    /// The workspace a tab or screen was closed from.
    #[serde(
        default,
        rename = "workspace_id",
        alias = "workspaceID",
        skip_serializing_if = "Option::is_none"
    )]
    pub workspace_id: Option<String>,
    /// The pane a tab was closed from.
    #[serde(
        default,
        rename = "pane_id",
        alias = "paneID",
        skip_serializing_if = "Option::is_none"
    )]
    pub pane_id: Option<String>,
    /// Position the item held when it closed.
    #[serde(default, deserialize_with = "null_zero_i64")]
    pub index: i64,
    /// Close time, ms since 1970: the daemon sends a decimal string or a number.
    #[serde(
        default,
        rename = "closed_at_ms",
        alias = "closedAtMs",
        deserialize_with = "state_decimal"
    )]
    pub closed_at_ms: u64,
    /// The first member's screens (closed-history-v2 mirrors its first member at the top level).
    #[serde(default, deserialize_with = "null_vec")]
    pub screens: Vec<Screen>,
    /// Every member, empty for a v1 item, whose `screens` are the whole item.
    #[serde(default, deserialize_with = "null_vec", skip_serializing_if = "Vec::is_empty")]
    pub members: Vec<Member>,
    /// Set when the item is a deleted personal workspace group.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub group: Option<Group>,
    /// The window record (`install/window`) the group left, or, for a `window` item, the closed
    /// window itself; None when no window listed it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub window: Option<String>,
}

impl ClosedItem {
    /// An item with `id` and `kind` and nothing else (tests and fixtures).
    pub fn new(id: &str, kind: Kind) -> ClosedItem {
        ClosedItem {
            id: id.to_owned(),
            kind,
            name: None,
            workspace_id: None,
            pane_id: None,
            index: 0,
            closed_at_ms: 0,
            screens: Vec::new(),
            members: Vec::new(),
            group: None,
            window: None,
        }
    }

    /// Every member's screens, one list per member (`memberScreens`); a member without
    /// screens has none.
    pub fn member_screens(&self) -> Vec<&[Screen]> {
        self.members.iter().map(|member| member.screens.as_deref().unwrap_or(&[])).collect()
    }

    /// Every member's name (`memberNames`).
    pub fn member_names(&self) -> Vec<Option<&str>> {
        self.members.iter().map(|member| member.name.as_deref()).collect()
    }

    /// Zero-allocation iterator over every tab the item would recreate, in order.
    pub(crate) fn tabs_iter(&self) -> TabsIter<'_> {
        if self.members.is_empty() {
            TabsIter { members: [].iter(), screens: self.screens.iter(), tabs: [].iter() }
        } else {
            TabsIter { members: self.members.iter(), screens: [].iter(), tabs: [].iter() }
        }
    }

    /// Every tab the item would recreate, in order: every member's (one close gesture of
    /// several tabs is one item), else the item's own screens'. A member list without screens
    /// means no tabs, even when the top level mirrors some (Swift's `tabs`).
    pub fn tabs(&self) -> Vec<&Tab> {
        let mut out = Vec::with_capacity(self.tab_count());
        out.extend(self.tabs_iter());
        out
    }

    /// How many tabs [`ClosedItem::tabs`] holds.
    pub fn tab_count(&self) -> usize {
        if self.members.is_empty() {
            self.screens.iter().map(|screen| screen.tabs.len()).sum()
        } else {
            self.members
                .iter()
                .filter_map(|member| member.screens.as_deref())
                .flat_map(|screens| screens.iter())
                .map(|screen| screen.tabs.len())
                .sum()
        }
    }

    /// The facts cmux-window-rules' page-once rule reads (`WindowRules.ClosedFacts(item,
    /// machine:)`): grouped is a group record, a tab is a page tab when it names its page.
    pub fn rules_facts(&self, machine: &str) -> cmux_window_rules::closed::ClosedItem {
        use cmux_window_rules::closed::{ClosedItem as Facts, ClosedTab};
        let mut tabs = Vec::with_capacity(self.tab_count());
        for tab in self.tabs_iter() {
            tabs.push(ClosedTab {
                kind: tab.kind.clone(),
                empty: tab.empty,
                page: tab.page.is_some(),
                url: tab.url.clone(),
            });
        }
        Facts {
            kind: self.kind.rules_kind(),
            grouped: self.group.is_some(),
            tabs,
            machine: machine.to_owned(),
        }
    }
}

pub(crate) struct TabsIter<'a> {
    members: std::slice::Iter<'a, Member>,
    screens: std::slice::Iter<'a, Screen>,
    tabs: std::slice::Iter<'a, Tab>,
}

impl<'a> Iterator for TabsIter<'a> {
    type Item = &'a Tab;

    #[inline]
    fn next(&mut self) -> Option<Self::Item> {
        loop {
            if let Some(tab) = self.tabs.next() {
                return Some(tab);
            }
            if let Some(screen) = self.screens.next() {
                self.tabs = screen.tabs.iter();
                continue;
            }
            let member = self.members.next()?;
            if let Some(screens) = member.screens.as_deref() {
                self.screens = screens.iter();
            }
        }
    }
}

/// `StateDecimal.decode`: a decimal string (one that does not parse reads as absent, so 0), or
/// an unsigned number; absent or null is 0. A negative or fractional number does not decode.
/// Zero-DOM `serde::de::Visitor` avoids allocating an intermediate `serde_json::Value` per item.
fn state_decimal<'de, D: Deserializer<'de>>(deserializer: D) -> Result<u64, D::Error> {
    struct StateDecimalVisitor;

    impl<'de> serde::de::Visitor<'de> for StateDecimalVisitor {
        type Value = u64;

        fn expecting(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
            f.write_str("a decimal string, unsigned integer, or null")
        }

        #[inline]
        fn visit_unit<E: serde::de::Error>(self) -> Result<u64, E> {
            Ok(0)
        }

        #[inline]
        fn visit_none<E: serde::de::Error>(self) -> Result<u64, E> {
            Ok(0)
        }

        #[inline]
        fn visit_u64<E: serde::de::Error>(self, v: u64) -> Result<u64, E> {
            Ok(v)
        }

        #[inline]
        fn visit_i64<E: serde::de::Error>(self, v: i64) -> Result<u64, E> {
            u64::try_from(v).map_err(|_| E::custom("closed_at_ms is not an unsigned integer"))
        }

        #[inline]
        fn visit_f64<E: serde::de::Error>(self, _: f64) -> Result<u64, E> {
            Err(E::custom("closed_at_ms is not an unsigned integer"))
        }

        #[inline]
        fn visit_str<E: serde::de::Error>(self, text: &str) -> Result<u64, E> {
            Ok(parse_decimal(text).unwrap_or(0))
        }

        #[inline]
        fn visit_bool<E: serde::de::Error>(self, _: bool) -> Result<u64, E> {
            Err(E::custom("closed_at_ms is neither a string nor a number"))
        }

        fn visit_seq<A: serde::de::SeqAccess<'de>>(self, _seq: A) -> Result<u64, A::Error> {
            Err(serde::de::Error::custom("closed_at_ms is neither a string nor a number"))
        }

        fn visit_map<A: serde::de::MapAccess<'de>>(self, _map: A) -> Result<u64, A::Error> {
            Err(serde::de::Error::custom("closed_at_ms is neither a string nor a number"))
        }
    }

    deserializer.deserialize_any(StateDecimalVisitor)
}

/// `UInt64(text, radix: 10)`: an optional sign, then only ASCII digits, within range; a minus
/// sign only before a zero value (`-0` is 0, `-1` does not parse).
#[inline]
pub fn parse_decimal(text: &str) -> Option<u64> {
    let bytes = text.as_bytes();
    let (negative, digits) = match bytes.first() {
        Some(b'+') => (false, bytes.get(1..)?),
        Some(b'-') => (true, bytes.get(1..)?),
        _ => (false, bytes),
    };
    if digits.is_empty() {
        return None;
    }
    let mut value = 0u64;
    for &b in digits {
        if !b.is_ascii_digit() {
            return None;
        }
        value = value.checked_mul(10)?.checked_add(u64::from(b.saturating_sub(b'0')))?;
    }
    (!negative || value == 0).then_some(value)
}

fn null_false<'de, D: Deserializer<'de>>(deserializer: D) -> Result<bool, D::Error> {
    Ok(Option::<bool>::deserialize(deserializer)?.unwrap_or(false))
}

fn null_zero_i64<'de, D: Deserializer<'de>>(deserializer: D) -> Result<i64, D::Error> {
    Ok(Option::<i64>::deserialize(deserializer)?.unwrap_or(0))
}

fn null_vec<'de, D: Deserializer<'de>, T: Deserialize<'de>>(
    deserializer: D,
) -> Result<Vec<T>, D::Error> {
    Ok(Option::<Vec<T>>::deserialize(deserializer)?.unwrap_or_default())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::feed::{self, FeedMachine};
    use crate::new_tab;
    use crate::undo::{self, RateLimit, Waiting};
    use cmux_window_rules::closed::{Expected, UndoState};
    use serde_json::json;

    #[test]
    fn wave67a_parity_state_decimal_and_zero_alloc_helpers() {
        let max_u64 = u64::MAX;
        let max_str = max_u64.to_string();
        let item_max: ClosedItem = serde_json::from_value(json!({
            "id": "c1", "kind": "tab", "closed_at_ms": max_str
        }))
        .unwrap();
        let item_num: ClosedItem = serde_json::from_value(json!({
            "id": "c2", "kind": "tab", "closed_at_ms": max_u64
        }))
        .unwrap();
        let item_neg_zero: ClosedItem = serde_json::from_value(json!({
            "id": "c3", "kind": "tab", "closed_at_ms": "-0"
        }))
        .unwrap();
        assert_eq!(
            (item_max.closed_at_ms, item_num.closed_at_ms, item_neg_zero.closed_at_ms),
            (max_u64, max_u64, 0)
        );
        assert!(
            serde_json::from_value::<ClosedItem>(json!({
                "id": "c4", "kind": "tab", "closed_at_ms": true
            }))
            .is_err()
        );
        assert!(
            serde_json::from_value::<ClosedItem>(json!({
                "id": "c5", "kind": "tab", "closed_at_ms": [1]
            }))
            .is_err()
        );
        assert_eq!(parse_decimal("+42"), Some(42));
        assert_eq!(parse_decimal("-0"), Some(0));
        assert_eq!(parse_decimal("-1"), None);
        assert_eq!(parse_decimal("99999999999999999999999"), None);

        let machines = vec![FeedMachine {
            machine: "mac-a".into(),
            connected: true,
            loaded: true,
            tab_list_revision: max_u64,
            closed: vec!["c1".into(), "c2".into()],
        }];
        let sig = feed::signature(&machines);
        assert_eq!(sig.first().map(String::as_str), Some(format!("mac-a:{max_u64}").as_str()));
        assert!(!feed::changed(&sig, &machines));
        assert!(feed::changed(&[format!("mac-a:0{max_u64}"), "c1".into(), "c2".into()], &machines));

        assert_eq!(new_tab::percent_decode("hello%20world%2F%E2%9C%93"), "hello world/✓");
        assert_eq!(new_tab::percent_decode("bad%ZZ%2"), "bad%ZZ%2");
        assert_eq!(new_tab::percent_decode("invalid%FFutf8"), "invalid%FFutf8");
        assert_eq!(
            new_tab::title(
                "https://example.com/a%20b?q=1",
                Some("https://example.com/a%20b?q=1"),
                None,
            ),
            "example.com/a b"
        );
        assert_eq!(new_tab::abbreviate_tilde("/Users/me/proj", "/Users/me"), "~/proj");

        let mut limit = RateLimit::new(1000);
        assert!(limit.allows("undo-close", 100));
        assert!(!limit.allows("undo-close", 500));
        assert!(limit.allows("undo-close", 1100));
        assert!(!limit.allows("undo-close", 2099));
        assert!(limit.allows("undo-close", 2100));

        let state = UndoState {
            expected: vec![
                Expected {
                    token: 1,
                    tabs: vec![],
                    panes: vec![],
                    costly: false,
                    items: vec![],
                    recorded: 0,
                },
                Expected {
                    token: 2,
                    tabs: vec![],
                    panes: vec!["p1".into()],
                    costly: false,
                    items: vec![],
                    recorded: 1,
                },
                Expected {
                    token: 3,
                    tabs: vec![],
                    panes: vec!["p2".into(), "p1".into()],
                    costly: false,
                    items: vec![],
                    recorded: 2,
                },
            ],
        };
        assert_eq!(
            undo::waiting(&state),
            vec![
                Waiting { pane: String::new(), tabs: 0, daemon_tabs: 0 },
                Waiting { pane: "p1".into(), tabs: 0, daemon_tabs: 1 },
                Waiting { pane: "p1,p2".into(), tabs: 0, daemon_tabs: 2 },
            ]
        );
    }
}
