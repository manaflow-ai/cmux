//! Part of `Hub`; see `hub/mod.rs`. The guarded receive of a moved chat (`transfer_in.rs`):
//! `_acpmux/transfer_receive {manifest, guard: {control, roots}}`, for a chat from a daemon this
//! one does not take as its own user (Move to Cloud: a Mac's chat on a cloud machine, or a cloud
//! machine's chat coming back to the Mac). Still the local socket only; the caller builds the
//! guard itself and never takes it from the other side.
//!
//! - `control`: `peer` or `web`, the rules the chat's queued prompts run under here (`web`
//!   also gates them on folder trust, `server/trust_gate.rs`).
//! - `roots`: existing folders strictly under the home folder the chat may work in: not the home
//!   folder, not one in a hidden folder of it, and none holding `~/.claude`, `~/.codex` or
//!   acpmux's own home.
//!
//! The guard is stored with the receive (`guard.json`), so `transfer_write` and
//! `transfer_finish` are held to it whatever they are sent. A guarded receive takes only the
//! bundle's own files and at most `native::MAX_GUARDED_FILES` agent store files ([`bundle_path_kind`]),
//! never a terminal agent, and for `web` never a family the Web does not drive. A guarded finish
//! ([`Hub::guard_session`]) refuses, never downgrades, a `web` chat that would run without asking,
//! and the queue it brings runs under the guard's control ([`guarded_record`]).

use super::*;
use crate::config::HarnessKind;
use crate::from_peer::FROM_PEER;
use cmux_json::JsonSet as _;

/// Marker written beside `bundle/` inside a receive directory by local unix-socket
/// `_acpmux/transfer_receive` when an unguarded caller explicitly asserted `vmBoundary: true`.
/// Never read from `bundle/session.json`.
pub(super) const VM_BOUNDARY_MARKER: &str = "vm-boundary";

/// Whether a returning non-`cmux-harness` bundle replaces `existing` on the same base agent
/// (for example `antigravity-6` mapped onto `antigravity` on a dedicated VM and moved back).
impl Hub {
    /// Settles imported `mode_set_by_cmux` and permission policy using either the verified
    /// transfer guard or an explicit `caller_vm_boundary` flag verified by `transfer_finish`
    /// from its validated `receive_dir` (never sniffed from `bundle.parent()`, and always
    /// `false` for `Hub::import` / `Live::No`).
    pub(super) async fn settle_import(
        &self,
        meta: &mut SessionMeta,
        guarded: Option<&GuardedImport<'_>>,
        caller_vm_boundary: bool,
    ) {
        let takes = self.takes_vm_boundary().await;
        if guarded.is_none() && caller_vm_boundary && takes {
            meta.vm_boundary = true;
        }
        settle_imported_mode_and_policy(
            meta,
            guarded.map(|g| g.guard),
            guarded.is_none() && caller_vm_boundary,
            takes,
            cfg!(target_os = "macos"),
            self.approve_all_allowed(),
            self.off_latch().allows_full_access(),
        );
    }
}

/// Reads the out-of-band VM boundary marker from a validated `receive_dir` under
/// `transfers_dir()`, using `symlink_metadata` so symlinks are never followed.
pub(super) fn read_vm_boundary_marker(dir: &Path) -> bool {
    std::fs::symlink_metadata(dir.join(VM_BOUNDARY_MARKER)).is_ok_and(|m| m.is_file())
}

/// Selects the `Live` import variant for `transfer_finish`: `Live::MovedVm` only when the
/// receive is unguarded and its validated `receive_dir` carries a regular `vm-boundary` marker.
pub(super) fn live_move(
    credential: Option<crate::agent_credentials::AgentCredential>,
    unguarded: bool,
    receive_dir: &Path,
) -> super::transfer::Live {
    if unguarded && read_vm_boundary_marker(receive_dir) {
        super::transfer::Live::MovedVm(credential)
    } else {
        super::transfer::Live::Moved(credential)
    }
}

/// Whether `name` in `cfg` runs the same base agent as `agent` (or `ours`), canonicalizing
/// numbered Antigravity profiles (e.g. `antigravity-6 -> antigravity`).
pub(super) fn same_received_agent(
    cfg: &crate::config::Config,
    name: &str,
    ours: &str,
    agent: Option<&str>,
) -> bool {
    agent.or(Some(ours)).is_some_and(|a| {
        cfg.harnesses.get(name).is_some_and(|p| {
            crate::config::base_agent(name, p) == crate::config::canonical_antigravity_agent(a)
        })
    })
}

/// Records the out-of-band VM boundary marker beside `bundle/` for an unguarded local receive
/// when the caller explicitly passed `"vmBoundary": true`.
pub(super) fn store_receive_guard_or_marker(
    dir: &Path,
    guard: Option<&Guard>,
    params: &Value,
) -> std::io::Result<()> {
    if let Some(g) = guard {
        g.store(dir)?;
    } else if params.get("vmBoundary") == Some(&Value::Bool(true)) {
        crate::home_fs::write(dir.join(VM_BOUNDARY_MARKER), b"1")?;
    }
    Ok(())
}

pub(super) fn replaces_moved_session(
    cfg: &crate::config::Config,
    existing: &SessionMeta,
    incoming: &SessionMeta,
) -> bool {
    if incoming.harness == "cmux-harness" {
        return existing.harness == incoming.harness
            && existing.agent_session_id == incoming.agent_session_id;
    }
    if existing.harness == incoming.harness {
        return true;
    }
    let agent_of = |name: &str, fam: Option<&str>| {
        cfg.harnesses
            .get(name)
            .map(|p| crate::config::base_agent(name, p))
            .or_else(|| fam.map(|f| crate::config::canonical_antigravity_agent(f).to_owned()))
            .unwrap_or_else(|| crate::config::name_agent(name))
    };
    agent_of(&existing.harness, existing.family.as_deref())
        == agent_of(&incoming.harness, incoming.family.as_deref())
}

/// Whether an arriving transfer on this host may preserve cmux's full-access mode mark
/// (`mode_set_by_cmux`) and `approve-all` policy on a dedicated Linux VM boundary.
///
/// Never true on macOS, for `Control::Web` guards, for non-`vmBoundary` peers, when
/// `vmHost: false`, or while MDM / `sessions.allowFullAccess` disallows full access.
pub(super) fn preserves_vm_full_access(
    guarded: Option<&Guard>,
    caller_vm_boundary: bool,
    takes_vm_boundary: bool,
    macos: bool,
    approve_all_allowed: bool,
    allows_full_access: bool,
) -> bool {
    let (from_peer, asked_boundary) = match guarded {
        Some(g) => (g.control == Control::Peer && !g.owner, g.vm_boundary),
        None => (true, caller_vm_boundary),
    };
    super::vm_boundary_peer_approves(
        asked_boundary && takes_vm_boundary,
        macos,
        from_peer,
        approve_all_allowed,
    ) && allows_full_access
}

/// Settles `mode_set_by_cmux`, `mode_held.set_by_cmux`, and `permission_policy` on an imported
/// session (`transfer.rs`). On a dedicated Linux VM boundary where the caller asserted
/// `vmBoundary: true`, an incoming full-access mode (such as Antigravity's synthetic
/// `full-access`, Claude's `bypassPermissions`, or Codex's `agent-full-access`) keeps its
/// `mode_set_by_cmux` mark so cold-start mode replay does not downgrade `full-access` to its
/// wire stand-in (`accept-edits`) or prompt on tool calls, and an unset/vmHost-cleared policy
/// keeps `approve-all` (`policySource: vmHost`). Explicit narrow policies (`ask`, `deny-all`)
/// remain preserved. On macOS, Web guards, and non-`vmBoundary` peers, `mode_set_by_cmux` is
/// always cleared and `settle_imported_grant` always runs.
#[allow(clippy::too_many_arguments)]
pub(super) fn settle_imported_mode_and_policy(
    meta: &mut SessionMeta,
    guarded: Option<&Guard>,
    caller_vm_boundary: bool,
    takes_vm_boundary: bool,
    macos: bool,
    approve_all_allowed: bool,
    allows_full_access: bool,
) {
    let preserve = preserves_vm_full_access(
        guarded,
        caller_vm_boundary,
        takes_vm_boundary,
        macos,
        approve_all_allowed,
        allows_full_access,
    );
    // Capture incoming cmux full-access marks before `settle_imported_grant` wipes them on a
    // cleared vmHost/unattributed grant. Never promote from `None` and never enable full-access
    // by default on a plain or narrow-policy chat.
    let incoming_cmux_mode = meta.mode_set_by_cmux.clone();
    let incoming_cmux_full =
        incoming_cmux_mode.as_deref().is_some_and(super::start_mode::is_full_access);
    let incoming_held_full = meta
        .mode_held
        .as_ref()
        .is_some_and(|h| h.set_by_cmux && super::start_mode::is_full_access(&h.mode));
    // 1. Settle permission policy FIRST.
    let cleared = super::policy_source::settle_imported_grant(meta);
    if preserve
        && (cleared
            || (meta.permission_policy.is_none() && (incoming_cmux_full || incoming_held_full)))
    {
        meta.permission_policy = Some(PermissionPolicy::ApproveAll.to_string());
        meta.policy_source = Some(super::policy_source::VM_HOST.to_owned());
    }
    // 2. Preserve cmux's full-access mark ONLY when the final settled policy is `ApproveAll`
    //    AND `mode_set_by_cmux` was ALREADY set to the session's current full-access mode.
    let effective_approve_all =
        meta.permission_policy.as_deref().and_then(|p| p.parse::<PermissionPolicy>().ok())
            == Some(PermissionPolicy::ApproveAll);
    if preserve && effective_approve_all {
        let current = crate::web_modes::mode_of(meta);
        if incoming_cmux_full && incoming_cmux_mode == current {
            meta.mode_set_by_cmux = incoming_cmux_mode;
        } else {
            meta.mode_set_by_cmux = None;
        }
        if let Some(held) = meta.mode_held.as_mut() {
            held.set_by_cmux = held.set_by_cmux && super::start_mode::is_full_access(&held.mode);
        }
    } else {
        meta.mode_set_by_cmux = None;
        if let Some(held) = meta.mode_held.as_mut() {
            held.set_by_cmux = false;
        }
    }
}

/// The longest `from` (serialized) a guarded finish records.
const MAX_FROM: usize = 4 << 10;
const MAX_ROOTS: usize = 16;
const GUARD_FILE: &str = "guard.json";

fn guard_error(what: &str, message: impl std::fmt::Display) -> RpcError {
    RpcError::new(-32000, format!("transfer.{what}: {message}"))
}

/// A guarded import (`transfer.rs` `import_into`): the guard, and whether the chat's agent file
/// replaces its moved-away copy's.
#[derive(Clone, Copy)]
pub(super) struct GuardedImport<'a> {
    pub(super) guard: &'a Guard,
    pub(super) replace_native: bool,
}

/// A receive's guard.
pub(super) struct Guard {
    pub(super) control: Control,
    pub(super) roots: Vec<PathBuf>,
    /// A hub move between two daemons of the same person (`hub/transfer_pull.rs`: op `move` is
    /// granted only through `sameUser`): the chat lands as the origin it had on the source, so
    /// the person's own chat stays theirs and its local prompts are owner prompts. Never read
    /// from a request's `guard` (`parse` refuses the key), only set by the pull and kept in the
    /// receive's guard file.
    pub(super) owner: bool,
    /// `vmBoundary: true` in a `peer` guard: the local caller (cmux-tui's `agent-transfer-receive`
    /// on a Cloud host, after its owner gate took the move's `vm_kind: "owner"`) says this chat
    /// is the person's own on their own VM, as a chat started there is (`vm_boundary.rs`). The
    /// chat lands at the VM boundary while this machine takes it (`Hub::takes_vm_boundary`), so
    /// it runs as the Cloud chats started there do, not in the bwrap sandbox, which refuses the
    /// projected folder Move to Cloud mounts (`fuse.cmux`, a non-local filesystem).
    pub(super) vm_boundary: bool,
    /// The chat's file is another machine's word ([`FROM_PEER`], [`Guard::from_peer`]): the chat
    /// asks and waits for the person here (`mesh_target_only.rs` `settle_move`), as one from a
    /// target-only machine. Its only root is the folder the finish names.
    pub(super) from_peer: bool,
}

impl Guard {
    /// The guard `params` ask for: their `guard`, else a [`FROM_PEER`] one, else none.
    pub(super) async fn asked(params: &Value) -> Result<Option<Guard>, RpcError> {
        let from_peer = match params.get(FROM_PEER) {
            None | Some(Value::Bool(false)) => false,
            Some(Value::Bool(true)) => true,
            Some(other) => {
                return Err(guard_error("guard", format!("{FROM_PEER} is a boolean, not {other}")));
            }
        };
        match params.get("guard") {
            Some(_) if from_peer => {
                Err(guard_error("guard", format!("{FROM_PEER} makes its own guard")))
            }
            Some(guard) => Ok(Some(Guard::parse(guard).await?)),
            None if from_peer => Ok(Some(Guard::from_peer(
                params.get(super::vm_boundary::FIELD) == Some(&Value::Bool(true)),
            ))),
            None => Ok(None),
        }
    }

    /// The guard of a chat read from another machine. At a VM boundary (`vm_boundary`) it lands
    /// as Move to Cloud's does; elsewhere as a hub move's, whose origin the chat keeps.
    pub(super) fn from_peer(vm_boundary: bool) -> Guard {
        let owner = !vm_boundary;
        Guard { control: Control::Peer, roots: Vec::new(), owner, vm_boundary, from_peer: true }
    }

    /// A [`Guard::from_peer`]'s root is the folder the person's client named at the finish
    /// (`cwd`), never the one the chat's file names; any other guard keeps its own. Refused when
    /// it is not here, and where no root may be ([`checked_folder`]); it may be outside the home
    /// folder, as the person named it.
    pub(super) async fn root_at(&mut self, cwd: Option<&str>) -> Result<(), RpcError> {
        if !self.from_peer {
            return Ok(());
        }
        let missing = |what: &str| {
            guard_error("cwd", what).with_data(json!({"reason": "cwd_missing", "cwd": cwd}))
        };
        let Some(cwd) = cwd else {
            return Err(missing("a chat read from another machine lands only in a named folder"));
        };
        if !Path::new(cwd).is_absolute() {
            return Err(missing("the chat's folder is not here; pass cwd"));
        }
        let root = spelled(Path::new(cwd)).await.filter(|root| root.is_dir());
        let root = root.ok_or_else(|| missing("the chat's folder is not here; pass cwd"))?;
        let (home, stores) = home_and_stores().await?;
        if let Err(why) = checked_folder(&root, &home, &stores) {
            return Err(guard_error("cwd", format!("{cwd:?} {why}; pass another cwd"))
                .with_data(json!({"reason": "cwd_refused", "cwd": cwd})));
        }
        self.roots = vec![root];
        Ok(())
    }

    /// `_acpmux/transfer_receive`'s `guard`, checked: `{control, roots}` and, for `peer` only,
    /// `vmBoundary` (a boolean).
    pub(super) async fn parse(v: &Value) -> Result<Guard, RpcError> {
        let bad = |m: String| guard_error("guard", m);
        let obj = v.as_object().ok_or_else(|| bad("must be {control, roots}".into()))?;
        if let Some(k) =
            obj.keys().find(|k| !matches!(k.as_str(), "control" | "roots" | "vmBoundary"))
        {
            return Err(bad(format!("unknown key {k:?}")));
        }
        let control = match obj.get("control").and_then(Value::as_str) {
            Some("peer") => Control::Peer,
            Some("web") => Control::Web,
            other => {
                return Err(bad(format!("control must be \"peer\" or \"web\", not {other:?}")));
            }
        };
        let raw = obj
            .get("roots")
            .and_then(Value::as_array)
            .filter(|r| !r.is_empty() && r.len() <= MAX_ROOTS)
            .ok_or_else(|| bad(format!("roots must be 1 to {MAX_ROOTS} folders")))?;
        let (home, stores) = home_and_stores().await?;
        let mut roots = Vec::new();
        for r in raw {
            let s = r.as_str().ok_or_else(|| bad(format!("root {r} is not a path")))?;
            let root = checked_root(s, &home, &stores)
                .await
                .map_err(|why| bad(format!("root {s:?} {why}")))?;
            if !roots.contains(&root) {
                roots.push(root);
            }
        }
        let vm_boundary = match obj.get("vmBoundary") {
            None | Some(Value::Bool(false)) => false,
            Some(Value::Bool(true)) if control == Control::Peer => true,
            Some(Value::Bool(true)) => {
                return Err(bad("vmBoundary is only for a peer guard".into()));
            }
            Some(other) => return Err(bad(format!("vmBoundary must be a boolean, not {other}"))),
        };
        Ok(Guard { control, roots, owner: false, vm_boundary, from_peer: false })
    }

    /// The guard of a same-person hub move (`transfer_pull.rs` `hub_move_guard`), built from
    /// this daemon's own config, never a request: `web_roots` under [`Guard::parse`]'s checks,
    /// and with `home` the home folder itself, which `parse` refuses to any other caller. It
    /// keeps the chat's origin (`owner`). Stored with the receive like any guard, so the write
    /// and finish are held to the same roots; nothing outside the home folder is ever a root.
    pub(super) async fn hub_move(web_roots: &[String], home: bool) -> Result<Guard, RpcError> {
        let mut guard = if web_roots.is_empty() {
            Guard {
                control: Control::Peer,
                roots: Vec::new(),
                owner: true,
                vm_boundary: false,
                from_peer: false,
            }
        } else {
            let mut g = Guard::from_config_roots(web_roots).await?;
            g.owner = true;
            g
        };
        if home {
            let h = dirs::home_dir()
                .ok_or_else(|| guard_error("guard", "this daemon has no home folder"))?;
            let h = spelled(&h).await.unwrap_or(h);
            if !guard.roots.contains(&h) {
                guard.roots.push(h);
            }
        }
        if guard.roots.is_empty() {
            return Err(guard_error("guard", "a hub move needs a root"));
        }
        Ok(guard)
    }

    /// A hub move's guard (`transfer_pull.rs`, `transfer_hub_precopy.rs`), built from this
    /// daemon's own `webRoots`: each root that passes the same checks as `parse` is kept, and one
    /// that fails (a `/tmp` a probe wrote, a folder since deleted) is left out rather than
    /// refusing every move, so the guard only narrows. With no root left, the refusal names
    /// every left-out root and why.
    pub(super) async fn from_config_roots(raw: &[String]) -> Result<Guard, RpcError> {
        let (home, stores) = home_and_stores().await?;
        let mut roots = Vec::new();
        let mut skipped = Vec::new();
        for s in raw {
            match checked_root(s, &home, &stores).await {
                Ok(root) if !roots.contains(&root) && roots.len() < MAX_ROOTS => roots.push(root),
                Ok(_) => {}
                Err(why) => skipped.push(format!("root {s:?} {why}")),
            }
        }
        if roots.is_empty() {
            let why =
                if skipped.is_empty() { "no webRoots".to_string() } else { skipped.join("; ") };
            return Err(guard_error(
                "guard",
                format!("this machine has no usable webRoots: {why}"),
            ));
        }
        if !skipped.is_empty() {
            tracing::warn!("hub move guard left out webRoots: {}", skipped.join("; "));
        }
        Ok(Guard {
            control: Control::Peer,
            roots,
            owner: false,
            vm_boundary: false,
            from_peer: false,
        })
    }

    pub(super) fn to_value(&self) -> Value {
        let mut v = json!({"control": self.control.as_str(), "roots": self.roots});
        if self.owner {
            v["owner"] = json!(true);
        }
        if self.vm_boundary {
            v["vmBoundary"] = json!(true);
        }
        if self.from_peer {
            v[FROM_PEER] = json!(true);
        }
        v
    }

    pub(super) fn store(&self, dir: &Path) -> std::io::Result<()> {
        crate::home_fs::write(dir.join(GUARD_FILE), serde_json::to_vec(&self.to_value())?)
    }

    /// The guard a receive stored, or None for an unguarded receive.
    pub(super) fn stored(dir: &Path) -> Result<Option<Guard>, RpcError> {
        let raw = match std::fs::read(dir.join(GUARD_FILE)) {
            Ok(raw) => raw,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(None),
            Err(e) => return Err(guard_error("guard", e)),
        };
        let v: Value = serde_json::from_slice(&raw).map_err(|e| guard_error("guard", e))?;
        let control = match v["control"].as_str() {
            Some("peer") => Control::Peer,
            Some("web") => Control::Web,
            _ => return Err(guard_error("guard", "the stored guard is unreadable")),
        };
        let roots: Vec<PathBuf> = v["roots"]
            .as_array()
            .into_iter()
            .flatten()
            .filter_map(|r| r.as_str().map(PathBuf::from))
            .collect();
        let from_peer = control == Control::Peer && v[FROM_PEER] == true;
        if roots.is_empty() && !from_peer {
            return Err(guard_error("guard", "the stored guard has no roots"));
        }
        let owner = control == Control::Peer && v["owner"] == true;
        let vm_boundary = control == Control::Peer && v["vmBoundary"] == true;
        Ok(Some(Guard { control, roots, owner, vm_boundary, from_peer }))
    }

    /// Whether the folder `path`, which may not be there yet, would be under one of the roots:
    /// asked before it is made, so a refused move leaves no folder behind.
    pub(super) async fn would_hold(&self, path: &Path) -> bool {
        spelled_ahead(path).await.is_some_and(|p| self.roots.iter().any(|r| p.starts_with(r)))
    }

    /// The canonical form of `path` when it is a folder under one of the roots.
    pub(super) async fn folder(&self, path: &str) -> Option<PathBuf> {
        if !Path::new(path).is_absolute() {
            return None;
        }
        let canonical = spelled(Path::new(path)).await?;
        let inside = canonical.is_dir() && self.roots.iter().any(|r| canonical.starts_with(r));
        inside.then_some(canonical)
    }
}

/// `path` as it would be spelled once made: its nearest folder that is there, spelled, then the
/// parts not made yet. None when it has a part that is no plain name.
async fn spelled_ahead(path: &Path) -> Option<PathBuf> {
    let plain = |c| matches!(c, std::path::Component::RootDir | std::path::Component::Normal(_));
    if !path.is_absolute() || !path.components().all(plain) {
        return None;
    }
    for there in path.ancestors() {
        // A link to nothing counts as there: `mkdir` would follow it.
        if std::fs::symlink_metadata(there).is_ok() {
            let rest = path.strip_prefix(there).ok()?;
            let base = spelled(there).await?;
            return Some(if rest.as_os_str().is_empty() { base } else { base.join(rest) });
        }
    }
    None
}

/// This daemon's home folder and the agent stores no root may hold, as the filesystem spells them.
async fn home_and_stores() -> Result<(PathBuf, Vec<PathBuf>), RpcError> {
    let home = match dirs::home_dir() {
        Some(h) => {
            let spelling = spelled(&h).await;
            spelling.unwrap_or(h)
        }
        None => return Err(guard_error("guard", "this daemon has no home folder")),
    };
    let mut stores = Vec::new();
    for store in [home.join(".claude"), home.join(".codex"), crate::config::home()] {
        let spelling = spelled(&store).await;
        stores.push(spelling.unwrap_or(store));
    }
    Ok((home, stores))
}

/// `path` resolved and spelled as the filesystem stores it (`remote_guard.rs`).
async fn spelled(path: &Path) -> Option<PathBuf> {
    crate::server::remote_guard::fs_spelling(&path.to_string_lossy()).await
}

async fn checked_root(s: &str, home: &Path, stores: &[PathBuf]) -> Result<PathBuf, &'static str> {
    if !Path::new(s).is_absolute() {
        return Err("is not absolute");
    }
    let root = spelled(Path::new(s)).await.ok_or("does not exist")?;
    if !root.is_dir() {
        return Err("is not a folder");
    }
    if !root.starts_with(home) {
        return Err("is not under the home folder");
    }
    checked_folder(&root, home, stores)?;
    Ok(root)
}

/// Whether another machine's chat may work in `root` (spelled), wherever it is: not the home
/// folder, a hidden folder of it or `~/Library`, whose files other programs run or read their
/// settings from, nor a folder that holds an agent's store.
fn checked_folder(root: &Path, home: &Path, stores: &[PathBuf]) -> Result<(), &'static str> {
    if let Ok(rel) = root.strip_prefix(home) {
        let first = rel.components().next().ok_or("is the home folder")?;
        let first = first.as_os_str().to_string_lossy();
        if first.starts_with('.') {
            return Err("is in a hidden folder of the home folder");
        }
        if first == "Library" {
            return Err("is in the Library folder of the home folder");
        }
    }
    if stores.iter().any(|s| s.starts_with(root)) || home.starts_with(root) {
        return Err("holds the home folder, an agent's store or acpmux's home");
    }
    Ok(())
}

/// Whether a guarded move takes the bundle file `path`: `Some(true)` for an agent store file,
/// `Some(false)` for the bundle's own (`session.json`, `manifest.json`, `events/*.ndjson`).
pub(super) fn bundle_path_kind(path: &str) -> Option<bool> {
    let parts: Vec<String> = Path::new(path)
        .components()
        .map(|c| match c {
            std::path::Component::Normal(p) => p.to_string_lossy().into_owned(),
            _ => String::new(),
        })
        .collect();
    let parts: Vec<&str> = parts.iter().map(String::as_str).collect();
    let jsonl = |f: &str| f.len() > ".jsonl".len() && f.ends_with(".jsonl");
    match parts.as_slice() {
        ["session.json"] | ["manifest.json"] => Some(false),
        // Each surface's draft and queue labels: text the composer shows, re-checked on restore.
        [f] if *f == super::composers::BUNDLE_FILE => Some(false),
        // A chat's images, each named by the SHA-256 of its bytes; a restore keeps one only when
        // its bytes have that hash, so a bundle cannot replace another chat's image.
        [d, id] if *d == super::prompt_images::BUNDLE_DIR && super::prompt_images::valid_id(id) => {
            Some(false)
        }
        // A chat's uploads, under their upload id; a restore writes each only in the chat's own
        // uploads folder (`transfer_uploads.rs`).
        [d, upload, name]
            if *d == super::transfer::transfer_uploads::BUNDLE_DIR
                && super::transfer::transfer_uploads::valid_parts(upload, name) =>
        {
            Some(false)
        }
        ["events", f] if f.len() > ".ndjson".len() && f.ends_with(".ndjson") => Some(false),
        ["harness", "journal.ndjson"] | ["harness", "session.jsonl"] => Some(false),
        ["native", "claude-project", ".claude", "projects", dir, f]
            if !dir.is_empty() && jsonl(f) =>
        {
            Some(true)
        }
        // A Claude subagent's transcript, beside the session's: `<dir>/<sid>/subagents/<f>`.
        ["native", "claude-subagent", ".claude", "projects", dir, sid, "subagents", f]
            if !dir.is_empty() && !sid.is_empty() && jsonl(f) =>
        {
            Some(true)
        }
        ["native", "pi-session", ".pi", "agent", "sessions", dir, f]
            if !dir.is_empty() && jsonl(f) =>
        {
            Some(true)
        }
        ["native", "opencode-export", f] if f.len() > ".json".len() && f.ends_with(".json") => {
            Some(true)
        }
        ["native", label, rest @ ..] if crate::native::antigravity::is_bundle_path(label, rest) => {
            Some(true)
        }
        ["native", "codex-rollout", ".codex", "sessions", rest @ ..]
            if (1..=5).contains(&rest.len())
                && rest.iter().all(|p| !p.is_empty())
                && rest.last().is_some_and(|f| jsonl(f)) =>
        {
            Some(true)
        }
        _ => None,
    }
}

/// A plain agent session id: the only kind a guarded chat resumes or restores a file for.
pub(super) fn plain_agent_session(id: &str) -> bool {
    (8..=128).contains(&id.len())
        && id.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
}

/// A bundle record whose prompt runs later here (queued, edited, or started before the move)
/// runs under the guard's control; `web` also gates it on folder trust. No record keeps a
/// prompt's provenance: only this daemon's unix socket says an agent sent a prompt.
pub(super) fn guarded_record(rec: &mut EventRecord, control: Control) {
    if matches!(rec.kind.as_str(), "queued" | "queue_updated" | "user_message")
        && let Some(meta) = rec.msg.get_mut("_meta").and_then(Value::as_object_mut)
    {
        meta.remove("provenance");
    }
    if matches!(rec.kind.as_str(), "queued" | "queue_updated" | "turn_started")
        && rec.msg.is_object()
    {
        rec.msg.set("control", json!(control.as_str()));
        if control == Control::Web {
            rec.msg.set("trustGate", json!(true));
        }
    }
}

impl Hub {
    /// Refuses a moved chat that lands remote when its agent cannot start here under the remote
    /// start rule (a `webAskingModes` entry for its harness): it would land and refuse every
    /// prompt sent to it.
    async fn remote_startable(&self, harness: &str) -> Result<(), RpcError> {
        let startable = {
            let cfg = self.config.read().await;
            match cfg.harnesses.get(harness) {
                Some(profile) => crate::web_modes::remote_start_for_config(&cfg, harness, profile),
                None => Err(format!("agent {harness:?} is not configured here")),
            }
        };
        let Err(why) = startable else { return Ok(()) };
        let e = guard_error(
            "harness",
            format!(
                "agent {harness:?} cannot start here for a moved chat ({why}): this machine \
                 needs a `webAskingModes` entry for it"
            ),
        );
        Err(e.with_data(json!({"reason": "remote.mode_not_asking", "harness": harness})))
    }

    /// What a guarded receive takes, from its manifest: a configured agent that is not a
    /// terminal one (and for `web`, of a family the Web drives), and only bundle files.
    pub(super) async fn guarded_receive_check(
        &self,
        guard: &Guard,
        manifest: &Value,
        harness: &str,
    ) -> Result<(), RpcError> {
        let family = {
            let cfg = self.config.read().await;
            let profile = cfg.harnesses.get(harness).filter(|p| p.kind != HarnessKind::Terminal);
            let profile = profile.ok_or_else(|| {
                guard_error("harness", format!("agent {harness:?} does not run here as a chat"))
            })?;
            crate::config::derive_family(harness, profile)
        };
        if guard.control == Control::Web && self.web_modes().refused().contains(&family) {
            return Err(guard_error(
                "family",
                format!("a {family} chat is never driven from a remote connection"),
            ));
        }
        // A guarded chat lands as a remote one (`guard_session`), and its agent starts only
        // under the remote start rule (`spawn.rs`, `resolve::admit_remote_profile`) unless it
        // lands at a dedicated Linux VM boundary (`Guard::vm_boundary` on a `peer` guard while
        // `takes_vm_boundary()` holds). Refused here instead, before the source freezes it, so
        // the chat stays where its prompts run. A same-person hub move (`owner`) keeps the
        // source's origin instead; one that was remote there is checked at finish.
        let vm_boundary_peer = super::vm_boundary_peer_approves(
            guard.vm_boundary && self.takes_vm_boundary().await,
            cfg!(target_os = "macos"),
            guard.control == Control::Peer,
            self.approve_all_allowed(),
        ) && self.off_latch().allows_full_access();
        if !guard.owner && !vm_boundary_peer {
            self.remote_startable(harness).await?;
        }
        let (mut native, mut native_bytes) = (0usize, 0u64);
        for f in manifest["files"].as_array().into_iter().flatten() {
            let path = f["path"].as_str().unwrap_or("");
            match bundle_path_kind(path) {
                None => {
                    return Err(guard_error(
                        "path",
                        format!("{path:?} is not a file a guarded move takes"),
                    ));
                }
                Some(true) => {
                    native += 1;
                    native_bytes =
                        native_bytes.saturating_add(f["size"].as_u64().unwrap_or(u64::MAX));
                }
                Some(false) => {}
            }
        }
        if native > crate::native::MAX_GUARDED_FILES
            || native_bytes > crate::native::MAX_GUARDED_BYTES
        {
            return Err(guard_error(
                "native",
                format!("{native} agent store files, {native_bytes} bytes"),
            ));
        }
        Ok(())
    }

    /// Rewrites a guarded receive's `session.json` to the chat it may be here, before the import,
    /// or refuses it: its folder (`cwd`, else its own) under a root, spelled canonically; its
    /// family from this daemon's profile; no policy is `ask` (the person's own move keeps none: this
    /// daemon's default), and under `web` its policy,
    /// rules, mode and options asking; no preset, session env, store roots, argv or tags, and a remote origin (no
    /// preset args, no cmux MCP servers); a model only when the profile declares it; a Claude
    /// profile only when configured; and its agent store files exactly its session's. It keeps
    /// its agent session only with its file, which must not be here already unless it is the
    /// session of the chat's own moved-away copy (`replaceable`). Answers the chat and whether
    /// its file replaces that copy's.
    pub(super) async fn guard_session(
        &self,
        bundle: &Path,
        guard: &Guard,
        cwd: Option<&str>,
        from: &Value,
        replaceable: Option<&str>,
    ) -> Result<(SessionMeta, bool), RpcError> {
        if super::page_bytes::json_bytes(from) > MAX_FROM {
            return Err(guard_error("from", format!("from is over {MAX_FROM} bytes")));
        }
        let path = bundle.join("session.json");
        let raw = std::fs::read(&path)
            .map_err(|e| RpcError::invalid_params(format!("read session.json: {e}")))?;
        let mut meta: SessionMeta = serde_json::from_slice(&raw)
            .map_err(|e| RpcError::invalid_params(format!("parse session.json: {e}")))?;
        // Capture cmux's full-access mark before `settle_imported_grant` clears it on a vmHost
        // grant; only preserved below when the target Linux VM boundary approves full access.
        let incoming_cmux_mode = meta.mode_set_by_cmux.clone();
        let incoming_cmux_full =
            incoming_cmux_mode.as_deref().is_some_and(super::start_mode::is_full_access);
        let incoming_held_full = meta
            .mode_held
            .as_ref()
            .is_some_and(|h| h.set_by_cmux && super::start_mode::is_full_access(&h.mode));
        // An approve-all an older daemon or a vmHost machine gave asks here (`policy_source.rs`).
        let cleared_grant = super::policy_source::settle_imported_grant(&mut meta);
        let wanted = cwd.map_or_else(|| meta.cwd.to_string_lossy().into_owned(), str::to_owned);
        meta.cwd = guard.folder(&wanted).await.ok_or_else(|| {
            guard_error("cwd", format!("{wanted:?} is not a folder under the move's roots"))
        })?;
        if guard.from_peer {
            // Its root is this folder, kept as the client spelled it: the client reads it back.
            meta.cwd = PathBuf::from(&wanted);
        }
        {
            let cfg = self.config.read().await;
            let profile =
                cfg.harnesses.get(&meta.harness).filter(|p| p.kind != HarnessKind::Terminal);
            let profile = profile.ok_or_else(|| {
                guard_error(
                    "harness",
                    format!("agent {:?} does not run here as a chat", meta.harness),
                )
            })?;
            meta.family = Some(crate::config::derive_family(&meta.harness, profile));
            meta.model_request = meta
                .model_request
                .take()
                .filter(|m| profile.models.iter().any(|d| d.id() == m.as_str()));
            meta.claude_profile =
                meta.claude_profile.take().filter(|p| cfg.harnesses.contains_key(p));
        }
        // A chat that names no policy runs on its daemon's default. The person's own move
        // (`owner`) keeps that: it lands with none, so it runs here on this daemon's default, as a
        // chat they start here with none does. Pinning `ask` refused every start of a moved chat
        // whose harness cannot ask (`policy_unenforceable`: benchecho, chief), so it took its
        // prompts into the inbox and never answered (offload round-trip probe, 2026-11-28 10:54Z:
        // "inbox; threadId from:...", no turn in 90 s). Any other guarded receive asks.
        let vm_host_peer = super::vm_boundary_peer_approves(
            guard.vm_boundary && self.takes_vm_boundary().await,
            cfg!(target_os = "macos"),
            guard.control == Control::Peer,
            self.approve_all_allowed(),
        ) && self.off_latch().allows_full_access();
        if !guard.owner {
            if vm_host_peer
                && (cleared_grant
                    || (meta.permission_policy.is_none()
                        && (incoming_cmux_full || incoming_held_full)))
            {
                meta.permission_policy = Some(PermissionPolicy::ApproveAll.to_string());
                meta.policy_source = Some(super::policy_source::VM_HOST.to_owned());
                if incoming_cmux_full && incoming_cmux_mode == crate::web_modes::mode_of(&meta) {
                    meta.mode_set_by_cmux = incoming_cmux_mode;
                }
            } else {
                meta.permission_policy.get_or_insert_with(|| "ask".to_owned());
            }
        }
        // Under the Web's control everything must ask. A peer guard moves the person's chat
        // between their own machines, and a peer's prompts have no mode rule at dispatch, so it
        // keeps its policy, rules and mode (`hub/web_control.rs`).
        if guard.control == Control::Web {
            let policy = meta.permission_policy.as_deref().unwrap_or("ask");
            if !person::asking_policy_value(Some(&json!(policy))) {
                return Err(guard_error(
                    "policy",
                    format!("policy {policy} does not ask before it acts"),
                ));
            }
            if !person::rules_cannot_auto_approve(meta.permission_rules.as_ref()) {
                return Err(guard_error(
                    "policy",
                    "its permission rules could approve without asking",
                ));
            }
            self.web_guard_modes(&meta)?;
        }
        meta.preset = None;
        meta.chat_store = None;
        meta.session_env.clear();
        meta.workspace_id = None;
        meta.harness_roots.clear();
        meta.harness_argv.clear();
        meta.spawn_argv = None;
        meta.launch_digest = None;
        meta.tags.clear();
        // The folders beside its own: each one under the move's roots, as its `cwd` is; any
        // other is dropped (`additional_dirs.rs`), so a bundle never widens what it can see.
        let mut dirs = Vec::new();
        for d in std::mem::take(&mut meta.additional_directories) {
            if let Some(c) = guard.folder(&d.to_string_lossy()).await
                && !dirs.contains(&c)
            {
                dirs.push(c);
            }
        }
        meta.additional_directories = super::additional_dirs::without_cwd(dirs, &meta.cwd);
        if guard.from_peer
            || from["daemonId"].as_str().is_some_and(|key| self.mesh_target_only(key))
        {
            super::mesh_target_only::settle_move(&mut meta);
        } else if guard.control == Control::Web {
            // Brought back from another machine: it asks already (above), and waits too.
            super::mesh_target_only::hold_move(&mut meta);
        }
        // The person's own move keeps the chat's origin: one they started is still theirs here,
        // so its local prompts are owner prompts (the super-highway goal: a chat moves between
        // the same person's machines and keeps working). Any other guarded move lands remote.
        if guard.owner {
            // A hub move never lands at the boundary (`kept_vm_boundary`), whatever its bundle says.
            meta.vm_boundary = false;
            if meta.remote_origin {
                self.remote_startable(&meta.harness).await?;
            }
        } else {
            meta.remote_origin = true;
            // The person's own chat on their own VM (`Guard::vm_boundary`): at the boundary, as
            // a chat started there. A machine that does not take it now keeps the sandbox, and a
            // bundle's own `vmBoundary` never counts, only this guard's.
            meta.vm_boundary = guard.vm_boundary && self.takes_vm_boundary().await;
        }
        if let Some(sid) = meta.agent_session_id.as_deref()
            && !plain_agent_session(sid)
        {
            return Err(guard_error(
                "native",
                format!("agent session id {sid:?} is not a plain id"),
            ));
        }
        let plan =
            crate::native::guarded_plan(bundle, &meta).map_err(|e| guard_error("native", e))?;
        let agy_store = self.antigravity_target_store(&meta).await;
        let agy_plan = crate::native::antigravity::guarded_plan(bundle, &meta, &agy_store)
            .map_err(|e| guard_error("native", e))?;
        // The chat resumes only an agent session it brings: with no file of it, its agent starts
        // fresh (with its acpmux history), never on a session that happens to be here. That
        // history still names the old root, so it stays retired, not a worker.
        if plan.is_empty() && agy_plan.is_empty() && meta.harness != "cmux-harness" {
            meta.retire_agent_session_id();
        }
        // One that is here already is another chat's, or this chat's from before it moved away:
        // only the latter gives way.
        let home = dirs::home_dir().unwrap_or_default();
        let taken = plan.iter().any(|(_, rel)| std::fs::symlink_metadata(home.join(rel)).is_ok())
            || agy_plan.iter().any(|(_, dst, _)| std::fs::symlink_metadata(dst).is_ok());
        let own = replaceable.is_some() && replaceable == meta.agent_session_id.as_deref();
        if taken && !own {
            return Err(guard_error(
                "session",
                "the chat's agent session is here already and is not this chat's",
            ));
        }
        let written = serde_json::to_vec_pretty(&meta)
            .map_err(anyhow::Error::from)
            .and_then(|bytes| Ok(crate::home_fs::write(&path, bytes)?));
        written.map_err(|e| RpcError::internal(format!("transfer: {e}")))?;
        Ok((meta, taken))
    }

    /// A web-guarded chat's mode, and every option that is not a model, effort or speed choice
    /// (`FREE_CONFIG_IDS`, `CARRIED_CONFIG_IDS`), must be
    /// one this daemon's table lists as asking for its family, never of a family the Web does not
    /// drive. A chat of a family with asking modes must have a recorded mode: a Web prompt for a
    /// chat with none passes dispatch on its policy (`session_asks_now`), and its agent could
    /// start in a mode that does not ask.
    fn web_guard_modes(&self, meta: &SessionMeta) -> Result<(), RpcError> {
        let table = self.web_modes();
        let family = crate::web_modes::family_of(meta);
        let listed = |mode: &str| table.modes(&family).iter().any(|m| m == mode);
        let mode = crate::web_modes::mode_of(meta);
        let refused = table.refused().contains(&family);
        // Dispatch takes a Web prompt for a chat with no recorded mode on its policy alone
        // (`remote_floor.rs` `session_asks_now`), so a family with asking modes must name one.
        let unnamed = table.modes(&family).is_empty();
        if refused || mode.as_deref().map_or(!unnamed, |m| !listed(m)) {
            let shown = mode.as_deref().unwrap_or("(none)");
            return Err(guard_error(
                "mode",
                format!("mode {shown} does not ask before it acts for a {family} chat here"),
            ));
        }
        let options = meta.config_options.as_deref().and_then(Value::as_array);
        for o in options.into_iter().flatten() {
            let id = o.get("id").and_then(Value::as_str).unwrap_or("");
            let value = o.get("currentValue").and_then(Value::as_str);
            let asks = crate::web_modes::FREE_CONFIG_IDS.contains(&id)
                || crate::web_modes::CARRIED_CONFIG_IDS.contains(&id)
                || (id == "mode" && value.is_some_and(&listed));
            if !asks {
                return Err(guard_error(
                    "mode",
                    format!("option {id:?} = {value:?} is not known to ask before it acts"),
                ));
            }
        }
        Ok(())
    }
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "transfer_guard_durable_harness_tests.rs"]
mod durable_harness_tests;

#[cfg(all(test, acpmux_tests_hub))]
#[path = "transfer_guard_retired_root_tests.rs"]
mod retired_root_tests;

#[cfg(all(test, acpmux_tests_hub))]
#[path = "transfer_guard_config_root_tests.rs"]
mod config_root_tests;

#[cfg(all(test, acpmux_tests_hub))]
#[path = "transfer_guard_kept_choices_tests.rs"]
mod kept_choices_tests;

#[cfg(all(test, acpmux_tests_hub))]
#[path = "transfer_guard_policy_tests.rs"]
mod policy_tests;

#[cfg(all(test, acpmux_tests_hub))]
#[path = "transfer_guard_hub_move_tests.rs"]
mod hub_move_tests;

#[cfg(all(test, acpmux_tests_hub))]
#[path = "transfer_guard_vm_boundary_tests.rs"]
mod vm_boundary_tests;
