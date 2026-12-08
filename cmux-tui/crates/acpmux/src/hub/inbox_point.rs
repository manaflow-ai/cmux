//! A chat's inbox point: where its next inbox restore (`Hub::restore_inbox`) begins.
//!
//! Leo, 2026-11-19: "we need to be able to have infinite chats, infinitely long chats".
//!
//! A restart's first prompt into a chat restores its inbox (`Session::inbox`), and the restore
//! read every inbox record of the whole log: each segment's kind copy (`store/kind_index.rs`),
//! whose lines are every kind a log load reads, hashed whole after a restart. So the first send
//! after a restart grew with the chat (cmux#51494, `chat_size_sweep`: 3 ms at 1 MB, 85 ms at
//! 4 GB, 157 ms after the next restart).
//!
//! A restore saves the seq it read through (every record through it was in the journal) with the
//! records the inbox it made is built from: the `inbox` record of each message it holds, and the
//! `inbox_noticed`, `inbox_returned`, `inbox_read` and `inbox_answered` records that name one of
//! them or its notice, as the log ordered them. What it let go of is carried as ids (`removed`,
//! `trimmed`, `held_evicted`), and the surge counts as journaled. The next restore folds those
//! records, then the log past the seq: the same fold, over the records that decide what it holds
//! (`inbox_point_tests.rs` folds both ways). A message it let go of is read, noticed and answered
//! ([`super::trim`]), or withdrawn: no later record brings it back.
//!
//! A point is used when the record at its seq is the one it names (a log replaced since, by an
//! import, does not match) and its seq is not past the log's end. A fork's log joins its
//! parent's: it keeps none. A restore while records wait outside the journal saves none.

use super::surge::Counts;
use super::*;

/// The point's format. Another one is not read: the restore reads the whole log.
const VERSION: u32 = 1;

#[derive(Debug, Clone, Default, serde::Serialize, serde::Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct InboxPoint {
    pub(crate) v: u32,
    /// The last seq the restore that saved it read every inbox record through.
    pub(crate) seq: u64,
    /// That record's time and kind.
    pub(crate) at: u64,
    pub(crate) kind: String,
    pub(super) counts: Counts,
    /// The records the inbox's messages are built from, in log order.
    pub(crate) records: Vec<EventRecord>,
    pub(crate) removed: Vec<String>,
    pub(crate) trimmed: Vec<String>,
    pub(crate) held_evicted: Vec<String>,
}

impl InboxPoint {
    /// The point of `inbox`, restored from `seen` (every inbox record through `seq`, in order),
    /// with `counts` as the restore read them.
    pub(super) fn of(inbox: &Inbox, seq: u64, counts: Counts, mut seen: Vec<EventRecord>) -> Self {
        let held: std::collections::HashSet<&str> =
            inbox.items.iter().map(|i| i.prompt_id.as_str()).collect();
        let notices: std::collections::HashSet<&str> =
            inbox.items.iter().filter_map(|i| i.notice.as_deref()).collect();
        let names_held = |e: &EventRecord| {
            let ids = e.msg.get("promptIds").and_then(Value::as_array);
            ids.is_some_and(|ids| ids.iter().filter_map(Value::as_str).any(|id| held.contains(id)))
        };
        seen.retain(|e| match e.kind.as_str() {
            "inbox" => {
                e.msg.get("promptId").and_then(Value::as_str).is_some_and(|id| held.contains(id))
            }
            "inbox_noticed" | "inbox_returned" | "inbox_read" => names_held(e),
            "inbox_answered" => e
                .msg
                .get("noticePromptId")
                .and_then(Value::as_str)
                .is_some_and(|n| notices.contains(n)),
            // A withdrawal is carried as its id (`removed`), a triage as the counts.
            _ => false,
        });
        Self {
            v: VERSION,
            seq,
            at: 0,
            kind: String::new(),
            counts,
            records: seen,
            removed: sorted(&inbox.removed),
            trimmed: sorted(&inbox.trimmed),
            held_evicted: sorted(&inbox.held_evicted),
        }
    }
}

/// `ids` in one order: the same inbox makes the same point, byte for byte, so a point the file
/// already holds is known by its bytes (`Hub::write_inbox_point`).
fn sorted(ids: &std::collections::HashSet<String>) -> Vec<String> {
    let mut ids: Vec<String> = ids.iter().cloned().collect();
    ids.sort_unstable();
    ids
}

impl Hub {
    /// `session`'s inbox point, when it matches its log; none for a chat read whole.
    pub(super) fn read_inbox_point(&self, session: &Session) -> Option<InboxPoint> {
        if session.read_meta(|m| m.fork_seq).is_some() {
            return None;
        }
        let bytes = self.store.inbox_point(&session.id)?;
        let point: InboxPoint = serde_json::from_slice(&bytes).ok()?;
        if point.v != VERSION || point.seq == 0 || point.seq > session.seq.load(Ordering::SeqCst) {
            return None;
        }
        let record = self.record_at(session, point.seq)?;
        (record.at == point.at && record.kind == point.kind).then_some(point)
    }

    /// Whether a restore of `session`'s inbox now may save a point: no fork, and no inbox
    /// record waits outside the journal (`kept_unstored`), past the seq the point would name.
    pub(super) fn inbox_point_saves(&self, session: &Session) -> bool {
        session.read_meta(|m| m.fork_seq).is_none()
            && self.kept_unstored(session, Self::INBOX_KINDS).is_empty()
    }

    /// Saves `point` for `session`'s next restore, off the caller's thread when a runtime runs
    /// (the caller may be a send's first look at the inbox). A failed write leaves the last one,
    /// which is still right: the log past it is read. `began` is the point the restore read
    /// from, as [`Began::of`] took it ([`Self::write_inbox_point`]).
    ///
    /// The write waits for the daemon's one disk writer (`disk_writer.rs`), the newest point of
    /// a chat in place of an older one still waiting ([`WAITING`]). Each save took a thread of
    /// the runtime's blocking pool before. A list read after a start is the first reader of
    /// every chat's inbox, so every chat saved at once: on a Mac with 1,484 chats (2026-12-06)
    /// 516 of those threads were in this write at one time, in its log read, its two syncs and
    /// its folder listing, and the runtime's 18 workers waited 16 s on locks they held
    /// (`store/fork_view.rs` `refs`), so no request was answered.
    pub(super) fn save_inbox_point(&self, session: &Session, point: InboxPoint, began: Began) {
        if point.seq == 0 {
            return;
        }
        let id = session.id.clone();
        let hub = session.hub_ref.get().and_then(std::sync::Weak::upgrade);
        match (hub, tokio::runtime::Handle::try_current()) {
            (Some(hub), Ok(_)) => write_later(&hub, id, point, began),
            _ => self.write_inbox_point(&id, point, began),
        }
    }

    /// Writes `point`, unless the file holds it already: the restore of a chat whose log did not
    /// move since its last one makes the point it read, and writing that again cost a log read,
    /// two syncs and a folder listing for each chat of a start. `began` names the record the
    /// point read from was checked against (`read_inbox_point`): at the same seq it is this
    /// point's too, so the log is not read for it.
    fn write_inbox_point(&self, id: &str, mut point: InboxPoint, began: Began) {
        match began.0.filter(|(seq, _, _)| *seq == point.seq) {
            Some((_, at, kind)) => (point.at, point.kind) = (at, kind),
            None => {
                let Some(record) = self.record_in(id, point.seq) else { return };
                (point.at, point.kind) = (record.at, record.kind);
            }
        }
        let Ok(bytes) = serde_json::to_vec(&point) else { return };
        if self.store.inbox_point(id).is_some_and(|saved| saved == bytes) {
            return;
        }
        if let Err(error) = self.store.save_inbox_point(id, &bytes) {
            tracing::debug!(session = %id, "inbox point not saved: {error:#}");
        }
    }
}

/// The seq, time and kind of the point a restore read from (`read_inbox_point` checked them
/// against the log); none when it read the whole log.
pub(super) struct Began(Option<(u64, u64, String)>);

impl Began {
    pub(super) fn of(point: Option<&InboxPoint>) -> Self {
        Self(point.map(|p| (p.seq, p.at, p.kind.clone())))
    }
}

/// A point that waits for the disk writer, with the hub that saves it (a hub that is gone by
/// then saves nothing).
struct Waits {
    hub: std::sync::Weak<Hub>,
    id: String,
    point: InboxPoint,
    began: Began,
}

/// The points that wait for the disk writer, by their job's key: the newest of each chat.
static WAITING: StdMutex<Option<std::collections::HashMap<String, Waits>>> = StdMutex::new(None);

/// Queues `point` for the disk writer under the chat's key. The job takes whatever point waits
/// under its key when it runs, so a second save of a chat before the first ran is one write, of
/// the newer point. The key names the hub too: two hubs of one process (tests) never share one.
fn write_later(hub: &Arc<Hub>, id: String, point: InboxPoint, began: Began) {
    let key = format!("inbox-point:{:p}:{id}", Arc::as_ptr(hub));
    let waits = Waits { hub: Arc::downgrade(hub), id, point, began };
    WAITING
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .get_or_insert_with(Default::default)
        .insert(key.clone(), waits);
    let job_key = key.clone();
    crate::disk_writer::run_later(&key, move || {
        let taken = WAITING
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .as_mut()
            .and_then(|waiting| waiting.remove(&job_key));
        if let Some(waits) = taken
            && let Some(hub) = waits.hub.upgrade()
        {
            hub.write_inbox_point(&waits.id, waits.point, waits.began);
        }
    });
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "inbox_point_tests.rs"]
mod tests;

#[cfg(all(test, acpmux_tests_hub))]
#[path = "inbox_point_writer_tests.rs"]
mod writer_tests;
