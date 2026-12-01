//! The phone's surface freshness over FFI ([`cmux_mobile_link::surface_freshness`]): every rule
//! (what is behind, what to fetch, what a surface says about itself, which chats stay fresh off
//! screen) is the Rust module's; Swift feeds it the Mac's `surface-versions` messages and what each
//! fetch applied, and does what it says.

use std::sync::{Mutex, MutexGuard, PoisonError};

use cmux_mobile_link::surface_freshness::{
    self, Action, BACKGROUND_CHATS, Focus, PhoneFreshness, Surface, SurfaceState, Version,
};

/// What the phone does for one surface.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum FreshnessAction {
    /// Read the records after `after_seq`.
    FetchAfter { after_seq: u64 },
    /// Read the surface whole.
    Refetch,
}

/// One surface's next step: its wire key (`c:<id>`, `l`, `t:<id>`) and the action.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FreshnessStep {
    pub key: String,
    pub action: FreshnessAction,
}

/// What a surface shows about itself.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FreshnessState {
    Live,
    CatchingUp { as_of_ms: Option<u64> },
    Saved { as_of_ms: u64 },
    Unreachable { as_of_ms: Option<u64> },
}

impl From<SurfaceState> for FreshnessState {
    fn from(state: SurfaceState) -> Self {
        match state {
            SurfaceState::Live => Self::Live,
            SurfaceState::CatchingUp { as_of_ms } => Self::CatchingUp { as_of_ms },
            SurfaceState::Saved { as_of_ms } => Self::Saved { as_of_ms },
            SurfaceState::Unreachable { as_of_ms } => Self::Unreachable { as_of_ms },
        }
    }
}

fn step(surface: Surface, action: Action) -> Option<FreshnessStep> {
    let action = match action {
        Action::None => return None,
        Action::FetchAfter(after_seq) => FreshnessAction::FetchAfter { after_seq },
        Action::Refetch => FreshnessAction::Refetch,
    };
    Some(FreshnessStep { key: surface.key(), action })
}

/// The chats kept fresh off screen: `pinned` first, then the newest of `recent_first`, at most
/// [`BACKGROUND_CHATS`] of those (Leo: "we need to cap a few dozen based off recency").
#[uniffi::export]
pub fn surface_freshness_background_chats(recent_first: Vec<String>, pinned: Vec<String>) -> Vec<String> {
    surface_freshness::background_chats(
        recent_first.iter().map(String::as_str),
        pinned.iter().map(String::as_str),
    )
}

/// [`BACKGROUND_CHATS`].
#[uniffi::export]
pub fn surface_freshness_background_chat_limit() -> u32 {
    BACKGROUND_CHATS as u32
}

/// The focus message (and the channel's open args) for `on_screen` keys and `pinned` chat ids.
#[uniffi::export]
pub fn surface_freshness_focus_message(on_screen: Vec<String>, pinned: Vec<String>) -> String {
    let on_screen = on_screen.iter().filter_map(|key| Surface::from_key(key)).collect();
    Focus { on_screen, pinned }.encode()
}

/// One Mac link's freshness on the phone.
#[derive(uniffi::Object, Default)]
pub struct SurfaceFreshness {
    inner: Mutex<PhoneFreshness>,
}

impl SurfaceFreshness {
    fn inner(&self) -> MutexGuard<'_, PhoneFreshness> {
        self.inner.lock().unwrap_or_else(PoisonError::into_inner)
    }
}

#[uniffi::export]
impl SurfaceFreshness {
    #[uniffi::constructor]
    pub fn new() -> Self {
        Self::default()
    }

    /// One `surface-versions` message from the Mac: the fetches it asks for, in order.
    pub fn mac_said(&self, message: String, now_ms: u64) -> Vec<FreshnessStep> {
        let mut inner = self.inner();
        surface_freshness::decode(&message)
            .into_iter()
            .filter_map(|update| {
                let action = inner.observe(update.surface.clone(), update.version, now_ms);
                step(update.surface, action)
            })
            .collect()
    }

    /// `key` came on screen or left it.
    pub fn set_on_screen(&self, key: String, on: bool, now_ms: u64) -> Option<FreshnessStep> {
        let surface = Surface::from_key(&key)?;
        let action = self.inner().set_on_screen(surface.clone(), on, now_ms);
        step(surface, action)
    }

    /// A fetch of `key` applied content whose store stands at `epoch`/`seq` (read from that
    /// content: a chat's attach reply `lastSeq`, the list's `listEpoch`/`listSeq`).
    pub fn applied(&self, key: String, epoch: String, seq: u64, now_ms: u64) -> Option<FreshnessStep> {
        let surface = Surface::from_key(&key)?;
        let action = self.inner().applied(surface.clone(), Version::of_store(epoch, seq), now_ms);
        step(surface, action)
    }

    /// A saved copy of `key` is on screen, as of `saved_at_ms`.
    pub fn restored(&self, key: String, epoch: String, seq: u64, saved_at_ms: u64) {
        if let Some(surface) = Surface::from_key(&key) {
            self.inner().restored(surface, Version::of_store(epoch, seq), saved_at_ms);
        }
    }

    /// A fetch of `key` failed.
    pub fn fetch_failed(&self, key: String) {
        if let Some(surface) = Surface::from_key(&key) {
            self.inner().fetch_failed(&surface);
        }
    }

    /// The link dropped.
    pub fn link_down(&self) {
        self.inner().link_down();
    }

    /// The on-screen surfaces that are behind (a link that came back).
    pub fn on_screen_behind(&self, now_ms: u64) -> Vec<FreshnessStep> {
        self.inner().on_screen_behind(now_ms).into_iter().filter_map(|(s, a)| step(s, a)).collect()
    }

    /// What `key` shows about itself.
    pub fn state(&self, key: String, link_up: bool) -> FreshnessState {
        let surface = Surface::from_key(&key).unwrap_or(Surface::List);
        self.inner().state(&surface, link_up).into()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_pushed_version_for_an_on_screen_chat_asks_for_its_delta_once() {
        let fresh = SurfaceFreshness::new();
        fresh.restored("c:s1".into(), "E".into(), 10, 5);
        assert_eq!(fresh.set_on_screen("c:s1".into(), true, 6), None);
        let steps = fresh.mac_said(r#"{"v":[["c:s1","E",12],["c:s2","E",3]]}"#.into(), 7);
        assert_eq!(
            steps,
            vec![FreshnessStep { key: "c:s1".into(), action: FreshnessAction::FetchAfter { after_seq: 10 } }]
        );
        // The same push again: the fetch is already out.
        assert!(fresh.mac_said(r#"{"v":[["c:s1","E",12]]}"#.into(), 8).is_empty());
        assert_eq!(fresh.state("c:s1".into(), true), FreshnessState::CatchingUp { as_of_ms: Some(5) });
        assert_eq!(fresh.applied("c:s1".into(), "E".into(), 12, 9), None);
        assert_eq!(fresh.state("c:s1".into(), true), FreshnessState::Live);
    }

    #[test]
    fn the_background_set_is_capped() {
        let recent: Vec<String> = (0..500).map(|n| format!("s{n}")).collect();
        let set = surface_freshness_background_chats(recent, vec!["p".into()]);
        assert_eq!(set.len(), BACKGROUND_CHATS + 1);
        assert_eq!(set[0], "p");
        assert_eq!(
            surface_freshness_focus_message(vec!["l".into(), "x".into()], vec![]),
            r#"{"onScreen":["l"],"pinned":[]}"#
        );
    }
}
