//! The tab the phone shows after the tab it showed closes under it (closed on the Mac, from
//! another phone, or by its program exiting): the tab the Mac's pane selects, so the phone
//! lands where the Mac does instead of on a rule of its own.
//!
//! The rule is the Mac's own, `cmux_focus_core::close_focus::tab` (Chrome's: the tab after
//! the closed one, else the one before it), which the daemon's `remove_surface` runs for a
//! pane's active tab. The phone keeps no opener or group relations, so the rule is
//! positional here, as in the daemon. It runs over the closed tab's pane first, as the Mac's
//! pane picks its active tab; when no tab of that pane survives (or the phone does not know
//! the pane, as with an older Mac), over the workspace's whole list as the phone showed it.
//!
//! Swift only binds: it passes the lists it showed before and after the close and shows the
//! tab this answers.

use std::collections::HashSet;

use cmux_focus_core::close_focus::{self, TabRelations};

/// One tab as the phone lists it: its id and its Mac pane's id (None: not known, e.g. an older Mac).
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ClosedTabPlace {
    pub id: String,
    pub pane: Option<String>,
}

/// The tab the phone shows after the tab it showed (`closed`) closed under it: the Mac's own
/// close-focus rule (cmux_focus_core::close_focus::tab, no opener relations: the phone keeps none)
/// over the closed tab's pane first (old pane order -> its surviving tabs), as the Mac's pane picks its
/// active tab; when no tab of that pane survives (or its pane is unknown), the same rule over the
/// workspace's whole list as the phone showed it. None when nothing survives.
///
/// `before` is the workspace's tabs as the phone showed them, `closed` included; `after` the
/// surviving tabs in their new order. A tab's pane is read from the list it is in, so a tab that
/// moved to another pane does not count as staying in the closed tab's pane. A `closed` tab that
/// is still in `after` did not close, and stays.
#[uniffi::export]
pub fn close_landing_tab(
    closed: String,
    before: Vec<ClosedTabPlace>,
    after: Vec<ClosedTabPlace>,
) -> Option<String> {
    landing(&closed, &before, &after)
}

fn landing(closed: &str, before: &[ClosedTabPlace], after: &[ClosedTabPlace]) -> Option<String> {
    if after.iter().any(|tab| tab.id == closed) {
        return Some(closed.to_owned());
    }
    let pane = before.iter().find(|tab| tab.id == closed).and_then(|tab| tab.pane.as_deref());
    if let Some(pane) = pane {
        let survivors = ids(after, Some(pane));
        if !survivors.is_empty() {
            return pick(closed, &ids(before, Some(pane)), &survivors);
        }
    }
    pick(closed, &ids(before, None), &ids(after, None))
}

/// The ids of `tabs` in order, only those of `pane` when one is named.
fn ids(tabs: &[ClosedTabPlace], pane: Option<&str>) -> Vec<String> {
    tabs.iter()
        .filter(|tab| pane.is_none() || tab.pane.as_deref() == pane)
        .map(|tab| tab.id.clone())
        .collect()
}

/// `close_focus::tab` with every survivor shown and no relations (the daemon's call).
fn pick(closed: &str, old: &[String], surviving: &[String]) -> Option<String> {
    let shown: HashSet<String> = surviving.iter().cloned().collect();
    close_focus::tab(Some(&closed.to_owned()), old, surviving, &shown, &TabRelations::<String>::default())
}

#[cfg(test)]
#[path = "close_landing_tests.rs"]
mod tests;
