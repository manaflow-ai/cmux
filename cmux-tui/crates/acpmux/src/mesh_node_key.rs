//! The acpmux node identity used by the Labs WireGuard transport.
//!
//! The key is raw Curve25519 private-key bytes in `node.wg.key`. The file is
//! created below [`crate::config::home`] after the same owner-only checks as
//! every other acpmux state file. It is opened only through
//! `cmux_link::key_holder`: the transport reads the private half with the key
//! lock held ([`load_or_create_held`]); everyone else gets the public half.

use anyhow::{Context, Result, anyhow};
use base64::Engine;
use cmux_link::key_holder::{self, KeyFile, KeyHolder};
use std::io::{Read, Write};
use std::path::Path;
use x25519_dalek::{PublicKey, StaticSecret};
use zeroize::Zeroizing;

/// A node's WireGuard identity: its public half. The private half leaves this
/// module only through [`load_or_create_held`].
#[derive(Debug)]
pub struct NodeKeypair {
    pub public_key: [u8; 32],
}

impl NodeKeypair {
    pub(crate) fn of(private: &[u8; 32]) -> Self {
        Self { public_key: PublicKey::from(&StaticSecret::from(*private)).to_bytes() }
    }

    /// Standard padded RFC 4648 base64, the spelling used by WireGuard tools.
    pub fn public_key_base64(&self) -> String {
        base64::engine::general_purpose::STANDARD.encode(self.public_key)
    }

    /// Alias used by `acpmux host join` and the platform API contract.
    pub fn public_key_b64(&self) -> String {
        self.public_key_base64()
    }
}

/// Load this daemon's node key, creating it on first use.
pub fn load_or_create() -> Result<NodeKeypair> {
    load_or_create_at(&crate::config::home())
}

/// Load or create a node key in `state_dir` for its public half. This is public
/// for the host-join command and tests; callers should pass the acpmux state
/// directory, not a user-controlled key path.
pub fn load_or_create_at(state_dir: &Path) -> Result<NodeKeypair> {
    let private = load_or_create_with(state_dir, || {
        key_holder::open_for_public_key(KeyFile::Node, state_dir, read_key)
    })?;
    Ok(NodeKeypair::of(&private))
}

/// The node key in `state_dir` for a session, read only (never created): only with this
/// machine's WireGuard key lock (`holder`) held. The cmux link's Cloud tunnel reads the joined
/// machine's key with it, under the lock the link holds for its whole life.
pub fn read_held(state_dir: &Path, holder: &KeyHolder) -> Result<Zeroizing<[u8; 32]>> {
    holder.open(KeyFile::Node, state_dir, read_key)
}

/// The node key in `state_dir` for a session, created on first use: only
/// with this machine's WireGuard key lock (`holder`) held.
pub fn load_or_create_held(
    state_dir: &Path,
    holder: &KeyHolder,
) -> Result<(NodeKeypair, Zeroizing<[u8; 32]>)> {
    let private =
        load_or_create_with(state_dir, || holder.open(KeyFile::Node, state_dir, read_key))?;
    Ok((NodeKeypair::of(&private), private))
}

fn load_or_create_with(
    state_dir: &Path,
    read: impl Fn() -> Result<Zeroizing<[u8; 32]>>,
) -> Result<Zeroizing<[u8; 32]>> {
    crate::config::private_state_dir(state_dir)?;
    let path = KeyFile::Node.path_in(state_dir);
    match std::fs::symlink_metadata(&path) {
        Ok(_) => read(),
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
            let mut bytes = Zeroizing::new([0u8; 32]);
            getrandom::fill(&mut *bytes).map_err(|error| anyhow!("generate node key: {error}"))?;
            // A fully synced temporary file is hard-linked into place. Unlike
            // rename, hard-link refuses to replace a key another process won.
            create_key_if_absent(&path, &bytes)
                .with_context(|| format!("write node key in {}", state_dir.display()))?;
            read()
        }
        Err(error) => Err(error.into()),
    }
}

/// The node key in `state_dir` as a Noise static key, read only (never created), with no key
/// lock: the hub carrier's door where the cmux link holds the lock for its WireGuard session
/// (`key_holder::open_for_noise_static` says why that is one holder still), and a team host
/// offer's (`cloud_join/team_host.rs`).
pub(crate) fn read_noise_static(state_dir: &Path) -> Result<Zeroizing<[u8; 32]>> {
    key_holder::open_for_noise_static(KeyFile::Node, state_dir, read_key)
}

/// The public half of the node key now in `state_dir`, or None when there is none or it cannot
/// be read. Never creates one: the hub carrier's key check (`hub_carrier.rs`) uses it to see a
/// key [`replace_at`] replaced.
pub fn public_key_at(state_dir: &Path) -> Option<[u8; 32]> {
    let private = key_holder::open_for_public_key(KeyFile::Node, state_dir, read_key).ok()?;
    Some(NodeKeypair::of(&private).public_key)
}

/// The refusal of a node key change an adoption depends on ([`adoption_depends`]).
pub(crate) const ADOPTED: &str = "node_key.adopted";

/// Whether the cmux link in `link_dir` adopted the node key in `home` as its only key: an
/// adoption record names the adopted key's directory in `key_dir` (the link's
/// `key_adoption.rs`), either the current one (`key-adopted.json`) or one a sign-out or an
/// install switch archived with its install (`key-adopted.<install>.json`, restored when that
/// install comes back). The paired peers of that install know the link by that key alone, so
/// nothing deletes, replaces or rotates it then. A record naming another directory adopted
/// another home's key; one that cannot be read or names none, or a link directory that cannot
/// be listed, counts as this home's, so the key stays.
pub(crate) fn link_adopted(link_dir: Option<&Path>, home: &Path) -> bool {
    let Some(link_dir) = link_dir else { return false };
    let mut entries = match std::fs::read_dir(link_dir) {
        Ok(entries) => entries,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return false,
        Err(_) => return true,
    };
    let canonical = |path: &Path| std::fs::canonicalize(path).unwrap_or_else(|_| path.to_owned());
    let names_home = |record: &Path| {
        let key_dir = std::fs::read(record)
            .ok()
            .and_then(|text| serde_json::from_slice::<serde_json::Value>(&text).ok())
            .and_then(|record| record.get("key_dir")?.as_str().map(std::path::PathBuf::from));
        key_dir.is_none_or(|key_dir| canonical(&key_dir) == canonical(home))
    };
    entries.any(|entry| match entry {
        Ok(entry) => {
            entry
                .file_name()
                .to_str()
                .is_some_and(|name| name.starts_with("key-adopted.") && name.ends_with(".json"))
                && names_home(&entry.path())
        }
        Err(_) => true,
    })
}

/// Whether an adoption, current or archived, depends on the node key in `home`
/// ([`link_adopted`] in this machine's link state directory). The one check before anything
/// deletes, replaces or rotates that key: [`lock_to_remove`] (`machine leave`, [`replace_at`])
/// and [`adoption_depends_held`] (`machine.tunnel.rekey`, [`promote_pending_held`]) ask it under
/// the WireGuard key lock, which the link adopts under.
pub(crate) fn adoption_depends(home: &Path) -> bool {
    link_dirs_for(home).iter().any(|link_dir| link_adopted(Some(link_dir), home))
}

/// [`adoption_depends`], asked with the key lock (`_held`) held, so no adoption begins before
/// the change it allows is done.
pub(crate) fn adoption_depends_held(home: &Path, _held: &KeyHolder) -> bool {
    adoption_depends(home)
}

/// Refused [`ADOPTED`] when an adoption depends on the node key in `home`
/// ([`adoption_depends_held`]). Until the link rekeys its paired peers itself, a rotation
/// would leave every one of them dialing a key it no longer serves.
pub(crate) fn refuse_adopted_held(home: &Path, held: &KeyHolder) -> Result<()> {
    anyhow::ensure!(
        !adoption_depends_held(home, held),
        "{ADOPTED}: the cmux link serves this node key, and its paired peers know the link by it \
         alone; it is not replaced or rotated"
    );
    Ok(())
}

/// Every cmux link state directory that may depend on the node key in `home`: each one the
/// app ever recorded there ([`record_link_home`], never forgotten: a link that adopted keeps
/// depending on the key after another link directory is set up on the same home), and the one
/// by this process's environment (a test's is beside its home).
pub(crate) fn link_dirs_for(home: &Path) -> Vec<std::path::PathBuf> {
    let mut dirs = recorded_link_dirs(home);
    let by_env = if cfg!(test) {
        Some(home.join("link"))
    } else {
        crate::wireguard_config::env_link_state_dir()
    };
    dirs.extend(by_env.filter(|dir| !dirs.contains(dir)));
    dirs
}

/// In a cmux link's state directory: the acpmux home whose node key the link adopts, resolved
/// in the app's own process (`cmux link init|ensure|install-agent`). `cmux link serve`, which
/// launchd starts with none of the app's environment, trusts only this record; it never
/// re-derives the home from its own environment.
pub const LINK_ACPMUX_HOME: &str = "acpmux-home.json";

/// In an acpmux home: every cmux link state directory recorded for it, oldest first (the other
/// half of [`LINK_ACPMUX_HOME`]). A set, only ever added to: each may have adopted the node key.
pub const HOME_LINK_DIR: &str = "cmux-link.json";

/// In a cmux link's state directory, once the link found the acpmux home it adopts from copied
/// from another machine ([`home_copied`]): the link's identity there (its key, its pairings, its
/// adoption record) is that machine's, and the link never serves it again, a new join included.
/// Only moving the state directory aside (and pairing again) ends it.
pub const LINK_COPIED: &str = "copied-from-another-machine.json";

#[derive(serde::Serialize, serde::Deserialize)]
struct HomeRecord {
    acpmux_home: std::path::PathBuf,
}

#[derive(Default, serde::Serialize, serde::Deserialize)]
struct LinkDirRecord {
    #[serde(default)]
    link_dirs: Vec<std::path::PathBuf>,
    /// The single entry an earlier build of this change wrote.
    #[serde(default, skip_serializing)]
    link_dir: Option<std::path::PathBuf>,
}

/// Record that the cmux link in `link_dir` adopts the node key of acpmux home `home`, resolved
/// by the caller in the app's own process: [`LINK_ACPMUX_HOME`] in the link's state directory
/// and [`HOME_LINK_DIR`] in the home. `None` (the link has no acpmux home: another state
/// directory, a test) removes the link's record, so a stale home is never trusted.
///
/// The home's half first: it is what acpmux reads to find the link (and a refusal the link
/// keeps there, [`link_refusals`]). A start cut short between the two leaves a link acpmux
/// knows of and that `serve` does not trust yet, never one that serves a home that cannot see
/// it.
pub fn record_link_home(link_dir: &Path, home: Option<&Path>) -> Result<()> {
    let record = link_dir.join(LINK_ACPMUX_HOME);
    let Some(home) = home else {
        return match crate::home_fs::remove_file(&record) {
            Err(error) if error.kind() != std::io::ErrorKind::NotFound => {
                Err(error).context("remove the link's acpmux home record")
            }
            _ => Ok(()),
        };
    };
    remember_link_dir(home, link_dir)?;
    #[cfg(test)]
    hooks::run();
    if recorded_home(link_dir).as_deref() != Some(home) {
        let bytes = serde_json::to_vec(&HomeRecord { acpmux_home: home.to_owned() })?;
        write_record(&record, &bytes)?;
    }
    Ok(())
}

/// A test hook in [`record_link_home`], between its two writes (a start cut short there).
#[cfg(test)]
pub(crate) mod hooks {
    use std::cell::RefCell;

    thread_local! {
        pub(crate) static BETWEEN_WRITES: RefCell<Option<Box<dyn FnOnce()>>> =
            const { RefCell::new(None) };
    }

    pub(crate) fn run() {
        if let Some(hook) = BETWEEN_WRITES.with(|hook| hook.borrow_mut().take()) {
            hook();
        }
    }
}

/// Adds `link_dir` to the cmux link state directories recorded in acpmux home `home`
/// ([`HOME_LINK_DIR`]), under a lock of its own: two links set up at once both stay.
pub fn remember_link_dir(home: &Path, link_dir: &Path) -> Result<()> {
    let mut dirs = recorded_link_dirs(home);
    if !dirs.iter().any(|dir| dir == link_dir) {
        crate::config::private_state_dir(home)?;
        // Read and written under a lock of its own: two links set up at once both stay.
        let lock = crate::config::private_state_rw(&home.join("cmux-link.lock"))?;
        lock.lock().context("lock the home's link record")?;
        dirs = recorded_link_dirs(home);
        let written = if dirs.iter().any(|dir| dir == link_dir) {
            Ok(())
        } else {
            dirs.push(link_dir.to_owned());
            serde_json::to_vec(&LinkDirRecord { link_dirs: dirs, link_dir: None })
                .map_err(anyhow::Error::from)
                .and_then(|bytes| write_record(&home.join(HOME_LINK_DIR), &bytes))
        };
        let _ = lock.unlock();
        written?;
    }
    Ok(())
}

/// The acpmux home the app recorded for the link in `link_dir` ([`record_link_home`]).
pub fn recorded_home(link_dir: &Path) -> Option<std::path::PathBuf> {
    let text = std::fs::read(link_dir.join(LINK_ACPMUX_HOME)).ok()?;
    serde_json::from_slice::<HomeRecord>(&text).ok().map(|record| record.acpmux_home)
}

/// Every link state directory the app recorded in acpmux home `home` ([`record_link_home`]),
/// oldest first.
pub(crate) fn recorded_link_dirs(home: &Path) -> Vec<std::path::PathBuf> {
    let Some(record) = std::fs::read(home.join(HOME_LINK_DIR))
        .ok()
        .and_then(|text| serde_json::from_slice::<LinkDirRecord>(&text).ok())
    else {
        return Vec::new();
    };
    let mut dirs = record.link_dirs;
    dirs.extend(record.link_dir.filter(|dir| !dirs.contains(dir)));
    dirs
}

/// The link state directory recorded in `home` that serves (or will serve) its node key: one
/// that adopted it first, else the last one whose own record still names `home`, else the one
/// recorded last.
///
/// The record only grows, so a link dir recorded later and since deleted (a test's temporary
/// link) must not hide the app's own: while it did, a hub carrier started during a sign-out
/// read "no link serves", kept the key lease, and the link's tunnel never started.
pub(crate) fn recorded_link_dir(home: &Path) -> Option<std::path::PathBuf> {
    let dirs = recorded_link_dirs(home);
    let adopted = dirs.iter().find(|dir| {
        std::fs::read(dir.join("key-adopted.json"))
            .ok()
            .and_then(|text| serde_json::from_slice::<serde_json::Value>(&text).ok())
            .and_then(|record| record.get("key_dir")?.as_str().map(std::path::PathBuf::from))
            .is_some_and(|key_dir| same_path(&key_dir, home))
    });
    let live = || {
        dirs.iter()
            .rev()
            .find(|dir| recorded_home(dir).is_some_and(|recorded| same_path(&recorded, home)))
    };
    adopted.or_else(live).or(dirs.last()).cloned()
}

fn same_path(a: &Path, b: &Path) -> bool {
    let canonical = |path: &Path| std::fs::canonicalize(path).unwrap_or_else(|_| path.to_owned());
    canonical(a) == canonical(b)
}

/// Whether the node key in acpmux home `home` is another machine's: by acpmux's own clone
/// check, asked live (`cloud_join::node_key_copied_at`: a record copied and not settled on
/// this box, a copy of a copy included), or a key recorded as copied ([`serves_copied_key`]).
/// A copy it finds is recorded ([`record_copied_key`]) before it answers. A home settled on
/// this box (its own fresh key) is not.
pub fn home_copied(home: &Path) -> bool {
    crate::machine_record::node_key_copied_at(home)
}

/// Whether a node key rotation is pending in `home` (`machine.tunnel.rekey` wrote its
/// candidate, the platform's answer not settled): the cmux link never adopts the node key
/// while one is, since the platform may already hold the candidate. Asked under the key lock,
/// which every rekey takes, so none begins before the adoption commits.
pub fn rekey_pending(home: &Path) -> bool {
    std::fs::symlink_metadata(KeyFile::NodePending.path_in(home)).is_ok()
}

/// In an acpmux home: the public halves of every node key found copied from another machine
/// ([`record_copied_key`]), a copy of a copy included. Never removed; a key stays named after
/// it is replaced.
pub const COPIED_KEY: &str = "node-key-copied.json";

#[derive(Default, serde::Serialize, serde::Deserialize)]
struct CopiedKey {
    /// Standard base64, one per copy found.
    #[serde(default)]
    public_keys: std::collections::BTreeSet<String>,
}

/// Record, synced, that the node key now in `home` was copied from another machine
/// ([`record_copied_public_key`] of the key read now). Only for a caller that holds what keeps
/// the key in place (the join lock, under which acpmux replaces it) or that read its evidence
/// after this key: any other passes the key it read before its evidence.
pub fn record_copied_key(home: &Path) -> Result<()> {
    let Some(key) = public_key_at(home) else { return Ok(()) };
    record_copied_public_key(home, &key)
}

/// Record, synced, that the node key `key` (its public half) in `home` was copied from another
/// machine, before anything removes the evidence (a leave deletes the machine record) or keeps
/// the key (the link adopted it). Always the key the evidence is about, read before it: never
/// the key in place when this runs, which a `host join` or a settled start may have replaced
/// with this box's own meanwhile. It adds the key to the ones already named, under a lock of
/// its own: a home copied, settled with a fresh key, and copied again names both, so a stale
/// entry never lets a later copy through. A record that cannot be read is replaced by one
/// naming this key (the keys it named are no longer in use: each was replaced when it was
/// found).
pub fn record_copied_public_key(home: &Path, key: &[u8; 32]) -> Result<()> {
    let key = base64::engine::general_purpose::STANDARD.encode(key);
    crate::config::private_state_dir(home)?;
    let lock = crate::config::private_state_rw(&home.join("node-key-copied.lock"))?;
    lock.lock().context("lock the copied node key record")?;
    let path = home.join(COPIED_KEY);
    let mut record = std::fs::read(&path)
        .ok()
        .and_then(|text| serde_json::from_slice::<CopiedKey>(&text).ok())
        .unwrap_or_default();
    let written = if record.public_keys.insert(key) {
        write_record(&path, &serde_json::to_vec(&record)?)
    } else {
        Ok(())
    };
    let _ = lock.unlock();
    written
}

/// Whether the node key now in `home` is one recorded as copied from another machine
/// ([`record_copied_key`]): nobody serves it here, not the WireGuard transport, the hub
/// carrier nor the cmux link. A record that cannot be read counts as naming it (fail closed).
pub fn serves_copied_key(home: &Path) -> bool {
    public_key_at(home).is_some_and(|now| named_copied(home, &now))
}

/// Whether `key` is one recorded as copied in `home` ([`record_copied_key`]), or one a cmux
/// link refusing this home names ([`refused_by_a_link`]); a record that cannot be read names
/// every key (fail closed).
fn named_copied(home: &Path, key: &[u8; 32]) -> bool {
    let path = home.join(COPIED_KEY);
    let recorded = match std::fs::read(&path) {
        Ok(text) => serde_json::from_slice::<CopiedKey>(&text).map_or(true, |record| {
            record.public_keys.contains(&base64::engine::general_purpose::STANDARD.encode(key))
        }),
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => false,
        Err(_) => true,
    };
    recorded || refused_by_a_link(home, key)
}

/// In a cmux link's state directory: the node key the link adopted (`{"public_key": ...}`,
/// standard base64), written before its adoption is committed. It travels with the state
/// directory, so a copy of the link names exactly the key that came with it.
pub const LINK_ADOPTED_KEY: &str = "adopted-node-key.json";

/// The node key the link in `link_dir` names as the one it adopted ([`LINK_ADOPTED_KEY`]).
pub fn link_adopted_key(link_dir: &Path) -> Option<[u8; 32]> {
    key_field(&std::fs::read(link_dir.join(LINK_ADOPTED_KEY)).ok()?)
}

fn key_field(text: &[u8]) -> Option<[u8; 32]> {
    let record = serde_json::from_slice::<serde_json::Value>(text).ok()?;
    let key = base64::engine::general_purpose::STANDARD
        .decode(record.get("public_key")?.as_str()?)
        .ok()?;
    key.try_into().ok()
}

/// The node keys every cmux link of `home` that refuses it ([`LINK_COPIED`]) names: the key
/// the refusal records, else the key the link adopted ([`LINK_ADOPTED_KEY`]), else `None` (a
/// refusal that names no key). A refusal that cannot be read refuses this home (fail closed).
///
/// The refusal is evidence of its own, read by acpmux as well as the link: a link that wrote
/// it and stopped before the copied key was recorded in the home ([`record_copied_key`]) still
/// keeps acpmux off that key, and acpmux's start finishes the recording
/// ([`finish_link_refusals`]).
fn link_refusals(home: &Path) -> Vec<Option<[u8; 32]>> {
    link_dirs_for(home)
        .into_iter()
        .filter_map(|dir| {
            let text = match std::fs::read(dir.join(LINK_COPIED)) {
                Ok(text) => text,
                Err(error) if error.kind() == std::io::ErrorKind::NotFound => return None,
                Err(_) => return Some(None),
            };
            let record = serde_json::from_slice::<serde_json::Value>(&text).ok();
            let named = record.as_ref().and_then(|record| {
                record.get("acpmux_home")?.as_str().map(std::path::PathBuf::from)
            });
            if named.is_some_and(|named| !same_path(&named, home)) {
                return None;
            }
            Some(key_field(&text).or_else(|| link_adopted_key(&dir)))
        })
        .collect()
}

/// Whether a cmux link refusing `home` names `key` as the copied one ([`link_refusals`]). A
/// refusal that names no key names the key in place unless it is provably this box's own
/// (`cloud_join::record_own_here`): when unsure, the key counts as copied.
fn refused_by_a_link(home: &Path, key: &[u8; 32]) -> bool {
    link_refusals(home).into_iter().any(|named| match named {
        Some(named) => named == *key,
        None => !crate::machine_record::record_own_here(home),
    })
}

/// Records in `home` ([`record_copied_public_key`]) every key a refusing link names
/// ([`link_refusals`]): what acpmux's start does, under the join lock, before it replaces a
/// copied key. A refusal written by a link that stopped before it recorded the key is finished
/// here.
pub fn finish_link_refusals(home: &Path) -> Result<()> {
    for named in link_refusals(home) {
        match named {
            Some(key) => record_copied_public_key(home, &key)?,
            None if !crate::machine_record::record_own_here(home) => record_copied_key(home)?,
            None => {}
        }
    }
    Ok(())
}

/// Whether the node key in `home` is provably this box's own: the home's machine record is
/// live and joined (or settled) on this box, and the key is not one recorded as copied. What
/// the cmux link asks before it records a key as copied with no key named by its own
/// evidence: a key acpmux settled and joined again here is never marked.
pub fn node_key_own_here(home: &Path) -> bool {
    crate::machine_record::node_key_own_at(home)
}

/// This box's stamp: the fingerprint acpmux's clone check compares (`cloud_join`
/// `host_fingerprint`), or none when the OS names no machine.
pub fn box_stamp() -> Option<String> {
    crate::host_fingerprint::current()
}

/// Whether `stamp`, recorded on the box that wrote it, is this box, by acpmux's clone check
/// (`host_fingerprint::same_box`, with `home`'s copy markers). A box with no fingerprint now
/// compares nothing, as acpmux does.
pub fn stamped_here(home: &Path, stamp: &str) -> bool {
    box_stamp().is_none_or(|here| crate::host_fingerprint::same_box(home, stamp, &here))
}

/// Whether the cmux link in `link_dir` serves the node key in `home` (or will, at its next
/// start), so acpmux's own WireGuard transport stays off for it: the link is set up (its
/// `config.json`), is no server-enrolled link, adopted this home's key (`key-adopted.json`
/// names it) or the app recorded this home for it ([`LINK_ACPMUX_HOME`]), and the link does not
/// refuse to serve it because the home or the link was copied from another machine
/// ([`LINK_COPIED`], [`home_copied`]). Any other link keeps a key of its own, or none, and the
/// transport runs.
pub fn link_serves_node_key(link_dir: Option<&Path>, home: &Path) -> bool {
    let Some(link_dir) = link_dir else { return false };
    let canonical = |path: &Path| std::fs::canonicalize(path).unwrap_or_else(|_| path.to_owned());
    let config = std::fs::read(link_dir.join("config.json"))
        .ok()
        .and_then(|text| serde_json::from_slice::<serde_json::Value>(&text).ok());
    let Some(config) = config else { return false };
    if config.get("server_identity").is_some_and(|identity| !identity.is_null()) {
        return false;
    }
    let adopted_here = std::fs::read(link_dir.join("key-adopted.json"))
        .ok()
        .and_then(|text| serde_json::from_slice::<serde_json::Value>(&text).ok())
        .and_then(|record| record.get("key_dir")?.as_str().map(std::path::PathBuf::from))
        .is_some_and(|key_dir| canonical(&key_dir) == canonical(home));
    let recorded_here =
        recorded_home(link_dir).is_some_and(|recorded| canonical(&recorded) == canonical(home));
    // Not adopted yet while a rekey is pending: the link puts the adoption off, and the
    // transport may take the lock and finish the rekey.
    (adopted_here || (recorded_here && !rekey_pending(home)))
        && !link_dir.join(LINK_COPIED).exists()
        && !home_copied(home)
}

/// `bytes` at `path`, owner-only: a synced temporary file renamed into place.
fn write_record(path: &Path, bytes: &[u8]) -> Result<()> {
    let temporary = write_temporary(path, bytes)?;
    let renamed = crate::home_fs::rename(&temporary, path);
    if renamed.is_err() {
        let _ = crate::home_fs::remove_file(&temporary);
    }
    renamed.with_context(|| format!("write {}", path.display()))?;
    sync_parent(path)
}

/// Who may delete or replace the node key in `home` ([`lock_to_remove`]).
pub(crate) enum RemoveLock {
    /// The WireGuard key lock, held: the key may go while it is.
    Free(KeyHolder),
    /// An adoption, current or archived, depends on the key ([`adoption_depends`]): it stays.
    Adopted,
    /// Another process holds the key lock (a running link or WireGuard transport): it stays.
    Held,
}

/// The WireGuard key lock in `home` for deleting or replacing its node key, or why the key
/// stays. The adoption is checked under the lock, which the link adopts under.
pub(crate) fn lock_to_remove(home: &Path) -> Result<RemoveLock> {
    let holder = match KeyHolder::acquire(home) {
        Ok(holder) => holder,
        Err(key_holder::KeyHolderError::KeyHeld { .. }) => return Ok(RemoveLock::Held),
        Err(key_holder::KeyHolderError::Io(e)) => {
            return Err(anyhow::Error::from(e).context("take the WireGuard key lock"));
        }
    };
    if adoption_depends(home) {
        return Ok(RemoveLock::Adopted);
    }
    Ok(RemoveLock::Free(holder))
}

/// A fresh node key in `state_dir`, in place of the one there: what a box whose home was copied
/// from another gets, so the two never answer with one WireGuard identity. Only the public half
/// of the new key is returned; the old key's bytes are not read. Refused, with the key left as it
/// is, when the cmux link adopted it or another process holds it ([`lock_to_remove`]).
pub fn replace_at(state_dir: &Path) -> Result<NodeKeypair> {
    replace_at_if(state_dir, |_| true)?
        .ok_or_else(|| anyhow::anyhow!("the node key was not replaced"))
}

/// [`replace_at`], a compare-and-replace: only while the node key in `state_dir` is one
/// `replaceable` accepts, asked again under the WireGuard key lock the replacement holds. A key
/// put in place after the caller's own check (a `host join`'s, registered with the platform)
/// is never deleted. `None` when the key stays. With no key there, `replaceable` is not asked
/// and a first key is made.
pub fn replace_at_if(
    state_dir: &Path,
    replaceable: impl Fn(&[u8; 32]) -> bool,
) -> Result<Option<NodeKeypair>> {
    let asked = || public_key_at(state_dir).is_none_or(|now| replaceable(&now));
    // Nothing to do asks for no lock: a key a running link or transport holds stays unasked.
    if !asked() {
        return Ok(None);
    }
    crate::config::private_state_dir(state_dir)?;
    // Held until the new key is in place.
    let _lock = match lock_to_remove(state_dir)? {
        RemoveLock::Free(holder) => holder,
        RemoveLock::Adopted if !asked() => return Ok(None),
        RemoveLock::Adopted => anyhow::bail!(
            "{ADOPTED}: the cmux link serves this node key, and its paired peers know the \
             link by it alone; it is not replaced"
        ),
        RemoveLock::Held => anyhow::bail!(
            "node_key.held: another process holds this machine's WireGuard key; the node key is \
             not replaced while it does"
        ),
    };
    if !asked() {
        return Ok(None);
    }
    let path = KeyFile::Node.path_in(state_dir);
    match std::fs::symlink_metadata(&path) {
        Ok(meta) => {
            anyhow::ensure!(meta.file_type().is_file(), "node key is not a regular file");
            crate::home_fs::remove_file(&path).context("remove the copied node key")?;
        }
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
        Err(error) => return Err(error.into()),
    }
    load_or_create_at(state_dir).map(Some)
}

/// The node key in `home` replaced while it is one recorded as copied from another machine
/// ([`serves_copied_key`]), asked under the key lock ([`replace_at_if`]): what acpmux's start
/// and a `host join` do, under the join lock, before either uses the key. `None` when the key
/// is not a copied one (or there is none) and stays.
pub fn replace_copied_at(home: &Path) -> Result<Option<NodeKeypair>> {
    if public_key_at(home).is_none() {
        return Ok(None);
    }
    replace_at_if(home, |now| named_copied(home, now))
}

/// `private` as the pending node key ([`KeyFile::NodePending`]): owner-only, fully synced and
/// renamed into place, so a crash leaves the old pending key or this one, never part of one.
pub(crate) fn write_pending_held(
    state_dir: &Path,
    holder: &KeyHolder,
    private: &[u8; 32],
) -> Result<()> {
    crate::config::private_state_dir(state_dir)?;
    holder.open(KeyFile::NodePending, state_dir, |path| -> Result<()> {
        let temporary = write_temporary(path, private)?;
        let renamed = std::fs::rename(&temporary, path);
        if renamed.is_err() {
            let _ = std::fs::remove_file(&temporary);
        }
        renamed.context("write the pending node key")?;
        sync_parent(path)
    })
}

/// The pending node key, or `None` when no rekey left one.
pub(crate) fn read_pending_held(
    state_dir: &Path,
    holder: &KeyHolder,
) -> Result<Option<Zeroizing<[u8; 32]>>> {
    holder.open(KeyFile::NodePending, state_dir, |path| {
        if std::fs::symlink_metadata(path).is_err() {
            return Ok(None);
        }
        read_key(path).map(Some)
    })
}

/// The pending node key becomes the node key in one rename; refused, with both left as they
/// are, while an adoption depends on the node key ([`refuse_adopted_held`]).
pub(crate) fn promote_pending_held(state_dir: &Path, holder: &KeyHolder) -> Result<()> {
    refuse_adopted_held(state_dir, holder)?;
    let pending = KeyFile::NodePending.path_in(state_dir);
    holder.open(KeyFile::Node, state_dir, |path| -> Result<()> {
        crate::home_fs::rename(&pending, path).context("put the pending node key in place")?;
        sync_parent(path)
    })
}

/// No pending node key any more (none is fine).
pub(crate) fn drop_pending_held(state_dir: &Path, holder: &KeyHolder) -> Result<()> {
    holder.open(KeyFile::NodePending, state_dir, |path| -> Result<()> {
        match std::fs::remove_file(path) {
            Err(error) if error.kind() != std::io::ErrorKind::NotFound => {
                Err(error).context("remove the pending node key")
            }
            _ => sync_parent(path),
        }
    })
}

fn read_key(path: &Path) -> Result<Zeroizing<[u8; 32]>> {
    let mut file = crate::config::private_state_file(path)?;
    let mut key = Zeroizing::new([0u8; 32]);
    if let Err(error) = file.read_exact(&mut *key) {
        if error.kind() == std::io::ErrorKind::UnexpectedEof {
            return Err(anyhow!("node key has invalid length"));
        }
        return Err(error).context("read node key");
    }
    let mut trailing = Zeroizing::new([0u8; 1]);
    if file.read(&mut *trailing).context("read node key")? != 0 {
        return Err(anyhow!("node key has invalid length"));
    }
    Ok(key)
}

fn create_key_if_absent(path: &Path, bytes: &[u8; 32]) -> Result<()> {
    let temporary = write_temporary(path, bytes)?;
    // Only remove a temporary file after this invocation created it.
    let result: Result<()> = (|| {
        match crate::home_fs::hard_link(&temporary, path) {
            Ok(()) => {}
            Err(error) if error.kind() == std::io::ErrorKind::AlreadyExists => {}
            Err(error) => return Err(error.into()),
        }
        sync_parent(path)
    })();
    let _ = crate::home_fs::remove_file(&temporary);
    result
}

/// `bytes` in a new owner-only file next to `path`, fully synced.
fn write_temporary(path: &Path, bytes: &[u8]) -> Result<std::path::PathBuf> {
    let temporary = path.with_extension(format!("wg-key-{}", uuid::Uuid::new_v4()));
    #[cfg(unix)]
    let mut file = {
        crate::home_fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .custom_flags(libc::O_NOFOLLOW)
            .open(&temporary)?
    };
    #[cfg(windows)]
    let mut file = crate::owner_only::create_new(&temporary)?;
    let written: Result<()> = (|| {
        file.write_all(bytes)?;
        file.sync_all()?;
        Ok(())
    })();
    drop(file);
    if let Err(error) = written {
        let _ = crate::home_fs::remove_file(&temporary);
        return Err(error);
    }
    Ok(temporary)
}

fn sync_parent(path: &Path) -> Result<()> {
    #[cfg(unix)]
    {
        let parent = path.parent().ok_or_else(|| anyhow!("node key has no state directory"))?;
        std::fs::File::open(parent)?.sync_all()?;
    }
    #[cfg(not(unix))]
    let _ = path;
    Ok(())
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "mesh_node_key_tests.rs"]
mod tests;
