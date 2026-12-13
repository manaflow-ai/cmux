//! Read grants: the person lets one of their other machines (a Cloud VM, say) read one folder on
//! this machine, without the full "control for my other machines" grant. An agent on that
//! machine reads what was not synced to it (`machine_read`: read, list, glob, grep), and nothing
//! else: no edit, no command, no folder outside the grant.
//!
//! - A grant names the asking machine by its hub `daemonId` (the carrier's Noise handshake
//!   proved it), one folder as this machine resolves it, and an optional expiry.
//! - A call's path is resolved (symlinks, `..`) here before it is compared, and the call runs on
//!   the resolved path, so a link swapped in after the check reads nothing new.
//! - Default deny: an unreadable grants file grants nothing, and a call no live grant covers is
//!   refused. The hand's own policy still runs after this (`machine_files.rs`): credentials and
//!   startup files stay refused inside a granted folder.
//! - A folder grant never covers the home folder itself or the root: a folder inside them, only.
//!   The person's "Allow All Reads" makes an all-reads grant ([`ReadGrant::all`]) for that one
//!   machine instead: every path here, with the hand's policy (credentials, startup files) still
//!   asking the owner per call. Leo, 2026-12-13: "there should be a \"these are whitelisted
//!   files/folders and you dont have to keep asking\"".
//! - One grant covers its whole subtree, and the folder a read asks for is the project the path
//!   is in (the nearest folder holding `.git`, inside the home folder), not the path's own folder:
//!   an agent reading `src/a/x.rs`, then `src/b/y.rs`, asks once, not once per folder.
//! - Not Now on a read ask keeps that machine's asks for that folder quiet for [`QUIET_TTL`]: an
//!   agent retrying the same read does not raise the same card again at once.
//! - Each grant is read again for every call, so a revoked or expired grant stops the next call.
//! - A read no grant covers records an ask ([`Ask`]) naming the folder it would need; the app
//!   here shows it as a card, and only the person's Allow there (Touch ID or the login password)
//!   makes the grant. A call the hand's policy keeps for the owner (credentials, startup files)
//!   records an owner ask the same way; its Allow lets that one call run once ([`Approval`]).

use std::path::{Component, Path, PathBuf};

use serde::{Deserialize, Serialize};
use serde_json::Value;

/// The actions a read grant covers.
pub const READ_ACTIONS: &[&str] = &["fs.read", "fs.list", "fs.glob", "fs.grep"];

/// The refusal code for a call no live read grant covers.
pub const NOT_GRANTED: &str = "read_grant.none";

/// One folder one machine may read.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ReadGrant {
    pub id: String,
    /// The asking machine's hub `daemonId`.
    pub machine: String,
    /// The folder, resolved when the grant was made.
    pub folder: PathBuf,
    /// Unix seconds after which the grant no longer holds; none: until revoked.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub expires_at: Option<u64>,
    /// The machine's name when the grant was made, for the list and the card.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub name: Option<String>,
    /// Every read on this machine, not one folder ([`grant_all`]); `folder` is then the root, so a
    /// daemon from before this field reads the same grant the same way.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub all: bool,
}

impl ReadGrant {
    fn live(&self, now: u64) -> bool {
        self.expires_at.is_none_or(|at| now < at)
    }

    /// Whether this grant covers the resolved `path` (its whole subtree; every path when `all`).
    pub fn covers(&self, path: &Path) -> bool {
        self.all || path.starts_with(&self.folder)
    }

    /// Whether this grant holds at least until a grant ending at `until` would.
    fn outlasts(&self, until: Option<u64>) -> bool {
        match (self.expires_at, until) {
            (None, _) => true,
            (Some(_), None) => false,
            (Some(own), Some(other)) => own >= other,
        }
    }
}

/// This machine's read-grant file: the grants, the asks the app here shows as a card, and the
/// one-call approvals the person gave from an owner ask.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct Store {
    #[serde(default)]
    pub grants: Vec<ReadGrant>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub asks: Vec<Ask>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub approvals: Vec<Approval>,
    /// Folders the person answered Not Now for, kept quiet a while ([`QUIET_TTL`]).
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub quiet: Vec<Quiet>,
}

/// One machine's read asks for one folder (and inside it) the person answered Not Now for: no new
/// card for them until `until`.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Quiet {
    pub machine: String,
    pub folder: PathBuf,
    pub until: u64,
}

/// What Allow on a read ask grants.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Scope {
    /// The ask's folder and everything inside it ("Always Allow This Folder").
    #[default]
    Folder,
    /// Every read from the asking machine ("Allow All Reads").
    All,
}

impl Scope {
    /// `scope` as the card sends it; folder when absent, none when it is something else.
    pub fn parse(scope: Option<&str>) -> Option<Self> {
        match scope {
            None | Some("folder") => Some(Self::Folder),
            Some("all") => Some(Self::All),
            Some(_) => None,
        }
    }
}

/// The store in `path`: empty when it is missing or unreadable (default deny).
pub fn load_store(path: &Path) -> Store {
    std::fs::read(path)
        .ok()
        .and_then(|bytes| serde_json::from_slice::<Store>(&bytes).ok())
        .unwrap_or_default()
}

/// The grants in `path`: none when it is missing or unreadable (default deny).
pub fn load(path: &Path) -> Vec<ReadGrant> {
    load_store(path).grants
}

/// Write `store` to `path` (a 0600 copy renamed over it, `home_fs::write`), owner-only, in the
/// home this daemon holds.
pub fn save_store(path: &Path, store: &Store) -> std::io::Result<()> {
    let body = serde_json::to_vec_pretty(store)?;
    crate::home_fs::write(path, body)
}

/// A new grant of `folder` to `machine`, resolved and checked; `home` is this machine's home.
pub fn grant(
    machine: &str,
    folder: &Path,
    home: &Path,
    expires_at: Option<u64>,
    id: String,
) -> Result<ReadGrant, String> {
    if machine.trim().is_empty() {
        return Err("a grant names the machine it is for".to_owned());
    }
    let folder =
        folder.canonicalize().map_err(|e| format!("cannot resolve {}: {e}", folder.display()))?;
    if !folder.is_dir() {
        return Err(format!("{} is not a folder", folder.display()));
    }
    let home = home.canonicalize().unwrap_or_else(|_| home.to_owned());
    if folder.parent().is_none() || folder == home || home.starts_with(&folder) {
        return Err(format!(
            "{} holds the whole home folder: grant a folder inside it",
            folder.display()
        ));
    }
    Ok(ReadGrant { id, machine: machine.to_owned(), folder, expires_at, name: None, all: false })
}

/// A new all-reads grant to `machine`: every path on this machine, the hand's policy still asking
/// the owner for credentials and startup files.
pub fn grant_all(machine: &str, expires_at: Option<u64>, id: String) -> Result<ReadGrant, String> {
    if machine.trim().is_empty() {
        return Err("a grant names the machine it is for".to_owned());
    }
    Ok(ReadGrant {
        id,
        machine: machine.to_owned(),
        folder: PathBuf::from("/"),
        expires_at,
        name: None,
        all: true,
    })
}

/// `grants` less the one whose id is `id`; whether one was there.
pub fn revoke(grants: &mut Vec<ReadGrant>, id: &str) -> bool {
    let before = grants.len();
    grants.retain(|g| g.id != id);
    grants.len() != before
}

/// Whether `machine` holds any live grant now.
pub fn any_live(grants: &[ReadGrant], machine: &str, now: u64) -> bool {
    grants.iter().any(|g| g.machine == machine && g.live(now))
}

/// The params key that names the path a read action reads.
fn path_key(action: &str) -> Option<&'static str> {
    match action {
        "fs.read" | "fs.list" => Some("path"),
        "fs.glob" | "fs.grep" => Some("root"),
        _ => None,
    }
}

/// A pattern that could reach outside its root: an absolute one, or one with a `..` part.
fn escapes(pattern: &str) -> bool {
    pattern.starts_with('/')
        || pattern.starts_with('~')
        || Path::new(pattern).components().any(|c| matches!(c, Component::ParentDir))
        || pattern.split(['/', '\\']).any(|part| part == "..")
}

fn refused(message: impl Into<String>) -> (&'static str, String) {
    (NOT_GRANTED, message.into())
}

/// Whether a live grant of `machine`'s covers the read `action` with `params`; on yes, `params`
/// with its path resolved, the form the call runs in.
pub fn admit(
    grants: &[ReadGrant],
    machine: &str,
    now: u64,
    action: &str,
    params: &Value,
) -> Result<Value, (&'static str, String)> {
    let Some(key) = path_key(action) else {
        return Err(refused(format!(
            "a read grant covers reading only ({}), not {action}",
            READ_ACTIONS.join(", ")
        )));
    };
    for key in ["pattern", "glob"] {
        if params.get(key).and_then(Value::as_str).is_some_and(escapes) {
            return Err(refused(format!("{key} may not leave the granted folder")));
        }
    }
    let raw = params.get(key).and_then(Value::as_str).unwrap_or_default();
    let raw = Path::new(raw);
    if !raw.is_absolute() {
        return Err(refused(format!("{key} must be an absolute path on this machine")));
    }
    let resolved = raw
        .canonicalize()
        .map_err(|e| refused(format!("cannot resolve {}: {e}", raw.display())))?;
    let covered = grants.iter().any(|g| g.machine == machine && g.live(now) && g.covers(&resolved));
    if !covered {
        return Err(refused(format!(
            "no read grant covers {} for this machine: the person can grant a folder on that \
             machine",
            resolved.display()
        )));
    }
    with_resolved_path(action, params, key, &resolved)
}

/// `params` with `key` set to `resolved`, the form an admitted call runs in; null params are an
/// empty object, and params of any other shape are refused, never indexed (which would panic).
fn with_resolved_path(
    action: &str,
    params: &Value,
    key: &str,
    resolved: &Path,
) -> Result<Value, (&'static str, String)> {
    let mut out = if params.is_null() { Value::Object(Default::default()) } else { params.clone() };
    let Some(fields) = out.as_object_mut() else {
        return Err(refused(format!("{action} params must be an object")));
    };
    fields.insert(key.to_owned(), Value::String(resolved.to_string_lossy().into_owned()));
    Ok(out)
}

/// What a pending ask is for.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum AskKind {
    /// A machine read a path no grant covers: the card offers its folder as a read grant.
    Read,
    /// A call touched credentials or startup files (the hand's policy asks the owner): the card
    /// offers to allow that one call, once.
    Owner,
}

/// One pending ask the app here shows as a card: who asked, for what. Never a grant by itself.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Ask {
    pub id: String,
    pub kind: AskKind,
    /// The asking machine's hub `daemonId`.
    pub machine: String,
    /// Its name in the hub's book, for the card.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub name: Option<String>,
    pub action: String,
    /// The folder a read ask would grant; for an owner ask, the first path the call touches.
    pub folder: PathBuf,
    /// An owner ask's paths, as the policy saw them.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub paths: Vec<PathBuf>,
    /// An owner ask's command line, for `exec`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub argv: Option<Vec<String>>,
    /// An owner ask's call, as a digest of its action and params ([`call_digest`]): its Allow lets
    /// exactly that call run, not another with the same paths.
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub call: String,
    /// Unix seconds of the newest call that asked.
    pub at: u64,
}

/// One call the person allowed once from an owner ask: the next matching call runs, then it is gone.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Approval {
    pub machine: String,
    /// The allowed call's digest ([`call_digest`]).
    pub call: String,
    /// Unix seconds after which it no longer holds.
    pub until: u64,
}

/// An ask older than this is dropped: the call that made it has long given up.
pub const ASK_TTL: u64 = 24 * 60 * 60;
/// The most asks kept; a new one drops the oldest.
pub const MAX_ASKS: usize = 16;
/// How long a one-call approval waits for its call to come again.
pub const APPROVAL_TTL: u64 = 10 * 60;
/// How long Not Now keeps one machine's read asks for one folder quiet.
pub const QUIET_TTL: u64 = 15 * 60;

/// The digest an owner ask and its approval name a call by: its action and params, hashed.
pub fn call_digest(action: &str, params: &Value) -> String {
    use sha2::Digest;
    let body = serde_json::to_vec(&serde_json::json!([action, params])).unwrap_or_default();
    sha2::Sha256::digest(body).iter().map(|b| format!("{b:02x}")).collect()
}

/// The folder a read of `path` asks for: the project it is in (the nearest folder at or above the
/// path's own folder holding `.git`, strictly inside the home folder), else the path's own folder
/// (or the path, when it is one), resolved; none when that is the home folder, holds it, or is the
/// root. One grant of the project then covers every later read in it.
pub fn suggest_folder(path: &Path, home: &Path) -> Option<PathBuf> {
    let mut at = path;
    let resolved = loop {
        if let Ok(resolved) = at.canonicalize() {
            break resolved;
        }
        at = at.parent()?;
    };
    let folder = if resolved.is_dir() { resolved } else { resolved.parent()?.to_owned() };
    let home = home.canonicalize().unwrap_or_else(|_| home.to_owned());
    let grantable = |f: &Path| f.parent().is_some() && !home.starts_with(f);
    let project = folder
        .ancestors()
        .take_while(|f| grantable(f) && f.starts_with(&home))
        .find(|f| f.join(".git").exists());
    project.map(Path::to_owned).or_else(|| grantable(&folder).then_some(folder))
}

/// The absolute path a read `action` names in `params`, as asked (not yet resolved).
pub fn asked_path(action: &str, params: &Value) -> Option<PathBuf> {
    let raw = params.get(path_key(action)?)?.as_str()?;
    let path = Path::new(raw);
    path.is_absolute().then(|| path.to_owned())
}

impl Store {
    /// Drops the grant or the pending ask whose id is `id`; whether one was there. Only narrows.
    pub fn revoke(&mut self, id: &str) -> bool {
        let asks = self.asks.len();
        self.asks.retain(|a| a.id != id);
        revoke(&mut self.grants, id) || asks != self.asks.len()
    }

    /// The asks still pending at `now`.
    pub fn pending(&self, now: u64) -> impl Iterator<Item = &Ask> {
        self.asks.iter().filter(move |a| now < a.at.saturating_add(ASK_TTL))
    }

    fn prune(&mut self, now: u64) {
        self.asks.retain(|a| now < a.at.saturating_add(ASK_TTL));
        self.approvals.retain(|a| now < a.until);
        self.quiet.retain(|q| now < q.until);
    }

    /// The live grant of `machine`'s that covers `folder` at `now`, if any.
    pub fn covering(&self, machine: &str, folder: &Path, now: u64) -> Option<&ReadGrant> {
        self.grants.iter().find(|g| g.machine == machine && g.live(now) && g.covers(folder))
    }

    /// Whether the person answered Not Now for `machine`'s read of `folder` (or a folder holding
    /// it) less than [`QUIET_TTL`] ago.
    pub fn quieted(&self, machine: &str, folder: &Path, now: u64) -> bool {
        self.quiet
            .iter()
            .any(|q| q.machine == machine && now < q.until && folder.starts_with(&q.folder))
    }

    /// Adds `made`; when a live grant of the same machine already covers its folder for at least
    /// as long, adds nothing and returns that grant. One folder is never granted twice.
    pub fn add_grant(&mut self, made: ReadGrant, now: u64) -> ReadGrant {
        if let Some(held) = self.grants.iter().find(|g| {
            g.machine == made.machine
                && g.live(now)
                && (g.all || (!made.all && made.folder.starts_with(&g.folder)))
                && g.outlasts(made.expires_at)
        }) {
            return held.clone();
        }
        // The machine's pending read asks and Not Now quiets this grant covers are settled by it.
        self.asks.retain(|a| {
            !(a.kind == AskKind::Read && a.machine == made.machine && made.covers(&a.folder))
        });
        self.quiet.retain(|q| !(q.machine == made.machine && made.covers(&q.folder)));
        self.grants.push(made.clone());
        made
    }

    /// Record `ask` (its `id` is used only when it is new); the id of the ask now pending for it.
    /// The same ask again (one machine's read of a folder, or its same owner call) moves its time.
    /// A read ask for a folder a live grant of that machine already covers records nothing and
    /// gives the grant's id: a read under a granted folder of a path that does not resolve (a
    /// file not there yet) asks for that same folder, and a card for it would only grant it again.
    pub fn ask(&mut self, ask: Ask, now: u64) -> String {
        self.prune(now);
        if ask.kind == AskKind::Read
            && let Some(held) = self.covering(&ask.machine, &ask.folder, now)
        {
            return held.id.clone();
        }
        // A read ask for a folder inside one already pending for that machine is that ask: the
        // card's Allow of the outer folder covers it.
        if ask.kind == AskKind::Read
            && let Some(outer) = self.asks.iter_mut().find(|a| {
                a.kind == AskKind::Read
                    && a.machine == ask.machine
                    && ask.folder.starts_with(&a.folder)
            })
        {
            outer.at = outer.at.max(ask.at);
            return outer.id.clone();
        }
        // A read ask for a folder holding ones already pending for that machine replaces them.
        if ask.kind == AskKind::Read {
            self.asks.retain(|a| {
                !(a.kind == AskKind::Read
                    && a.machine == ask.machine
                    && a.folder.starts_with(&ask.folder))
            });
        }
        if let Some(same) = self.asks.iter_mut().find(|a| {
            a.kind == ask.kind
                && a.machine == ask.machine
                && match a.kind {
                    AskKind::Read => a.folder == ask.folder,
                    AskKind::Owner => a.call == ask.call,
                }
        }) {
            same.at = ask.at;
            if ask.name.is_some() {
                same.name = ask.name;
            }
            return same.id.clone();
        }
        let id = ask.id.clone();
        self.asks.push(ask);
        if self.asks.len() > MAX_ASKS {
            self.asks.sort_by_key(|a| a.at);
            let extra = self.asks.len() - MAX_ASKS;
            self.asks.drain(..extra);
        }
        id
    }

    /// The person's answer to ask `id`. Allow on a read ask makes its grant (`new_id`, until
    /// `expires_at`): of the ask's folder, or of every read from that machine for [`Scope::All`],
    /// and drops the machine's read asks it covers; Allow on an owner ask lets that one call run
    /// once within [`APPROVAL_TTL`]. Not Now on a read ask keeps its folder quiet for
    /// [`QUIET_TTL`]. Either answer drops the ask.
    #[allow(clippy::too_many_arguments)]
    pub fn answer(
        &mut self,
        id: &str,
        allow: bool,
        scope: Scope,
        home: &Path,
        now: u64,
        expires_at: Option<u64>,
        new_id: String,
    ) -> Result<Option<ReadGrant>, String> {
        self.prune(now);
        let at = self.asks.iter().position(|a| a.id == id).ok_or("no such ask")?;
        if !allow {
            let ask = self.asks.remove(at);
            if ask.kind == AskKind::Read {
                self.quiet.push(Quiet {
                    machine: ask.machine,
                    folder: ask.folder,
                    until: now.saturating_add(QUIET_TTL),
                });
            }
            return Ok(None);
        }
        let ask = self.asks.get(at).cloned().ok_or("no such ask")?;
        match ask.kind {
            AskKind::Read => {
                let mut made = match scope {
                    Scope::Folder => grant(&ask.machine, &ask.folder, home, expires_at, new_id)?,
                    Scope::All => grant_all(&ask.machine, expires_at, new_id)?,
                };
                made.name = ask.name.clone();
                self.asks.retain(|a| a.id != ask.id);
                Ok(Some(self.add_grant(made, now)))
            }
            AskKind::Owner => {
                self.asks.remove(at);
                self.approvals.push(Approval {
                    machine: ask.machine,
                    call: ask.call,
                    until: now.saturating_add(APPROVAL_TTL),
                });
                Ok(None)
            }
        }
    }

    /// Takes the person's one-call approval of exactly this call, when there is a live one.
    pub fn take_approval(&mut self, machine: &str, call: &str, now: u64) -> bool {
        self.prune(now);
        let Some(at) = self
            .approvals
            .iter()
            .position(|a| a.machine == machine && a.call == call && !call.is_empty())
        else {
            return false;
        };
        self.approvals.remove(at);
        true
    }
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "machine_read_grant_tests.rs"]
mod tests;
