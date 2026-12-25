//! Part of `Hub`; see `hub/mod.rs`. The same person's other machines that reach this daemon
//! through the mesh hub, and their sessions, from the hub's address book (`GET /v1/mesh/sessions`,
//! read after each heartbeat the hub takes, `server/mesh_relay.rs`). Their rows join the session
//! list, `watch`, `resolve` and `peers` as an ssh peer's do, marked `via: "hub"`, so the app lists a
//! joined machine's chats and opens one; the open reads it through the hub (`server/mesh_read.rs`).
//! They are kept apart from the ssh peers' rows (`remote_sessions`): a send or read that names one
//! is still the hub's to route (`Hub::mesh_may_route`), and an ssh peer's host is never listed twice.

use super::*;
use crate::mesh::{AddressBook, BookSession, RoleClaim};
use acpmux_book::index::OriginState;
use std::collections::BTreeMap;

/// The most hub rows kept: a person's machines list far fewer, and the list stays bounded.
const MAX_BOOK_ROWS: usize = 2048;

/// How long a machine a read stopped listing counts as dropped a moment ago, not never listed:
/// the hub's 30 s row TTL, plus a heartbeat backoff's 60 s cap, plus room for one more read.
#[cfg(feature = "hub-carrier")]
pub(crate) const RELIST_GRACE: std::time::Duration = std::time::Duration::from_secs(120);

/// How long `resolve` waits for a machine dropped a moment ago to be listed again: past a
/// backoff's 60 s cap less the stall itself, with this daemon reading the book every 10 s.
/// Gates wait at most [`GATE_RELIST_WAIT`] (inside the dialer's answer wait); the move's own
/// resolve on the source takes the long wait first.
#[cfg(feature = "hub-carrier")]
pub(crate) const DROPPED_RELIST_WAIT: std::time::Duration = std::time::Duration::from_secs(45);

#[derive(Default)]
pub(crate) struct MeshBook {
    /// `HOST/ID` to the hub's fields of it (`row_of`) and its row.
    rows: BTreeMap<String, (Bare, Arc<RemoteSession>)>,
    /// Rows a read no longer lists, by `HOST/ID`, kept as they were (at most [`MAX_BOOK_ROWS`],
    /// the longest gone dropped first): one that comes back as it left keeps its `updatedAt`.
    /// A hub outage longer than a heartbeat's TTL drops every machine's rows from the book until
    /// each one heartbeats again, and each came back stamped with this daemon's clock: 587 of 596
    /// rows one read listed at 00:14:38Z on 2026-11-27, after a 503 from 00:14:16Z, had no field
    /// changed.
    left: BTreeMap<String, Bare>,
    /// Each machine listed, with its newest heartbeat (ms since the epoch).
    pub(super) hosts: BTreeMap<String, u64>,
    /// The machines listed that the hub knows as Cloud machines (`BookDaemon::cloud`): their
    /// rows say `where: "cloud"`, every other hub machine's `where: "device"`.
    cloud_hosts: std::collections::BTreeSet<String>,
    /// The health each machine's daemon pushed on its heartbeat (RFD 0181 T1), with when the hub
    /// took it (ms): placement weighs a hub-only machine from it with no ask.
    pub(super) pushed: BTreeMap<String, (u64, Value)>,
    /// The book reads so far: a row no read lists now has an older one (`Bare::read`).
    reads: u64,
    /// Each machine listed, by its hub `daemonId` (its node key: what the hub carrier dials and
    /// what its Noise handshake proves), to its host. Kept whole by each read (`mine_by_key`),
    /// an ssh peer's machine too: the carrier is that machine's route when its ssh is down.
    /// Only the hub carrier reads it; the app's workspace targets leave ssh peers out
    /// (`mesh_book_route_machines`).
    #[cfg(feature = "hub-carrier")]
    machines: BTreeMap<String, String>,
    /// Each machine an earlier read listed and the newest read does not, by `daemonId`, to its
    /// host and when a read last listed it (ms). Not a listing: a gate never admits from it.
    /// Its one use is to tell "dropped a moment ago" from "never listed" (`mesh_book_machine_settled`).
    /// A hub stall longer than the 30 s row TTL expires every machine's row; the first read after
    /// it lists only the machines whose heartbeat the hub took since, while the rest sit in their
    /// backoff (up to 60 s). Two lane VMs were each unlisted for the other then, and a move
    /// between them was refused both ways (session-move-gcp, 2026-12-01 04:48Z).
    #[cfg(feature = "hub-carrier")]
    dropped: BTreeMap<String, (String, u64)>,
    /// Each of this person's machines the hub lists, ssh peers too, with its newest heartbeat
    /// (ms since the epoch). `hosts` leaves ssh peers out; this is the second signal a watch
    /// needs before it calls an ssh peer offline (`peer_link::offline_verdict`).
    beats: BTreeMap<String, u64>,
    /// The machines a read listed that the newest one does not: `peers` keeps them, offline.
    away: super::mesh_away::Away,
    /// The hosts of `away` as the last read left them, each a `Down` origin of the v2 list.
    down: std::collections::BTreeSet<String>,
    /// Whether a hub read has filled `machines` since this daemon started: before it, an empty
    /// list means "not read yet", not "the hub lists none" (`mesh_book_machines_once_read`).
    #[cfg(feature = "hub-carrier")]
    machines_read: bool,
    /// The reads of `machines` so far: a lookup that missed waits for one past it
    /// (`mesh_book_find_fresh`).
    #[cfg(feature = "hub-carrier")]
    machines_reads: u64,
    /// Why the hub's last heartbeat or book read failed with a failure that passes (a 503
    /// `mesh.unavailable`, no answer); None once a read succeeds. While set, `machines` is the
    /// last list read, not the hub's current one: a name it lacks is "not known", not "not listed".
    #[cfg(feature = "hub-carrier")]
    hub_failure: Option<String>,
    /// Woken by each read of `machines` (`apply_mesh_book`).
    #[cfg(feature = "hub-carrier")]
    machines_changed: Arc<tokio::sync::Notify>,
}

/// Whether `book` lists daemon `d` as one of this person's other machines (`mine`).
fn is_mine(
    d: &crate::mesh::BookDaemon,
    own_user: &str,
    own_daemon: Option<&str>,
    skip: &dyn Fn(&str) -> bool,
) -> bool {
    !(own_user.is_empty()
        || d.user != own_user
        || d.host.is_empty()
        || own_daemon == Some(d.daemon_id.as_str())
        || super::mesh_rows::is_own_host(&d.host)
        || skip(&d.host))
}

/// The hosts of this person's machines in `book` that the hub knows as Cloud machines.
fn cloud_hosts(
    book: &AddressBook,
    own_user: &str,
    own_daemon: Option<&str>,
    skip: &dyn Fn(&str) -> bool,
) -> std::collections::BTreeSet<String> {
    book.daemons
        .iter()
        .filter(|d| d.cloud && is_mine(d, own_user, own_daemon, skip))
        .take(MAX_BOOK_ROWS)
        .map(|d| d.host.clone())
        .collect()
}

/// Where a hub machine runs, as a listing says it: `cloud` for a Cloud machine, `device` for a
/// person's own computer or server. This machine's own rows carry no `where`.
pub(crate) fn where_of(cloud: bool) -> &'static str {
    if cloud { "cloud" } else { "device" }
}

/// The machines of `book` [`mine`] lists, by hub `daemonId`, to their host. A machine with no
/// `daemonId` is left out: nothing can dial it.
pub(crate) fn mine_by_key(
    book: &AddressBook,
    own_user: &str,
    own_daemon: Option<&str>,
    skip: &dyn Fn(&str) -> bool,
) -> BTreeMap<String, String> {
    book.daemons
        .iter()
        .filter(|d| !d.daemon_id.is_empty() && is_mine(d, own_user, own_daemon, skip))
        .take(MAX_BOOK_ROWS)
        .map(|d| (d.daemon_id.clone(), d.host.clone()))
        .collect()
}

/// What a hub row is built from beside its key: `row_of` reads a session through this alone, and
/// `Bare` keeps it, so a field a row reads is a field whose change builds the row again.
#[derive(PartialEq, Eq, Clone, Copy)]
struct Fields<'a> {
    name: &'a str,
    harness: &'a str,
    state: &'a str,
    stuck_reason: Option<&'a str>,
    cwd: Option<&'a str>,
    title: Option<&'a str>,
    title_source: Option<&'a str>,
    name_given: Option<bool>,
    model: Option<&'a str>,
    agent_session_id: Option<&'a str>,
    host_build: Option<&'a str>,
    handle: Option<&'a str>,
    /// Its tags as its heartbeat lists them (`SessionRow::tags`).
    tags: Option<&'a std::collections::BTreeMap<String, String>>,
    /// When the session last changed on its machine, as its heartbeat says (`updatedAt`).
    updated_at: Option<u64>,
    /// Its long tool call in flight, as its heartbeat says (`callStartedAt`, `callBoundMs`).
    call_started_at: Option<u64>,
    call_bound_ms: Option<u64>,
    /// The roles its heartbeat lists (`SessionRow::roles`): `acpmux role ls` names a holder on
    /// another machine from these (`Hub::mesh_role_holders`).
    roles: &'a [RoleClaim],
}

impl<'a> Fields<'a> {
    fn of(s: &'a BookSession) -> Self {
        Self {
            name: &s.name,
            harness: &s.harness,
            state: &s.state,
            stuck_reason: s.stuck_reason.as_deref(),
            cwd: s.cwd.as_deref().filter(|c| !c.is_empty()),
            title: s.title.as_deref().filter(|t| !t.is_empty()),
            title_source: s.title_source.as_deref().filter(|t| !t.is_empty()),
            name_given: s.name_given,
            model: s.model.as_deref().filter(|m| !m.is_empty()),
            agent_session_id: s.agent_session_id.as_deref().filter(|a| !a.is_empty()),
            host_build: s.host_build.as_deref().filter(|b| !b.is_empty()),
            // Only a given handle: a derived one is every reader's to derive, and an invalid one
            // is no handle at all (`session_handle::valid`).
            handle: s.handle.as_deref().filter(|h| crate::session_handle::valid(h)),
            tags: s.tags.as_ref().filter(|t| !t.is_empty()),
            updated_at: s.updated_at.filter(|&at| at > 0),
            call_started_at: s.call_started_at.filter(|&at| at > 0),
            call_bound_ms: s.call_started_at.and(s.call_bound_ms).filter(|&b| b > 0),
            roles: &s.roles,
        }
    }
}

/// The fields a hub row was built from (`Fields`), owned, and the last read that listed it. A
/// heartbeat that changes nothing is told by these, not by building each row again: at 2,048
/// rows that build took 2.65 ms a read, and the next allocation, whoever made it, paid another
/// 100 us for its frees (`list_tee/gates.rs`, `hub_row_drain_steps`, 2026-11-14).
struct Bare {
    name: String,
    harness: String,
    state: String,
    stuck_reason: Option<String>,
    cwd: Option<String>,
    title: Option<String>,
    title_source: Option<String>,
    name_given: Option<bool>,
    model: Option<String>,
    agent_session_id: Option<String>,
    host_build: Option<String>,
    handle: Option<String>,
    tags: Option<std::collections::BTreeMap<String, String>>,
    updated_at: Option<u64>,
    call_started_at: Option<u64>,
    call_bound_ms: Option<u64>,
    roles: Vec<RoleClaim>,
    read: u64,
    /// The `updatedAt` its row lists.
    stamped: u64,
    /// Whether the row says its machine stopped answering (`peer_cache::mark_stale`): a read that
    /// lists it again builds it again.
    last_known: bool,
}

impl Bare {
    fn of(fields: &Fields<'_>, read: u64, stamped: u64) -> Self {
        let own = |s: Option<&str>| s.map(str::to_owned);
        Self {
            name: fields.name.into(),
            harness: fields.harness.into(),
            state: fields.state.into(),
            stuck_reason: own(fields.stuck_reason),
            cwd: own(fields.cwd),
            title: own(fields.title),
            title_source: own(fields.title_source),
            name_given: fields.name_given,
            model: own(fields.model),
            agent_session_id: own(fields.agent_session_id),
            host_build: own(fields.host_build),
            handle: own(fields.handle),
            tags: fields.tags.cloned(),
            updated_at: fields.updated_at,
            call_started_at: fields.call_started_at,
            call_bound_ms: fields.call_bound_ms,
            roles: fields.roles.to_vec(),
            read,
            stamped,
            last_known: false,
        }
    }

    fn fields(&self) -> Fields<'_> {
        Fields {
            name: &self.name,
            harness: &self.harness,
            state: &self.state,
            stuck_reason: self.stuck_reason.as_deref(),
            cwd: self.cwd.as_deref(),
            title: self.title.as_deref(),
            title_source: self.title_source.as_deref(),
            name_given: self.name_given,
            model: self.model.as_deref(),
            agent_session_id: self.agent_session_id.as_deref(),
            host_build: self.host_build.as_deref(),
            handle: self.handle.as_deref(),
            tags: self.tags.as_ref(),
            updated_at: self.updated_at,
            call_started_at: self.call_started_at,
            call_bound_ms: self.call_bound_ms,
            roles: &self.roles,
        }
    }

    /// Whether `fields` build the row this was built from.
    fn builds(&self, fields: &Fields<'_>) -> bool {
        !self.last_known && self.fields() == *fields
    }
}

/// The machines and sessions of `book` this daemon lists: those of the same person (`own_user`)
/// on another daemon (not `own_daemon`), another host than this one, and not a host `skip` names
/// (an ssh peer, whose own rows list it).
pub(crate) fn mine(
    book: AddressBook,
    own_user: &str,
    own_daemon: Option<&str>,
    skip: &dyn Fn(&str) -> bool,
) -> (BTreeMap<String, u64>, Vec<BookSession>) {
    let mut hosts = BTreeMap::new();
    let mut daemons = std::collections::HashSet::new();
    for d in book.daemons {
        if !is_mine(&d, own_user, own_daemon, skip) {
            continue;
        }
        let seen = hosts.entry(d.host.clone()).or_insert(0);
        *seen = (*seen).max(d.last_seen_at);
        daemons.insert(d.daemon_id);
    }
    let sessions = book
        .sessions
        .into_iter()
        .filter(|s| daemons.contains(&s.daemon_id) && hosts.contains_key(&s.host))
        .filter(|s| !s.session_id.is_empty() && !s.session_id.contains('/'))
        .take(MAX_BOOK_ROWS)
        .collect();
    (hosts, sessions)
}

/// Each of this person's machines the book lists, ssh peers included, with its newest heartbeat.
pub(crate) fn beats(
    book: &AddressBook,
    own_user: &str,
    own_daemon: Option<&str>,
) -> BTreeMap<String, u64> {
    let mut out = BTreeMap::new();
    for d in book.daemons.iter().filter(|d| is_mine(d, own_user, own_daemon, &|_| false)) {
        let seen = out.entry(d.host.clone()).or_insert(0);
        *seen = (*seen).max(d.last_seen_at);
    }
    out
}

/// How old a pushed reading may be and still stand in for a pull: a few heartbeats.
pub(crate) const PUSHED_FRESH_MS: u64 = 2 * 60_000;

/// The newest reading each of this person's machines pushed (`BookDaemon::health`), by host.
/// Taken from the same daemons `mine` lists.
pub(crate) fn pushed_health(
    book: &AddressBook,
    own_user: &str,
    own_daemon: Option<&str>,
    skip: &dyn Fn(&str) -> bool,
) -> BTreeMap<String, (u64, Value)> {
    let mut out: BTreeMap<String, (u64, Value)> = BTreeMap::new();
    for d in &book.daemons {
        let Some(health) = &d.health else { continue };
        let Some(at) = d.health_at.or_else(|| (d.last_seen_at > 0).then_some(d.last_seen_at))
        else {
            continue;
        };
        if !health.is_object() || !is_mine(d, own_user, own_daemon, skip) {
            continue;
        }
        if out.get(&d.host).is_none_or(|(was, _)| at > *was) {
            out.insert(d.host.clone(), (at, health.clone()));
        }
    }
    out
}

/// The keys every session row lists, from this machine or another: a hub row lists each one,
/// null when the hub does not say, so no reader drops or misfiles a chat for a missing key (Leo,
/// 2026-11-22: "my gui chats are not showing yet").
#[cfg(test)]
pub(crate) const ROW_KEYS: [&str; 12] = [
    "name",
    "nameGiven",
    "title",
    "titleSource",
    "cwd",
    "model",
    "harness",
    "agentSessionId",
    "hostBuild",
    "handle",
    "tags",
    "status",
];

/// A hub session's row before `remote_summary` names it for its host. `updatedAt` is when it last
/// changed on its machine (`SessionRow::updated_at`), or, from a hub that does not say, when this
/// daemon first saw it as it is now; a heartbeat that changes nothing changes no row.
fn row_of(session_id: &str, fields: &Fields<'_>) -> Value {
    let Fields {
        name,
        harness,
        state,
        stuck_reason,
        cwd,
        title,
        title_source,
        name_given,
        model,
        agent_session_id,
        host_build,
        handle,
        tags,
        // `set_mesh_book` sets `updatedAt` itself, from this or its own reading.
        updated_at: _,
        call_started_at,
        call_bound_ms,
        // Read by `acpmux role ls` from `Bare`, not listed in the row.
        roles: _,
    } = *fields;
    let failed = state == "failed";
    let mut row = json!({
        "sessionId": session_id,
        "name": name,
        // Unknown unless the hub says: the name came from its machine, given or derived there.
        "nameGiven": name_given,
        "title": title,
        "titleSource": title.and(title_source),
        "cwd": cwd,
        "model": model,
        "harness": harness,
        "agentSessionId": agent_session_id,
        "hostBuild": host_build,
        // Its given handle (`acpmux rename ... --handle`), which `resolve`, `send` and `locate`
        // match (`peer_row::Hot`) and `ls` shows; null for a derived one, which readers derive
        // from the id (`session_handle::display`, `session_handle::matches`).
        "handle": handle,
        "displayName": handle,
        // Its tags, as a local row lists them (`session::live_tags`): null when the hub says none.
        "tags": tags,
        // Keep the daemon's lifecycle status usable by existing summary views. The synthetic
        // failed heartbeat state is carried by the last turn they already know how to render.
        "status": if failed { "idle" } else { state },
        // A waiting session waits on its person: listed with the asks (`pendingOnly`).
        "pendingPermissions": u64::from(state == "waiting"),
        "via": "hub",
        "stale": false,
    });
    if failed {
        // Existing summary views derive their failed indicator from the last turn. Keep that
        // projection even when an older peer omitted the optional reason.
        row["lastTurn"] = json!({"status": "failed"});
    }
    if let Some(reason) = stuck_reason {
        row["stuckReason"] = json!(reason);
        if failed {
            row["lastTurn"]["errorText"] = json!(reason);
        }
    }
    // Its long tool call in flight, flat (`turn.wchan`, never a partial `turn`, which readers
    // parse as a whole turn): what a stuck-call check reads of another machine's row.
    if let Some(at) = call_started_at {
        row["turn.wchan"] = json!({"startedAt": at, "boundMs": call_bound_ms});
    }
    row
}

impl Hub {
    /// Read the address book's rows of this person's other machines into the list
    /// (`mesh_book::mine`).
    pub(crate) fn apply_mesh_book(
        &self,
        book: AddressBook,
        own_user: &str,
        own_daemon: Option<&str>,
    ) {
        let ssh: std::collections::HashSet<String> = self.peers.load().keys().cloned().collect();
        let skip = |host: &str| ssh.contains(host);
        // Every one of this person's other machines keeps its carrier route, an ssh peer's too
        // (no skip): the carrier is how `remote.pipe` (`tools/carrier-pipe`, ssh's ProxyCommand)
        // reaches a machine when its ssh is the thing that is down. Skipping ssh peers here made
        // every fleet lane VM an ssh peer of the controller `machine.unknown` on the carrier
        // (2026-11-22). Only the session rows below leave ssh peers out, so none is listed twice.
        #[cfg(feature = "hub-carrier")]
        {
            self.set_mesh_book_machines(mine_by_key(&book, own_user, own_daemon, &|_| false));
            let mut book = self.mesh_book.lock().unwrap_or_else(|e| e.into_inner());
            book.machines_read = true;
            book.hub_failure = None;
            book.machines_changed.notify_waiters();
        }
        let beats = beats(&book, own_user, own_daemon);
        let cloud = cloud_hosts(&book, own_user, own_daemon, &skip);
        let listed = mine_by_key(&book, own_user, own_daemon, &skip);
        {
            let mut held = self.mesh_book.lock().unwrap_or_else(|e| e.into_inner());
            let MeshBook { away, hosts, cloud_hosts, .. } = &mut *held;
            let (seen, was_cloud) =
                (|h: &str| hosts.get(h).copied(), |h: &str| cloud_hosts.contains(h));
            let asleep = book.asleep.as_deref();
            away.read(own_user, listed, asleep, seen, was_cloud, skip);
            held.beats = beats;
            held.cloud_hosts = cloud;
        }
        let pushed = pushed_health(&book, own_user, own_daemon, &skip);
        let (hosts, sessions) = mine(book, own_user, own_daemon, &skip);
        self.set_mesh_book_with_health(hosts, sessions, pushed);
    }

    /// Replace the machines the book lists by `daemonId` (`mine_by_key`). Empty when the relay
    /// stops.
    #[cfg(feature = "hub-carrier")]
    pub fn set_mesh_book_machines(&self, machines: BTreeMap<String, String>) {
        let mut book = self.mesh_book.lock().unwrap_or_else(|e| e.into_inner());
        let now = crate::store::now_ms();
        let gone: Vec<(String, String)> = book
            .machines
            .iter()
            .filter(|(key, _)| !machines.contains_key(*key))
            .map(|(k, h)| (k.clone(), h.clone()))
            .collect();
        for (key, host) in gone {
            book.dropped.insert(key, (host, now));
        }
        book.dropped.retain(|key, (_, at)| {
            !machines.contains_key(key) && now.saturating_sub(*at) < RELIST_GRACE.as_millis() as u64
        });
        while book.dropped.len() > MAX_BOOK_ROWS {
            let oldest = book.dropped.iter().min_by_key(|(_, (_, at))| *at).map(|(k, _)| k.clone());
            match oldest {
                Some(key) => book.dropped.remove(&key),
                None => break,
            };
        }
        book.machines = machines;
        // A set book is a read one: a move that resolves a name must not wait for a heartbeat.
        book.machines_read = true;
        book.machines_reads = book.machines_reads.wrapping_add(1);
        book.machines_changed.notify_waiters();
    }

    /// Record that the hub's last call failed in a way that passes (`why`), or, with None, that a
    /// read succeeded. See `MeshBook::hub_failure`.
    #[cfg(feature = "hub-carrier")]
    pub(crate) fn set_mesh_hub_failure(&self, why: Option<String>) {
        let mut book = self.mesh_book.lock().unwrap_or_else(|e| e.into_inner());
        let changed = book.hub_failure != why;
        book.hub_failure = why;
        if changed {
            book.machines_changed.notify_waiters();
        }
    }

    /// Why the hub's last call failed, while it is failing ([`Self::set_mesh_hub_failure`]).
    #[cfg(feature = "hub-carrier")]
    pub(crate) fn mesh_hub_failure(&self) -> Option<String> {
        self.mesh_book.lock().unwrap_or_else(|e| e.into_inner()).hub_failure.clone()
    }

    /// The host of the machine whose hub `daemonId` is `key`, when the book lists it as one of
    /// this person's other machines.
    #[cfg(feature = "hub-carrier")]
    pub(crate) fn mesh_book_machine(&self, key: &str) -> Option<String> {
        self.mesh_book.lock().unwrap_or_else(|e| e.into_inner()).machines.get(key).cloned()
    }

    /// Whether `key` (a `daemonId` or a host) is a machine a read listed within
    /// [`RELIST_GRACE`] that the newest read does not: dropped a moment ago, not "never listed".
    #[cfg(feature = "hub-carrier")]
    pub(crate) fn mesh_book_dropped_lately(&self, key: &str) -> bool {
        let now = crate::store::now_ms();
        let book = self.mesh_book.lock().unwrap_or_else(|e| e.into_inner());
        book.dropped.iter().any(|(k, (host, at))| {
            (k == key || host.eq_ignore_ascii_case(key))
                && now.saturating_sub(*at) < RELIST_GRACE.as_millis() as u64
        })
    }

    /// The host of machine `key` (a `daemonId`) once the book lists it, within
    /// [`GATE_RELIST_WAIT`] ([`Self::mesh_book_find_settled`]). Every gate that admits another
    /// machine's circuit by the book asks this, never the bare lookup, and its bound stays inside
    /// the dialer's 10 s answer wait. It admits only what a read lists.
    #[cfg(feature = "hub-carrier")]
    pub(crate) async fn mesh_book_machine_settled(&self, key: &str) -> Option<String> {
        self.mesh_book_find_settled(key, false, GATE_RELIST_WAIT).await.map(|(_, host)| host)
    }

    /// The `(daemonId, host)` the book lists for `name` (a `daemonId`, or a host when `by_host`),
    /// within one bound `within`: a hit at once; on a miss, a fresh read asked for
    /// ([`Self::mesh_book_find_fresh`]: a machine that restarted or joined since the last read);
    /// then, for a machine a read dropped within [`RELIST_GRACE`] or while the hub is failing,
    /// the reads until the bound ([`Self::mesh_book_listed_within`]). The fresh read alone misses
    /// the case of a hub stall past the 30 s row TTL: the read after it lists only the machines
    /// the hub heard from since, and a live one still in its heartbeat backoff (up to 60 s) is
    /// missing from that read and the next (2026-12-01 04:48Z, refused both ways). A machine no
    /// read ever listed is refused after the fresh read, never waited for.
    #[cfg(feature = "hub-carrier")]
    pub(crate) async fn mesh_book_find_settled(
        &self,
        name: &str,
        by_host: bool,
        within: std::time::Duration,
    ) -> Option<(String, String)> {
        let deadline = tokio::time::Instant::now() + within;
        let named = |machines: &BTreeMap<String, String>| {
            machines
                .iter()
                .find(|(k, h)| *k == name || (by_host && h.eq_ignore_ascii_case(name)))
                .map(|(k, h)| (k.clone(), h.clone()))
        };
        if let Some(hit) = self.mesh_book_find_fresh(within, named).await {
            return Some(hit);
        }
        let left = deadline.saturating_duration_since(tokio::time::Instant::now());
        self.mesh_book_listed_within(name, by_host, left).await
    }

    /// The `(daemonId, host)` the book lists for `name` (a `daemonId`, or a host when `by_host`),
    /// waiting up to `wait` for the reads to list it again when it was dropped within
    /// [`RELIST_GRACE`] or the hub is failing; at once otherwise.
    #[cfg(feature = "hub-carrier")]
    pub(crate) async fn mesh_book_listed_within(
        &self,
        name: &str,
        by_host: bool,
        wait: std::time::Duration,
    ) -> Option<(String, String)> {
        let find = |book: &MeshBook| {
            book.machines
                .iter()
                .find(|(k, h)| *k == name || (by_host && h.eq_ignore_ascii_case(name)))
                .map(|(k, h)| (k.clone(), h.clone()))
        };
        let deadline = tokio::time::Instant::now() + wait;
        loop {
            let changed = {
                let book = self.mesh_book.lock().unwrap_or_else(|e| e.into_inner());
                if let Some(hit) = find(&book) {
                    return Some(hit);
                }
                book.machines_changed.clone()
            };
            if !self.mesh_book_dropped_lately(name) && self.mesh_hub_failure().is_none() {
                return None;
            }
            let notified = changed.notified();
            tokio::pin!(notified);
            notified.as_mut().enable();
            // A read between the check and `enable` would be missed: look once more.
            if let Some(hit) = find(&self.mesh_book.lock().unwrap_or_else(|e| e.into_inner())) {
                return Some(hit);
            }
            if tokio::time::timeout_at(deadline, notified).await.is_err() {
                return find(&self.mesh_book.lock().unwrap_or_else(|e| e.into_inner()));
            }
        }
    }

    /// Each of this person's other machines the book lists: `(daemonId, host)`.
    #[cfg(feature = "hub-carrier")]
    pub(crate) fn mesh_book_machines(&self) -> Vec<(String, String)> {
        let book = self.mesh_book.lock().unwrap_or_else(|e| e.into_inner());
        book.machines.iter().map(|(key, host)| (key.clone(), host.clone())).collect()
    }

    /// [`Self::mesh_book_machines`] once a hub read has filled them, waiting up to `wait` for the
    /// first read after this daemon starts; `None` when none came in time. A `session move` run
    /// 3 s after a restart found the list still empty and called its target unlisted
    /// (session-move-gcp, 2026-11-27 00:52Z).
    #[cfg(feature = "hub-carrier")]
    pub(crate) async fn mesh_book_machines_once_read(
        &self,
        wait: std::time::Duration,
    ) -> Option<Vec<(String, String)>> {
        let deadline = tokio::time::Instant::now() + wait;
        loop {
            let changed = {
                let book = self.mesh_book.lock().unwrap_or_else(|e| e.into_inner());
                if book.machines_read {
                    return Some(
                        book.machines.iter().map(|(k, h)| (k.clone(), h.clone())).collect(),
                    );
                }
                book.machines_changed.clone()
            };
            let notified = changed.notified();
            tokio::pin!(notified);
            notified.as_mut().enable();
            // A read between the check and `enable` would be missed: look once more.
            if self.mesh_book.lock().unwrap_or_else(|e| e.into_inner()).machines_read {
                continue;
            }
            if tokio::time::timeout_at(deadline, notified).await.is_err() {
                return None;
            }
        }
    }

    /// `find` over the machines the book lists; on a miss while a mesh relay runs, a heartbeat
    /// asked for (a book read follows each one the hub takes) and `find` again over each read
    /// that lands after it, within `within`. A miss in the last read is not a verdict: a machine
    /// that restarted or joined after it is listed by the next. A rollout restarts every lane VM
    /// within a minute; each one's first read misses the others that had left the hub, and moves
    /// both ways were refused "the hub book does not list" for up to a heartbeat
    /// (session-move-gcp, 2026-12-01 04:48Z, 47 s after the source's daemon started).
    #[cfg(feature = "hub-carrier")]
    pub(crate) async fn mesh_book_find_fresh<T>(
        &self,
        within: std::time::Duration,
        find: impl Fn(&BTreeMap<String, String>) -> Option<T>,
    ) -> Option<T> {
        let deadline = tokio::time::Instant::now() + within;
        let (mut seen, changed) = {
            let book = self.mesh_book.lock().unwrap_or_else(|e| e.into_inner());
            if let Some(found) = find(&book.machines) {
                return Some(found);
            }
            (book.machines_reads, book.machines_changed.clone())
        };
        let beat = self.mesh_beat.lock().unwrap_or_else(|e| e.into_inner()).upgrade()?;
        let notified = changed.notified();
        tokio::pin!(notified);
        notified.as_mut().enable();
        // The beat is a nudge; only a read answers. A read landing before the heartbeat is taken
        // may be an older one, so the verdict is the first read after it, or the bound.
        let nudge = beat.now(within);
        tokio::pin!(nudge);
        let mut taken = None;
        loop {
            {
                let book = self.mesh_book.lock().unwrap_or_else(|e| e.into_inner());
                if book.machines_reads != seen {
                    seen = book.machines_reads;
                    if let Some(found) = find(&book.machines) {
                        return Some(found);
                    }
                    if taken.is_some_and(|at| seen != at) {
                        return None;
                    }
                }
            }
            tokio::select! {
                () = &mut notified => {
                    notified.set(changed.notified());
                    notified.as_mut().enable();
                }
                () = &mut nudge, if taken.is_none() => taken = Some(seen),
                () = tokio::time::sleep_until(deadline) => return None,
            }
        }
    }

    /// The machines of [`Self::mesh_book_machines`] no ssh peer of this daemon already names:
    /// the app's workspace targets (`_acpmux/machine_routes`), where an ssh peer's machine is
    /// listed by its ssh row, not twice.
    #[cfg(feature = "hub-carrier")]
    pub(crate) fn mesh_book_route_machines(&self) -> Vec<(String, String)> {
        let ssh: std::collections::HashSet<String> = self.peers.load().keys().cloned().collect();
        let mut machines = self.mesh_book_machines();
        machines.retain(|(_, host)| !ssh.contains(host));
        machines
    }

    /// The role holders on this person's other machines, as the last hub read lists them
    /// (`BookSession::roles`): `{host, sessionId, name, roles}` each, and whether the book was
    /// read, the machines it lists, and why its last read failed. A session there holds its role while this machine
    /// lists none of its own: a caller that read only this machine's roles took one held on
    /// another machine for unowned, and claimed it from its holder (`acpmux role ls`,
    /// `area:base-reds`, 2026-12-14 08:27Z and 2026-12-15 01:23Z).
    pub(crate) fn mesh_role_holders(&self) -> (Vec<Value>, bool, Vec<String>, Option<String>) {
        let book = self.mesh_book.lock().unwrap_or_else(|e| e.into_inner());
        let rows = book
            .rows
            .iter()
            .filter(|(_, (bare, _))| !bare.roles.is_empty() && !bare.last_known)
            .map(|(key, (bare, row))| {
                let id = key.split_once('/').map_or(key.as_str(), |(_, id)| id);
                json!({"host": row.peer, "sessionId": id, "name": bare.name, "roles": bare.roles})
            })
            .collect();
        #[cfg(feature = "hub-carrier")]
        let failure = book.hub_failure.clone();
        #[cfg(not(feature = "hub-carrier"))]
        let failure = None;
        (rows, book.reads > 0, book.hosts.keys().cloned().collect(), failure)
    }

    /// Replace the hub rows: watching clients hear each one that appeared, changed or left, and
    /// the shared list is rebuilt once (`list_guard.rs`). Empty when the relay stops.
    pub(crate) fn set_mesh_book(&self, hosts: BTreeMap<String, u64>, sessions: Vec<BookSession>) {
        // No read: the relay stopped (a sign-out) or was refused, so no machine is known here.
        self.mesh_book.lock().unwrap_or_else(|e| e.into_inner()).away = Default::default();
        self.set_mesh_book_with_health(hosts, sessions, BTreeMap::new());
    }

    fn set_mesh_book_with_health(
        &self,
        hosts: BTreeMap<String, u64>,
        sessions: Vec<BookSession>,
        pushed: BTreeMap<String, (u64, Value)>,
    ) {
        let now = now_ms();
        let (gone, changed, moved, came, left, pushed_changed) = {
            let mut book = self.mesh_book.lock().unwrap_or_else(|e| e.into_inner());
            book.reads = book.reads.wrapping_add(1);
            let read = book.reads;
            let mut changed = Vec::new();
            // A row the book lists as it was keeps its entry and its key: an unchanged read
            // allocates and frees nothing per row.
            let mut key = String::new();
            for s in &sessions {
                key.clear();
                key.push_str(&s.host);
                key.push('/');
                key.push_str(&s.session_id);
                let fields = Fields::of(s);
                if let Some((was, _)) = book.rows.get_mut(key.as_str())
                    && was.builds(&fields)
                {
                    was.read = read;
                    continue;
                }
                // When it last changed on its machine, as its heartbeat says. A hub or daemon that
                // does not send it leaves the old reading: when this daemon first saw the row as it
                // is now, kept for a row that left the book and came back unchanged (`left`); a
                // restart of this daemon still moves every such row at once.
                let back = book.left.remove(key.as_str()).filter(|was| was.builds(&fields));
                let slept = book.rows.get(key.as_str()).map(|(was, _)| was);
                let slept = slept.filter(|was| was.last_known && was.fields() == fields);
                let stamped = back.map(|was| was.stamped).or(slept.map(|was| was.stamped));
                let updated_at = fields.updated_at.or(stamped).unwrap_or(now);
                let bare = Bare::of(&fields, read, updated_at);
                let mut fields = row_of(&s.session_id, &fields);
                fields.set("updatedAt", json!(updated_at));
                // Where it runs: another Cloud machine of this person, or one of their devices.
                fields.set("where", json!(where_of(book.cloud_hosts.contains(&s.host))));
                let summary = Self::remote_summary(&s.host, fields);
                let row = PeerRow::new(&summary);
                changed.push((s.host.clone(), summary));
                let row = Arc::new(RemoteSession {
                    peer: s.host.clone(),
                    summary: row,
                    receipt: SessionReceipt::new(
                        &s.host,
                        &s.session_id,
                        s.agent_session_id.clone().filter(|a| !a.is_empty()),
                        0,
                    ),
                });
                book.rows.insert(key.clone(), (bare, row));
            }
            let mut went: Vec<String> = Vec::new();
            let MeshBook { rows, away, .. } = &mut *book;
            for (key, (bare, row)) in rows.iter_mut().filter(|(_, (bare, _))| bare.read != read) {
                // Its machine sleeps: the chat stays, as last known.
                let Some(seen) = away.seen(&row.peer) else {
                    went.push(key.clone());
                    continue;
                };
                if !std::mem::replace(&mut bare.last_known, true) {
                    let mut marked = RemoteSession::clone(row);
                    if marked.summary.mark_stale(Some(seen)) {
                        changed.push((marked.peer.clone(), marked.summary.value()));
                        *row = Arc::new(marked);
                    }
                }
            }
            let mut gone: Vec<(String, Value)> = Vec::with_capacity(went.len());
            for key in went {
                if let Some((bare, r)) = book.rows.remove(&key) {
                    gone.push((r.peer.clone(), r.summary.value()));
                    book.left.insert(key, bare);
                }
            }
            // Bounded: past the cap, the rows gone longest are forgotten.
            if book.left.len() > MAX_BOOK_ROWS {
                let mut by_read: Vec<(u64, String)> =
                    book.left.iter().map(|(key, bare)| (bare.read, key.clone())).collect();
                by_read.sort_unstable();
                let cut = by_read.len() - MAX_BOOK_ROWS;
                for (_, key) in by_read.into_iter().take(cut) {
                    book.left.remove(&key);
                }
            }
            // A heartbeat's time alone changes no row: only a machine coming or going does.
            let moved = !book.hosts.keys().eq(hosts.keys());
            let (came, left) = if moved {
                let came: Vec<String> =
                    hosts.keys().filter(|h| !book.hosts.contains_key(*h)).cloned().collect();
                let left: Vec<String> =
                    book.hosts.keys().filter(|h| !hosts.contains_key(*h)).cloned().collect();
                (came, left)
            } else {
                Default::default()
            };
            book.hosts = hosts;
            let pushed_changed = book.pushed != pushed;
            book.pushed = pushed;
            // A sleeping machine is a `Down` origin; one no longer kept leaves the list.
            let down = book.away.hosts();
            let was_down = std::mem::replace(&mut book.down, down.clone());
            let left: Vec<(String, OriginState)> = left
                .into_iter()
                .chain(was_down.into_iter().filter(|h| !down.contains(h)))
                .filter(|host| !book.hosts.contains_key(host))
                .map(|host| {
                    let state =
                        if down.contains(&host) { OriginState::Down } else { OriginState::Removed };
                    (host, state)
                })
                .collect();
            (gone, changed, moved, came, left, pushed_changed)
        };
        if pushed_changed {
            crate::peer_health::changes().notify_waiters();
        }
        if !gone.is_empty() || !changed.is_empty() || moved {
            self.remote_sessions.write().writes += 1;
        }
        for (peer, summary) in gone {
            self.announce_remote(&peer, summary, "purged");
        }
        for (peer, summary) in changed {
            self.announce_remote(&peer, summary, "status");
        }
        // Each machine is an origin of the v2 list, as an ssh peer is (`list_tee.rs`): connected
        // while the book lists it, down while it sleeps, else removed with its rows. A machine that left
        // because it is an ssh peer now keeps its one origin, which the peer's link states.
        if !came.is_empty() || !left.is_empty() {
            let ssh: std::collections::HashSet<String> =
                self.peers.load().keys().cloned().collect();
            for (host, state) in left.into_iter().filter(|(host, _)| !ssh.contains(host)) {
                self.events.origin_tee(&host, state, now);
            }
            for host in &came {
                self.events.origin_tee(host, OriginState::Connected, now);
            }
        }
    }

    /// The machines the book lists or keeps and the `(host, id)` of each of its rows, copied under its
    /// lock: what the v2 list's reconcile compares its rows to (`list_tee.rs`).
    pub(super) fn mesh_book_keys(&self) -> (Vec<(String, OriginState)>, Vec<(String, String)>) {
        let book = self.mesh_book.lock().unwrap_or_else(|e| e.into_inner());
        let up = book.hosts.keys().map(|host| (host.clone(), OriginState::Connected));
        let down = book.away.hosts().into_iter().map(|host| (host, OriginState::Down));
        let hosts = up.chain(down).collect();
        let keys = book
            .rows
            .values()
            .map(|(_, r)| (r.peer.clone(), r.receipt.mux_session_id.clone()))
            .collect();
        (hosts, keys)
    }

    /// The session ids of machine `host`'s hub rows, read from its own range of the book: what
    /// the v2 list offers again when a slot of its index frees (`list_tee/refused.rs`).
    pub(super) fn mesh_book_ids(&self, host: &str) -> Vec<String> {
        let book = self.mesh_book.lock().unwrap_or_else(|e| e.into_inner());
        let start = format!("{host}/");
        book.rows
            .range::<str, _>((
                std::ops::Bound::Included(start.as_str()),
                std::ops::Bound::Unbounded,
            ))
            .take_while(|(key, _)| key.starts_with(&start))
            .filter(|(_, (_, r))| r.peer == host)
            .map(|(_, (_, r))| r.receipt.mux_session_id.clone())
            .collect()
    }

    /// The hub rows `keep` takes, cloning no other.
    pub(super) fn mesh_book_rows(
        &self,
        keep: impl Fn(&RemoteSession) -> bool,
    ) -> Vec<Arc<RemoteSession>> {
        let book = self.mesh_book.lock().unwrap_or_else(|e| e.into_inner());
        book.rows.values().map(|(_, r)| r).filter(|r| keep(r)).cloned().collect()
    }

    /// How many hub rows `keep` takes, counted under the book's lock with none cloned.
    pub(super) fn mesh_book_count(&self, keep: impl Fn(&RemoteSession) -> bool) -> usize {
        let book = self.mesh_book.lock().unwrap_or_else(|e| e.into_inner());
        book.rows.values().filter(|(_, r)| keep(r)).count()
    }

    /// The hub row listed under `key` (`HOST/ID`).
    pub(super) fn mesh_book_row(&self, key: &str) -> Option<Arc<RemoteSession>> {
        let book = self.mesh_book.lock().unwrap_or_else(|e| e.into_inner());
        book.rows.get(key).map(|(_, row)| row.clone())
    }

    /// The machines the hub lists for this person, as `peers` lists an ssh peer: connected, with
    /// their session count and newest heartbeat; then the ones it stopped listing, offline.
    /// With each one's last health reading through the hub and when it came (`hub_health.rs`),
    /// as a direct peer's row carries its link's (`health`, `healthAt`), so placement weighs it.
    pub(super) fn mesh_book_hosts(&self) -> Vec<Value> {
        let now = now_ms();
        let (mut rows, away): (Vec<Value>, Vec<Value>) = {
            let book = self.mesh_book.lock().unwrap_or_else(|e| e.into_inner());
            // One walk of the rows for every host, not one per host.
            let mut counts: HashMap<&str, usize> = HashMap::new();
            for (_, row) in book.rows.values() {
                *counts.entry(row.peer.as_str()).or_default() += 1;
            }
            let up = book
                .hosts
                .iter()
                .map(|(host, seen)| {
                    let count = counts.get(host.as_str()).copied().unwrap_or(0);
                    let mut row = json!({
                        "name": host,
                        "connected": true,
                        "state": "connected",
                        "via": "hub",
                        "where": where_of(book.cloud_hosts.contains(host)),
                        "lastSeen": seen,
                        "sessions": count,
                    });
                    // What the machine's own heartbeat carried; a pulled reading newer than it
                    // replaces it below.
                    if let Some((at, reading)) = book.pushed.get(host)
                        && let Some(fields) = row.as_object_mut()
                    {
                        // Keep the time after the metrics expire: placement distinguishes a
                        // machine that has gone stale from one it has never heard from.
                        fields.insert("healthAt".into(), json!(at));
                        if now.saturating_sub(*at) <= PUSHED_FRESH_MS {
                            fields.insert("health".into(), reading.clone());
                        }
                    }
                    row
                })
                .collect();
            let sessions = |host: &str| counts.get(host).copied().unwrap_or(0);
            (up, book.away.rows(sessions).collect())
        };
        // Taken after the book's lock is let go: the two are never held together.
        let health = self.hub_health.lock().unwrap_or_else(|e| e.into_inner());
        for row in &mut rows {
            health.annotate_row(row, now);
        }
        rows.extend(away);
        rows
    }

    /// The hosts of the machines kept while they sleep (`mesh_away.rs`).
    pub(super) fn mesh_book_down(&self) -> std::collections::BTreeSet<String> {
        self.mesh_book.lock().unwrap_or_else(|e| e.into_inner()).away.hosts()
    }

    /// A Cloud machine was deleted from this computer: the hub's lists are read now, not at the
    /// next heartbeat, so it leaves at once. Again a little later, as the platform takes the
    /// machine off the hub just after it answers the delete.
    pub(crate) fn cloud_machine_deleted(self: &Arc<Self>) {
        let hub = self.clone();
        self.scope.spawn_until_cancelled("cloud-machine-deleted", async move {
            for wait_ms in [0, 1_000, 3_000] {
                tokio::time::sleep(std::time::Duration::from_millis(wait_ms)).await;
                if !hub.list_on_mesh_now(std::time::Duration::from_secs(2)).await {
                    return;
                }
            }
        });
    }

    /// Takes sleeping machine `host` and its chats out of the lists, until the hub lists it again
    /// (`host rm`): whether it was one.
    pub(super) fn forget_away_machine(&self, host: &str) -> bool {
        let gone: Vec<Value> = {
            let mut book = self.mesh_book.lock().unwrap_or_else(|e| e.into_inner());
            if !book.away.forget(host) {
                return false;
            }
            book.down.remove(host);
            let mut gone = Vec::new();
            book.rows.retain(|_, (_, row)| {
                let keep = row.peer != host;
                if !keep {
                    gone.push(row.summary.value());
                }
                keep
            });
            gone
        };
        self.remote_sessions.write().writes += 1;
        for summary in gone {
            self.announce_remote(host, summary, "purged");
        }
        self.events.origin_tee(host, OriginState::Removed, now_ms());
        true
    }

    /// Members and machines due for a pull, taken from the same book revision.
    pub(crate) fn mesh_health_hosts(&self, now: u64) -> super::hub_health::HealthHosts {
        let book = self.mesh_book.lock().unwrap_or_else(|e| e.into_inner());
        let listed = book.hosts.keys().cloned().collect();
        let pull = book
            .hosts
            .keys()
            .filter(|host| {
                book.pushed
                    .get(*host)
                    .is_none_or(|(at, _)| now.saturating_sub(*at) > PUSHED_FRESH_MS)
            })
            .cloned()
            .collect();
        super::hub_health::HealthHosts { listed, pull }
    }

    /// A session the hub lists on machine `host`, the one a machine read goes through: the hub
    /// takes a read only when it names one session (cmux-platform `Core.ts`, `mesh.invalid: a read
    /// names one session by sessionId or name`), and the far daemon answers a health read before
    /// it looks the session up (`mesh_read.rs` `HOST_HEALTH`). None when it lists none there.
    pub(crate) fn mesh_book_session_on(&self, host: &str) -> Option<String> {
        let book = self.mesh_book.lock().unwrap_or_else(|e| e.into_inner());
        let prefix = format!("{host}/");
        book.rows
            .range(prefix.clone()..)
            .take_while(|(key, _)| key.starts_with(&prefix))
            .map(|(_, (_, r))| r.receipt.mux_session_id.clone())
            .find(|id| !id.is_empty())
    }

    /// The session id of the one hub row `key` names: its bare id, `HOST/ID` or `HOST/name`.
    pub(crate) fn mesh_book_resolve(&self, key: &str) -> Option<String> {
        let book = self.mesh_book.lock().unwrap_or_else(|e| e.into_inner());
        let mut found = book.rows.iter().filter_map(|(qualified, (_, r))| {
            let id = r.receipt.mux_session_id.as_str();
            let name = r.summary.name();
            (key == id || key == qualified || name == Some(key) || names_by_handle(r, key))
                .then(|| id.to_owned())
        });
        let id = found.next()?;
        found.next().is_none().then_some(id)
    }

    /// The hub row `key` names by its handle, bare (`Mango`) or on its machine (`HOST/Mango`),
    /// as `(host, id)` when one row only does. The hub and the far daemon know a chat by its id
    /// and name, never its handle, so a send or read through the hub names it by id
    /// (`mesh_send.rs`, `mesh_read.rs`).
    pub(crate) fn mesh_book_handle(&self, key: &str) -> Option<(String, String)> {
        let book = self.mesh_book.lock().unwrap_or_else(|e| e.into_inner());
        let mut found = book
            .rows
            .values()
            .map(|(_, r)| r)
            .filter(|r| names_by_handle(r, key))
            .map(|r| (r.peer.clone(), r.receipt.mux_session_id.clone()));
        let Some(row) = found.next() else {
            drop(book);
            // Created through the hub seconds ago: the book lists it at the next heartbeat.
            return self.recent_create(key).filter(|(host, _)| self.peer(host).is_none());
        };
        found.next().is_none().then_some(row)
    }

    /// Machine `host`'s newest health reading through the hub, however old, and when it was taken
    /// (ms): its heartbeat's or a pulled one, whichever is newer. A lane death says what a silent
    /// machine last read (`lane_death_watch::overloaded_why`), where placement drops a stale one.
    pub(crate) fn mesh_book_last_health(&self, host: &str) -> Option<(u64, Value)> {
        let pushed =
            self.mesh_book.lock().unwrap_or_else(|e| e.into_inner()).pushed.get(host).cloned();
        let pulled = self.hub_health.lock().unwrap_or_else(|e| e.into_inner()).reading(host);
        match (pushed, pulled) {
            (Some(a), Some(b)) => Some(if b.0 > a.0 { b } else { a }),
            (a, b) => a.or(b),
        }
    }

    /// Machine `host`'s newest hub heartbeat (ms), an ssh peer's too; `None` when the hub has not
    /// listed it.
    pub(crate) fn mesh_book_beat(&self, host: &str) -> Option<u64> {
        self.mesh_book.lock().unwrap_or_else(|e| e.into_inner()).beats.get(host).copied()
    }

    /// Whether the hub lists machine `host` for this person.
    pub(crate) fn mesh_book_has_host(&self, host: &str) -> bool {
        self.mesh_book.lock().unwrap_or_else(|e| e.into_inner()).hosts.contains_key(host)
    }

    /// The machine whose hub row has session id `id`, when one only has it: the app opens a
    /// listed chat by its bare id.
    pub(crate) fn mesh_book_host(&self, id: &str) -> Option<String> {
        let book = self.mesh_book.lock().unwrap_or_else(|e| e.into_inner());
        let mut hosts = book
            .rows
            .values()
            .map(|(_, r)| r)
            .filter(|r| r.receipt.mux_session_id == id)
            .map(|r| &r.peer);
        let host = hosts.next()?.clone();
        hosts.next().is_none().then_some(host)
    }
}

/// Whether `key` names hub row `r` by its handle (`session_handle::matches`: its given one, or
/// the one derived from its id), bare or as `HOST/HANDLE` with the row's machine.
fn names_by_handle(r: &RemoteSession, key: &str) -> bool {
    let id = r.receipt.mux_session_id.as_str();
    let handle = r.summary.handle();
    match key.strip_prefix(r.peer.as_str()).and_then(|rest| rest.strip_prefix('/')) {
        Some(rest) => crate::session_handle::matches(handle, id, rest),
        None => crate::session_handle::matches(handle, id, key),
    }
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "mesh_book_tests.rs"]
mod tests;

/// How long a gate admitting another machine's circuit waits for a fresh book read that lists
/// the dialer: inside the dialer's 10 s wait for the service answer (`HubCarrierTimings::handshake`).
#[cfg(feature = "hub-carrier")]
// timeout: a bound on one re-read of the hub book, not a retry loop; past it the gate refuses.
pub(crate) const GATE_RELIST_WAIT: std::time::Duration = std::time::Duration::from_secs(7);
