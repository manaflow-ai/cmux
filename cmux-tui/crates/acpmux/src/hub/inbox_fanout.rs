//! Part of the chat inbox (`inbox.rs`): one sender's identical message to many chats of this
//! daemon wakes the first [`FANOUT_WAKES`] of them; the rest take it as an FYI, held in the inbox.
//!
//! Leo: "not getting swamped by our own wake-ups, our own tool calls". On 2026-11-30 three Codex
//! swarm VMs each sent one `[blocker]` "The VM recovered after a restart. Re-read
//! /tmp/cx-lanes/leo1024rd/SWARM-COMMON.txt ..." to every session they could list, one send per
//! session id. On cherry-chi-2 alone that was 1,203 wakes into 528 sessions in 24 h (36% of the
//! host's peer wakes, about 16% of all its wakes), and none of those sessions was a swarm lane.
//! A blocker is never folded by the broker (hq `docs/handbook/notice-flood.md` rule 4), and a
//! sender with its own acpmux never passes the broker at all, so the receiving daemon, which sees
//! every copy, is where the fan-out shows.
//!
//! The text is compared after case, digits and spacing are folded. A FIRE, a person's message
//! and a message to a chat that sender started or gave work (it is a prompt, `inbox_route`) are
//! never capped. Nothing is dropped: the capped copy is delivered, it only does not wake.

use super::*;
use std::collections::hash_map::DefaultHasher;
use std::hash::{Hash, Hasher};

/// How many chats one sender's identical message wakes on this daemon within [`FANOUT_WINDOW_MS`].
pub(in crate::hub) const FANOUT_WAKES: usize = 8;
/// How long a fan-out is remembered after its first copy.
pub(in crate::hub) const FANOUT_WINDOW_MS: u64 = 60 * 60 * 1000;
/// Above this many remembered fan-outs, those past their window are pruned.
const PRUNE_ABOVE: usize = 256;

#[derive(Default)]
pub(in crate::hub) struct Fanouts {
    seen: HashMap<u64, Fan>,
}

struct Fan {
    first_at: u64,
    chats: HashSet<String>,
}

/// The sender and text with case, digits and spacing folded, hashed.
fn key(sender: &str, text: &str) -> u64 {
    let mut norm = String::with_capacity(text.len().min(4096));
    let mut space = false;
    for c in text.chars().take(4096) {
        if c.is_ascii_digit() {
            continue;
        }
        if c.is_whitespace() {
            space = true;
            continue;
        }
        if space && !norm.is_empty() {
            norm.push(' ');
        }
        space = false;
        norm.extend(c.to_lowercase());
    }
    let mut h = DefaultHasher::new();
    sender.trim().to_lowercase().hash(&mut h);
    norm.hash(&mut h);
    h.finish()
}

impl Fanouts {
    /// Counts `chat` for `sender`'s `text` at `now`: true when that text has already woken
    /// [`FANOUT_WAKES`] other chats in its window, so this copy should not wake. The same chat
    /// counted twice is one chat.
    pub(in crate::hub) fn over(&mut self, sender: &str, text: &str, chat: &str, now: u64) -> bool {
        if self.seen.len() > PRUNE_ABOVE {
            self.seen.retain(|_, f| now.saturating_sub(f.first_at) < FANOUT_WINDOW_MS);
        }
        let fan = self
            .seen
            .entry(key(sender, text))
            .or_insert_with(|| Fan { first_at: now, chats: HashSet::new() });
        if now.saturating_sub(fan.first_at) >= FANOUT_WINDOW_MS {
            fan.first_at = now;
            fan.chats.clear();
        }
        if fan.chats.contains(chat) {
            return false;
        }
        fan.chats.insert(chat.to_owned());
        fan.chats.len() > FANOUT_WAKES
    }
}

/// The class `class` becomes for a copy past the cap: an FYI the sender named, so it never wakes
/// on a wait (`notice_waited`). A FIRE or a person's message keeps its class.
pub(in crate::hub) fn capped_class(
    over: bool,
    class: PromptClass,
    given: bool,
    fire: bool,
    human: bool,
) -> (PromptClass, bool) {
    if !over || fire || human || class == PromptClass::Fyi {
        return (class, given);
    }
    (PromptClass::Fyi, true)
}

#[cfg(test)]
#[path = "inbox_fanout_tests.rs"]
mod tests;
