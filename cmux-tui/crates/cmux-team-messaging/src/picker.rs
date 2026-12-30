//! The composer's recipient picker (RFD 0170, "Native surfaces" 2, phase 1).
//!
//! One picker covers person, agent, team and space recipients, then recent threads. It starts with
//! people and pair spaces in the current team; an agent row shows its owner, harness, session and
//! status. `@name` resolves a person and `@agent-handle` the agent, through
//! [`identity::resolve_handle`]. Each candidate carries where the message would be stored, the
//! viewer's effective grants there and the wake mode the composer would suggest, so the preview is
//! known before send. A space the viewer cannot read is never listed, and a bridge author is never a
//! recipient. Nothing here does I/O; the host passes the records in.

use std::collections::{HashMap, HashSet};

use serde::{Deserialize, Serialize};

use cmux_sync::presence::Status;

use crate::delivery::DeliveryMode;
use crate::identity::{self, PrincipalKind, Resolved};
use crate::model::{Principal, Space, SpaceKind, Team, Thread};
use crate::permission::{Grants, TeamViewer, wake_allowed_member};
use crate::presence::Participant;

/// What the picker reads.
#[derive(Debug, Clone, Copy)]
pub struct PickerContext<'a> {
    pub team: &'a Team,
    pub spaces: &'a [Space],
    pub principals: &'a [Principal],
    /// The viewer's recent threads, newest first.
    pub recent: &'a [Thread],
    /// Presence in the team's scope. A lease: read, never stored.
    pub here: &'a [Participant],
}

/// The picker's tiers, in the order they are shown.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum CandidateKind {
    Person,
    PairSpace,
    Agent,
    Team,
    Space,
    Thread,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Candidate {
    pub kind: CandidateKind,
    /// A principal, space or thread id, by kind.
    pub id: String,
    pub label: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub handle: Option<String>,
    /// Where the message is stored: the pair space for a person, the shared space for an agent, the
    /// space itself, or the thread's space. `None` for a person with no pair space yet (the composer
    /// creates one).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub space_id: Option<String>,
    /// The viewer's effective grants in `space_id` (none when there is no space yet).
    pub grants: Grants,
    /// What the composer suggests. A person is never woken; an agent's `wake` holds only with its
    /// owner's grant in that space.
    pub mode: DeliveryMode,
    pub wake_allowed: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub owner: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub harness: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub session_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub status: Option<Status>,
    pub working: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Picked {
    /// For an `@handle` query: the resolved principal id, or every id when it is ambiguous (the
    /// composer asks, never guesses).
    pub resolved: Vec<String>,
    pub candidates: Vec<Candidate>,
}

/// Zero-allocation case-insensitive comparison matching `a.to_lowercase().cmp(&b.to_lowercase())`
/// for ASCII strings, falling back to Unicode lowercasing only when either string is non-ASCII.
#[inline]
pub(crate) fn cmp_ci(a: &str, b: &str) -> std::cmp::Ordering {
    if a.is_ascii() && b.is_ascii() {
        for (&ba, &bb) in a.as_bytes().iter().zip(b.as_bytes()) {
            let ord = ba.to_ascii_lowercase().cmp(&bb.to_ascii_lowercase());
            if ord != std::cmp::Ordering::Equal {
                return ord;
            }
        }
        a.len().cmp(&b.len())
    } else {
        a.to_lowercase().cmp(&b.to_lowercase())
    }
}

/// A query normalized once before scanning candidates.
pub(crate) struct PreparedQuery {
    lower: String,
    is_ascii: bool,
    first_byte: u8,
    has_non_alnum: bool,
}

impl PreparedQuery {
    pub(crate) fn new(query: &str) -> Self {
        let trimmed = query.trim().trim_start_matches('@');
        let lower =
            if trimmed.is_ascii() { trimmed.to_ascii_lowercase() } else { trimmed.to_lowercase() };
        let is_ascii = lower.is_ascii();
        let first_byte = lower.as_bytes().first().copied().unwrap_or(0);
        let has_non_alnum = is_ascii && lower.bytes().any(|b| !b.is_ascii_alphanumeric());
        Self { lower, is_ascii, first_byte, has_non_alnum }
    }

    pub(crate) fn is_empty(&self) -> bool {
        self.lower.is_empty()
    }

    /// Match score against `fields`: 0 exact, 1 prefix, 2 word prefix, 3 substring.
    pub(crate) fn score_fields(&self, fields: &[&str]) -> Option<u8> {
        if self.lower.is_empty() {
            return Some(3);
        }
        let q = self.lower.as_str();
        let q_bytes = q.as_bytes();
        let q_len = q_bytes.len();
        let mut best: u8 = u8::MAX;
        for &field in fields {
            if self.is_ascii && field.is_ascii() {
                let fb = field.as_bytes();
                if fb.len() < q_len {
                    continue;
                }
                if fb.len() == q_len && fb.eq_ignore_ascii_case(q_bytes) {
                    return Some(0);
                }
                if best <= 1 {
                    continue;
                }
                if fb.get(..q_len).is_some_and(|prefix| prefix.eq_ignore_ascii_case(q_bytes)) {
                    best = 1;
                    continue;
                }
                let limit = fb.len().saturating_sub(q_len);
                let first_q = self.first_byte;
                let mut i = 1usize;
                while i <= limit {
                    if let Some(&b) = fb.get(i)
                        && b.to_ascii_lowercase() == first_q
                        && fb
                            .get(i..i.saturating_add(q_len))
                            .is_some_and(|w| w.eq_ignore_ascii_case(q_bytes))
                    {
                        let prev_sep = fb
                            .get(i.saturating_sub(1))
                            .is_some_and(|pb| !pb.is_ascii_alphanumeric());
                        if !self.has_non_alnum && prev_sep {
                            best = 2;
                            break;
                        }
                        if best > 3 {
                            best = 3;
                        }
                        if best <= 2 || self.has_non_alnum {
                            break;
                        }
                    }
                    i = i.saturating_add(1);
                }
            } else {
                let lowered = field.to_lowercase();
                if lowered == q {
                    return Some(0);
                }
                if best <= 1 {
                    continue;
                }
                if lowered.starts_with(q) {
                    best = 1;
                } else if best > 2
                    && lowered.split(|c: char| !c.is_alphanumeric()).any(|w| w.starts_with(q))
                {
                    best = 2;
                } else if best > 3 && lowered.contains(q) {
                    best = 3;
                }
            }
        }
        (best != u8::MAX).then_some(best)
    }
}

/// Match score for `query` against `fields`: 0 is an exact match, 1 a prefix, 2 a word prefix, 3 a
/// substring. An empty query matches everything at 3.
#[cfg(test)]
pub(crate) fn score(query: &str, fields: &[&str]) -> Option<u8> {
    PreparedQuery::new(query).score_fields(fields)
}

/// Resolves an agent viewer's owner once before scoring spaces.
pub(crate) fn viewer_owner<'a>(
    viewer: &Principal,
    principals: &'a [Principal],
) -> Option<&'a Principal> {
    match viewer.kind {
        PrincipalKind::Agent => {
            viewer.owner_person_id.as_deref().and_then(|o| principals.iter().find(|p| p.id == o))
        }
        PrincipalKind::Person => None,
    }
}

/// Whether `viewer` may act at all: a rights-holding, well-formed principal.
pub(crate) fn has_rights(viewer: &Principal) -> bool {
    identity::require_rights(viewer).is_ok() && identity::validate(viewer).is_ok()
}

fn space_rank(kind: SpaceKind) -> u8 {
    match kind {
        SpaceKind::Pair => 0,
        SpaceKind::Session => 1,
        SpaceKind::Project => 2,
        SpaceKind::Rfd => 3,
        SpaceKind::Team => 4,
    }
}

/// Ranked recipients for `query` as `viewer` may address them.
pub fn pick(viewer: &Principal, query: &str, cx: &PickerContext<'_>) -> Picked {
    let mut out = Picked { resolved: Vec::new(), candidates: Vec::new() };
    if !has_rights(viewer) {
        return out;
    }
    let team = cx.team;
    let pq = PreparedQuery::new(query);
    let owner = viewer_owner(viewer, cx.principals);
    let tv = TeamViewer::new(viewer, owner, team);
    let readable: Vec<(&Space, Grants)> = cx
        .spaces
        .iter()
        .filter_map(|s| tv.grants_if_readable(&team.id, s).map(|g| (s, g)))
        .collect();
    // Every per-principal and per-thread lookup below is a hash probe, built once per call, so a
    // keystroke costs O(principals + spaces x members + recent) rather than O(principals x spaces x
    // members).
    // Score principals first, so the space index below covers only the agents that matched.
    let matched: Vec<(&Principal, u8)> = cx
        .principals
        .iter()
        .filter(|p| {
            p.id != viewer.id
                && p.team_id == team.id
                && p.via.is_none()
                && identity::validate(p).is_ok()
        })
        .filter_map(|p| Some((p, pq.score_fields(&[&p.handle, &p.display_name])?)))
        .collect();
    let mut matched_agents: Vec<&str> = Vec::new();
    let mut has_person = false;
    for &(p, _) in &matched {
        match p.kind {
            PrincipalKind::Agent => matched_agents.push(p.id.as_str()),
            PrincipalKind::Person => has_person = true,
        }
    }
    let agents_set: Option<HashSet<&str>> =
        (matched_agents.len() > 4).then(|| matched_agents.iter().copied().collect());
    // The viewer's pair space with each other member (lowest id wins), and each matched agent's
    // best readable space: a pair first, then session, project, RFD, team; lowest id within a rank.
    let mut pair_of: HashMap<&str, &(&Space, Grants)> = HashMap::new();
    let mut best_of: HashMap<&str, &(&Space, Grants)> =
        HashMap::with_capacity(matched_agents.len());
    for entry in &readable {
        let s = entry.0;
        if has_person
            && s.kind == SpaceKind::Pair
            && s.members.len() == 2
            && s.is_member(&viewer.id)
        {
            for m in &s.members {
                let slot = pair_of.entry(m.as_str()).or_insert(entry);
                if s.id < slot.0.id {
                    *slot = entry;
                }
            }
        }
        if matched_agents.is_empty() {
            continue;
        }
        let rank = space_rank(s.kind);
        match &agents_set {
            Some(set) => {
                for m in &s.members {
                    if !set.contains(m.as_str()) {
                        continue;
                    }
                    let slot = best_of.entry(m.as_str()).or_insert(entry);
                    if (rank, &s.id) < (space_rank(slot.0.kind), &slot.0.id) {
                        *slot = entry;
                    }
                }
            }
            None => {
                for &agent_id in &matched_agents {
                    if let Some(slot) = best_of.get(agent_id)
                        && (rank, &s.id) >= (space_rank(slot.0.kind), &slot.0.id)
                    {
                        continue;
                    }
                    if s.is_member(agent_id) {
                        best_of.insert(agent_id, entry);
                    }
                }
            }
        }
    }

    if query.trim().starts_with('@') {
        out.resolved = match identity::resolve_handle(query, &team.id, cx.principals) {
            Resolved::One(p) if p.id != viewer.id => vec![p.id.clone()],
            Resolved::Ambiguous(ps) => ps.into_iter().map(|p| p.id).collect(),
            _ => Vec::new(),
        };
    }

    let here: HashMap<&str, &Participant> = if matched.is_empty() {
        HashMap::new()
    } else {
        cx.here.iter().map(|h| (h.principal_id.as_str(), h)).collect()
    };
    let mut by_id: Option<HashMap<&str, &Principal>> = None;

    // Tuple: (unresolved, kind, score, recency_index, Candidate)
    let resolved_set: Option<HashSet<&str>> =
        (out.resolved.len() > 2).then(|| out.resolved.iter().map(String::as_str).collect());
    let is_unresolved = |id: &str| match &resolved_set {
        Some(set) => !set.contains(id),
        None => !out.resolved.iter().any(|r| r == id),
    };

    let mut scored: Vec<(bool, CandidateKind, u8, Option<usize>, Candidate)> =
        Vec::with_capacity(matched.len().saturating_add(readable.len()));
    let mut paired: HashSet<&str> = HashSet::new();
    for &(p, s) in &matched {
        let h = here.get(p.id.as_str()).copied();
        let c = match p.kind {
            PrincipalKind::Person => {
                let pair = pair_of.get(p.id.as_str()).copied();
                if let Some((ps, _)) = pair {
                    paired.insert(ps.id.as_str());
                }
                Candidate {
                    kind: CandidateKind::Person,
                    id: p.id.clone(),
                    label: p.display_name.clone(),
                    handle: Some(p.handle.clone()),
                    space_id: pair.map(|(ps, _)| ps.id.clone()),
                    grants: pair.map(|(_, g)| g.clone()).unwrap_or_default(),
                    mode: DeliveryMode::Ask,
                    wake_allowed: false,
                    owner: None,
                    harness: p.harness.clone(),
                    session_id: p.session_id.clone(),
                    status: h.map(|h| h.status),
                    working: h.is_some_and(|h| h.working),
                }
            }
            PrincipalKind::Agent => {
                // The agent's space with the viewer: a pair first, then session, project, RFD, team.
                let Some((sp, g)) = best_of.get(p.id.as_str()).copied() else {
                    continue;
                };
                let wake = wake_allowed_member(sp, p);
                let suggested = sp
                    .agent_policy
                    .get(&p.id)
                    .filter(|a| Some(a.granted_by.as_str()) == p.owner_person_id.as_deref())
                    .map_or(DeliveryMode::Ask, |a| a.default_mode);
                let mode = match suggested {
                    DeliveryMode::Wake if !wake => DeliveryMode::Ask,
                    m => m,
                };
                let owner_name = p.owner_person_id.as_deref().map(|o| {
                    let map = by_id.get_or_insert_with(|| {
                        cx.principals.iter().map(|pr| (pr.id.as_str(), pr)).collect()
                    });
                    map.get(o).map_or_else(|| o.to_owned(), |op| op.display_name.clone())
                });
                Candidate {
                    kind: CandidateKind::Agent,
                    id: p.id.clone(),
                    label: p.display_name.clone(),
                    handle: Some(p.handle.clone()),
                    space_id: Some(sp.id.clone()),
                    grants: g.clone(),
                    mode,
                    wake_allowed: wake,
                    owner: owner_name,
                    harness: p.harness.clone(),
                    session_id: p.session_id.clone(),
                    status: h.map(|h| h.status),
                    working: h.is_some_and(|h| h.working),
                }
            }
        };
        let unresolved = is_unresolved(&c.id);
        let kind = c.kind;
        scored.push((unresolved, kind, s, None, c));
    }

    let space_candidate = |kind: CandidateKind, s: &Space, g: &Grants| Candidate {
        kind,
        id: s.id.clone(),
        label: s.title.clone(),
        handle: None,
        space_id: Some(s.id.clone()),
        grants: g.clone(),
        mode: DeliveryMode::Ask,
        wake_allowed: false,
        owner: None,
        harness: None,
        session_id: None,
        status: None,
        working: false,
    };
    for (s, g) in &readable {
        if paired.contains(s.id.as_str()) {
            continue;
        }
        let Some(sc) = pq.score_fields(&[&s.title, &s.id]) else { continue };
        let kind = match s.kind {
            SpaceKind::Pair => CandidateKind::PairSpace,
            SpaceKind::Team => CandidateKind::Team,
            _ => CandidateKind::Space,
        };
        let unresolved = is_unresolved(&s.id);
        scored.push((unresolved, kind, sc, None, space_candidate(kind, s, g)));
    }

    if !cx.recent.is_empty() {
        let mut readable_by: HashMap<&str, &(&Space, Grants)> =
            HashMap::with_capacity(readable.len());
        for e in &readable {
            readable_by.entry(e.0.id.as_str()).or_insert(e);
        }
        // Keep last-seen recency index if duplicate thread ids exist, matching HashMap::collect.
        let mut last_idx: Option<HashMap<&str, usize>> = None;
        for (i, t) in cx.recent.iter().enumerate() {
            let Some((s, g)) = readable_by.get(t.space_id.as_str()).copied() else { continue };
            let Some(sc) = pq.score_fields(&[&t.subject]) else { continue };
            let at = if last_idx.is_some() {
                last_idx.as_ref().and_then(|m| m.get(t.id.as_str()).copied()).unwrap_or(i)
            } else {
                // Fast path: recent thread ids are unique in practice.
                let _ = &mut last_idx;
                i
            };
            let unresolved = is_unresolved(&t.id);
            scored.push((
                unresolved,
                CandidateKind::Thread,
                sc,
                Some(at),
                Candidate {
                    kind: CandidateKind::Thread,
                    id: t.id.clone(),
                    label: t.subject.clone(),
                    ..space_candidate(CandidateKind::Thread, s, g)
                },
            ));
        }
    }

    scored.sort_by(|a, b| {
        (a.0, a.1, a.2, a.3)
            .cmp(&(b.0, b.1, b.2, b.3))
            .then_with(|| cmp_ci(&a.4.label, &b.4.label))
            .then_with(|| a.4.id.cmp(&b.4.id))
    });
    out.candidates = scored.into_iter().map(|(_, _, _, _, c)| c).collect();
    out
}

#[cfg(test)]
#[path = "picker_tests.rs"]
mod tests;
