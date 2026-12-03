//! Surface freshness: whether what the phone shows is current, per surface, without fetching
//! content (Leo, 2026-11-30: "Ok but just because you have a link, the ui should probably update
//! intelligently"; "Can these be safely and quickly self-updating").
//!
//! A surface is one thing the phone draws from the Mac: a chat, the chat list, a terminal.
//!
//! - **Derived, never maintained.** A [`Version`] is the surface's store's own monotonic
//!   sequence (acpmux's transcript `seq` for a chat, the list's `listSeq`, the terminal's output
//!   sequence) under the epoch that numbers it (`listEpoch`, acpmux's instance). It is read from
//!   the store in the same step as the content it numbers ([`Version::of_store`]); there is no
//!   counter here to bump, so no code path can write content and forget its version. A restart or
//!   a Mac relaunch numbers from a new epoch, and a new epoch always reads as "refetch", never as
//!   "up to date".
//! - **Pushed on change** ([`VersionPush`], the Mac): the surfaces the phone says are on screen
//!   get their new version as soon as it changes, coalesced per surface (at most one per
//!   [`PUSH_MIN_INTERVAL_MS`]) and bounded in bytes per second ([`PUSH_BYTES_PER_SEC`]); the
//!   heartbeat carries every other surface as a catch-up.
//! - **Self-updating on the phone** ([`PhoneFreshness`]): a newer version for an on-screen
//!   surface asks for the delta from the phone's cursor ([`Action::FetchAfter`]), one at a time,
//!   in order; an applied delta moves the cursor only forward, so the same delta twice is
//!   harmless. An off-screen surface only marks itself behind.
//! - **Safe under loss and reorder**: versions only move forward within an epoch; an older or
//!   repeated one is ignored; a lost one is covered by the next (each says where the store is,
//!   not what changed) or by the heartbeat; a gap is read from the cursor; a phone ahead of the
//!   Mac (the Mac's store went back) or on another epoch refetches whole.
//!
//! Cost: one update on the wire is `["c:<id>","<epoch>",<seq>]`, about 80 bytes with a 36-byte
//! chat id and a 16-byte epoch ([`Update::wire_len`]). Pushes are at most one per surface per
//! 250 ms and at most 1024 bytes per second in total (about 12 updates a second); a heartbeat's
//! catch-up is at most [`HEARTBEAT_MAX_BYTES`].

use std::collections::{BTreeMap, HashMap, HashSet};

use serde_json::Value;

/// One surface the phone draws from the Mac.
#[derive(Clone, Debug, PartialEq, Eq, Hash, PartialOrd, Ord)]
pub enum Surface {
    /// An agent chat, by acpmux session id.
    Chat(String),
    /// The chat list.
    List,
    /// A terminal, by its surface id.
    Terminal(String),
}

impl Surface {
    /// The surface's key on the wire: `c:<id>`, `l`, `t:<id>`.
    pub fn key(&self) -> String {
        match self {
            Self::Chat(id) => format!("c:{id}"),
            Self::List => "l".to_owned(),
            Self::Terminal(id) => format!("t:{id}"),
        }
    }

    /// The surface a wire key names; None for a key this build does not know.
    pub fn from_key(key: &str) -> Option<Self> {
        if key == "l" {
            return Some(Self::List);
        }
        let (kind, id) = key.split_once(':')?;
        if id.is_empty() {
            return None;
        }
        match kind {
            "c" => Some(Self::Chat(id.to_owned())),
            "t" => Some(Self::Terminal(id.to_owned())),
            _ => None,
        }
    }
}

/// Where a surface's store is: its own sequence under the epoch that numbers it.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct Version {
    epoch: String,
    seq: u64,
}

impl Version {
    /// The version of a store's content: the epoch numbering its sequence and the sequence of its
    /// newest record, read with that content. The only way to make one: nothing bumps a version.
    pub fn of_store(epoch: impl Into<String>, seq: u64) -> Self {
        Self { epoch: epoch.into(), seq }
    }

    pub fn epoch(&self) -> &str {
        &self.epoch
    }

    pub fn seq(&self) -> u64 {
        self.seq
    }

    /// `self` moves forward to `next`: a later sequence in the same epoch, or another epoch.
    fn superseded_by(&self, next: &Self) -> bool {
        self.epoch != next.epoch || next.seq > self.seq
    }
}

/// The phone's copy against the Mac's version.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Compare {
    /// The copy is the Mac's.
    Current,
    /// Same epoch, the Mac is further on: the delta after the copy's sequence is enough.
    Behind,
    /// No copy, another epoch, or a copy ahead of the Mac: read it whole.
    Refetch,
}

/// The phone's copy `held` against the Mac's version `mac`.
pub fn compare(held: Option<&Version>, mac: &Version) -> Compare {
    match held {
        Some(held) if held.epoch == mac.epoch => match held.seq.cmp(&mac.seq) {
            std::cmp::Ordering::Equal => Compare::Current,
            std::cmp::Ordering::Less => Compare::Behind,
            std::cmp::Ordering::Greater => Compare::Refetch,
        },
        _ => Compare::Refetch,
    }
}

/// What the phone does for one surface after a step.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Action {
    /// Nothing.
    None,
    /// Ask for the records after this sequence (the surface is on screen and behind).
    FetchAfter(u64),
    /// Read the surface whole (on screen, and no copy, another epoch or ahead of the Mac).
    Refetch,
}

/// What one surface shows about itself, from its own data, not the link bit.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SurfaceState {
    /// The copy is the Mac's newest.
    Live,
    /// Reading what is new; the copy on screen is as of `as_of_ms` (None: no copy yet).
    CatchingUp { as_of_ms: Option<u64> },
    /// A saved copy, as of `as_of_ms`; the Mac is reachable but this surface is not being read.
    Saved { as_of_ms: u64 },
    /// The Mac cannot be reached; the copy on screen (if any) is as of `as_of_ms`.
    Unreachable { as_of_ms: Option<u64> },
}

#[derive(Clone, Debug, Default)]
struct Entry {
    /// The copy the phone shows.
    held: Option<Version>,
    /// The newest version heard from the Mac on this link.
    mac: Option<Version>,
    on_screen: bool,
    /// A fetch for this surface is out (one at a time, so deltas apply in order).
    fetching: bool,
    /// When the copy was last known to be the Mac's (or, for a copy restored from disk, when it
    /// was saved).
    as_of_ms: Option<u64>,
}

/// The phone's view of every surface's freshness: one per Mac link.
#[derive(Debug, Default)]
pub struct PhoneFreshness {
    surfaces: HashMap<Surface, Entry>,
}

impl PhoneFreshness {
    pub fn new() -> Self {
        Self::default()
    }

    /// A saved copy of `surface` is on screen (read from disk), at `version`, saved at `saved_at_ms`.
    pub fn restored(&mut self, surface: Surface, version: Version, saved_at_ms: u64) {
        let entry = self.surfaces.entry(surface).or_default();
        if entry.held.is_none() {
            entry.held = Some(version);
            entry.as_of_ms = Some(saved_at_ms);
        }
    }

    /// `surface` came on screen or left it. Coming on screen while behind asks for the delta.
    pub fn set_on_screen(&mut self, surface: Surface, on: bool, now_ms: u64) -> Action {
        let entry = self.surfaces.entry(surface).or_default();
        entry.on_screen = on;
        if on { Self::next(entry, now_ms) } else { Action::None }
    }

    /// The Mac says `surface` is at `mac` (a push or the heartbeat).
    pub fn observe(&mut self, surface: Surface, mac: Version, now_ms: u64) -> Action {
        let entry = self.surfaces.entry(surface).or_default();
        if let Some(known) = &entry.mac {
            // Versions only move forward: an older or repeated one changes nothing.
            if !known.superseded_by(&mac) {
                return Action::None;
            }
        }
        entry.mac = Some(mac);
        Self::next(entry, now_ms)
    }

    /// A fetch for `surface` applied content whose newest record is at `version` (derived from that
    /// content). Applying the same content twice is harmless: the copy only moves forward. Asks
    /// for the next delta when the Mac is still further on.
    pub fn applied(&mut self, surface: Surface, version: Version, now_ms: u64) -> Action {
        let entry = self.surfaces.entry(surface).or_default();
        entry.fetching = false;
        let moves = entry.held.as_ref().is_none_or(|held| held.superseded_by(&version));
        if moves {
            entry.held = Some(version);
        }
        Self::next(entry, now_ms)
    }

    /// A fetch for `surface` failed: the next observation or coming on screen asks again.
    pub fn fetch_failed(&mut self, surface: &Surface) {
        if let Some(entry) = self.surfaces.get_mut(surface) {
            entry.fetching = false;
        }
    }

    /// The link dropped: nothing is being read, and the Mac's versions are no longer known (the
    /// next link's push or heartbeat says them again). Copies and their ages stay.
    pub fn link_down(&mut self) {
        for entry in self.surfaces.values_mut() {
            entry.fetching = false;
            entry.mac = None;
        }
    }

    /// What `surface` shows about itself.
    pub fn state(&self, surface: &Surface, link_up: bool) -> SurfaceState {
        let Some(entry) = self.surfaces.get(surface) else {
            return if link_up {
                SurfaceState::CatchingUp { as_of_ms: None }
            } else {
                SurfaceState::Unreachable { as_of_ms: None }
            };
        };
        if !link_up {
            return SurfaceState::Unreachable { as_of_ms: entry.as_of_ms };
        }
        let Some(mac) = &entry.mac else {
            // Linked, but this surface's version is not known yet: not "live".
            return SurfaceState::CatchingUp { as_of_ms: entry.as_of_ms };
        };
        match compare(entry.held.as_ref(), mac) {
            Compare::Current => SurfaceState::Live,
            _ if entry.fetching || entry.on_screen => SurfaceState::CatchingUp { as_of_ms: entry.as_of_ms },
            _ => match entry.as_of_ms {
                Some(as_of_ms) => SurfaceState::Saved { as_of_ms },
                None => SurfaceState::CatchingUp { as_of_ms: None },
            },
        }
    }

    /// The surfaces on screen that are behind, with what each asks for (a link that came back).
    pub fn on_screen_behind(&mut self, now_ms: u64) -> Vec<(Surface, Action)> {
        let mut out = Vec::new();
        for (surface, entry) in &mut self.surfaces {
            if entry.on_screen {
                let action = Self::next(entry, now_ms);
                if action != Action::None {
                    out.push((surface.clone(), action));
                }
            }
        }
        out.sort_by(|a, b| a.0.cmp(&b.0));
        out
    }

    fn next(entry: &mut Entry, now_ms: u64) -> Action {
        let Some(mac) = &entry.mac else { return Action::None };
        let action = match compare(entry.held.as_ref(), mac) {
            Compare::Current => {
                entry.as_of_ms = Some(now_ms);
                return Action::None;
            }
            Compare::Behind => Action::FetchAfter(entry.held.as_ref().map_or(0, Version::seq)),
            Compare::Refetch => Action::Refetch,
        };
        if !entry.on_screen || entry.fetching {
            return Action::None;
        }
        entry.fetching = true;
        action
    }
}

/// The least time between two pushes of one surface's version.
pub const PUSH_MIN_INTERVAL_MS: u64 = 250;
/// The most bytes of pushed versions in one second, every surface together.
pub const PUSH_BYTES_PER_SEC: usize = 1024;
/// The most bytes one heartbeat's catch-up carries.
pub const HEARTBEAT_MAX_BYTES: usize = 4096;

/// One surface's version on the wire.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Update {
    pub surface: Surface,
    pub version: Version,
}

impl Update {
    /// Its bytes in [`encode`]'s array: `["<key>","<epoch>",<seq>]` and a separator.
    pub fn wire_len(&self) -> usize {
        self.to_value().to_string().len() + 1
    }

    fn to_value(&self) -> Value {
        serde_json::json!([self.surface.key(), self.version.epoch, self.version.seq])
    }
}

/// `{"v":[["c:s1","e1",42],...]}`: the versions of one push or heartbeat.
pub fn encode(updates: &[Update]) -> String {
    serde_json::json!({ "v": updates.iter().map(Update::to_value).collect::<Vec<_>>() }).to_string()
}

/// The versions in an [`encode`]d message; entries this build cannot read are skipped.
pub fn decode(text: &str) -> Vec<Update> {
    let Ok(value) = serde_json::from_str::<Value>(text) else { return Vec::new() };
    let Some(items) = value.get("v").and_then(Value::as_array) else { return Vec::new() };
    items
        .iter()
        .filter_map(|item| {
            let surface = Surface::from_key(item.get(0)?.as_str()?)?;
            let epoch = item.get(1)?.as_str()?;
            let seq = item.get(2)?.as_u64()?;
            Some(Update { surface, version: Version::of_store(epoch, seq) })
        })
        .collect()
}

/// The Mac's side: which versions to push to one phone, and when.
#[derive(Debug, Default)]
pub struct VersionPush {
    on_screen: HashSet<Surface>,
    /// The newest version of each changed on-screen surface not pushed yet.
    pending: BTreeMap<Surface, Version>,
    /// What each surface was last told at, and when (ms).
    told: HashMap<Surface, (Version, u64)>,
    window_start_ms: u64,
    window_bytes: usize,
}

impl VersionPush {
    pub fn new() -> Self {
        Self::default()
    }

    /// The surfaces the phone says are on screen now (replaces the last set).
    pub fn set_on_screen(&mut self, surfaces: impl IntoIterator<Item = Surface>) {
        self.on_screen = surfaces.into_iter().collect();
        self.pending.retain(|surface, _| self.on_screen.contains(surface));
    }

    /// `surface`'s store wrote content at `version`. Kept for the next [`Self::due`] when the
    /// surface is on screen (the newest only: a burst is one push); the heartbeat tells the rest.
    pub fn changed(&mut self, surface: Surface, version: Version) {
        if !self.on_screen.contains(&surface) {
            return;
        }
        if let Some((told, _)) = self.told.get(&surface)
            && !told.superseded_by(&version)
        {
            return;
        }
        match self.pending.get(&surface) {
            Some(pending) if !pending.superseded_by(&version) => {}
            _ => {
                self.pending.insert(surface, version);
            }
        }
    }

    /// The pushes due at `now_ms`: each pending surface not told within [`PUSH_MIN_INTERVAL_MS`],
    /// within [`PUSH_BYTES_PER_SEC`]. What does not fit stays pending.
    pub fn due(&mut self, now_ms: u64) -> Vec<Update> {
        if now_ms.saturating_sub(self.window_start_ms) >= 1000 {
            self.window_start_ms = now_ms;
            self.window_bytes = 0;
        }
        let mut out = Vec::new();
        let ready: Vec<Surface> = self
            .pending
            .keys()
            .filter(|surface| {
                self.told
                    .get(*surface)
                    .is_none_or(|(_, at)| now_ms.saturating_sub(*at) >= PUSH_MIN_INTERVAL_MS)
            })
            .cloned()
            .collect();
        for surface in ready {
            let Some(version) = self.pending.get(&surface).cloned() else { continue };
            let update = Update { surface: surface.clone(), version };
            let len = update.wire_len();
            if self.window_bytes + len > PUSH_BYTES_PER_SEC {
                break;
            }
            self.window_bytes += len;
            self.pending.remove(&surface);
            self.told.insert(surface, (update.version.clone(), now_ms));
            out.push(update);
        }
        out
    }

    /// The heartbeat's catch-up at `now_ms`: every surface in `current` whose version differs from
    /// what was last told, at most [`HEARTBEAT_MAX_BYTES`] (the rest go on the next heartbeat).
    pub fn heartbeat(
        &mut self,
        current: impl IntoIterator<Item = (Surface, Version)>,
        now_ms: u64,
    ) -> Vec<Update> {
        let mut out = Vec::new();
        let mut bytes = 0;
        for (surface, version) in current {
            if self.told.get(&surface).is_some_and(|(told, _)| told == &version) {
                continue;
            }
            let update = Update { surface: surface.clone(), version: version.clone() };
            let len = update.wire_len();
            if bytes + len > HEARTBEAT_MAX_BYTES {
                break;
            }
            bytes += len;
            self.pending.remove(&surface);
            self.told.insert(surface, (version, now_ms));
            out.push(update);
        }
        out
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn chat(id: &str) -> Surface {
        Surface::Chat(id.to_owned())
    }

    fn v(epoch: &str, seq: u64) -> Version {
        Version::of_store(epoch, seq)
    }

    #[test]
    fn keys_round_trip_and_unknown_kinds_are_skipped() {
        for surface in [chat("s1"), Surface::List, Surface::Terminal("7".to_owned())] {
            assert_eq!(Surface::from_key(&surface.key()), Some(surface));
        }
        assert_eq!(Surface::from_key("x:1"), None);
        assert_eq!(Surface::from_key("c:"), None);
    }

    #[test]
    fn an_on_screen_surface_behind_fetches_its_delta_and_an_off_screen_one_only_marks_itself() {
        let mut phone = PhoneFreshness::new();
        phone.restored(chat("open"), v("e1", 10), 1_000);
        phone.restored(chat("away"), v("e1", 10), 1_000);
        assert_eq!(phone.set_on_screen(chat("open"), true, 2_000), Action::None);
        assert_eq!(phone.observe(chat("open"), v("e1", 14), 2_000), Action::FetchAfter(10));
        assert_eq!(phone.observe(chat("away"), v("e1", 14), 2_000), Action::None);
        assert_eq!(phone.state(&chat("away"), true), SurfaceState::Saved { as_of_ms: 1_000 });
        assert_eq!(phone.state(&chat("open"), true), SurfaceState::CatchingUp { as_of_ms: Some(1_000) });
        assert_eq!(phone.applied(chat("open"), v("e1", 14), 2_500), Action::None);
        assert_eq!(phone.state(&chat("open"), true), SurfaceState::Live);
        // Opened later, the other one asks for its delta then.
        assert_eq!(phone.set_on_screen(chat("away"), true, 3_000), Action::FetchAfter(10));
    }

    #[test]
    fn duplicate_and_reordered_updates_change_nothing() {
        let mut phone = PhoneFreshness::new();
        phone.restored(chat("s"), v("e1", 5), 0);
        phone.set_on_screen(chat("s"), true, 0);
        assert_eq!(phone.observe(chat("s"), v("e1", 9), 10), Action::FetchAfter(5));
        // The same push again, and an older one arriving late: nothing, and no second fetch.
        assert_eq!(phone.observe(chat("s"), v("e1", 9), 11), Action::None);
        assert_eq!(phone.observe(chat("s"), v("e1", 7), 12), Action::None);
        // A newer one while the fetch is out waits for it: deltas apply in order.
        assert_eq!(phone.observe(chat("s"), v("e1", 12), 13), Action::None);
        // The fetch landed at 9; the Mac is at 12: the next delta, from 9.
        assert_eq!(phone.applied(chat("s"), v("e1", 9), 14), Action::FetchAfter(9));
        // The same delta applied twice is harmless, and an older one never moves the copy back.
        assert_eq!(phone.applied(chat("s"), v("e1", 12), 15), Action::None);
        assert_eq!(phone.applied(chat("s"), v("e1", 12), 16), Action::None);
        assert_eq!(phone.applied(chat("s"), v("e1", 9), 17), Action::None);
        assert_eq!(phone.state(&chat("s"), true), SurfaceState::Live);
    }

    #[test]
    fn a_restart_mid_stream_refetches_and_never_reads_as_up_to_date() {
        let mut phone = PhoneFreshness::new();
        phone.restored(chat("s"), v("e1", 40), 0);
        phone.set_on_screen(chat("s"), true, 0);
        // The Mac relaunched: a new epoch whose sequence is lower, or even equal, is not "current".
        assert_eq!(phone.observe(chat("s"), v("e2", 40), 10), Action::Refetch);
        assert_eq!(phone.state(&chat("s"), true), SurfaceState::CatchingUp { as_of_ms: Some(0) });
        assert_eq!(phone.applied(chat("s"), v("e2", 3), 20), Action::FetchAfter(3));
        assert_eq!(phone.applied(chat("s"), v("e2", 40), 30), Action::None);
        assert_eq!(phone.state(&chat("s"), true), SurfaceState::Live);
    }

    #[test]
    fn a_phone_ahead_of_the_mac_refetches() {
        let mut phone = PhoneFreshness::new();
        phone.restored(chat("s"), v("e1", 50), 0);
        phone.set_on_screen(chat("s"), true, 0);
        assert_eq!(phone.observe(chat("s"), v("e1", 20), 10), Action::Refetch);
    }

    #[test]
    fn linked_is_not_live_until_the_surface_itself_is_current() {
        let mut phone = PhoneFreshness::new();
        phone.restored(Surface::Terminal("t".to_owned()), v("e1", 3), 500);
        let terminal = Surface::Terminal("t".to_owned());
        assert_eq!(phone.state(&terminal, true), SurfaceState::CatchingUp { as_of_ms: Some(500) });
        phone.observe(terminal.clone(), v("e1", 3), 900);
        assert_eq!(phone.state(&terminal, true), SurfaceState::Live);
        phone.link_down();
        assert_eq!(phone.state(&terminal, false), SurfaceState::Unreachable { as_of_ms: Some(900) });
        // Back up, the surface is not live again until the Mac says its version.
        assert_eq!(phone.state(&terminal, true), SurfaceState::CatchingUp { as_of_ms: Some(900) });
    }

    #[test]
    fn a_burst_of_changes_is_one_push_per_surface_per_interval() {
        let mut mac = VersionPush::new();
        mac.set_on_screen([chat("s")]);
        for seq in 1..=100 {
            mac.changed(chat("s"), v("e1", seq));
        }
        assert_eq!(mac.due(0), vec![Update { surface: chat("s"), version: v("e1", 100) }]);
        mac.changed(chat("s"), v("e1", 101));
        assert!(mac.due(100).is_empty(), "within the interval: held");
        assert_eq!(mac.due(250), vec![Update { surface: chat("s"), version: v("e1", 101) }]);
        // Off screen: nothing pushed; the heartbeat tells it.
        mac.changed(chat("away"), v("e1", 7));
        assert!(mac.due(600).is_empty());
        let caught = mac.heartbeat([(chat("away"), v("e1", 7)), (chat("s"), v("e1", 101))], 700);
        assert_eq!(caught, vec![Update { surface: chat("away"), version: v("e1", 7) }]);
    }

    #[test]
    fn pushes_stay_within_their_bytes_per_second() {
        let mut mac = VersionPush::new();
        let surfaces: Vec<Surface> = (0..100).map(|n| chat(&format!("{n:036}"))).collect();
        mac.set_on_screen(surfaces.clone());
        for surface in &surfaces {
            mac.changed(surface.clone(), v("0123456789abcdef", 123_456));
        }
        let first = mac.due(0);
        let bytes: usize = first.iter().map(Update::wire_len).sum();
        assert!(!first.is_empty() && bytes <= PUSH_BYTES_PER_SEC, "{bytes} bytes");
        assert!(first[0].wire_len() <= 90, "one update is about 80 bytes: {}", first[0].wire_len());
        assert!(mac.due(500).is_empty(), "the second's budget is spent");
        assert!(!mac.due(1_000).is_empty(), "the next second goes on");
    }

    #[test]
    fn encode_and_decode_round_trip_and_skip_what_they_cannot_read() {
        let updates = vec![
            Update { surface: chat("s1"), version: v("e1", 42) },
            Update { surface: Surface::List, version: v("le", 7) },
        ];
        let text = encode(&updates);
        assert_eq!(decode(&text), updates);
        assert_eq!(
            decode(r#"{"v":[["z:1","e",1],["c:s","e",-1],["l","e",3]]}"#),
            vec![Update { surface: Surface::List, version: v("e", 3) }]
        );
        assert!(decode("not json").is_empty());
    }
}
