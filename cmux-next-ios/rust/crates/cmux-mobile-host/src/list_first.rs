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
//! snapshot's first page or any page after it) is reading it, from that request until the
//! channel ends: the phone closes the channel when the list is whole. [`Gate::settled`] is what
//! waits: it returns when a read that was seen has ended, when none started within the grace
//! (a list answered `unchanged`, a phone that pages on its bound channel), or at the longest
//! wait, whichever is first. A link whose list was read once is settled from then on.

use std::collections::HashMap;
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

/// One link session's list reads.
#[derive(Debug)]
pub struct Gate {
    state: watch::Sender<State>,
}

fn gates() -> &'static Mutex<HashMap<String, Weak<Gate>>> {
    static GATES: OnceLock<Mutex<HashMap<String, Weak<Gate>>>> = OnceLock::new();
    GATES.get_or_init(Default::default)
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

impl Gate {
    /// A channel started reading the list.
    pub fn reading(self: &Arc<Self>) -> Reading {
        self.state.send_modify(|state| state.reading += 1);
        Reading { gate: Arc::clone(self) }
    }

    /// Returns when nothing should wait for this link's list any more: a read ended and none
    /// runs, or none started within `grace`, or `most` passed.
    pub async fn settled(self: Arc<Self>, grace: Duration, most: Duration) {
        let mut state = self.state.subscribe();
        let read = async {
            let started = state.wait_for(|state| state.reading > 0 || state.done);
            if tokio::time::timeout(grace, started).await.is_err() {
                return;
            }
            let _ = state.wait_for(|state| state.reading == 0 && state.done).await;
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
