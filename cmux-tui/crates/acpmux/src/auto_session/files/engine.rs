//! One sync round: the laptop's folder, the machine's and the tree both last agreed on.

use std::collections::{BTreeMap, HashMap};
use std::path::{Path, PathBuf};

use anyhow::{Result, bail};
use cmux_auto_session::chunks::name_of;
use cmux_sync::two_way::{self, Content, Op, Tree};

use super::local::{self, Scanner, keep_path};
use super::remote::{Put, Remote};
use super::{is_executable, sha_of};

/// What a round did.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub(crate) struct Outcome {
    /// The machine's folder is not there yet.
    pub missing: bool,
    /// The machine's folder signature before the round's own writes.
    pub sig: String,
    /// Files written or removed on the laptop.
    pub pulled: usize,
    /// Files written or removed on the machine.
    pub pushed: usize,
    /// Paths that kept both versions.
    pub conflicts: Vec<String>,
    /// Ops that could not be done this round (the file moved under it, a write failed): the next
    /// round decides them again.
    pub deferred: usize,
}

impl Outcome {
    pub fn moved(&self) -> bool {
        self.pulled + self.pushed > 0 || self.deferred > 0
    }
}

/// Content hashes are never text here: two edits of one file keep both versions (the base's
/// bytes are not stored, so a line merge could not tell what each side changed).
struct NoMerge;

impl Content for NoMerge {
    fn is_text(&self, _hash: &str) -> bool {
        false
    }
    fn merge(&mut self, _base: Option<&str>, _local: &str, _remote: &str) -> Option<String> {
        None
    }
}

pub(crate) struct Engine<R> {
    scanner: Scanner,
    pub synced: Tree,
    state: Option<PathBuf>,
    pub remote: R,
}

fn load_state(path: &Path) -> Tree {
    std::fs::read(path)
        .ok()
        .and_then(|b| serde_json::from_slice::<BTreeMap<String, String>>(&b).ok())
        .unwrap_or_default()
}

fn save_state(path: &Path, tree: &Tree) -> Result<()> {
    let tmp = path.with_extension("tmp");
    if let Some(dir) = path.parent() {
        std::fs::create_dir_all(dir)?;
    }
    std::fs::write(&tmp, serde_json::to_vec(tree)?)?;
    std::fs::rename(&tmp, path)?;
    Ok(())
}

impl<R: Remote> Engine<R> {
    pub fn new(root: &Path, state: Option<PathBuf>, remote: R) -> Self {
        let synced = state.as_deref().map(load_state).unwrap_or_default();
        Engine { scanner: Scanner::new(root), synced, state, remote }
    }

    pub async fn round(&mut self) -> Result<Outcome> {
        let root = self.scanner.root().to_owned();
        let listing = self.remote.list().await?;
        if listing.missing {
            return Ok(Outcome { missing: true, ..Outcome::default() });
        }
        let local = self.scanner.scan()?;
        // A side that looks wiped while the two agreed on files is more likely a half-done import
        // or a lost mount than a deletion of everything: nothing is deleted from it.
        if !self.synced.is_empty() && local.is_empty() && !listing.tree.is_empty() {
            bail!("the laptop's folder looks empty: not syncing until it has files");
        }
        if !self.synced.is_empty() && listing.tree.is_empty() && !local.is_empty() {
            bail!("the machine's folder looks empty: not syncing until it has files");
        }
        let plan = two_way::round(&self.synced, &local, &listing.tree, &mut NoMerge);
        let mut out = Outcome {
            sig: listing.sig.clone(),
            conflicts: plan.conflicts.clone(),
            ..Outcome::default()
        };
        let mut synced = plan.synced.clone();
        // A path whose op did not happen keeps what it was: the next round decides it again.
        let mut revert = |synced: &mut Tree, before: &Tree, path: &str| match before.get(path) {
            Some(k) => {
                synced.insert(path.to_owned(), k.clone());
            }
            None => {
                synced.remove(path);
            }
        };

        // Where each key's bytes can be had.
        let mut here: HashMap<&str, &str> = HashMap::new();
        for (p, k) in &local {
            here.entry(k.as_str()).or_insert(p.as_str());
        }
        let mut there: HashMap<&str, &str> = HashMap::new();
        for (p, k) in &listing.tree {
            there.entry(k.as_str()).or_insert(p.as_str());
        }
        let mut from_machine: Vec<String> = Vec::new();
        let mut machine_bytes: HashMap<String, Vec<u8>> = HashMap::new();
        for op in &plan.local_ops {
            if let Op::Write { hash, .. } = op {
                if !here.contains_key(hash.as_str()) {
                    if let Some(p) = there.get(hash.as_str()) {
                        if !from_machine.iter().any(|q| q == p) {
                            from_machine.push((*p).to_owned());
                        }
                    }
                }
            }
        }
        if !from_machine.is_empty() {
            machine_bytes = self.remote.read(&from_machine).await?;
        }
        // Every version this round writes is read before anything is written: a conflict writes
        // the laptop's version aside after the machine's took its path, so reading it later would
        // find the machine's bytes and lose the laptop's. Checked against its key.
        let mut held: HashMap<String, Vec<u8>> = HashMap::new();
        for op in plan.local_ops.iter().chain(&plan.remote_ops) {
            let Op::Write { hash, .. } = op else { continue };
            if held.contains_key(hash) {
                continue;
            }
            let try_local = here.get(hash.as_str()).and_then(|p| std::fs::read(root.join(p)).ok());
            let got = try_local
                .filter(|b| name_of(b) == sha_of(hash))
                .or_else(|| there.get(hash.as_str()).and_then(|p| machine_bytes.get(*p).cloned()))
                .filter(|b| name_of(b) == sha_of(hash));
            if let Some(bytes) = got {
                held.insert(hash.clone(), bytes);
            }
        }
        let bytes_of = |key: &str| -> Option<Vec<u8>> { held.get(key).cloned() };

        // Creations first (a conflict's kept-aside copy is one): nothing is written over or
        // deleted after one of them failed, so a version is never replaced before it is kept.
        let creates_first = |ops: &[Op], before: &Tree| -> Vec<Op> {
            let mut ops = ops.to_vec();
            ops.sort_by_key(|op| match op {
                Op::Write { path, .. } if !before.contains_key(path) => 0,
                Op::Write { .. } => 1,
                Op::Delete { .. } => 2,
            });
            ops
        };
        let mut created_failed = false;
        for op in creates_first(&plan.local_ops, &local) {
            let (path, done) = match &op {
                Op::Write { path, hash } => {
                    let creates = !local.contains_key(path);
                    let bytes = if (creates || !created_failed)
                        && keep_path(&root, path, self.scanner.plain)
                    {
                        bytes_of(hash)
                    } else {
                        None
                    };
                    let done = bytes.is_some_and(|b| {
                        local::write(
                            &root,
                            path,
                            &b,
                            is_executable(hash),
                            local.get(path).map(String::as_str),
                        )
                        .is_ok()
                    });
                    created_failed |= creates && !done;
                    (path, done)
                }
                Op::Delete { path } => (
                    path,
                    !created_failed
                        && local::remove(&root, path, local.get(path).map(String::as_str)).is_ok(),
                ),
            };
            if done {
                out.pulled += 1;
            } else {
                revert(&mut synced, &self.synced, path);
                out.deferred += 1;
            }
        }

        let mut puts: Vec<Put> = Vec::new();
        for op in creates_first(&plan.remote_ops, &listing.tree) {
            match op {
                Op::Write { path, hash } => match bytes_of(&hash) {
                    Some(bytes) => {
                        let expected = listing.tree.get(&path).cloned();
                        puts.push(Put::Write {
                            path,
                            bytes,
                            executable: is_executable(&hash),
                            expected,
                        });
                    }
                    None => {
                        revert(&mut synced, &self.synced, &path);
                        out.deferred += 1;
                    }
                },
                Op::Delete { path } => {
                    let expected = listing.tree.get(&path).cloned();
                    puts.push(Put::Delete { path, expected });
                }
            }
        }
        if !puts.is_empty() {
            match self.remote.apply(&puts).await {
                Ok(skipped) => {
                    for p in &skipped {
                        revert(&mut synced, &self.synced, p);
                    }
                    out.deferred += skipped.len();
                    out.pushed += puts.len().saturating_sub(skipped.len());
                }
                Err(e) => {
                    for put in &puts {
                        revert(&mut synced, &self.synced, put.path());
                    }
                    out.deferred += puts.len();
                    tracing_warn(&e);
                }
            }
        }
        if synced != self.synced {
            if let Some(state) = &self.state {
                save_state(state, &synced)?;
            }
            self.synced = synced;
        }
        Ok(out)
    }
}

fn tracing_warn(e: &anyhow::Error) {
    tracing::warn!("auto session: a write to the machine's folder failed: {e:#}");
}
