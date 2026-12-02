//! The phone's paging core for Swift (`cmux-mobile-paging`): `PagedWindowCore`, one list's
//! window from one Mac (workspaces, notifications, Home), and `FeedPagerCore`, the Feed's merge of
//! its sources. Swift sends the requests these build, hands back the replies, and applies the
//! edits they return to its PagedList model; every rule is here.
//!
//! Calls are cheap and take one lock: the app makes them on the main actor.

use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use cmux_mobile_paging::edits::Edit;
use cmux_mobile_paging::feed_pager::{Card, FeedPager, Merge, Why};
use cmux_mobile_paging::paged_window::{
    Applied, Config, Layout, Outcome, PagedWindow, Place, ReadKind, RowPlace, Want,
};
use cmux_mobile_paging::wire;

/// Which list a window pages: its rows' id key and whether sticky rows are drawn first.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum PagedListKind {
    /// `workspace.list`: rows keyed `resource_id`, Needs You and pinned rows drawn above the rest.
    Workspaces,
    /// `notification.list`: rows keyed `id`, in the list's own order.
    Notifications,
    /// `home.list`: rows keyed `id`, sticky rows drawn above the rest.
    Home,
}

/// What a read asks for, from the least to the most a read covers.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum PagedReadKind {
    /// The rows that entered the band since they were last checked (the reader scrolled).
    Band,
    /// Every held row the phone checks (an event, a reconnect).
    Check,
    /// The next page past the prefix.
    Page,
    /// A check that reads the top rows' bodies again (pull to refresh).
    Refresh,
    /// The first window.
    First,
}

/// The read to start next, if any, and whether it skips the coalescing wait.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Record)]
pub struct PagedWant {
    pub read: Option<PagedReadKind>,
    pub urgent: bool,
}

/// A request to send: `window_json` is the list command's `window` object.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct PagedRead {
    pub seq: u64,
    pub kind: PagedReadKind,
    pub window_json: String,
}

/// One edit of the drawn order, in PagedList's vocabulary.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum PagedEdit {
    Remove {
        ids: Vec<String>,
    },
    /// New rows, in order, right below `after` (at the top when `None`).
    Insert {
        ids: Vec<String>,
        after: Option<String>,
    },
    /// A row moves right below `after` (to the top when `None`).
    Move {
        id: String,
        after: Option<String>,
    },
    /// Rows whose bodies came again, in place.
    Update {
        ids: Vec<String>,
    },
}

/// Where a body belongs.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum PagedBodyPlace {
    Prefix,
    Sticky,
    Needed,
}

/// A row's body as the reply sent it: the row's JSON, with its `digest` and `place`.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct PagedBody {
    pub id: String,
    pub place: PagedBodyPlace,
    pub json: String,
}

/// A listed row that left the window, and the daemon's reason (`closed`, `filtered`, `outside`).
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct PagedLeft {
    pub id: String,
    pub why: String,
}

/// What became of a reply.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum PagedOutcome {
    Applied,
    Unchanged,
    /// It answered a read that is no longer in flight: nothing applied.
    Dropped,
    /// The reply has no `window`: this Mac does not page this list; keep the whole-list path.
    NotPaged,
    /// The window was dropped and is read again from the start (its edits remove every row).
    Reset {
        why: String,
    },
    /// The reply could not be read.
    Failed {
        why: String,
    },
}

/// A reply applied.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct PagedApplied {
    pub outcome: PagedOutcome,
    /// The drawn order's edits, in order.
    pub edits: Vec<PagedEdit>,
    /// A page read's new rows, appended at the end of the drawn order.
    pub page: Vec<String>,
    /// Every body the reply carried.
    pub bodies: Vec<PagedBody>,
    pub left: Vec<PagedLeft>,
    /// The `position` the read began with.
    pub position: u64,
    pub next: PagedWant,
}

/// A sticky row and its reason (`needs_you`, `pinned`, `home`, ...).
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct PagedSticky {
    pub id: String,
    pub why: String,
}

/// Where a held row is.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum PagedRowPlace {
    Sticky { why: String },
    Prefix,
    Needed,
}

/// The answer for one needed id: `answered` once a reply named it, and the row that holds it.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct PagedNeeded {
    pub answered: bool,
    pub row: Option<String>,
}

/// The phone's own Needs You move of a held row, and the check that confirms it.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct PagedLocalMove {
    pub edits: Vec<PagedEdit>,
    pub next: PagedWant,
}

#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error, uniffi::Error)]
pub enum PagedWindowError {
    #[error("{message}")]
    Invalid { message: String },
}

/// One list's window from one Mac.
#[derive(Debug, uniffi::Object)]
pub struct PagedWindowCore {
    window: Mutex<PagedWindow>,
}

#[uniffi::export]
impl PagedWindowCore {
    /// A window on `list`, reading `page` rows a page (1 to 200).
    #[uniffi::constructor]
    pub fn new(list: PagedListKind, page: u32) -> Arc<Self> {
        let mut config = match list {
            PagedListKind::Workspaces => Config::workspaces(),
            PagedListKind::Notifications => Config::notifications(),
            PagedListKind::Home => Config::home(),
        };
        config.page = page as usize;
        Arc::new(Self { window: Mutex::new(PagedWindow::new(config)) })
    }

    /// A window on a list keyed `id_key`, sticky rows drawn first when `sticky_first`.
    #[uniffi::constructor]
    pub fn custom(id_key: String, sticky_first: bool, page: u32) -> Arc<Self> {
        let layout = if sticky_first { Layout::StickyFirst } else { Layout::Prefix };
        let config = Config { id_key, layout, page: page as usize };
        Arc::new(Self { window: Mutex::new(PagedWindow::new(config)) })
    }

    /// The rows the list draws, top to bottom.
    pub fn drawn(&self) -> Vec<String> {
        self.lock().drawn()
    }

    pub fn place_of(&self, id: String) -> Option<PagedRowPlace> {
        self.lock().place_of(&id).map(|place| match place {
            RowPlace::Sticky(why) => PagedRowPlace::Sticky { why },
            RowPlace::Prefix => PagedRowPlace::Prefix,
            RowPlace::Needed => PagedRowPlace::Needed,
        })
    }

    pub fn sticky(&self) -> Vec<PagedSticky> {
        self.lock().sticky().into_iter().map(|(id, why)| PagedSticky { id, why }).collect()
    }

    /// The held prefix, in the Mac's order.
    pub fn prefix(&self) -> Vec<String> {
        self.lock().prefix().to_vec()
    }

    /// The digest of the body held for `id` (16 hex digits), or `None` for a placeholder.
    pub fn digest(&self, id: String) -> Option<String> {
        self.lock().digest(&id).map(wire::digest_text)
    }

    /// Which row holds the id `key` of kind `kind` (`workspaces`, `surfaces`, `tabs`, `sessions`).
    pub fn needed(&self, kind: String, key: String) -> PagedNeeded {
        match self.lock().needed(&kind, &key) {
            Some(row) => PagedNeeded { answered: true, row },
            None => PagedNeeded { answered: false, row: None },
        }
    }

    pub fn loaded(&self) -> bool {
        self.lock().loaded()
    }

    pub fn count(&self) -> u64 {
        self.lock().count() as u64
    }

    /// The list's length at the last reply.
    pub fn total(&self) -> u64 {
        self.lock().total() as u64
    }

    /// Rows past the prefix exist.
    pub fn more(&self) -> bool {
        self.lock().more()
    }

    pub fn registry_id(&self) -> Option<String> {
        self.lock().registry_id().map(str::to_owned)
    }

    /// The reply fields the window does not read itself (`edges`, `groups`, `needs_you_total`,
    /// ...), as one JSON object.
    pub fn extras_json(&self) -> String {
        serde_json::Value::Object(self.lock().extras().clone()).to_string()
    }

    /// The line the list's command goes over now (a reconnect is a new line).
    pub fn set_line(&self, line: u64) -> PagedWant {
        want(self.lock().set_line(line))
    }

    /// The drawn row at the reader's top.
    pub fn reading(&self, row: Option<String>) -> PagedWant {
        want(self.lock().reading(row.as_deref()))
    }

    /// The ids the window must hold, as JSON (`{"workspaces": [...], "surfaces": [...]}`).
    pub fn set_need(&self, need_json: String) -> Result<PagedWant, PagedWindowError> {
        let need = parse(&need_json)?;
        self.lock().set_need(&need).map(want).map_err(invalid)
    }

    /// The list's own request fields, as one JSON object (`query`, `filter`, `shape`, ...).
    pub fn set_params(&self, params_json: String) -> Result<PagedWant, PagedWindowError> {
        let params = parse(&params_json)?;
        self.lock().set_params(&params).map(want).map_err(invalid)
    }

    /// A held row entered (`on`) or left Needs You on the phone's own evidence.
    pub fn needs_you(&self, row: String, on: bool) -> PagedLocalMove {
        let (edits, next) = self.lock().needs_you(&row, on);
        PagedLocalMove { edits: edits.into_iter().map(edit).collect(), next: want(next) }
    }

    /// The list dropped these rows' bodies from memory.
    pub fn forget(&self, rows: Vec<String>) -> PagedWant {
        want(self.lock().forget(&rows))
    }

    /// Drops the window: the rows it drew, for the list to remove.
    pub fn reset(&self) -> Vec<String> {
        self.lock().reset()
    }

    /// Milliseconds to wait before a check read starts.
    pub fn check_delay(&self, urgent: bool, now_ms: u64) -> u64 {
        self.lock().check_delay(urgent, now_ms)
    }

    /// The request for a read of `kind`, or `None` while another is in flight (a check asked for
    /// then comes back in that reply's `next`).
    pub fn begin(&self, kind: PagedReadKind, position: u64, now_ms: u64) -> Option<PagedRead> {
        let read = self.lock().begin(read_kind(kind), position, now_ms)?;
        Some(PagedRead {
            seq: read.seq,
            kind: paged_read_kind(read.kind),
            window_json: read.window.to_string(),
        })
    }

    /// The read `seq` got no reply.
    pub fn fail(&self, seq: u64) -> PagedWant {
        want(self.lock().fail(seq))
    }

    /// Applies the list command's whole reply to read `seq`.
    pub fn apply(&self, seq: u64, reply_json: String) -> PagedApplied {
        applied(self.lock().apply(seq, &reply_json))
    }
}

impl PagedWindowCore {
    fn lock(&self) -> MutexGuard<'_, PagedWindow> {
        self.window.lock().unwrap_or_else(PoisonError::into_inner)
    }
}

fn parse(json: &str) -> Result<serde_json::Value, PagedWindowError> {
    serde_json::from_str(json).map_err(|error| PagedWindowError::Invalid { message: error.to_string() })
}

fn invalid(message: String) -> PagedWindowError {
    PagedWindowError::Invalid { message }
}

fn read_kind(kind: PagedReadKind) -> ReadKind {
    match kind {
        PagedReadKind::Band => ReadKind::Band,
        PagedReadKind::Check => ReadKind::Check,
        PagedReadKind::Page => ReadKind::Page,
        PagedReadKind::Refresh => ReadKind::Refresh,
        PagedReadKind::First => ReadKind::First,
    }
}

fn paged_read_kind(kind: ReadKind) -> PagedReadKind {
    match kind {
        ReadKind::Band => PagedReadKind::Band,
        ReadKind::Check => PagedReadKind::Check,
        ReadKind::Page => PagedReadKind::Page,
        ReadKind::Refresh => PagedReadKind::Refresh,
        ReadKind::First => PagedReadKind::First,
    }
}

fn want(want: Want) -> PagedWant {
    PagedWant { read: want.read.map(paged_read_kind), urgent: want.urgent }
}

fn edit(edit: Edit) -> PagedEdit {
    match edit {
        Edit::Remove(ids) => PagedEdit::Remove { ids },
        Edit::Insert { ids, after } => PagedEdit::Insert { ids, after },
        Edit::Move { id, after } => PagedEdit::Move { id, after },
        Edit::Update(ids) => PagedEdit::Update { ids },
    }
}

fn applied(applied: Applied) -> PagedApplied {
    let outcome = match applied.outcome {
        Outcome::Applied => PagedOutcome::Applied,
        Outcome::Unchanged => PagedOutcome::Unchanged,
        Outcome::Dropped => PagedOutcome::Dropped,
        Outcome::NotPaged => PagedOutcome::NotPaged,
        Outcome::Reset(why) => PagedOutcome::Reset { why },
        Outcome::Failed(why) => PagedOutcome::Failed { why },
    };
    PagedApplied {
        outcome,
        edits: applied.edits.into_iter().map(edit).collect(),
        page: applied.page,
        bodies: applied
            .bodies
            .into_iter()
            .map(|body| PagedBody {
                id: body.id,
                place: match body.place {
                    Place::Prefix => PagedBodyPlace::Prefix,
                    Place::Sticky => PagedBodyPlace::Sticky,
                    Place::Needed => PagedBodyPlace::Needed,
                },
                json: body.json,
            })
            .collect(),
        left: applied.left.into_iter().map(|(id, why)| PagedLeft { id, why }).collect(),
        position: applied.position,
        next: want(applied.next),
    }
}

// MARK: The Feed

/// One card of a Feed source: its id and its key (milliseconds; newer is larger).
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FeedPagerCard {
    pub id: String,
    pub key: i64,
}

/// Why a source should be read.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FeedPagerWhy {
    /// It has not answered its first page.
    First,
    /// It is late: it reads back toward the shown bottom.
    Backfill,
    /// The reader nears the end and this source holds the cutoff.
    More,
}

/// A page to ask a source for.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FeedPagerAsk {
    pub source: String,
    pub why: FeedPagerWhy,
}

/// The shown list's edits from one call, and the "N new" pill after it.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FeedPagerMerge {
    pub edits: Vec<PagedEdit>,
    pub pill: u32,
}

/// The Feed's merged list over its sources (one per linked Mac and kind).
#[derive(Debug, Default, uniffi::Object)]
pub struct FeedPagerCore {
    pager: Mutex<FeedPager>,
}

#[uniffi::export]
impl FeedPagerCore {
    #[uniffi::constructor]
    pub fn new() -> Arc<Self> {
        Arc::new(Self::default())
    }

    /// A source joins: it counts, and owes its first page from `now_ms`.
    pub fn add_source(&self, id: String, now_ms: u64) {
        self.lock().add_source(&id, now_ms);
    }

    /// A source leaves: it stops holding the cutoff (its cards stay until removed).
    pub fn remove_source(&self, id: String) -> FeedPagerMerge {
        merge(self.lock().remove_source(&id))
    }

    /// A page was asked of `source` at `now_ms`.
    pub fn asked(&self, source: String, now_ms: u64) {
        self.lock().asked(&source, now_ms);
    }

    /// `source` answered a page (`more` when older pages exist; an empty page ends it).
    pub fn page(&self, source: String, cards: Vec<FeedPagerCard>, more: bool, now_ms: u64) -> FeedPagerMerge {
        merge(self.lock().page(&source, &cards_of(cards), more, now_ms))
    }

    /// Cards that arrived live (new ones, or a card's new key).
    pub fn arrive(&self, cards: Vec<FeedPagerCard>, now_ms: u64) -> FeedPagerMerge {
        merge(self.lock().arrive(&cards_of(cards), now_ms))
    }

    /// Cards that left.
    pub fn remove(&self, ids: Vec<String>) -> FeedPagerMerge {
        merge(self.lock().remove(&ids))
    }

    /// The top and bottom rows on screen, and whether the reader is at the top.
    pub fn viewport(&self, top: Option<String>, bottom: Option<String>, at_top: bool) -> FeedPagerMerge {
        merge(self.lock().viewport(top.as_deref(), bottom.as_deref(), at_top))
    }

    /// Sources to read now, `near_end` when the reader nears the end of the shown list.
    pub fn wants(&self, near_end: bool) -> Vec<FeedPagerAsk> {
        self.lock()
            .wants(near_end)
            .into_iter()
            .map(|ask| FeedPagerAsk {
                source: ask.source,
                why: match ask.why {
                    Why::First => FeedPagerWhy::First,
                    Why::Backfill => FeedPagerWhy::Backfill,
                    Why::More => FeedPagerWhy::More,
                },
            })
            .collect()
    }

    /// Time passed (call about once a second while a source owes a page).
    pub fn tick(&self, now_ms: u64) -> FeedPagerMerge {
        merge(self.lock().tick(now_ms))
    }

    /// The shown cards' ids, newest first.
    pub fn shown(&self) -> Vec<String> {
        self.lock().shown()
    }

    pub fn pill(&self) -> u32 {
        self.lock().pill()
    }

    /// The reader asked for the newest cards (tapped the pill).
    pub fn clear_pill(&self) {
        self.lock().clear_pill();
    }

    /// Cards waiting: below the cutoff, or held off a place on screen.
    pub fn waiting(&self) -> u64 {
        self.lock().waiting() as u64
    }

    /// The key below which cards wait.
    pub fn cutoff(&self) -> Option<i64> {
        self.lock().cutoff()
    }

    /// Whether `source` counts toward the cutoff now (`None`: no such source).
    pub fn counts(&self, source: String) -> Option<bool> {
        self.lock().counts(&source)
    }

    /// A filter shows `filtered` rows, fewer than a screen: whether to read on.
    pub fn reach_more(&self, filtered: u64, screen: u64) -> bool {
        self.lock().reach_more(filtered as usize, screen as usize)
    }
}

impl FeedPagerCore {
    fn lock(&self) -> MutexGuard<'_, FeedPager> {
        self.pager.lock().unwrap_or_else(PoisonError::into_inner)
    }
}

fn cards_of(cards: Vec<FeedPagerCard>) -> Vec<Card> {
    cards.into_iter().map(|card| Card { id: card.id, key: card.key }).collect()
}

fn merge(merge: Merge) -> FeedPagerMerge {
    FeedPagerMerge { edits: merge.edits.into_iter().map(edit).collect(), pill: merge.pill }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The window through the FFI: a first read, its reply, a page.
    #[test]
    fn a_window_reads_and_applies_through_the_ffi() {
        let core = PagedWindowCore::new(PagedListKind::Workspaces, 2);
        let read = core.begin(PagedReadKind::Check, 1, 0).expect("a read");
        assert_eq!(read.kind, PagedReadKind::First);
        let window: serde_json::Value = serde_json::from_str(&read.window_json).expect("json");
        assert_eq!(window["limit"], 2);
        let row = |id: &str| {
            let body = serde_json::json!({"resource_id": id, "title": id});
            let digest = wire::digest_text(wire::fnv1a(body.to_string().as_bytes()));
            serde_json::json!({"resource_id": id, "title": id, "digest": digest, "place": "prefix"})
        };
        let reply = serde_json::json!({"workspaces": [], "window": {
            "prefix": [{"ids": ["a", "b"]}], "rows": [row("a"), row("b")], "count": 2, "anchor": "b",
            "more": true, "total": 3, "registry_id": "r", "sticky": [], "sticky_digest": "0000000000000001",
        }});
        let applied = core.apply(read.seq, reply.to_string());
        assert_eq!(applied.outcome, PagedOutcome::Applied);
        assert_eq!(applied.page, vec!["a".to_owned(), "b".to_owned()]);
        assert_eq!(applied.bodies.len(), 2);
        assert_eq!(applied.position, 1);
        assert!(core.more());
        assert_eq!(core.place_of("a".into()), Some(PagedRowPlace::Prefix));
        assert!(core.digest("a".into()).is_some_and(|digest| digest.len() == 16));
        assert!(matches!(core.set_params("{\"limit\": 3}".into()), Err(PagedWindowError::Invalid { .. })));
        assert!(matches!(core.set_need("[".into()), Err(PagedWindowError::Invalid { .. })));
        let next = core.begin(PagedReadKind::Page, 2, 10).expect("a page");
        assert_eq!(next.kind, PagedReadKind::Page);
        assert!(core.begin(PagedReadKind::Check, 3, 10).is_none(), "one read at a time");
        assert_eq!(core.fail(next.seq), PagedWant { read: Some(PagedReadKind::Check), urgent: false });
    }

    /// The Feed through the FFI.
    #[test]
    fn the_feed_merges_through_the_ffi() {
        let core = FeedPagerCore::new();
        core.add_source("a".into(), 0);
        assert_eq!(core.wants(false), vec![FeedPagerAsk { source: "a".into(), why: FeedPagerWhy::First }]);
        core.asked("a".into(), 0);
        let cards =
            vec![FeedPagerCard { id: "x".into(), key: 20 }, FeedPagerCard { id: "y".into(), key: 10 }];
        let merged = core.page("a".into(), cards, false, 100);
        assert_eq!(merged.edits, vec![PagedEdit::Insert { ids: vec!["x".into(), "y".into()], after: None }]);
        assert_eq!(core.shown(), vec!["x".to_owned(), "y".to_owned()]);
        assert_eq!(core.remove(vec!["x".into()]).edits[0], PagedEdit::Remove { ids: vec!["x".into()] });
    }
}
