//! `_acpmux/chats_search` (`cmux agent search`) answered from the held text instead of each chat's
//! transcript. The search read and parsed every listed chat's transcript per query: its cost grew
//! with the transcripts (136 ms for one 10k-line chat, 484 ms at 100k here), and a host-wide
//! search ran into its time budget. The text thread already holds every chat's prompts and
//! answers, kept current by the chat index's stamp (`text.rs`), so a chat held at its current
//! stamp is answered by one pass over its held text in memory: the same cost at 10k lines as at
//! 100k. A chat not held (past [`super::TOTAL_BYTES`], or not read yet) or held from an older read
//! is left to the transcript read, so an answer is never older than the chat index.
//!
//! The answer is [`find`](super::super::search::find)'s over the held messages: the newest message
//! holding every word, its turn as `_acpmux/chat_transcript` numbers it, the snippet cut as
//! `find` cuts it, and how many messages hold every word. A chat whose text fits
//! [`super::CHAT_BYTES`] answers exactly what `find` over its turns does
//! (`text_held_tests.rs` checks it on random chats); a longer one searches its newest
//! [`super::CHAT_BYTES`], as the chats page does, and its held text has secrets masked
//! (`secret_scan`), so a snippet never shows one.

use std::collections::HashMap;
use std::sync::Arc;

use cmux_chat_index::ChatEntry;

use super::super::search::{Hit, Needle, snippet};
use super::{ChatText, Doc, Matched, Matcher, Stamp, key_text, lock, par_filter_map};

impl ChatText {
    /// For each of `entries` whose text is held at the chat index's current stamp for it, the
    /// newest message holding every word of `needle` (None: no message does), by chat key
    /// ([`key_text`]). A chat not held, or held from an older read, is left out: the caller reads
    /// its transcript. The lock is held only to take the docs; the pass runs without it.
    pub fn find_current(
        &self,
        entries: &[&ChatEntry],
        needle: &Needle,
    ) -> HashMap<String, Option<Hit>> {
        let docs: Vec<(String, Arc<Doc>)> = {
            let inner = lock(&self.inner);
            entries
                .iter()
                .filter_map(|entry| {
                    let key = key_text(&entry.key());
                    let doc = inner.docs.get(&key).filter(|doc| doc.stamp == Stamp::of(entry))?;
                    Some((key, doc.clone()))
                })
                .collect()
        };
        let matcher = Matcher::new(needle);
        let refs: Vec<(&String, &Arc<Doc>)> = docs.iter().map(|(key, doc)| (key, doc)).collect();
        par_filter_map(&refs, |&(key, doc)| {
            let hit = doc.find(needle, &matcher).and_then(|matched| held_hit(doc, matched, needle));
            Some((key.clone(), hit))
        })
        .into_iter()
        .collect()
    }
}

/// [`find`](super::super::search::find)'s hit for the held message `matched` names.
fn held_hit(doc: &Doc, matched: Matched, needle: &Needle) -> Option<Hit> {
    let i = matched.message as usize;
    let message = doc.messages.get(i)?;
    let text = doc.message(i);
    Some(Hit {
        turn: message.turn.saturating_sub(doc.first_turn) as usize,
        role: if message.answer { "answer" } else { "prompt" },
        snippet: snippet(text, needle.find(text).unwrap_or(0)),
        matches: matched.matches as usize,
    })
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "text_held_tests.rs"]
mod tests;
