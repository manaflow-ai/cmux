//! The team switcher, space navigator and search (RFD 0170, "Native surfaces" 1, phase 1).
//!
//! The sidebar lists the viewer's teams, the current team's spaces with unread counts and who is
//! live in each, and a search that opens a person, agent, thread, RFD or session without knowing
//! which backend stores it. Every space, thread and session goes through the viewer's own read
//! permission. Spaces follow the team's own order (`team.spaces`, its customization), then title.
//! Nothing here does I/O; the host passes the records in.

use std::collections::{BTreeMap, HashMap, HashSet};

use serde::{Deserialize, Serialize};

use cmux_sync::presence::Status;

use crate::identity::{self, PrincipalKind};
use crate::model::{Principal, Space, SpaceKind, Team, Thread, ThreadState};
use crate::permission::{Grants, TeamViewer};
use crate::picker::{PreparedQuery, cmp_ci, has_rights, viewer_owner};
use crate::presence::Participant;
use crate::refs::{RefKey, RefKind, RefSource};

/// A session the host knows, with the space it lives in.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SessionEntry {
    pub id: String,
    pub title: String,
    pub space_id: String,
}

/// What the navigator reads.
#[derive(Debug, Clone, Copy)]
pub struct NavContext<'a> {
    pub teams: &'a [Team],
    pub current_team_id: &'a str,
    pub spaces: &'a [Space],
    pub principals: &'a [Principal],
    pub threads: &'a [Thread],
    /// Thread id to the viewer's unread count.
    pub unread: &'a BTreeMap<String, u32>,
    /// Space id to who is here. A lease: read, never stored.
    pub here: &'a BTreeMap<String, Vec<Participant>>,
    pub sessions: &'a [SessionEntry],
    /// RFDs the host may show this viewer, with titles.
    pub rfds: &'a [(RefKey, String)],
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TeamRow {
    pub id: String,
    pub name: String,
    pub current: bool,
    pub unread: u32,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct LiveRow {
    pub principal_id: String,
    pub name: String,
    pub status: Status,
    pub working: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SpaceRow {
    pub id: String,
    pub title: String,
    pub kind: SpaceKind,
    pub unread: u32,
    /// Open threads.
    pub open: u32,
    pub grants: Grants,
    /// The first [`LIVE_PREVIEW`] live people by name; `people_live` counts all of them.
    pub people: Vec<LiveRow>,
    /// The first [`LIVE_PREVIEW`] live agents by name; `agents_live` counts all of them.
    pub agents: Vec<LiveRow>,
    pub people_live: u32,
    pub agents_live: u32,
}

/// Live rows a space row carries per kind. The sidebar shows a few faces and a count, so the
/// answer stays the same size however many are live: at 1000 people and 1000 agents in 200
/// spaces, every live row made a 1.56 MB answer. The whole list is the picker's and Session
/// Info's.
pub const LIVE_PREVIEW: usize = 8;

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Navigator {
    pub teams: Vec<TeamRow>,
    pub spaces: Vec<SpaceRow>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum HitKind {
    Person,
    Agent,
    Thread,
    Rfd,
    Session,
    Space,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Hit {
    pub kind: HitKind,
    pub label: String,
    /// A principal id for a person or agent; else the ref's id.
    pub id: String,
    /// What opening the hit navigates to; `None` for a principal (the host opens its profile).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub open: Option<RefKey>,
    /// A space title, an agent's owner, or an RFD's label.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub detail: Option<String>,
}

/// Longest search result list.
pub const SEARCH_LIMIT: usize = 50;

fn teams_of<'a>(viewer: &Principal, cx: &NavContext<'a>) -> Vec<&'a Team> {
    cx.teams.iter().filter(|t| t.id == viewer.team_id || t.members.contains(&viewer.id)).collect()
}

fn readable<'a>(
    viewer: &Principal,
    owner: Option<&Principal>,
    team: &Team,
    cx: &NavContext<'a>,
) -> Vec<(&'a Space, Grants)> {
    let tv = TeamViewer::new(viewer, owner, team);
    cx.spaces.iter().filter_map(|s| tv.grants_if_readable(&team.id, s).map(|g| (s, g))).collect()
}

/// Per space id: the viewer's unread count and open threads, from one pass over the threads.
fn thread_counts<'a>(cx: &NavContext<'a>) -> HashMap<&'a str, (u32, u32)> {
    let mut counts: HashMap<&str, (u32, u32)> = HashMap::new();
    for t in cx.threads {
        let c = counts.entry(t.space_id.as_str()).or_default();
        c.0 += cx.unread.get(&t.id).copied().unwrap_or(0);
        if t.state == ThreadState::Open {
            c.1 += 1;
        }
    }
    counts
}

/// The sidebar as `viewer` may see it, or `None` for a bridge author, a malformed principal or a
/// viewer outside the current team.
pub fn navigator(viewer: &Principal, cx: &NavContext<'_>) -> Option<Navigator> {
    if !has_rights(viewer) {
        return None;
    }
    let teams = teams_of(viewer, cx);
    let current = teams.iter().find(|t| t.id == cx.current_team_id).copied()?;
    let owner = viewer_owner(viewer, cx.principals);
    let counts = thread_counts(cx);
    let count = |s: &Space| counts.get(s.id.as_str()).copied().unwrap_or_default();

    // Single pass over `cx.spaces` for all member teams' unread counts and the current team's
    // readable spaces, avoiding O(teams * spaces * principals).
    let team_viewers: HashMap<&str, TeamViewer<'_>> =
        teams.iter().map(|&t| (t.id.as_str(), TeamViewer::new(viewer, owner, t))).collect();
    let mut team_unread: HashMap<&str, u32> = HashMap::with_capacity(teams.len());
    let mut current_readable: Vec<(&Space, Grants)> = Vec::new();
    for s in cx.spaces {
        let Some(tv) = team_viewers.get(s.team_id.as_str()) else { continue };
        let Some(g) = tv.grants_if_readable(&s.team_id, s) else { continue };
        let slot = team_unread.entry(s.team_id.as_str()).or_default();
        *slot = slot.saturating_add(count(s).0);
        if s.team_id == current.id {
            current_readable.push((s, g));
        }
    }
    let team_rows = teams
        .iter()
        .map(|t| TeamRow {
            id: t.id.clone(),
            name: t.name.clone(),
            current: t.id == current.id,
            unread: team_unread.get(t.id.as_str()).copied().unwrap_or(0),
        })
        .collect();

    let position: HashMap<&str, usize> =
        current.spaces.iter().enumerate().rev().map(|(i, id)| (id.as_str(), i)).collect();
    let mut spaces: Vec<(usize, &Space, Grants)> = current_readable
        .into_iter()
        .map(|(s, g)| {
            let order = position.get(s.id.as_str()).copied().unwrap_or(usize::MAX);
            (order, s, g)
        })
        .collect();
    spaces.sort_by(|(oa, a, _), (ob, b, _)| {
        oa.cmp(ob).then_with(|| cmp_ci(&a.title, &b.title)).then_with(|| a.id.cmp(&b.id))
    });
    let bridged: HashSet<&str> =
        cx.principals.iter().filter(|p| p.via.is_some()).map(|p| p.id.as_str()).collect();
    let mut people_top: Vec<&Participant> = Vec::with_capacity(LIVE_PREVIEW);
    let mut agents_top: Vec<&Participant> = Vec::with_capacity(LIVE_PREVIEW);
    let space_rows = spaces
        .into_iter()
        .map(|(_, s, grants)| {
            let live = cx.here.get(&s.id).map_or(&[][..], Vec::as_slice);
            // Member sets pay off only past a few lookups; a small space scans its list.
            let members: Option<HashSet<&str>> = (live.len() > 4 && s.members.len() > 8)
                .then(|| s.members.iter().map(String::as_str).collect());
            let is_member = |id: &str| match &members {
                Some(m) => m.contains(id),
                None => s.is_member(id),
            };
            people_top.clear();
            agents_top.clear();
            let mut people_live: u32 = 0;
            let mut agents_live: u32 = 0;
            for h in live {
                if !is_member(&h.principal_id)
                    || (!bridged.is_empty() && bridged.contains(h.principal_id.as_str()))
                {
                    continue;
                }
                match h.kind {
                    PrincipalKind::Person => {
                        people_live = people_live.saturating_add(1);
                        insert_top_participant(&mut people_top, h, LIVE_PREVIEW);
                    }
                    PrincipalKind::Agent => {
                        agents_live = agents_live.saturating_add(1);
                        insert_top_participant(&mut agents_top, h, LIVE_PREVIEW);
                    }
                }
            }
            let people = people_top
                .iter()
                .map(|h| LiveRow {
                    principal_id: h.principal_id.clone(),
                    name: h.name.clone(),
                    status: h.status,
                    working: h.working,
                })
                .collect();
            let agents = agents_top
                .iter()
                .map(|h| LiveRow {
                    principal_id: h.principal_id.clone(),
                    name: h.name.clone(),
                    status: h.status,
                    working: h.working,
                })
                .collect();
            let (unread, open) = count(s);
            SpaceRow {
                id: s.id.clone(),
                title: s.title.clone(),
                kind: s.kind,
                unread,
                open,
                grants,
                people,
                agents,
                people_live,
                agents_live,
            }
        })
        .collect();
    Some(Navigator { teams: team_rows, spaces: space_rows })
}

#[inline]
fn cmp_participant(a: &Participant, b: &Participant) -> std::cmp::Ordering {
    cmp_ci(&a.name, &b.name).then_with(|| a.principal_id.cmp(&b.principal_id))
}

#[inline]
fn insert_top_participant<'a>(top: &mut Vec<&'a Participant>, cand: &'a Participant, limit: usize) {
    if limit == 0 {
        return;
    }
    if top.len() == limit
        && let Some(&worst) = top.last()
        && cmp_participant(cand, worst) != std::cmp::Ordering::Less
    {
        return;
    }
    let pos = top.partition_point(|&existing| {
        cmp_participant(existing, cand) != std::cmp::Ordering::Greater
    });
    if top.len() == limit {
        top.pop();
    }
    top.insert(pos, cand);
}

/// Search the current team for `query`: people, agents, threads, RFDs, sessions and spaces, each
/// through the viewer's read permission; best match first, at most [`SEARCH_LIMIT`].
#[inline]
fn trimmed_plain_ref_id(id: &str) -> Option<&str> {
    let trimmed = id.trim();
    (!trimmed.is_empty() && !trimmed.chars().any(char::is_control)).then_some(trimmed)
}

enum RawHitDetail<'a> {
    None,
    AgentOwner(Option<&'a str>),
    SpaceTitle(&'a str),
    RfdKey(&'a RefKey),
}

struct RawHit<'a> {
    score: u8,
    kind: HitKind,
    label: &'a str,
    id: &'a str,
    detail: RawHitDetail<'a>,
}

#[inline]
fn cmp_raw_hit(a: &RawHit<'_>, b: &RawHit<'_>) -> std::cmp::Ordering {
    (a.score, a.kind)
        .cmp(&(b.score, b.kind))
        .then_with(|| cmp_ci(a.label, b.label))
        .then_with(|| a.id.cmp(b.id))
}

pub fn search(viewer: &Principal, query: &str, cx: &NavContext<'_>) -> Vec<Hit> {
    let pq = PreparedQuery::new(query);
    if !has_rights(viewer) || pq.is_empty() {
        return Vec::new();
    }
    let Some(team) = teams_of(viewer, cx).into_iter().find(|t| t.id == cx.current_team_id) else {
        return Vec::new();
    };
    let owner = viewer_owner(viewer, cx.principals);
    let spaces = readable(viewer, owner, team, cx);
    let by_space: HashMap<&str, &Space> = spaces.iter().map(|(s, _)| (s.id.as_str(), *s)).collect();
    let space_of = |id: &str| by_space.get(id).copied();
    let mut raw_hits: Vec<RawHit<'_>> = Vec::with_capacity(SEARCH_LIMIT.saturating_mul(2));

    for p in cx.principals {
        if p.team_id != team.id || p.via.is_some() || identity::validate(p).is_err() {
            continue;
        }
        let Some(sc) = pq.score_fields(&[&p.handle, &p.display_name]) else { continue };
        let (kind, detail) = match p.kind {
            PrincipalKind::Person => (HitKind::Person, RawHitDetail::None),
            PrincipalKind::Agent => {
                (HitKind::Agent, RawHitDetail::AgentOwner(p.owner_person_id.as_deref()))
            }
        };
        raw_hits.push(RawHit { score: sc, kind, label: &p.display_name, id: &p.id, detail });
    }
    for t in cx.threads {
        let Some(s) = space_of(&t.space_id) else { continue };
        let Some(sc) = pq.score_fields(&[&t.subject]) else { continue };
        let Some(id) = trimmed_plain_ref_id(&t.id) else { continue };
        raw_hits.push(RawHit {
            score: sc,
            kind: HitKind::Thread,
            label: &t.subject,
            id,
            detail: RawHitDetail::SpaceTitle(&s.title),
        });
    }
    let mut rfd_label = String::with_capacity(16);
    for (key, title) in cx.rfds.iter().filter(|(k, _)| k.kind == RefKind::Rfd) {
        rfd_label.clear();
        rfd_label.push_str("RFD ");
        rfd_label.push_str(&key.id);
        let Some(sc) = pq.score_fields(&[title, &rfd_label, &key.id]) else { continue };
        raw_hits.push(RawHit {
            score: sc,
            kind: HitKind::Rfd,
            label: title,
            id: &key.id,
            detail: RawHitDetail::RfdKey(key),
        });
    }
    for e in cx.sessions {
        let Some(s) = space_of(&e.space_id) else { continue };
        let Some(sc) = pq.score_fields(&[&e.title, &e.id]) else { continue };
        let Some(id) = trimmed_plain_ref_id(&e.id) else { continue };
        raw_hits.push(RawHit {
            score: sc,
            kind: HitKind::Session,
            label: &e.title,
            id,
            detail: RawHitDetail::SpaceTitle(&s.title),
        });
    }
    for (s, _) in &spaces {
        let Some(sc) = pq.score_fields(&[&s.title]) else { continue };
        let Some(id) = trimmed_plain_ref_id(&s.id) else { continue };
        raw_hits.push(RawHit {
            score: sc,
            kind: HitKind::Space,
            label: &s.title,
            id,
            detail: RawHitDetail::None,
        });
    }

    if raw_hits.len() > SEARCH_LIMIT {
        raw_hits.select_nth_unstable_by(SEARCH_LIMIT, cmp_raw_hit);
        raw_hits.truncate(SEARCH_LIMIT);
    }
    raw_hits.sort_by(cmp_raw_hit);

    let mut by_id: Option<HashMap<&str, &Principal>> = None;
    raw_hits
        .into_iter()
        .map(|r| match r.detail {
            RawHitDetail::None => match r.kind {
                HitKind::Space => {
                    let key = RefKey {
                        kind: RefKind::Space,
                        source: RefSource::Cmux,
                        id: r.id.to_owned(),
                    };
                    Hit {
                        kind: HitKind::Space,
                        label: r.label.to_owned(),
                        id: key.id.clone(),
                        open: Some(key),
                        detail: None,
                    }
                }
                _ => Hit {
                    kind: r.kind,
                    label: r.label.to_owned(),
                    id: r.id.to_owned(),
                    open: None,
                    detail: None,
                },
            },
            RawHitDetail::AgentOwner(owner_id) => {
                let detail = owner_id.map(|o| {
                    let map = by_id.get_or_insert_with(|| {
                        cx.principals.iter().map(|p| (p.id.as_str(), p)).collect()
                    });
                    map.get(o).map_or_else(|| o.to_owned(), |op| op.display_name.clone())
                });
                Hit {
                    kind: HitKind::Agent,
                    label: r.label.to_owned(),
                    id: r.id.to_owned(),
                    open: None,
                    detail,
                }
            }
            RawHitDetail::SpaceTitle(title) => {
                let ref_kind = match r.kind {
                    HitKind::Thread => RefKind::Thread,
                    _ => RefKind::Session,
                };
                let key = RefKey { kind: ref_kind, source: RefSource::Cmux, id: r.id.to_owned() };
                Hit {
                    kind: r.kind,
                    label: r.label.to_owned(),
                    id: key.id.clone(),
                    open: Some(key),
                    detail: Some(title.to_owned()),
                }
            }
            RawHitDetail::RfdKey(key) => {
                let mut detail = String::with_capacity(4 + key.id.len());
                detail.push_str("RFD ");
                detail.push_str(&key.id);
                Hit {
                    kind: HitKind::Rfd,
                    label: r.label.to_owned(),
                    id: key.id.clone(),
                    open: Some(key.clone()),
                    detail: Some(detail),
                }
            }
        })
        .collect()
}
