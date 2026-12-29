//! The thread list the UI reads, kept current by feed events so only the feed is polled.

use std::collections::BTreeMap;
use std::collections::btree_map::Entry;

use serde::{Deserialize, Serialize};

use crate::client::StateFilter;
use crate::model::{EventKind, FeedEvent, Thread, ThreadState};

/// One thread's row in a list.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default)]
pub struct ThreadSummary {
    pub number: u64,
    pub space: String,
    pub title: String,
    pub state: ThreadState,
    /// Counted from events for a thread first seen in the feed, so it can trail the server's.
    pub comments: u64,
    pub created_at: String,
    pub updated_at: String,
    /// The newest comment's one-line excerpt, when the feed carried it.
    pub last_excerpt: Option<String>,
    /// The feed seq this row is current as of; older events are skipped.
    pub seq: u64,
}

/// One team's threads, by number (numbers are unique per team).
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default)]
pub struct ThreadCache {
    threads: BTreeMap<u64, ThreadSummary>,
}

impl ThreadCache {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn len(&self) -> usize {
        self.threads.len()
    }

    pub fn is_empty(&self) -> bool {
        self.threads.is_empty()
    }

    pub fn get(&self, number: u64) -> Option<&ThreadSummary> {
        self.threads.get(&number)
    }

    /// Loads threads fetched by a list call, current as of feed seq `seq` (the head when fetched).
    /// A row already newer than `seq` is kept.
    pub fn seed(&mut self, threads: &[Thread], seq: u64) {
        for t in threads {
            match self.threads.entry(t.number) {
                Entry::Occupied(mut occupied) => {
                    let row = occupied.get_mut();
                    if row.seq > seq {
                        continue;
                    }
                    row.space.clone_from(&t.space);
                    row.title.clone_from(&t.title);
                    row.state = t.state;
                    row.comments = t.comments;
                    row.created_at.clone_from(&t.created_at);
                    row.updated_at.clone_from(&t.updated_at);
                    row.seq = seq;
                }
                Entry::Vacant(vacant) => {
                    vacant.insert(ThreadSummary {
                        number: t.number,
                        space: t.space.clone(),
                        title: t.title.clone(),
                        state: t.state,
                        comments: t.comments,
                        created_at: t.created_at.clone(),
                        updated_at: t.updated_at.clone(),
                        last_excerpt: None,
                        seq,
                    });
                }
            }
        }
    }

    /// Applies one event; returns whether a row changed. Replayed or older events are skipped.
    pub fn apply(&mut self, event: &FeedEvent) -> bool {
        if event.thread == 0 {
            return false;
        }
        let row = match self.threads.entry(event.thread) {
            Entry::Occupied(occupied) => {
                let row = occupied.into_mut();
                if row.seq >= event.seq {
                    return false;
                }
                row
            }
            Entry::Vacant(vacant) => vacant.insert(ThreadSummary {
                number: event.thread,
                created_at: event.at.clone(),
                ..ThreadSummary::default()
            }),
        };
        row.seq = event.seq;
        row.space.clone_from(&event.space);
        if !event.title.is_empty() {
            row.title.clone_from(&event.title);
        }
        if event.state != ThreadState::Unknown {
            row.state = event.state;
        }
        if event.at > row.updated_at {
            row.updated_at.clone_from(&event.at);
        }
        if event.kind == EventKind::CommentCreated {
            row.comments = row.comments.saturating_add(1);
            if let Some(c) = &event.comment {
                match &mut row.last_excerpt {
                    Some(dst) => dst.clone_from(&c.excerpt),
                    None => row.last_excerpt = Some(c.excerpt.clone()),
                }
            }
        }
        true
    }

    /// Applies events in order; returns how many changed a row.
    pub fn apply_all(&mut self, events: &[FeedEvent]) -> usize {
        events.iter().filter(|e| self.apply(e)).count()
    }

    /// A space's threads (every space for `None`), most recently updated first.
    pub fn list(&self, space: Option<&str>, state: StateFilter) -> Vec<&ThreadSummary> {
        let mut rows = Vec::with_capacity(if space.is_none() && state == StateFilter::All {
            self.threads.len()
        } else {
            0
        });
        for row in self.threads.values() {
            if space.is_some_and(|s| row.space != s) {
                continue;
            }
            let state_ok = match state {
                StateFilter::All => true,
                StateFilter::Open => row.state == ThreadState::Open,
                StateFilter::Closed => row.state == ThreadState::Closed,
            };
            if state_ok {
                rows.push(row);
            }
        }
        // Thread numbers are unique keys in `BTreeMap`, so total order is strict and unstable sort
        // produces the exact same sequence without merge-sort scratch allocation.
        rows.sort_unstable_by(|a, b| b.updated_at.cmp(&a.updated_at).then(b.number.cmp(&a.number)));
        rows
    }

    pub fn to_json(&self) -> Result<String, serde_json::Error> {
        serde_json::to_string(self)
    }

    pub fn from_json(json: &str) -> Result<Self, serde_json::Error> {
        serde_json::from_str(json)
    }
}

#[cfg(test)]
mod cache_unit_tests {
    use super::*;
    use crate::model::EventComment;

    #[test]
    fn seed_updates_in_place_preserving_excerpt_and_newer_seq() {
        let mut cache = ThreadCache::new();
        assert!(cache.apply(&FeedEvent {
            seq: 10,
            kind: EventKind::CommentCreated,
            at: "2026-12-01T00:00:01Z".to_owned(),
            space: "eng".to_owned(),
            thread: 7,
            title: "Original".to_owned(),
            state: ThreadState::Open,
            comment: Some(EventComment {
                excerpt: "first excerpt".to_owned(),
                ..Default::default()
            }),
            ..Default::default()
        }));
        assert_eq!(cache.get(7).and_then(|r| r.last_excerpt.as_deref()), Some("first excerpt"));

        // Older seed seq (5 < 10) must be ignored
        let t_old = Thread {
            number: 7,
            title: "Stale".to_owned(),
            space: "eng".to_owned(),
            comments: 99,
            ..Default::default()
        };
        cache.seed(&[t_old], 5);
        assert_eq!(cache.get(7).map(|r| r.title.as_str()), Some("Original"));
        assert_eq!(cache.get(7).map(|r| r.seq), Some(10));

        // Newer seed seq (20 >= 10) updates fields in place and preserves last_excerpt
        let t_new = Thread {
            number: 7,
            title: "Refreshed".to_owned(),
            space: "eng".to_owned(),
            comments: 3,
            updated_at: "2026-12-01T00:05:00Z".to_owned(),
            ..Default::default()
        };
        cache.seed(&[t_new], 20);
        let row = cache.get(7).expect("row");
        assert_eq!(row.title, "Refreshed");
        assert_eq!(row.comments, 3);
        assert_eq!(row.seq, 20);
        assert_eq!(row.last_excerpt.as_deref(), Some("first excerpt"));

        // Subsequent comment event updates excerpt in place
        assert!(cache.apply(&FeedEvent {
            seq: 21,
            kind: EventKind::CommentCreated,
            at: "2026-12-01T00:06:00Z".to_owned(),
            space: "eng".to_owned(),
            thread: 7,
            comment: Some(EventComment {
                excerpt: "second excerpt".to_owned(),
                ..Default::default()
            }),
            ..Default::default()
        }));
        let row = cache.get(7).expect("row");
        assert_eq!(row.comments, 4);
        assert_eq!(row.last_excerpt.as_deref(), Some("second excerpt"));
    }
}
