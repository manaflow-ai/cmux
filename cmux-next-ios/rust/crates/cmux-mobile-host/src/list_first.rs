//! Whether a phone is reading its Workspaces list on a link, for the things that wait for it
//! (2026-12-11).
//!
//! A phone that links a few seconds after the Mac app restarted got, in the same minute, a row
//! for nearly every chat acpmux restored (365 of 366, 709 KB on the link) while it read the
//! Workspaces list: the list's pages had about 17 KB/s of a relayed link and took 67.6 s, where
//! the same list on the same builds took 6.6 s two minutes later with no restart behind it
//! (Aziz's Mac, 1,492 workspaces, 13:04 PST). The rows of chats that are not open on the phone
//! can wait for the list; the list cannot wait for them (`acpmux_row_pace.rs`, its settle hold).
//!
//! This is the list's side of that: one [`Gate`] per link session. A `daemon` channel on a
//! stream of its own that asks for a page of the list (`WorkspaceListLane` on the phone: a
//! snapshot's first page or any page after it) is reading it, from that request until the phone
//! has the last page ([`Read`]), or until the channel ends. The phone keeps that channel open
//! after the last page (it starts the list's next read there within a tenth of a second), so
//! the channel's end says nothing: a hold that waited for it ran to its longest wait on every
//! link (2026-12-12, a real pair: `held_ms=45003`). The phone has the last page when it says
//! anything on the channel after that page was handed to the link, or [`LAST_PAGE_WAIT`] after
//! the hand-off (the page still has the link to cross). [`Gate::settled`] is what
//! waits: it returns when a read that was seen has ended, when none started within the grace
//! (a list answered `unchanged`, a phone that pages on its bound channel), or at the longest
//! wait, whichever is first. A link whose list was read once is settled from then on.

use std::collections::{HashMap, HashSet};
use std::sync::{Arc, Mutex, OnceLock, Weak};
use std::time::Duration;

use tokio::sync::watch;

/// How long a new link has to start reading its list before nothing waits for it any more.
pub const GRACE: Duration = Duration::from_secs(8);
/// The longest anything waits for a list that is being read: a list of 1,492 workspaces took
/// 6.6 s on a good link and 18 s on the measured-bad one with the hold on. Past this the link
/// is too slow for the wait to help, and the rows go.
pub const MOST: Duration = Duration::from_secs(45);

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
struct State {
    /// Channels reading the list now.
    reading: u32,
    /// A read ended on this link.
    done: bool,
}

/// How long after the list's last page was handed to the link the phone is taken to have it,
/// when it says nothing on the list's channel sooner: a 64 KiB page at the 17 kB/s the list had
/// in the measured minute.
pub const LAST_PAGE_WAIT: Duration = Duration::from_secs(4);

/// One link session's list reads.
#[derive(Debug)]
pub struct Gate {
    state: watch::Sender<State>,
}

fn gates() -> &'static Mutex<HashMap<String, Weak<Gate>>> {
    static GATES: OnceLock<Mutex<HashMap<String, Weak<Gate>>>> = OnceLock::new();
    GATES.get_or_init(Default::default)
}

/// Whether a `daemon` channel may be the one a phone's Workspaces list is read on, and so takes
/// the link's gate: a phone's channel on the input stream (where the list's pages were read
/// before the lanes, and still are on a link without a list lane) or on the list lane. Never a
/// machine's, and never one on the main, chat or body stream.
pub fn may_read_list(machine: bool, on_input_stream: bool, lane: cmux_mobile_link::Lane) -> bool {
    !machine && (on_input_stream || lane == cmux_mobile_link::Lane::List)
}

/// The gate of the link session `session`: the same one for every channel of the link, gone
/// with the last of them.
pub fn gate(session: &str) -> Arc<Gate> {
    let mut gates = gates().lock().unwrap_or_else(std::sync::PoisonError::into_inner);
    if let Some(gate) = gates.get(session).and_then(Weak::upgrade) {
        return gate;
    }
    gates.retain(|_, gate| gate.strong_count() > 0);
    let gate = Arc::new(Gate { state: watch::Sender::new(State::default()) });
    gates.insert(session.to_owned(), Arc::downgrade(&gate));
    gate
}

/// A channel that reads the list: the read ends when this is dropped.
#[derive(Debug)]
pub struct Reading {
    gate: Arc<Gate>,
}

impl Drop for Reading {
    fn drop(&mut self) {
        self.gate.state.send_modify(|state| {
            state.reading = state.reading.saturating_sub(1);
            state.done = true;
        });
    }
}

/// One `daemon` channel's reads of the list: which page requests wait for their answer, and the
/// [`Reading`] they hold. A read's pages are whole when a page with no `next` was answered (a
/// refused page too) and no page request waits; the read ends when the phone has that page, or
/// with the channel.
#[derive(Debug)]
pub struct Read {
    gate: Arc<Gate>,
    state: Mutex<ReadState>,
}

#[derive(Debug, Default)]
struct ReadState {
    asked: HashSet<String>,
    /// A page with no `next` was answered in this read.
    last_answered: bool,
    /// The read's last page was handed to the link.
    last_sent: bool,
    /// Counts the reads, so a timer of an earlier one ends nothing of a later one.
    read: u64,
    reading: Option<Reading>,
}

/// What of a daemon's answer says whether a page is the last: its `id` and `data.next`.
#[derive(serde::Deserialize)]
struct Answer {
    id: serde_json::Value,
    #[serde(default)]
    data: Option<AnswerData>,
}

#[derive(serde::Deserialize)]
struct AnswerData {
    #[serde(default)]
    next: Option<serde::de::IgnoredAny>,
}

#[derive(serde::Deserialize)]
struct Asked {
    id: serde_json::Value,
}

impl Read {
    pub fn new(gate: Arc<Gate>) -> Self {
        Self { gate, state: Mutex::default() }
    }

    fn state(&self) -> std::sync::MutexGuard<'_, ReadState> {
        self.state.lock().unwrap_or_else(std::sync::PoisonError::into_inner)
    }

    /// The phone said `line` on the channel. After the last page was handed to the link, any
    /// line says the phone has it: the read ends. A page request starts (or goes on with) a read.
    pub fn heard(&self, line: &[u8]) {
        let mut state = self.state();
        if state.last_sent {
            Self::end(&mut state);
        }
        if !is_page_request(line) {
            return;
        }
        let Ok(asked) = serde_json::from_slice::<Asked>(line) else { return };
        state.asked.insert(asked.id.to_string());
        if state.reading.is_none() {
            state.read += 1;
            state.reading = Some(self.gate.reading());
        }
    }

    /// Whether the daemon's line `line` completes this channel's read: the answer to a page
    /// request, after which a page with no `next` was answered and none waits (a window of
    /// pages is answered in any order). Costs a parse only while a page request waits.
    pub fn last_page(&self, line: &[u8]) -> bool {
        if self.state().asked.is_empty() {
            return false;
        }
        let Ok(answer) = serde_json::from_slice::<Answer>(line) else { return false };
        let mut state = self.state();
        if !state.asked.remove(&answer.id.to_string()) {
            return false;
        }
        if answer.data.and_then(|data| data.next).is_none() {
            state.last_answered = true;
        }
        state.last_answered && state.asked.is_empty()
    }

    /// The read's last page was handed to the link: the read ends at the phone's next line on
    /// the channel, or `wait` from now.
    pub fn last_page_sent(self: &Arc<Self>, wait: Duration) {
        let read = {
            let mut state = self.state();
            if state.reading.is_none() {
                return;
            }
            state.last_sent = true;
            state.read
        };
        let this = Arc::downgrade(self);
        tokio::spawn(async move {
            tokio::time::sleep(wait).await;
            let Some(this) = this.upgrade() else { return };
            let mut state = this.state();
            if state.last_sent && state.read == read {
                Self::end(&mut state);
            }
        });
    }

    fn end(state: &mut ReadState) {
        state.asked.clear();
        state.last_answered = false;
        state.last_sent = false;
        state.reading = None;
    }
}

impl Gate {
    /// A channel started reading the list.
    pub fn reading(self: &Arc<Self>) -> Reading {
        self.state.send_modify(|state| state.reading += 1);
        Reading { gate: Arc::clone(self) }
    }

    /// Returns when nothing should wait for this link's list any more: a read ended, or none
    /// started within `grace`, or `most` passed.
    pub async fn settled(self: Arc<Self>, grace: Duration, most: Duration) {
        let mut state = self.state.subscribe();
        let read = async {
            let started = state.wait_for(|state| state.reading > 0 || state.done);
            if tokio::time::timeout(grace, started).await.is_err() {
                return;
            }
            // A read that ended, not "none runs": the phone starts its next read on the same
            // channel at once, and a wait that looked for the gap between them could miss it.
            let _ = state.wait_for(|state| state.done).await;
        };
        let _ = tokio::time::timeout(most, read).await;
    }
}

/// Whether an `acpmux` channel opened with `args` holds its rows for the list: unless it says
/// `listFirst: false`, or `CMUX_MOBILE_LIST_FIRST=0` turns it off for this host.
pub fn asked(args: &serde_json::Value) -> bool {
    if args.get("listFirst").and_then(serde_json::Value::as_bool) == Some(false) {
        return false;
    }
    std::env::var("CMUX_MOBILE_LIST_FIRST").map_or(true, |value| value != "0")
}

/// Whether a phone's `daemon` line asks for a page of a list being read: a snapshot (its first
/// page, `"snapshot":true`, or a page of it by id) or a page past the first (`after`). The
/// setup's first request (`known` and a `limit`) is not one: most often it answers `unchanged`.
pub fn is_page_request(line: &[u8]) -> bool {
    fn has(line: &[u8], needle: &[u8]) -> bool {
        line.windows(needle.len()).any(|window| window == needle)
    }
    has(line, b"list-workspaces") && (has(line, b"\"snapshot\"") || has(line, b"\"after\""))
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A phone's list channel takes the gate on the input stream and on the list lane (the lane
    /// a phone with lane routing reads its list on); no other stream's channel and no machine's
    /// does.
    #[test]
    fn a_phones_channel_on_the_input_stream_or_the_list_lane_may_read_the_list() {
        use cmux_mobile_link::Lane;
        assert!(may_read_list(false, true, Lane::Input));
        assert!(may_read_list(false, false, Lane::List));
        for lane in [Lane::Bulk, Lane::Chat, Lane::Body] {
            assert!(!may_read_list(false, false, lane), "{lane:?}");
        }
        for (on_input, lane) in [(true, Lane::Input), (false, Lane::List)] {
            assert!(!may_read_list(true, on_input, lane), "a machine's on {lane:?}");
        }
    }

    #[test]
    fn a_page_request_is_told_from_the_setup_s_first_list() {
        assert!(is_page_request(
            br#"{"id":"7","cmd":"list-workspaces","limit":65536,"snapshot":true,"known":{}}"#
        ));
        assert!(is_page_request(
            br#"{"id":"8","cmd":"list-workspaces","limit":65536,"after":120,"snapshot":"s-1"}"#
        ));
        assert!(is_page_request(br#"{"id":"9","cmd":"list-workspaces","limit":65536,"after":120}"#));
        assert!(!is_page_request(br#"{"id":"5","cmd":"list-workspaces","known":{},"limit":65536}"#));
        assert!(!is_page_request(br#"{"id":"6","cmd":"send","surface":3,"text":"after snapshot"}"#));
    }

    #[tokio::test(start_paused = true)]
    async fn a_link_that_reads_no_list_settles_at_the_grace() {
        let gate = gate("list-first-none");
        let began = tokio::time::Instant::now();
        gate.settled(GRACE, MOST).await;
        assert_eq!(began.elapsed(), GRACE);
    }

    #[tokio::test(start_paused = true)]
    async fn a_read_holds_until_its_channel_ends() {
        let gate = gate("list-first-read");
        let began = tokio::time::Instant::now();
        let waiter = tokio::spawn(Arc::clone(&gate).settled(GRACE, MOST));
        tokio::time::sleep(Duration::from_secs(2)).await;
        let reading = gate.reading();
        tokio::time::sleep(Duration::from_secs(5)).await;
        assert!(!waiter.is_finished(), "past the grace, the read still holds");
        drop(reading);
        waiter.await.unwrap();
        assert_eq!(began.elapsed(), Duration::from_secs(7));
        // The link's list was read: a channel opened later (a reopened acpmux) waits for nothing.
        let again = tokio::time::Instant::now();
        gate.settled(GRACE, MOST).await;
        assert_eq!(again.elapsed(), Duration::ZERO);
    }

    const P0: &[u8] = br#"{"id":"p0","cmd":"list-workspaces","limit":65536,"snapshot":true,"known":{}}"#;

    #[tokio::test(start_paused = true)]
    async fn a_read_ends_when_the_phone_speaks_after_the_last_page_on_a_channel_that_stays_open() {
        let gate = gate("list-first-last-page");
        let read = Arc::new(Read::new(Arc::clone(&gate)));
        let began = tokio::time::Instant::now();
        let waiter = tokio::spawn(Arc::clone(&gate).settled(GRACE, MOST));
        read.heard(P0);
        tokio::time::sleep(Duration::from_secs(3)).await;
        // Another request's answer, and a page with more after it, end nothing.
        assert!(!read.last_page(br#"{"id":"other","ok":true,"data":{}}"#));
        assert!(!read.last_page(br#"{"id":"p0","ok":true,"data":{"snapshot":"s-1","next":120}}"#));
        // A window of two pages, answered last one first: the read is whole at the second answer.
        read.heard(br#"{"id":7,"cmd":"list-workspaces","limit":65536,"after":120,"snapshot":"s-1"}"#);
        read.heard(br#"{"id":8,"cmd":"list-workspaces","limit":65536,"after":240,"snapshot":"s-1"}"#);
        tokio::time::sleep(Duration::from_secs(9)).await;
        assert!(!read.last_page(br#"{"id":8,"ok":true,"data":{"snapshot":"s-1","next":null}}"#));
        assert!(read.last_page(br#"{"id":7,"ok":true,"data":{"snapshot":"s-1","next":240}}"#));
        read.last_page_sent(LAST_PAGE_WAIT);
        tokio::time::sleep(Duration::from_secs(1)).await;
        assert!(!waiter.is_finished(), "the last page is on the link, the phone has not spoken");
        // The phone's next read, on the same channel: it has the last page.
        read.heard(br#"{"id":"again","cmd":"list-workspaces","limit":65536,"snapshot":true,"known":{}}"#);
        waiter.await.unwrap();
        assert_eq!(began.elapsed(), Duration::from_secs(13), "the channel is still open, a read runs on it");
        // The link's list was read: nothing waits for the read that runs now, nor after it.
        let again = tokio::time::Instant::now();
        Arc::clone(&gate).settled(GRACE, MOST).await;
        assert!(read.last_page(br#"{"id":"again","ok":true,"data":{"rows":[]}}"#));
        read.last_page_sent(LAST_PAGE_WAIT);
        tokio::time::sleep(LAST_PAGE_WAIT * 2).await;
        Arc::clone(&gate).settled(GRACE, MOST).await;
        assert_eq!(again.elapsed(), LAST_PAGE_WAIT * 2);
    }

    #[tokio::test(start_paused = true)]
    async fn a_read_ends_a_while_after_the_last_page_when_the_phone_says_nothing() {
        let gate = gate("list-first-quiet");
        let read = Arc::new(Read::new(Arc::clone(&gate)));
        read.heard(P0);
        assert!(read.last_page(br#"{"id":"p0","ok":true,"data":{"snapshot":"s-1"}}"#));
        let began = tokio::time::Instant::now();
        read.last_page_sent(LAST_PAGE_WAIT);
        Arc::clone(&gate).settled(GRACE, MOST).await;
        assert_eq!(began.elapsed(), LAST_PAGE_WAIT);
    }

    #[tokio::test(start_paused = true)]
    async fn a_refused_page_ends_the_read() {
        let gate = gate("list-first-refused");
        let read = Arc::new(Read::new(Arc::clone(&gate)));
        read.heard(P0);
        assert!(read.last_page(br#"{"id":"p0","ok":false,"error":"no"}"#));
        read.last_page_sent(Duration::ZERO);
        let began = tokio::time::Instant::now();
        Arc::clone(&gate).settled(GRACE, MOST).await;
        assert_eq!(began.elapsed(), Duration::ZERO);
    }

    #[tokio::test(start_paused = true)]
    async fn a_read_ends_with_its_channel() {
        let gate = gate("list-first-channel-end");
        let read = Arc::new(Read::new(Arc::clone(&gate)));
        read.heard(P0);
        let waiter = tokio::spawn(Arc::clone(&gate).settled(GRACE, MOST));
        tokio::time::sleep(Duration::from_secs(20)).await;
        assert!(!waiter.is_finished());
        drop(read);
        waiter.await.unwrap();
    }

    #[tokio::test(start_paused = true)]
    async fn a_read_that_never_ends_holds_no_longer_than_the_most() {
        let gate = gate("list-first-long");
        let _reading = gate.reading();
        let began = tokio::time::Instant::now();
        Arc::clone(&gate).settled(GRACE, MOST).await;
        assert_eq!(began.elapsed(), MOST);
    }

    #[tokio::test(start_paused = true)]
    async fn two_channels_of_one_link_share_a_gate_and_a_new_link_has_its_own() {
        let first = gate("list-first-shared");
        let second = gate("list-first-shared");
        assert!(Arc::ptr_eq(&first, &second));
        drop(first.reading());
        let other = gate("list-first-other");
        let began = tokio::time::Instant::now();
        other.settled(GRACE, MOST).await;
        assert_eq!(began.elapsed(), GRACE, "another link's read says nothing of this one");
    }
}
