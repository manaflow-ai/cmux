//! Which chat an open of an existing session binds, and on which host (`agent.openSessionTab`,
//! `agent.openSessionWorkspace`, `cmux agent open`/`open-tab`, `AgentLaneStore.tabSession`),
//! decided before any workspace is made, so a refusal makes nothing.
//!
//! RFD 0074 ("One session, many views"): a view attaches to the session's journal by its id;
//! where the session runs is not what the view looks at. A tab never binds to another machine's
//! daemon (cx-k21v): a peer's chat binds to the session this Mac's acpmux mirrors, which forwards
//! to the peer. So a machine name in `--host` (or a `host/id` id) is a way to say which chat,
//! never where the tab goes:
//!
//! - a home agent's host (`chief:<id>`) and the host the home agent runs on stay as given;
//! - this Mac's host, one of this Mac's own machine names (`local_names`: `--host <this Mac>` run
//!   on that machine), or none: this Mac's chat by acpmux's id, its harness's id or its name;
//!   a plain id no chat here has, but one peer's live chat has, is that chat;
//! - a peer's name: that peer's live chat by id, `<peer>/<id>` or `<peer>/<name>`; an id whose
//!   chat moved (its copy there is closed, a live copy runs elsewhere) is the live copy;
//! - one id live on more than one machine is refused with the machines to choose from, and the
//!   chosen one binds by its machine-qualified id (`<peer>/<id>`), which this Mac's acpmux routes;
//! - a host that is no peer, no home agent and not this Mac is refused, naming the peers;
//! - while the lane watch has not listed every session (`lanesLive` false), nothing can be
//!   checked: a peer's chat binds by its qualified id, and the chat pane says what it finds.

use serde::{Deserialize, Serialize};

use crate::session_tab::CHIEF_HOST_PREFIX;

/// One live chat the lane watch lists (`AgentActivityLane`): closed sessions have no lane.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct TargetLane {
    /// acpmux's session id (the peer's own id for a peer's chat).
    pub id: String,
    /// acpmux's name (`<peer>/<name>` for a peer's).
    pub name: String,
    /// The peer that runs it; none on this Mac.
    pub peer: Option<String>,
    /// The harness's own session id.
    pub agent_session: Option<String>,
    /// acpmux's short name.
    pub short_name: Option<String>,
}

/// What the open reads of the app: the asked session and host, and the lane watch.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct SessionTargetFacts {
    /// The asked session: an id, `<host>/<id>`, a name or `<peer>/<name>`.
    pub session: String,
    /// The asked host (`--host`): a machine name or `chief:<id>`; none: wherever it runs.
    pub host: Option<String>,
    /// This Mac's acpmux host.
    pub local_host: Option<String>,
    /// The host the home agent runs on.
    pub chief_host: Option<String>,
    /// The lane watch has listed every session (`AgentLaneStore.live`).
    pub lanes_live: bool,
    /// Every live chat, this Mac's and its peers'. The same id may be listed once per machine.
    pub lanes: Vec<TargetLane>,
    /// Peers this Mac mirrors beyond the lanes' (a peer whose chats are all closed).
    pub peers: Vec<String>,
    /// This Mac's own machine names (its host name, local host name), any case: a `--host` that
    /// names one is this Mac, never a peer to find.
    pub local_names: Vec<String>,
}

/// Why an open binds no chat.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", tag = "kind")]
pub enum SessionTargetRefusal {
    /// No session was named.
    SessionRequired,
    /// More than one chat here goes by `session`.
    AmbiguousLocal {
        /// The asked session.
        session: String,
    },
    /// `peer` has no live chat named `session`.
    NoPeerSession {
        /// The asked session.
        session: String,
        /// The asked peer.
        peer: String,
    },
    /// More than one live chat of `peer` has the name `session`.
    AmbiguousPeerSession {
        /// The asked session.
        session: String,
        /// The asked peer.
        peer: String,
    },
    /// `session` is live on more than one machine: name one.
    AmbiguousHosts {
        /// The asked session.
        session: String,
        /// The machines it is live on, sorted; this Mac's as its host name.
        hosts: Vec<String>,
    },
    /// `host` is no machine this Mac mirrors.
    UnknownHost {
        /// The asked host.
        host: String,
        /// The peers this Mac mirrors, sorted.
        peers: Vec<String>,
    },
}

impl SessionTargetRefusal {
    /// The refusal's English text (the app localizes by kind).
    pub fn message(&self) -> String {
        match self {
            SessionTargetRefusal::SessionRequired => "name a session to open".to_owned(),
            SessionTargetRefusal::AmbiguousLocal { session } => {
                format!("More than one chat here is named {session}. Name it by its session id.")
            }
            SessionTargetRefusal::NoPeerSession { session, peer } => {
                format!("{peer} has no running chat named {session}.")
            }
            SessionTargetRefusal::AmbiguousPeerSession { session, peer } => {
                format!("{peer} has more than one chat named {session}. Name it by its session id.")
            }
            SessionTargetRefusal::AmbiguousHosts { session, hosts } => format!(
                "{session} runs on more than one machine ({}). Choose one with --host, or name it as HOST/{session}.",
                hosts.join(", ")
            ),
            SessionTargetRefusal::UnknownHost { host, peers } if peers.is_empty() => {
                format!("{host} is not a machine this Mac mirrors.")
            }
            SessionTargetRefusal::UnknownHost { host, peers } => format!(
                "{host} is not a machine this Mac mirrors. Choose one of: {}.",
                peers.join(", ")
            ),
        }
    }
}

/// Which chat to bind, or why none.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", tag = "kind")]
pub enum SessionTarget {
    /// Bind `session` with the record host `host` (none: this Mac's acpmux, a peer's chat included).
    Open {
        /// The session id the tab records.
        session: String,
        /// The record's host; none: this Mac's acpmux.
        host: Option<String>,
    },
    /// Refused before anything is made.
    Refused {
        /// Why.
        refusal: SessionTargetRefusal,
        /// Its English text.
        message: String,
    },
}

impl SessionTarget {
    fn open(session: impl Into<String>, host: Option<String>) -> Self {
        SessionTarget::Open { session: session.into(), host }
    }

    fn refused(refusal: SessionTargetRefusal) -> Self {
        let message = refusal.message();
        SessionTarget::Refused { refusal, message }
    }
}

fn non_empty(text: Option<&str>) -> Option<String> {
    text.map(str::trim).filter(|text| !text.is_empty()).map(str::to_owned)
}

/// Whether `name` is one of this Mac's own machine names (ASCII case-insensitive).
fn names_this_mac(facts: &SessionTargetFacts, name: &str) -> bool {
    facts.local_names.iter().any(|own| {
        let own = own.trim();
        !own.is_empty() && own.eq_ignore_ascii_case(name)
    })
}

/// The peers the facts know: the lanes' and the listed ones, sorted, once each.
fn known_peers(facts: &SessionTargetFacts) -> Vec<String> {
    let mut peers: Vec<String> = facts
        .lanes
        .iter()
        .filter_map(|lane| lane.peer.clone())
        .chain(facts.peers.iter().cloned())
        .filter(|peer| !peer.is_empty())
        .collect();
    peers.sort();
    peers.dedup();
    peers
}

/// The machines a lane list holds `id` live on: a peer's name, or this Mac's host (`local`) for
/// this Mac's chat. Sorted, once each.
fn live_hosts(lanes: &[&TargetLane], local: &str) -> Vec<String> {
    let mut hosts: Vec<String> =
        lanes.iter().map(|lane| lane.peer.clone().unwrap_or_else(|| local.to_owned())).collect();
    hosts.sort();
    hosts.dedup();
    hosts
}

/// The chat `session` on `peer` binds: its id, qualified when the id is live on another machine
/// too (this Mac's acpmux then needs the machine to know which).
fn peer_bind(facts: &SessionTargetFacts, peer: &str, id: &str) -> SessionTarget {
    let elsewhere =
        facts.lanes.iter().any(|lane| lane.id == id && lane.peer.as_deref() != Some(peer));
    if elsewhere {
        SessionTarget::open(format!("{peer}/{id}"), None)
    } else {
        SessionTarget::open(id, None)
    }
}

/// Which chat an open of `facts.session` binds (see the module).
pub fn session_target(facts: &SessionTargetFacts) -> SessionTarget {
    let Some(mut session) = non_empty(Some(&facts.session)) else {
        return SessionTarget::refused(SessionTargetRefusal::SessionRequired);
    };
    let mut host = non_empty(facts.host.as_deref());
    let local_host = non_empty(facts.local_host.as_deref());
    let peers = known_peers(facts);

    // `<host>/<id>` with no `--host`: the machine the id is qualified with.
    if host.is_none()
        && let Some((prefix, rest)) = session.split_once('/')
        && !prefix.is_empty()
        && !rest.is_empty()
        && (peers.iter().any(|peer| peer == prefix)
            || local_host.as_deref() == Some(prefix)
            || names_this_mac(facts, prefix))
    {
        (host, session) = (Some(prefix.to_owned()), rest.to_owned());
    }

    // One of this Mac's own names (`--host <this Mac>` run here): this Mac's host, so the chat
    // opens here and the tab records this Mac's acpmux (cmux agent open run on the machine it names).
    if let Some(named) = host.as_deref()
        && local_host.as_deref() != Some(named)
        && !named.starts_with(CHIEF_HOST_PREFIX)
        && facts.chief_host.as_deref() != Some(named)
        && names_this_mac(facts, named)
    {
        host = local_host.clone();
    }

    match host {
        Some(chief)
            if chief.starts_with(CHIEF_HOST_PREFIX)
                || facts.chief_host.as_deref() == Some(chief.as_str()) =>
        {
            SessionTarget::open(session, Some(chief))
        }
        None => local_target(facts, session, None, local_host.as_deref()),
        Some(local) if Some(local.as_str()) == local_host.as_deref() => {
            local_target(facts, session, Some(local.clone()), Some(local.as_str()))
        }
        Some(peer) if peers.contains(&peer) => peer_target(facts, session, &peer),
        // The watch has not listed every session: no peer can be ruled out, so the chat binds by
        // its qualified id through this Mac's acpmux, which routes it or says it has none.
        Some(peer) if !facts.lanes_live => SessionTarget::open(format!("{peer}/{session}"), None),
        Some(host) => SessionTarget::refused(SessionTargetRefusal::UnknownHost { host, peers }),
    }
}

/// This Mac's chat (`host` this Mac's, or none): acpmux's id wins, then the harness's id, the
/// acpmux name or its short name, which must name one chat. With no host asked, an id only peers
/// list live is the peer's chat when one machine runs it, else refused with the machines.
fn local_target(
    facts: &SessionTargetFacts,
    session: String,
    host: Option<String>,
    local_host: Option<&str>,
) -> SessionTarget {
    if !facts.lanes_live {
        return SessionTarget::open(session, host);
    }
    let local = local_host.unwrap_or("this Mac");
    let by_id: Vec<&TargetLane> = facts.lanes.iter().filter(|lane| lane.id == session).collect();
    if by_id.iter().any(|lane| lane.peer.is_none()) {
        return SessionTarget::open(session, host);
    }
    if host.is_none() && !by_id.is_empty() {
        let hosts = live_hosts(&by_id, local);
        return match hosts.as_slice() {
            [_] => SessionTarget::open(session, None),
            _ => SessionTarget::refused(SessionTargetRefusal::AmbiguousHosts { session, hosts }),
        };
    }
    let named: Vec<&TargetLane> = facts
        .lanes
        .iter()
        .filter(|lane| {
            lane.peer.is_none()
                && (lane.agent_session.as_deref() == Some(session.as_str())
                    || lane.name == session
                    || lane.short_name.as_deref() == Some(session.as_str()))
        })
        .collect();
    match named.as_slice() {
        [] => SessionTarget::open(session, host),
        [one] => SessionTarget::open(one.id.clone(), host),
        _ => SessionTarget::refused(SessionTargetRefusal::AmbiguousLocal { session }),
    }
}

/// Peer `peer`'s chat: by id (also `<peer>/<id>`), else by its acpmux name `<peer>/<name>`, which
/// must name one chat. An id the peer has no live chat of, live on exactly one other machine, is
/// that live copy (the chat moved there); live on several, refused with the machines.
fn peer_target(facts: &SessionTargetFacts, session: String, peer: &str) -> SessionTarget {
    let bare = session.strip_prefix(&format!("{peer}/")).unwrap_or(&session).to_owned();
    let mirrored: Vec<&TargetLane> =
        facts.lanes.iter().filter(|lane| lane.peer.as_deref() == Some(peer)).collect();
    if mirrored.iter().any(|lane| lane.id == bare) {
        return peer_bind(facts, peer, &bare);
    }
    let qualified = format!("{peer}/{bare}");
    let named: Vec<&TargetLane> =
        mirrored.iter().copied().filter(|lane| lane.name == qualified).collect();
    match named.as_slice() {
        [one] => return peer_bind(facts, peer, &one.id),
        [_, _, ..] => {
            return SessionTarget::refused(SessionTargetRefusal::AmbiguousPeerSession {
                session: bare,
                peer: peer.to_owned(),
            });
        }
        [] => {}
    }
    if !facts.lanes_live {
        return SessionTarget::open(qualified, None);
    }
    // The chat moved: its copy on `peer` is closed, and its live copy runs elsewhere.
    let elsewhere: Vec<&TargetLane> = facts.lanes.iter().filter(|lane| lane.id == bare).collect();
    let hosts = live_hosts(&elsewhere, facts.local_host.as_deref().unwrap_or("this Mac"));
    match (hosts.len(), elsewhere.first().map(|lane| lane.peer.as_deref())) {
        (0, _) | (_, None) => SessionTarget::refused(SessionTargetRefusal::NoPeerSession {
            session: bare,
            peer: peer.to_owned(),
        }),
        (1, Some(Some(other))) => peer_bind(facts, other, &bare),
        (1, Some(None)) => SessionTarget::open(bare, None),
        _ => SessionTarget::refused(SessionTargetRefusal::AmbiguousHosts { session: bare, hosts }),
    }
}
