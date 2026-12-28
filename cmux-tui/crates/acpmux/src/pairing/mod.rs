//! Pairing: add a machine with one pasted line.
//!
//! The person mints a ticket here (`acpmux host ticket new --role R`). The new
//! machine redeems it once (`acpmux host join`, the ticket on its stdin, which
//! the install line runs) over this daemon's WebSocket listener, and gets a device
//! credential bound to the role the minter chose:
//!
//! - `client`: the new machine adds this daemon as its peer and drives its
//!   sessions. Its connections are served as `Origin::Peer`.
//! - `read-only`: the same direction, but its connections may only list,
//!   watch and read (`read_only.rs`), enforced here, never by the client.
//! - `daemon`: this daemon adds the new machine as its peer, at the URL the
//!   new machine advertises, with a `client` credential the new machine
//!   issued for this one.
//! - `phone`: a phone paired with the Mac app, which the app's mobile host
//!   (cmux-mobile-host) splices to this daemon. Never from a ticket: only
//!   the person issues one (`_acpmux/pair_issue`), and the app holds it in
//!   memory for that phone's link. Its connections are served as
//!   `Origin::Web` and name the phone. With its Full-access setting on (the
//!   default) it is held to what the Mac app is held to
//!   (`Hub::owner_phone_as_app`, T45); turned off, to every rule the shared
//!   dashboard token has.
//!
//! A ticket is a bearer secret: single use, short-lived (15 minutes by
//! default), revocable, and stored here only as its SHA-256. A device
//! credential is stored the same way, so `pairing.json` holds no secret.
//! Both travel only over `wss://` or `ws://` to a loopback host
//! (`ws_auth::carries_peer_token`): the joining side refuses anything else
//! before it sends a byte, and the listener accepts a ticket or a device
//! credential only from a loopback address (the end of a TLS terminator or
//! an ssh tunnel on this machine), as it does the peer token.
//!
//! Full access, per machine: on by default for a `phone`, off by default for a
//! `client` machine. It began off for every machine (Leo: "#2 seems
//! reasonable i think... it's a gate that you can enable for your phone,
//! which is an attack vector you opt in to"); phones moved to on by default
//! (Aziz, 2026-11-13: "Make it so that the default for all iphones is full
//! access"), since only the person issues a phone's credential and a phone
//! the person paired is the person's own. A chat a remote connection (but
//! that phone with the setting on, which starts chats as the Mac app does)
//! starts has the policy `ask` (`server/remote_guard.rs`), which holds it in
//! a mode that asks (`hub/policy_mode.rs`). The person may let one `client`
//! machine or `phone` move such a chat out of it (not one held by deny-all, and not a
//! chat started on this machine): `_acpmux/pair_set {id, fullAccess}`,
//! on the unix socket only (an off is kept, so a phone stays off once turned
//! off), and turning it on needs the person
//! (`hub/person.rs`), so an agent on this machine cannot grant it to a
//! machine it paired itself. The setting is on the device's record, so
//! revoking the machine ends it; it is read again on every request
//! ([`Pairing::full_access`]), and turning it off (or revoking the
//! machine) puts every chat out of its policy's mode back at once
//! (`Hub::hold_policies_again`). It covers only a connection that
//! presented that machine's own credential (`ConnAuth::Device`): the
//! shared dashboard token, a peer token and a read-only machine never. The
//! mobile host marks what its own phone filter refuses
//! (`_meta.acpmux.requireFullAccess`, `server/remote_guard.rs`): that runs only
//! when the setting covers it.

use cmux_json::JsonSet as _;

mod app_claims;
mod read_only;
mod store;
mod ticket;

pub use app_claims::{AppClaims, Stop as AppClaimStop};
pub use read_only::{allows as read_only_allows, scrub as read_only_scrub};
pub use store::{Device, Redeemed, Store, TicketRecord, TicketState};
pub use ticket::{TICKET_PREFIX, Ticket};

use std::collections::{HashMap, HashSet};
use std::path::PathBuf;
use std::sync::{Arc, Mutex as StdMutex};

use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

use crate::rpc::RpcError;

/// The upgrade request header that carries a ticket's secret at redeem.
pub const TICKET_HEADER: &str = "x-acpmux-pair-ticket";

/// How long a ticket lives unless the minter says otherwise.
pub const DEFAULT_TTL_SECS: u64 = 15 * 60;
/// The longest a ticket may live.
pub const MAX_TTL_SECS: u64 = 24 * 60 * 60;

/// What a paired machine may do.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum Role {
    /// This daemon drives the new machine's sessions.
    Daemon,
    /// The new machine drives this daemon's sessions.
    Client,
    /// The new machine lists and watches this daemon's sessions, nothing more.
    ReadOnly,
    /// A phone the Mac app's mobile host serves: the Web's rules, named by its
    /// own credential (module docs). Issued by the person only, never by a ticket.
    Phone,
}

impl Role {
    pub fn parse(name: &str) -> Option<Self> {
        match name.trim().to_ascii_lowercase().as_str() {
            "daemon" => Some(Self::Daemon),
            "client" => Some(Self::Client),
            "read-only" | "readonly" | "read_only" => Some(Self::ReadOnly),
            "phone" => Some(Self::Phone),
            _ => None,
        }
    }

    /// A record of this role drives chats here, so its Full-access setting may be on.
    pub fn drives_chats(self) -> bool {
        matches!(self, Self::Client | Self::Phone)
    }

    pub fn as_str(self) -> &'static str {
        match self {
            Self::Daemon => "daemon",
            Self::Client => "client",
            Self::ReadOnly => "read-only",
            Self::Phone => "phone",
        }
    }
}

/// A device credential the listener accepted: who it is and what it may do.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DeviceAuth {
    pub id: String,
    pub role: Role,
}

/// The start of the id of a phone the owner's own peer daemon vouches for: a phone paired with
/// that daemon's Mac, not this one, so no record here names it (`server/remote_guard.rs`
/// `sending_device`, `_meta.acpmux.ownerPhone`). A store id is `dv-…` (`store::new_id`), so no
/// record's id starts with this prefix.
pub const VOUCHED_PHONE_PREFIX: &str = "vouched-phone:";

/// The device a prompt from the owner's own phone carries when it comes over this machine's unix
/// socket stamped `via: cloud-mobile` (`server/remote_guard.rs` `sending_device`): cmux-tui's
/// owner-scoped Cloud mobile client and the Mac's mobile chat relay stamp it, for the owner's
/// phone only (a teammate's prompt comes through the carrier as a Web connection). The socket
/// already controls every chat here, so naming it the owner's phone gives nothing the socket
/// lacks: it passes D13 (`Hub::local_claude_refusal`) for a Claude chat this machine started,
/// such as the one the phone just started, and it never grants Full access, so the Cloud mobile
/// asking-mode floor still holds. No store id (`dv-…`) is this.
pub const CLOUD_MOBILE_OWNER: &str = "cloud-mobile-owner";

/// The id of the phone `device` (its id on the vouching daemon) that the owner's peer daemon
/// vouches for on connection `conn` ([`VOUCHED_PHONE_PREFIX`]).
pub fn vouched_phone_id(conn: &str, device: &str) -> String {
    format!("{VOUCHED_PHONE_PREFIX}{conn}/{device}")
}

/// The pairing name of the phone with link id `device`: the name the Mac app issues that phone's
/// own credential under (`MobileHostPairedDevices.acpmuxRecordName`: `phone-`, then the id
/// lowercased, ASCII letters, digits and `-` only, at most 74 of them).
pub fn phone_record_name(device: &str) -> String {
    let id: String = device
        .to_lowercase()
        .chars()
        .filter(|c| c.is_ascii_alphanumeric() || *c == '-')
        .take(74)
        .collect();
    format!("phone-{id}")
}

/// What this daemon's pairing store says of a phone named by its pairing name
/// ([`Pairing::phone_lane`]), read again whenever the store changes.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PhoneLane {
    /// Its live `phone` record: its id, and whether its Full-access setting is on.
    Phone { id: String, full_access: bool },
    /// No live record of that name, a revoked one: the person removed the phone.
    Removed,
    /// No record of that name at all: the Mac app has not issued it one yet.
    Unpaired,
}

impl PhoneLane {
    /// Whether a lane served as `self` is served the same as `other`: the same Full access, or
    /// both removed, or both without a record. The record's id alone is no change: the Mac app
    /// issues the phone a new credential at each launch and reconnect, which keeps its setting
    /// ([`Pairing::issue_phone`]), so an open lane outlives it.
    pub fn served_as(&self, other: &PhoneLane) -> bool {
        match (self, other) {
            (Self::Phone { full_access: a, .. }, Self::Phone { full_access: b, .. }) => a == b,
            (Self::Removed, Self::Removed) | (Self::Unpaired, Self::Unpaired) => true,
            _ => false,
        }
    }
}

/// What the Full-access setting lets a machine do, shown where it is turned on.
pub fn full_access_allows(name: &str) -> String {
    format!(
        "lets {name} run chats in Full access: the agent edits files and runs commands on this Mac without asking"
    )
}

/// Whether a ticket or a device credential may arrive over `url`: `wss://`,
/// or `ws://` to a loopback host.
pub fn transport_ok(url: &str) -> bool {
    (url.starts_with("ws://") || url.starts_with("wss://"))
        && crate::ws_auth::carries_peer_token(url)
}

/// Whether a connection from `from` may present a ticket or a device
/// credential: the listener has no TLS, so only a loopback address (a TLS
/// terminator or an ssh tunnel on this machine) proves it did not cross a
/// network in clear.
pub fn source_ok(from: std::net::SocketAddr) -> bool {
    from.ip().to_canonical().is_loopback()
}

/// This machine's name as a peer: the name it was given at its hub join (`machine join
/// --name`, `machine_record::joined_name_at`), else [`host_label`]. Two machines with one host
/// name (VMs made from one image) joined under their own names never shadow each other.
pub fn machine_name() -> String {
    let current = crate::host_fingerprint::current();
    crate::machine_record::joined_name_at(&crate::machine_record::state_dir(), current.as_deref())
        .unwrap_or_else(host_label)
}

/// The host name's first label, lowercased, or `host`: a join's default name and the
/// `hostname` it reports to the hub.
pub fn host_label() -> String {
    let host = crate::hand::pair::hostname();
    let first = host.split('.').next().unwrap_or_default().to_ascii_lowercase();
    if crate::session_name::validate(&first).is_ok() { first } else { "host".into() }
}

/// This machine's name on the mesh hub: what its heartbeat lists and the host other machines
/// address (`cmux chat --on NAME`). A machine joined by a pasted line or by Door A
/// (`cmux device add HOST --yes --hub --name NAME`, which runs that line over ssh) uses the name it
/// joined with, so two fresh VMs whose host names are both `ubuntu` are two hosts. A sign-in
/// join does too: an untagged build signs in as its host name, so nothing changes for it, and a
/// tagged build (`<host>-<tag>`, `enroll_name`) is a host of its own, so two builds signed in on
/// one Mac are two hosts. It used to keep the host name, and then both heartbeat `mac` while
/// `cmux chat --on` named the one it meant by its join name, which the hub never heard
/// (`mesh.unknown_recipient`, own-machine-parity run 45761196106). No join, or a revoked or
/// copied one, keeps the host name.
pub fn mesh_host() -> String {
    mesh_host_of(crate::machine_record::load().ok().flatten().as_ref(), machine_name())
}

/// [`mesh_host`] for the join record `record`, with `machine` the host name's.
pub(crate) fn mesh_host_of(
    record: Option<&crate::machine_record::MachineCredential>,
    machine: String,
) -> String {
    record
        .filter(|record| !record.revoked && !record.cloned)
        .map(|record| record.name.trim().to_ascii_lowercase())
        .filter(|name| name != "host" && crate::session_name::validate(name).is_ok())
        .unwrap_or(machine)
}

/// Whether `host` names this machine: its [`mesh_host`] or its [`machine_name`] (never the
/// "host" stand-in for an unusable one).
pub fn is_this_machine(host: &str) -> bool {
    own_names().iter().any(|own| host.eq_ignore_ascii_case(own))
}

/// The names [`is_this_machine`] takes for this machine, as they are now.
pub(crate) fn own_names() -> Vec<String> {
    [machine_name(), mesh_host()].into_iter().filter(|own| own != "host").collect()
}

/// 32 random bytes as 64 lowercase hex digits.
pub fn random_secret() -> Result<String, RpcError> {
    let mut bytes = [0u8; 32];
    getrandom::fill(&mut bytes)
        .map_err(|e| RpcError::internal(format!("the OS random generator: {e}")))?;
    Ok(bytes.iter().map(|b| format!("{b:02x}")).collect())
}

/// The daemon's pairing state: the store (in memory until the daemon gives
/// it a file), its open device connections, and a revocation signal.
pub struct Pairing {
    inner: StdMutex<Inner>,
    /// Revoked device ids, read by the `ended` futures of open connections.
    revoked_ids: Arc<StdMutex<HashSet<String>>>,
    /// Bumped on each revocation and each Full-access change, which the `ended` futures of open
    /// connections wait on.
    revoked: tokio::sync::watch::Sender<u64>,
    /// The phones the owner's peer daemons vouch for ([`vouched_phone_id`] to their Full-access
    /// setting there), in memory only. Each forwarded request carrying the vouching daemon's
    /// word sets its entry (`Pairing::vouch`); the vouching daemon's notice that the phone's
    /// setting went off or the phone was removed (`_acpmux/owner_phone_changed`), and the end of
    /// its connection, end it (`Pairing::unvouch`), so a turn the phone started is held at its
    /// next tool as one of this daemon's own phones is.
    vouched: StdMutex<HashMap<String, bool>>,
    /// Each vouched-for device's last narrowing (its vouching daemon's clock, the setting it
    /// left: `Some(false)` off, None removed), against which a late claim is read
    /// ([`Pairing::vouch`]).
    narrowed: StdMutex<HashMap<String, (u64, Option<bool>)>>,
    /// The phone credentials [`Pairing::issue_phone`] replaced (the Mac app issues each paired
    /// phone a new one whenever its link to acpmux starts: each launch, each reconnect), by the
    /// record name they were replaced under (`phone-<link id>`), oldest first, at most
    /// [`REPLACED_KEPT`] per name: what the phone sent under an old one is still that phone's
    /// ([`Pairing::current_phone`]). Removing the phone drops its name's. In memory only.
    replaced: StdMutex<Replaced>,
    /// The runs here that another of the owner's daemons sent for the phone it serves as its Mac
    /// app, each ended when that daemon says the phone's Full access ended ([`AppClaims`]).
    pub app_claims: AppClaims,
}

/// [`Pairing`]'s replaced phone credentials: each name's, oldest first, and each id's name, so a
/// lookup of an id (`Pairing::replaced_phone`, on every device request) costs no scan.
#[derive(Default)]
struct Replaced {
    by_name: HashMap<String, std::collections::VecDeque<String>>,
    name_of: HashMap<String, String>,
}

impl Replaced {
    /// Notes `old`, replaced under `name`, dropping that name's oldest past [`REPLACED_KEPT`].
    fn push(&mut self, name: &str, old: String) {
        let ids = self.by_name.entry(name.to_owned()).or_default();
        while ids.len() >= REPLACED_KEPT {
            if let Some(gone) = ids.pop_front() {
                self.name_of.remove(&gone);
            }
        }
        ids.push_back(old.clone());
        self.name_of.insert(old, name.to_owned());
    }

    /// Drops every id replaced under `name` (the phone was removed).
    fn forget(&mut self, name: &str) {
        for gone in self.by_name.remove(name).unwrap_or_default() {
            self.name_of.remove(&gone);
        }
    }
}

/// How many replaced credentials of one phone [`Pairing::current_phone`] still follows: a bound
/// on memory only, past what a queued prompt or a running turn meets. The app reissues at each
/// launch and each reconnect of its sync, and that reconnects at most every 30 s even while acpmux
/// refuses it, so 4096 is over 34 hours of such a loop. Past it, work the phone sent under an
/// older credential reads as no phone's and is refused as if its Full access had ended (#77642
/// F6). Memory: an id is 15 bytes; with its `String` in the name's list and in the id index, a
/// phone at the cap keeps under 1 MB, in memory only. A replaced id is looked up in the index,
/// with no scan.
const REPLACED_KEPT: usize = 4096;

/// How many narrowings [`Pairing::unvouch`] keeps before it drops those over
/// [`NARROWED_KEPT_MS`] older than the newest.
const MAX_NARROWED: usize = 4096;
const NARROWED_KEPT_MS: u64 = 60 * 60 * 1000;

struct Inner {
    store: Store,
    path: Option<PathBuf>,
    /// Open connections per device id.
    open: HashMap<String, usize>,
}

impl Default for Pairing {
    fn default() -> Self {
        Self {
            inner: StdMutex::new(Inner {
                store: Store::default(),
                path: None,
                open: Default::default(),
            }),
            revoked_ids: Arc::default(),
            revoked: tokio::sync::watch::channel(0).0,
            vouched: StdMutex::default(),
            narrowed: StdMutex::default(),
            replaced: StdMutex::default(),
            app_claims: AppClaims::default(),
        }
    }
}

impl Pairing {
    fn lock(&self) -> std::sync::MutexGuard<'_, Inner> {
        self.inner.lock().unwrap_or_else(|e| e.into_inner())
    }

    /// The phones peer daemons vouch for now, with their Full-access setting, sorted (tests).
    #[doc(hidden)]
    pub fn vouched_for_tests(&self) -> Vec<(String, bool)> {
        let mut all: Vec<_> = self.vouched().iter().map(|(k, v)| (k.clone(), *v)).collect();
        all.sort();
        all
    }

    /// The id of the live phone record named `name`, if any: the one [`Self::issue_phone`] replaces.
    pub fn live_phone_id(&self, name: &str) -> Option<String> {
        Self::live_phone_in(&self.lock(), name)
    }

    /// [`Self::live_phone_id`] in `inner`, locked by the caller.
    fn live_phone_in(inner: &Inner, name: &str) -> Option<String> {
        let live = |d: &&Device| d.revoked_ms.is_none() && d.name == name && d.role == Role::Phone;
        inner.store.devices.iter().find(live).map(|d| d.id.clone())
    }

    fn vouched(&self) -> std::sync::MutexGuard<'_, HashMap<String, bool>> {
        self.vouched.lock().unwrap_or_else(|e| e.into_inner())
    }

    fn narrowed(&self) -> std::sync::MutexGuard<'_, HashMap<String, (u64, Option<bool>)>> {
        self.narrowed.lock().unwrap_or_else(|e| e.into_inner())
    }

    /// The owner's peer daemon on connection `conn` vouches, for this request, that `device` is
    /// the owner's own phone there, with its Full-access setting `full`, as it read them at
    /// `epoch` (its clock, read before the setting). A claim read no later than that daemon's
    /// last narrowing of the phone ([`Self::unvouch`]: requests run concurrently, so a claim
    /// read before it may arrive after it) gets no more than the narrowing left: no Full access
    /// after a turn-off, nothing after a removal. The id: [`vouched_phone_id`].
    pub fn vouch(&self, conn: &str, device: &str, full: bool, epoch: u64) -> String {
        let id = vouched_phone_id(conn, device);
        let since = self.narrowed().get(device).copied();
        let full = match since {
            Some((at, None)) if epoch <= at => return id,
            Some((at, Some(left))) if epoch <= at => full && left,
            _ => full,
        };
        self.vouched().insert(id.clone(), full);
        id
    }

    /// A vouching daemon says `device` is no longer the owner's phone with Full access (`full`
    /// its setting now, None when the phone was removed, `epoch` its clock at the change): on
    /// every link, since a daemon may forward on one link and tell on another. Or connection
    /// `conn` ended (`device` None: every phone vouched for on it). Whether an entry with Full
    /// access changed: the caller then holds every chat out of its policy again
    /// (`Hub::hold_policies_again`).
    pub fn unvouch(
        &self,
        conn: &str,
        device: Option<&str>,
        full: Option<bool>,
        epoch: u64,
    ) -> bool {
        if let Some(d) = device {
            let mut narrowed = self.narrowed();
            let newer = narrowed.get(d).is_none_or(|(at, _)| *at <= epoch);
            if newer {
                narrowed.insert(d.to_owned(), (epoch, full));
            }
            // Bounded: a claim an hour older than the newest narrowing never arrives.
            if narrowed.len() > MAX_NARROWED {
                let newest = narrowed.values().map(|(at, _)| *at).max().unwrap_or(0);
                narrowed.retain(|_, (at, _)| at.saturating_add(NARROWED_KEPT_MS) >= newest);
            }
        }
        let mut vouched = self.vouched();
        let on_conn = format!("{VOUCHED_PHONE_PREFIX}{conn}/");
        let mut narrowed = false;
        vouched.retain(|id, on| {
            let matched = match device {
                Some(d) => id
                    .strip_prefix(VOUCHED_PHONE_PREFIX)
                    .and_then(|r| r.rsplit_once('/'))
                    .is_some_and(|(_, dev)| dev == d),
                None => id.starts_with(&on_conn),
            };
            if !matched {
                return true;
            }
            narrowed |= *on && full != Some(true);
            match full {
                Some(f) => {
                    *on = f;
                    true
                }
                None => false,
            }
        });
        narrowed
    }

    /// Keep the store in `path` (the daemon's `pairing.json`), loading what
    /// it holds. A file that does not parse is kept aside, never trusted.
    pub fn persist_at(&self, path: PathBuf) {
        let store = match std::fs::read(&path) {
            Ok(bytes) => serde_json::from_slice(&bytes).unwrap_or_else(|e| {
                tracing::warn!("pairing.json does not parse ({e}); starting with no tickets");
                let _ = crate::home_fs::rename(&path, path.with_extension("json.bad"));
                Store::default()
            }),
            Err(_) => Store::default(),
        };
        *self.revoked_ids.lock().unwrap_or_else(|e| e.into_inner()) =
            store.devices.iter().filter(|d| d.revoked_ms.is_some()).map(|d| d.id.clone()).collect();
        let mut inner = self.lock();
        inner.store = store;
        inner.path = Some(path);
    }

    /// Run `f` on the store and save it when `f` succeeded and changed it.
    /// A failed save puts the store back as it was and fails.
    fn change<T>(&self, f: impl FnOnce(&mut Store) -> Result<T, RpcError>) -> Result<T, RpcError> {
        let mut inner = self.lock();
        let before = inner.store.clone();
        let out = f(&mut inner.store)?;
        if inner.store != before
            && let Some(path) = inner.path.clone()
        {
            let bytes = serde_json::to_vec_pretty(&inner.store)
                .map_err(|e| RpcError::internal(e.to_string()))?;
            if let Err(e) = crate::config::write_atomic(&path, &bytes) {
                inner.store = before;
                return Err(RpcError::internal(format!("could not save pairing.json: {e:#}")));
            }
        }
        Ok(out)
    }

    /// Mint a ticket; returns it and its record.
    pub fn mint(
        &self,
        role: Role,
        ttl_secs: u64,
        label: Option<String>,
        url: String,
        minter: String,
        identity: String,
    ) -> Result<(Ticket, TicketRecord), RpcError> {
        let secret = random_secret()?;
        let now = crate::store::now_ms();
        let record = self.change(|s| s.mint(&secret, role, identity, ttl_secs, label, now))?;
        let ticket = Ticket { url, minter, role, expires_ms: record.expires_ms, secret };
        Ok((ticket, record))
    }

    /// Whether the ticket `secret` could be redeemed now (the handshake's check).
    pub fn ticket_open(&self, secret: &str, identity: &str) -> bool {
        let inner = self.lock();
        inner
            .store
            .find_open(secret, crate::store::now_ms())
            .is_some_and(|ticket| ticket.identity.is_empty() || ticket.identity == identity)
    }

    /// Tailnet ingress never accepts migration-era unbound tickets.
    pub fn ticket_open_bound(&self, secret: &str, identity: &str) -> bool {
        !identity.is_empty()
            && self
                .lock()
                .store
                .find_open(secret, crate::store::now_ms())
                .is_some_and(|ticket| ticket.identity == identity)
    }

    /// Redeem `secret` for a device named `name`; `check` runs on the ticket's
    /// role before anything is consumed (the daemon role's peer checks).
    pub fn redeem(
        &self,
        secret: &str,
        name: &str,
        self_instance: &str,
        check: impl FnOnce(Role) -> Result<(), RpcError>,
    ) -> Result<Redeemed, RpcError> {
        let token = random_secret()?;
        let device_id = store::new_id("dv")?;
        let now = crate::store::now_ms();
        self.change(|s| s.redeem((secret, self_instance), name, &token, &device_id, now, check))
    }

    /// Issue a device credential with no ticket: the joining side's own
    /// `client` credential for the daemon that will drive it (role daemon).
    pub fn issue(&self, name: &str, role: Role) -> Result<(Device, String), RpcError> {
        let token = random_secret()?;
        let id = store::new_id("dv")?;
        let now = crate::store::now_ms();
        let device = self.change(|s| s.issue(name, role, &token, &id, None, now))?;
        Ok((device, token))
    }

    /// Issue a phone's credential (`Role::Phone`, the person only): it
    /// replaces a live phone record named `name` (whose open connections
    /// close) and takes its Full-access setting, so the Mac app gets a fresh
    /// credential each launch without the person turning the setting on again.
    pub fn issue_phone(&self, name: &str) -> Result<(Device, String), RpcError> {
        let token = random_secret()?;
        let id = store::new_id("dv")?;
        let now = crate::store::now_ms();
        // Held across the change: a `current_phone` that no longer finds the old record finds the
        // name it was replaced under.
        let mut kept = self.replaced.lock().unwrap_or_else(|e| e.into_inner());
        let (device, replaced) = self.change(|s| s.issue_phone(name, &token, &id, now))?;
        if let Some(old) = replaced {
            kept.push(name, old.clone());
            self.revoked_ids.lock().unwrap_or_else(|e| e.into_inner()).insert(old);
        }
        // Every issue counts, a first one too: whatever waits on the phone's record
        // ([`Pairing::lane_ended`]) reads it again. A lane served by the replaced record is served
        // the same ([`PhoneLane::served_as`]) and stays.
        self.revoked.send_modify(|n| *n += 1);
        Ok((device, token))
    }

    /// The device a presented credential proves, if any (never a revoked one).
    pub fn device_for(&self, token: &str) -> Option<DeviceAuth> {
        self.lock().store.device_for(token).map(|d| DeviceAuth { id: d.id.clone(), role: d.role })
    }

    /// Whether device `id`'s Full-access setting covers a request now: read
    /// from the store on every call, so turning it off or revoking the
    /// machine counts for its very next request.
    pub fn full_access(&self, id: &str) -> bool {
        if id == CLOUD_MOBILE_OWNER {
            return false;
        }
        if id.starts_with(VOUCHED_PHONE_PREFIX) {
            return self.vouched().get(id).copied().unwrap_or(false);
        }
        // A phone's replaced credential reads as the phone's record now (`current_phone`), in one
        // reading of it.
        if let Some((_, on)) = self.resolved_phone(id) {
            return on;
        }
        self.lock().store.devices.iter().any(|d| d.id == id && d.grants_full_access())
    }

    /// The live phone record device `id` is now: `id` itself, or, for a credential the Mac app
    /// replaced when it issued the same phone a new one ([`Pairing::issue_phone`]), the live
    /// phone record under the exact record name it was replaced under. None once that phone was
    /// removed, for a replaced id past the last [`REPLACED_KEPT`], and for any other id.
    pub fn current_phone(&self, id: &str) -> Option<String> {
        self.resolved_phone(id).map(|(id, _)| id)
    }

    /// [`Pairing::current_phone`] and that record's Full-access setting, read under one lock of
    /// each, `replaced` first as [`Pairing::issue_phone`] and [`Pairing::revoke`] take them: a
    /// reissue or a removal is wholly before or wholly after it, never between its two reads.
    fn resolved_phone(&self, id: &str) -> Option<(String, bool)> {
        self.resolved(id, |d| (d.id.clone(), d.grants_full_access()))
    }

    /// What `read` takes from the live phone record device `id` is now
    /// ([`Pairing::current_phone`]), read under the locks that find it.
    fn resolved<T>(&self, id: &str, read: impl Fn(&Device) -> T) -> Option<T> {
        let kept = self.replaced.lock().unwrap_or_else(|e| e.into_inner());
        let inner = self.lock();
        let live = |d: &&Device| d.role == Role::Phone && d.revoked_ms.is_none();
        if let Some(d) = inner.store.devices.iter().filter(live).find(|d| d.id == id) {
            return Some(read(d));
        }
        let name = kept.name_of.get(id)?;
        inner.store.devices.iter().filter(live).find(|d| &d.name == name).map(read)
    }

    /// Whether `id` is a phone credential the Mac app replaced with a newer one
    /// ([`Pairing::issue_phone`]) and that phone is still paired: its open connections are
    /// closing ([`Pairing::ended`]) and run nothing more (`server/pairing.rs` `gate`), while what
    /// the phone sent under it before reads as its record now ([`Pairing::current_phone`]).
    pub fn replaced_phone(&self, id: &str) -> bool {
        self.replaced.lock().unwrap_or_else(|e| e.into_inner()).name_of.contains_key(id)
    }

    /// Whether `id` is itself a live phone record, and its Full-access setting: what a connection
    /// on that very credential is served by. A replaced one is not, though work the phone sent
    /// under it reads as its record now ([`Pairing::current_phone`]): its connections are closing,
    /// and peers were told it ended (`server/pairing.rs` `issue`).
    pub fn phone_credential(&self, id: &str) -> Option<bool> {
        let inner = self.lock();
        let live = |d: &&Device| d.id == id && d.role == Role::Phone && d.revoked_ms.is_none();
        inner.store.devices.iter().find(live).map(Device::grants_full_access)
    }

    /// The record name of the live phone `id` is now ([`Pairing::current_phone`]): the Mac app
    /// issues one phone every credential under one name, so a run kept to run later names its
    /// phone by it, across reissues and restarts (`hub/phone_sender.rs`). None once removed.
    /// Read under the locks that find it, so a removal in between never names a removed phone.
    pub fn phone_name(&self, id: &str) -> Option<String> {
        self.resolved(id, |d| d.name.clone())
    }

    /// The live phone record named `name` that a run kept since `since_ms` names now: none when
    /// the person removed a phone of that name at or after `since_ms`, also once one is paired
    /// again under it (a new phone). A reissue drops the record it replaces, so only a removal
    /// leaves a revoked record.
    pub fn phone_named(&self, name: &str, since_ms: u64) -> Option<String> {
        let inner = self.lock();
        let removed = |d: &Device| {
            d.role == Role::Phone && d.name == name && d.revoked_ms.is_some_and(|at| at >= since_ms)
        };
        if inner.store.devices.iter().any(removed) {
            return None;
        }
        Self::live_phone_in(&inner, name)
    }

    /// Whether device `id` is the owner's own paired phone now: a live `phone` record. Only the
    /// person issues one (`_acpmux/pair_issue`), from the Mac app, for a phone its mobile host
    /// lists under Settings > Mobile > Phones and admits only under the Mac owner's account
    /// (cmux-mobile-host `host.rs` `admitted`); removing the phone there revokes it. Read from the
    /// store on every call, as `full_access` is, so a removed phone's very next request is not.
    pub fn own_phone(&self, id: &str) -> bool {
        if id == CLOUD_MOBILE_OWNER {
            return true;
        }
        if id.starts_with(VOUCHED_PHONE_PREFIX) {
            return self.vouched().contains_key(id);
        }
        self.paired_phone(id)
    }

    /// Whether device `id` is a live `phone` record of this machine's own store: the phone the
    /// person paired here, on its own credential. Neither the Cloud mobile owner
    /// ([`CLOUD_MOBILE_OWNER`]) nor a phone another daemon vouches for
    /// ([`VOUCHED_PHONE_PREFIX`]) is one. Read from the store on every call, as
    /// [`Pairing::own_phone`] is.
    pub fn paired_phone(&self, id: &str) -> bool {
        self.current_phone(id).is_some()
    }

    /// The phone named `name` (its pairing name, [`phone_record_name`]) as the store has it now:
    /// its live record, or why there is none. Read from the store on every call, as
    /// [`Pairing::full_access`] is.
    pub fn phone_lane(&self, name: &str) -> PhoneLane {
        let inner = self.lock();
        let mut named =
            inner.store.devices.iter().filter(|d| d.name == name && d.role == Role::Phone);
        if let Some(live) = named.clone().find(|d| d.revoked_ms.is_none()) {
            return PhoneLane::Phone {
                id: live.id.clone(),
                full_access: live.grants_full_access(),
            };
        }
        if named.next().is_some() { PhoneLane::Removed } else { PhoneLane::Unpaired }
    }

    /// Resolves once phone `name` is no longer served as a daemon lane was (`served`, read by
    /// [`Pairing::phone_lane`], compared by [`PhoneLane::served_as`]): its setting changed, it was
    /// removed, or it got its first record (at once when that holds already); a new credential
    /// alone is no change. Subscribed before it reads the store, so no change falls between.
    pub fn lane_ended(
        self: &Arc<Self>,
        name: &str,
        served: PhoneLane,
    ) -> impl std::future::Future<Output = ()> + Send + 'static {
        let mut rx = self.revoked.subscribe();
        let pairing = self.clone();
        let name = name.to_owned();
        async move {
            while pairing.phone_lane(&name).served_as(&served) {
                if rx.changed().await.is_err() {
                    return;
                }
            }
        }
    }

    /// Turn the Full-access setting of a live device (by id or name) on or off. A phone's open
    /// connection, served by the setting it had (`server/pairing.rs` `origin_of`), ends
    /// ([`Pairing::ended`]).
    pub fn set_full_access(&self, key: &str, on: bool) -> Result<Device, RpcError> {
        let device = self.change(|s| s.set_full_access(key, on))?;
        self.revoked.send_modify(|n| *n += 1);
        Ok(device)
    }

    /// Revoke a ticket or a device by id (or a device by name). Returns the
    /// record and how many open connections the revocation closes.
    pub fn revoke(&self, key: &str) -> Result<Value, RpcError> {
        let now = crate::store::now_ms();
        let revoked = {
            // Held across the change, as `issue_phone` holds it: a lookup sees the removal and
            // the dropped names together (`resolved_phone`).
            let mut kept = self.replaced.lock().unwrap_or_else(|e| e.into_inner());
            let revoked = self.change(|s| s.revoke(key, now))?;
            // A removed phone's replaced credentials are no one's: a phone paired again under the
            // same name is a new one. Only the live record's removal: revoking a record already
            // revoked (an earlier pairing under that name) leaves the phone paired now as it is.
            if let store::Revoked::Device(d, false) = &revoked
                && d.role == Role::Phone
            {
                kept.forget(&d.name);
            }
            revoked
        };
        let open = match &revoked {
            store::Revoked::Device(d, _) => {
                self.revoked_ids.lock().unwrap_or_else(|e| e.into_inner()).insert(d.id.clone());
                self.lock().open.get(&d.id).copied().unwrap_or(0)
            }
            store::Revoked::Ticket(..) => 0,
        };
        self.revoked.send_modify(|n| *n += 1);
        Ok(revoked.to_value(open))
    }

    /// Every ticket and device, newest first, for `ticket ls`.
    pub fn list(&self) -> Value {
        let inner = self.lock();
        let now = crate::store::now_ms();
        let tickets: Vec<Value> =
            inner.store.tickets.iter().rev().map(|t| t.to_value(now)).collect();
        let devices: Vec<Value> = inner
            .store
            .devices
            .iter()
            .rev()
            .map(|d| {
                let mut v = d.to_value();
                v.set("connections", json!(inner.open.get(&d.id).copied().unwrap_or(0)));
                v
            })
            .collect();
        json!({"tickets": tickets, "devices": devices})
    }

    /// This daemon's own pairing origin: a random id kept in `pairing.json`, made at its first
    /// read, so a phone's claim key ([`Self::app_phone_key`]) stays one across restarts. An older
    /// acpmux drops it from the file; the next read makes a new one.
    pub fn origin(&self) -> String {
        let mut inner = self.lock();
        if inner.store.origin.is_empty() {
            inner.store.origin = random_secret().unwrap_or_else(|_| store::fallback_origin());
            let saved = serde_json::to_vec_pretty(&inner.store).map_err(|e| e.to_string());
            if let (Some(path), Ok(bytes)) = (inner.path.clone(), saved)
                && let Err(e) = crate::config::write_atomic(&path, &bytes)
            {
                tracing::warn!("could not save pairing.json's origin ({e:#}); kept for this run");
            }
        }
        inner.store.origin.clone()
    }

    /// The key that names the phone recorded as `name` here to the owner's other daemons
    /// ([`AppClaims`]): the SHA-256 of this daemon's [`Self::origin`] and the name, so a peer
    /// learns no name, and the same phone paired with another daemon has another key.
    pub fn app_phone_key(&self, name: &str) -> String {
        crate::sha256::sha256_hex(format!("{}\n{name}", self.origin()).as_bytes())
    }

    /// Resolves once the phone device `id` is now ([`Self::current_phone`]) no longer covers a
    /// request as the app: its Full access went off or it was removed. Never on a new credential
    /// the Mac app issued it, which is the same phone (`owner_phone_app::wait_on_turn`).
    pub fn app_ended(
        self: &Arc<Self>,
        id: &str,
    ) -> impl std::future::Future<Output = ()> + Send + 'static {
        let mut rx = self.revoked.subscribe();
        let pairing = self.clone();
        let id = id.to_owned();
        async move {
            while pairing.resolved_phone(&id).is_some_and(|(_, on)| on) {
                if rx.changed().await.is_err() {
                    return;
                }
            }
        }
    }

    /// A device connection opened; the guard counts it until dropped.
    pub fn opened(self: &Arc<Self>, id: &str) -> OpenGuard {
        *self.lock().open.entry(id.to_owned()).or_insert(0) += 1;
        OpenGuard { pairing: self.clone(), id: id.to_owned() }
    }

    /// Resolves once the connection of device `id`, served as the app's pane when `as_app`
    /// (`server/pairing.rs` `origin_of`), ends: the device is revoked, or it is a phone whose
    /// Full-access setting no longer says how it is served (at once when either holds already).
    /// Subscribed before it reads the store, so no change falls between.
    pub fn ended(
        self: &Arc<Self>,
        id: &str,
        as_app: bool,
    ) -> impl std::future::Future<Output = ()> + Send + 'static {
        let mut rx = self.revoked.subscribe();
        let pairing = self.clone();
        let id = id.to_owned();
        async move {
            loop {
                let revoked =
                    pairing.revoked_ids.lock().unwrap_or_else(|e| e.into_inner()).contains(&id);
                if revoked || (pairing.paired_phone(&id) && pairing.full_access(&id) != as_app) {
                    return;
                }
                if rx.changed().await.is_err() {
                    return;
                }
            }
        }
    }
}

/// Counts one open device connection while it lives.
pub struct OpenGuard {
    pairing: Arc<Pairing>,
    id: String,
}

impl Drop for OpenGuard {
    fn drop(&mut self) {
        let mut inner = self.pairing.lock();
        if let Some(n) = inner.open.get_mut(&self.id) {
            *n = n.saturating_sub(1);
            if *n == 0 {
                inner.open.remove(&self.id);
            }
        }
    }
}

#[cfg(all(test, acpmux_tests_rest))]
mod tests;
