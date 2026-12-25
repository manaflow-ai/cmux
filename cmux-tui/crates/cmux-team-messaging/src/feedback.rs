//! Comments and votes on a target (an RFD, a thread, a session).
//!
//! Votes are feedback, never permissions or merge gates. One person has one current vote per target;
//! changing it appends an event and updates the summary. An agent's vote is advisory and records its
//! owner. The same feedback id arriving twice (a retry, a bridge echo) counts once, and a bridge
//! author never casts a vote, so a Slack message never creates a second one.

use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};

use serde::{Deserialize, Serialize};

use crate::identity::{self, IdentityError, PrincipalKind};
use crate::model::Feedback;
use crate::refs::RefKey;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum FeedbackKind {
    Comment,
    Vote,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum FeedbackError {
    Identity(IdentityError),
    /// A vote with no value.
    NoValue,
}

/// What one target's feedback adds up to.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct VoteSummary {
    /// Value to the number of people whose current vote it is.
    pub people: BTreeMap<i8, u32>,
    /// The same for agents, labelled advisory and never mixed into `people`.
    pub advisory: BTreeMap<i8, u32>,
    pub comments: u32,
}

#[derive(Debug, Clone, Default)]
struct TargetFeedback {
    /// Author id -> index into `VoteBoard::events` of their latest vote on this target.
    current: HashMap<String, usize>,
    /// Distinct agent author ids that cast a vote on this target, in sorted order.
    agent_voters: BTreeSet<String>,
    comments: u32,
}

/// The feedback log and current votes.
#[derive(Debug, Clone, Default)]
pub struct VoteBoard {
    events: Vec<Feedback>,
    seen: HashSet<String>,
    by_target: HashMap<RefKey, TargetFeedback>,
}

impl VoteBoard {
    pub fn new() -> Self {
        Self::default()
    }

    /// Record one comment or vote. Returns `Ok(false)` for a feedback id already recorded.
    pub fn record(&mut self, f: Feedback) -> Result<bool, FeedbackError> {
        identity::validate(&f.author).map_err(FeedbackError::Identity)?;
        identity::require_rights(&f.author).map_err(FeedbackError::Identity)?;
        if f.kind == FeedbackKind::Vote && f.value.is_none() {
            return Err(FeedbackError::NoValue);
        }
        if !self.seen.insert(f.id.clone()) {
            return Ok(false);
        }
        let idx = self.events.len();
        let entry = self.by_target.entry(f.target_ref.key.clone()).or_default();
        match f.kind {
            FeedbackKind::Comment => {
                entry.comments = entry.comments.saturating_add(1);
            }
            FeedbackKind::Vote => {
                if f.author.kind == PrincipalKind::Agent {
                    entry.agent_voters.insert(f.author.id.clone());
                }
                // The latest vote is current, whatever order the events arrive in (ties: the larger id).
                let newer = entry
                    .current
                    .get(f.author.id.as_str())
                    .and_then(|&old_idx| self.events.get(old_idx))
                    .is_none_or(|old| (f.created_at, &f.id) > (old.created_at, &old.id));
                if newer {
                    entry.current.insert(f.author.id.clone(), idx);
                }
            }
        }
        self.events.push(f);
        Ok(true)
    }

    /// Every event in arrival order: the history behind the summary.
    pub fn events(&self) -> &[Feedback] {
        &self.events
    }

    /// The author's current vote on `target`.
    pub fn current(&self, target: &RefKey, author: &str) -> Option<&Feedback> {
        let &idx = self.by_target.get(target)?.current.get(author)?;
        self.events.get(idx)
    }

    /// Current votes of agents on `target`, ordered by agent id.
    pub(crate) fn agent_votes(&self, target: &RefKey) -> Vec<&Feedback> {
        let Some(entry) = self.by_target.get(target) else {
            return Vec::new();
        };
        entry
            .agent_voters
            .iter()
            .filter_map(|author| {
                entry.current.get(author.as_str()).and_then(|&i| self.events.get(i))
            })
            .collect()
    }

    pub fn summary(&self, target: &RefKey) -> VoteSummary {
        let mut s = VoteSummary::default();
        let Some(entry) = self.by_target.get(target) else {
            return s;
        };
        for &idx in entry.current.values() {
            let Some(f) = self.events.get(idx) else { continue };
            let Some(v) = f.value else { continue };
            let bucket = match f.author.kind {
                PrincipalKind::Person => &mut s.people,
                PrincipalKind::Agent => &mut s.advisory,
            };
            *bucket.entry(v).or_default() += 1;
        }
        s.comments = entry.comments;
        s
    }
}
