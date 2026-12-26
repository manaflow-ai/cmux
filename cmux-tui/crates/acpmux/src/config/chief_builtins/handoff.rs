//! A restart launched by a CLI or service manager often has ACPMUX_HOME but no
//! ACPMUX_CHIEF_MUX_HOME. Keep one short-lived binding between daemons holding
//! the same lock. The record contains no path or credentials. The replacement
//! derives the only eligible root from its own layout, then checks the binding.
//! Other layouts still require their launcher to name the Chief home.
mod models;
use super::CHIEF_MUX_HOME_ENV;
use crate::home_fs;
pub(crate) use models::{matches_restored_model, restore_model, retry};
use std::collections::{BTreeMap, BTreeSet};
use std::io::Read;
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};
use std::sync::OnceLock;
use std::time::Duration;

const FILE: &str = "chief-handoff.v1";
// A local Chief waits 20 s for the next daemon (optchat-chief acpmux_daemon::HANDOFF_WAIT).
const MAX_AGE: Duration = Duration::from_secs(30);
type Pins = BTreeMap<String, String>;
type Digest = [u8; blake3::OUT_LEN];

struct Restored {
    root: PathBuf,
    // Some even if no saved preset matched. Never import replacement
    // launcher sockets for a standalone Chief.
    standalone: Option<(Digest, Pins)>,
    // Older daemons only asserted a home. Never infer standalone
    // ownership just because an app has temporarily unpublished its links.
    legacy: bool,
    published: OnceLock<()>,
}

static RESTORED: OnceLock<Restored> = OnceLock::new();

// A reconnect refreshes every preset. Keep evidence that the home id
// was bound even when its earlier, pre-binding siblings lacked MUX_HOME.
// It only vetoes launches: never take a route or a path from a preset.
static BOUND: OnceLock<BTreeSet<String>> = OnceLock::new();

pub(super) fn was_bound(id: &str) -> bool {
    BOUND.get().is_some_and(|ids| ids.contains(id))
}

pub(super) fn restored() -> Option<PathBuf> {
    RESTORED.get().map(|r| r.root.clone())
}

pub(super) fn standalone() -> Option<&'static Pins> {
    RESTORED.get()?.standalone.as_ref().map(|(_, pins)| pins)
}

impl Restored {
    fn awaiting_app(&self) -> bool {
        if !self.legacy || self.published.get().is_some() {
            return false;
        }
        if self.root.join("state/app.sock").is_symlink() {
            let _ = self.published.set(());
            return false;
        }
        true
    }
}

pub(super) fn check_owner() -> Result<(), String> {
    if let Some(previous) = RESTORED.get() {
        if previous.awaiting_app() {
            return Err("Waiting for the original Chief app links after upgrade. Reopen the original app, or restart standalone Chief with its original home and sockets.".into());
        }
        if let Some((mark, pins)) = &previous.standalone
            && *mark != direct_marker(pins)
        {
            return Err("Restart Chief with its original standalone sockets".into());
        }
    }
    Ok(())
}

fn app_marker() -> Digest {
    *blake3::hash(b"chief/app-links/v1").as_bytes()
}

// A private home identifies the account, not who owns its terminals.
// Bind only the exact pins of the previous launcher. A saved subagent
// preset is a candidate, never by itself authority to retarget the CLI.
fn direct_marker(env: &Pins) -> Digest {
    let mut hash = blake3::Hasher::new();
    hash.update(b"chief/standalone/v1");
    for key in super::SUBAGENT_PINNED_KEYS {
        if let Some(value) = env.get(key) {
            hash.update(key.as_bytes()).update(&[0]);
            hash.update(&(value.len() as u64).to_le_bytes()).update(value.as_bytes());
        }
    }
    *hash.finalize().as_bytes()
}

fn matching_pins(cfg: &crate::config::Config, marker: Digest) -> Pins {
    for (name, preset) in &cfg.presets {
        if super::parse(name).is_some_and(|b| b.is_subagent())
            && direct_marker(&preset.env) == marker
        {
            return super::SUBAGENT_PINNED_KEYS
                .into_iter()
                .filter_map(|k| preset.env.get(k).map(|v| (k.to_owned(), v.clone())))
                .collect();
        }
    }
    Pins::new()
}

/// The private daemon lives in <Chief>/acpmux. NIGHTLY uses the app's ~/.acpmux
/// for its default Chief. Never enumerate accounts or take a directory from a preset.
pub(super) fn candidate(home: &Path, user: &Path) -> Option<PathBuf> {
    if !home.is_absolute() || home.components().any(|part| part == std::path::Component::ParentDir)
    {
        return None;
    }
    let root = if home == crate::config::default_home_in(user) {
        cmux_agent_pane_policy::build_identity::chief_homes_root(user).join("default")
    } else if home.file_name()? == "acpmux" {
        home.parent()?.to_owned()
    } else {
        return None;
    };
    (root != user).then_some(root)
}

/// Bind the daemon home, socket and exact directory the previous daemon was
/// launched for. A directory replaced at the same path is a different Chief.
fn binding(home: &Path, socket: &Path, root: &Path) -> Option<blake3::Hash> {
    let meta = std::fs::symlink_metadata(root).ok()?;
    // SAFETY: getuid has no preconditions.
    let uid = unsafe { libc::getuid() };
    // The app or CLI can make the parent with the login umask, before
    // optchat-chief creates the private data folder (Paths::create).
    if !meta.is_dir() || meta.uid() != uid || meta.mode() & 0o022 != 0 {
        return None;
    }
    let optchat = root.join("optchat");
    let data = std::fs::symlink_metadata(&optchat).ok()?;
    let daemon = std::fs::symlink_metadata(home).ok()?;
    let private = |m: &std::fs::Metadata| m.is_dir() && m.uid() == uid && m.mode() & 0o077 == 0;
    if !private(&data) || !private(&daemon) {
        return None;
    }
    crate::config::validate_private_state_ancestors(&optchat).ok()?;
    let mut digest = blake3::Hasher::new();
    for path in [home, socket, root] {
        digest.update(path.as_os_str().as_encoded_bytes()).update(&[0]);
    }
    for entry in [meta, data, daemon] {
        digest.update(&entry.dev().to_le_bytes()).update(&entry.ino().to_le_bytes());
    }
    Some(digest.finalize())
}

/// Before releasing daemon.lock, only when hosted agents can survive the stop.
pub(crate) fn leave(home: &Path, socket: &Path) {
    let Some(root) = super::chief_home() else { return };
    let Some(user) = dirs::home_dir() else { return };
    if candidate(home, &user).as_ref() != Some(&root) {
        return;
    }
    let Some(key) = binding(home, socket, &root) else { return };
    let marker = if let Some(previous) = RESTORED.get() {
        (!previous.awaiting_app())
            .then(|| previous.standalone.as_ref().map_or_else(app_marker, |(mark, _)| *mark))
    } else {
        let links = cmux_home_rules::chief_home::acpmux::links(&root.to_string_lossy());
        let pins = super::Context::current().pinned;
        Some(if super::app_launch(&root, &pins, &links) {
            app_marker()
        } else {
            direct_marker(&pins)
        })
    };
    let mut bytes = key.as_bytes().to_vec();
    if let Some(mark) = marker {
        bytes.extend_from_slice(&mark);
    }
    if let Err(e) = home_fs::write(home.join(FILE), &bytes) {
        tracing::warn!("could not leave Chief restart binding: {e}");
    }
}

/// Consume once while holding daemon.lock. Even an invalid explicit setting
/// supersedes a predecessor. Only a matching, recent binding can fill an omission.
pub(crate) async fn restore(home: &Path, socket: &Path, cfg: &mut crate::config::Config) {
    BOUND.get_or_init(|| {
        cfg.presets
            .iter()
            .filter_map(|(name, preset)| {
                let builtin = super::parse(name)?;
                (preset.env.contains_key("MUX_HOME") || builtin.requires_home())
                    .then_some(builtin.home_id)
            })
            .collect()
    });
    let Some(user) = dirs::home_dir() else { return };
    let configured = std::env::var_os(CHIEF_MUX_HOME_ENV).is_some();
    if let Some((root, marker)) = take(home, socket, &user, configured) {
        let standalone = marker
            .filter(|mark| *mark != app_marker())
            .map(|mark| (mark, matching_pins(cfg, mark)));
        let restored =
            Restored { root, standalone, legacy: marker.is_none(), published: OnceLock::new() };
        // Observe a control-only publication now even if the app
        // goes away again before the first turn.
        restored.awaiting_app();
        let _ = RESTORED.set(restored);
    }
    models::discover(cfg, home, &user).await;
}

fn take(
    home: &Path,
    socket: &Path,
    user: &Path,
    configured: bool,
) -> Option<(PathBuf, Option<Digest>)> {
    let path = home.join(FILE);
    let mut file = home_fs::private_state_file(&path).ok()?;
    home_fs::remove_file(&path).ok()?;
    let meta = file.metadata().ok()?;
    let mut bytes = [0; blake3::OUT_LEN];
    let tagged = meta.len() == (2 * blake3::OUT_LEN) as u64;
    if configured
        || (!tagged && meta.len() != blake3::OUT_LEN as u64)
        || meta.modified().ok()?.elapsed().ok()? > MAX_AGE
    {
        return None;
    }
    let root = candidate(home, user)?;
    let expected = binding(home, socket, &root)?;
    file.read_exact(&mut bytes).ok()?;
    if expected.as_bytes() != &bytes {
        return None;
    }
    let marker = if tagged {
        file.read_exact(&mut bytes).ok()?;
        Some(bytes)
    } else {
        None
    };
    Some((root, marker))
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "handoff_tests.rs"]
mod tests;
