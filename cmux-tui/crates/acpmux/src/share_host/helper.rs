//! The Screen Sharing helper a share runs (cmux#44069: `<app> Helper.app`, `<app> Screen
//! Sharing.app` in older builds; bundle id `<app id>.screen-sharing`, executable
//! `Contents/MacOS/cmux-screen-sharing serve`), and the join's facts the registration carries.
//!
//! In order, a share runs: `CMUX_SCREEN_HELPER_APP`, the join's install, then a helper of the
//! cmux app holding this binary, cmux NIGHTLY or cmux in /Applications. The join's install runs
//! where it is, checked against cmux's Developer ID requirement (the floor). A helper inside an
//! app bundle is never run from there: it is copied to the helper's one fixed path,
//! `~/Library/Application Support/cmux-next/helper/<bundle id>/<bundle name>.app`
//! (`cmux_signed_bundle::helper_folder`, shared under its lock with the cmux-tui daemon's
//! Computer Use and the app, so every build runs the same path and macOS keeps its
//! screen-capture approval), and the copy is checked against the source bundle's own
//! designated requirement (so a DEV build's helper runs too).

use serde_json::{Value, json};
use std::path::{Path, PathBuf};

/// The helper's executable inside its bundle.
pub(crate) const EXECUTABLE: &str = "cmux-screen-sharing";
/// cmux's signing team, the floor the join's install must carry.
const TEAM: &str = "7WLXT3NR37";
/// The apps whose helper a share runs, after the app holding this binary.
const APPS: [&str; 2] = cmux_signed_bundle::INSTALLED_APPS;
/// The join's folder under the acpmux home (`screen_share::DIR`) and its files.
const JOIN_DIR: &str = "screen-sharing";
const JOIN_HELPER_RECORD: &str = "helper.json";
const JOIN_MARK: &str = "joined-from-another-device";
/// What the last share resolved, for `share-host status`.
const RESOLVED_RECORD: &str = "helper.json";
/// The grants the helper last read in its own process (`<helper> permissions`).
const GRANTS_RECORD: &str = "helper-permissions.json";

/// The join's installed helper executable, when there is one.
///
/// TODO(share-join-zero-touch): `crate::screen_share::installed(home).map(|i| i.executable())`.
pub(crate) fn installed(home: &Path) -> Option<PathBuf> {
    let text = std::fs::read_to_string(home.join(JOIN_DIR).join(JOIN_HELPER_RECORD)).ok()?;
    let record: Value = serde_json::from_str(&text).ok()?;
    let app = PathBuf::from(record.get("app")?.as_str()?);
    let executable = app.join("Contents/MacOS").join(EXECUTABLE);
    executable.is_file().then_some(executable)
}

/// Whether this machine's device asks the hub to turn its sharing on at registration: joined
/// from another device (any join but signing in here, or `cmux device setup`'s mark).
///
/// TODO(share-join-zero-touch): `crate::screen_share::share_by_join_here(home)`.
pub(crate) fn share_by_join_here(home: &Path) -> bool {
    let Ok(Some(credential)) = crate::machine_record::load_at(home) else { return false };
    let marked = home.join(JOIN_DIR).join(JOIN_MARK).is_file();
    marked || credential.joined_by.as_deref() != Some(crate::machine_record::JOINED_BY_SIGN_IN)
}

/// Whether `id` is a cmux Screen Sharing helper's bundle id.
pub(crate) fn is_helper_bundle_id(id: &str) -> bool {
    id.strip_suffix(".screen-sharing")
        .is_some_and(|app| app == "com.cmuxterm.app" || app.starts_with("com.cmuxterm.app."))
        && id.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'.' || b == b'-')
}

/// Where a helper comes from.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum Source {
    /// `CMUX_SCREEN_HELPER_APP`: a helper bundle, staged.
    Env(PathBuf),
    /// The join's verified install: its executable, run in place.
    Join(PathBuf),
    /// A helper bundle inside an app, staged.
    App(PathBuf),
}

impl Source {
    fn name(&self) -> &'static str {
        match self {
            Self::Env(_) => "env",
            Self::Join(_) => "join",
            Self::App(_) => "app",
        }
    }
}

/// The helper bundles `app` carries in `Contents/Library`, sorted.
pub(crate) fn helpers_in(app: &Path) -> Vec<PathBuf> {
    cmux_signed_bundle::helpers_in(app, EXECUTABLE)
}

/// The app bundle holding `executable` (`X.app/Contents/Resources/bin/acpmux` -> `X.app`).
pub(crate) fn app_of(executable: &Path) -> Option<PathBuf> {
    cmux_signed_bundle::app_of(executable)
}

/// Every helper a share may run, in order: `env`, `join`, then the helpers of `apps`.
pub(crate) fn sources(
    env: Option<PathBuf>,
    join: Option<PathBuf>,
    apps: &[PathBuf],
) -> Vec<Source> {
    let mut out: Vec<Source> = env.into_iter().map(Source::Env).collect();
    out.extend(join.map(Source::Join));
    for app in apps {
        for helper in helpers_in(app) {
            if !out.contains(&Source::App(helper.clone())) {
                out.push(Source::App(helper));
            }
        }
    }
    out
}

/// The folder of the copy of `helper` (bundle id `bundle_id`): its build's own, keyed by the app
/// that carries it (`cmux_signed_bundle::folder_for`), the same folder the cmux-tui daemon's
/// Computer Use and the app stage that build's helper in.
pub(crate) fn staging_root(user_home: &Path, helper: &Path, bundle_id: &str) -> PathBuf {
    cmux_signed_bundle::folder_for(user_home, helper, bundle_id)
}

/// This daemon's folder of the per-digest layout before the fixed path
/// (`.../cmux-next/screen-sharing/<bundle id>/daemon/<16 hex>/`), and the folder its cleanup
/// stops at.
pub(crate) fn legacy_root(user_home: &Path, bundle_id: &str) -> (PathBuf, PathBuf) {
    let support = user_home.join("Library/Application Support/cmux-next");
    (support.join("screen-sharing").join(bundle_id).join("daemon"), support)
}

/// The helper a share runs, how it was found, and the digest of its staged copy.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Resolved {
    pub executable: PathBuf,
    pub source: &'static str,
    pub digest: Option<String>,
}

/// Finds, checks and (from an app bundle) stages the helper a share runs now. Blocking: a
/// first staging copies and checks a bundle.
pub(crate) fn resolve(home: &Path) -> Result<Resolved, String> {
    let mut apps = Vec::new();
    if let Some(app) = cmux_link::app_caller::own_executable().ok().as_deref().and_then(app_of) {
        apps.push(app);
    }
    apps.extend(APPS.iter().map(PathBuf::from));
    let env = std::env::var_os("CMUX_SCREEN_HELPER_APP").map(PathBuf::from);
    let candidates = sources(env, installed(home), &apps);
    if candidates.is_empty() {
        return Err("no Screen Sharing helper is installed (install cmux NIGHTLY)".into());
    }
    let user_home = dirs::home_dir().ok_or("no home folder")?;
    let mut refused = Vec::new();
    for source in candidates {
        match resolve_one(&source, &user_home) {
            Ok(resolved) => {
                keep(home, &resolved);
                return Ok(resolved);
            }
            Err(why) => refused.push(format!("{} ({}): {why}", source.name(), path_of(&source))),
        }
    }
    Err(refused.join("; "))
}

fn path_of(source: &Source) -> String {
    match source {
        Source::Env(p) | Source::Join(p) | Source::App(p) => p.display().to_string(),
    }
}

fn resolve_one(source: &Source, user_home: &Path) -> Result<Resolved, String> {
    match source {
        Source::Join(executable) => {
            let app = app_of(executable).ok_or("the install is not a bundle")?;
            let id = cmux_signed_bundle::bundle_id(&app).ok_or("the bundle has no identifier")?;
            if !is_helper_bundle_id(&id) {
                return Err(format!("{id} is not a cmux Screen Sharing helper"));
            }
            cmux_signed_bundle::verify(&app, &cmux_signed_bundle::team_requirement(&id, TEAM))?;
            Ok(Resolved { executable: executable.clone(), source: "join", digest: None })
        }
        Source::Env(bundle) | Source::App(bundle) => {
            let id = cmux_signed_bundle::bundle_id(bundle).ok_or("the bundle has no identifier")?;
            if !is_helper_bundle_id(&id) {
                return Err(format!("{id} is not a cmux Screen Sharing helper"));
            }
            // The copy must be the source's own code, signed as the source is.
            let requirement = cmux_signed_bundle::designated_requirement(bundle)?;
            let parts = cmux_signed_bundle::digest_parts(EXECUTABLE);
            let root = staging_root(user_home, bundle, &id);
            let staged = cmux_signed_bundle::stage(bundle, &root, &parts, |copy| {
                cmux_signed_bundle::verify(copy, &requirement)
            })?;
            let (legacy, stop) = legacy_root(user_home, &id);
            cmux_signed_bundle::remove_legacy_root(&legacy, &stop);
            Ok(Resolved {
                executable: staged.executable(EXECUTABLE),
                source: source.name(),
                digest: Some(staged.digest),
            })
        }
    }
}

/// Records what a share resolved, for `share-host status`.
fn keep(home: &Path, resolved: &Resolved) {
    let record = json!({
        "path": resolved.executable,
        "source": resolved.source,
        "digest": resolved.digest,
        "at": crate::store::now_ms(),
    });
    let file = super::dir(home).join(RESOLVED_RECORD);
    let _ = write_record_if_changed(&file, &record);
}

/// Whether two persisted helper records agree on every field except their `"at"` timestamp.
fn same_record_ignoring_at(existing: &Value, next: &Value) -> bool {
    let Some((existing, next)) = existing.as_object().zip(next.as_object()) else {
        return false;
    };
    let count = |map: &serde_json::Map<String, Value>| {
        map.keys().filter(|key| key.as_str() != "at").count()
    };
    count(existing) == count(next)
        && next
            .iter()
            .filter(|(key, _)| key.as_str() != "at")
            .all(|(key, value)| existing.get(key) == Some(value))
}

/// Persists `record` only when `file` is missing, unreadable, or differs in any field other than
/// `"at"`, avoiding redundant atomic file rewrites on repeated readiness probes.
fn write_record_if_changed(file: &Path, record: &Value) -> bool {
    let unchanged = cmux_hub_host::identity::read_private(file)
        .ok()
        .flatten()
        .and_then(|bytes| serde_json::from_slice::<Value>(&bytes).ok())
        .is_some_and(|existing| same_record_ignoring_at(&existing, record));
    if unchanged {
        return false;
    }
    let _ = cmux_hub_host::identity::write_private(file, record.to_string().as_bytes());
    true
}

/// What the last share resolved, as `share-host status` shows it, with the join's install and
/// the grants the helper read itself (`permissions`). With no reading kept yet, the helper reads
/// them once per process before the first status answers (a fresh NIGHTLY whose helper is granted
/// read as "cmux app ... off" until a share ran it: hq run 45924035242 on cmux21).
pub(crate) fn status_json(home: &Path) -> Value {
    read_grants_once(home, || {
        #[cfg(target_os = "macos")]
        {
            resolve(home).ok().map(|resolved| resolved.executable)
        }
        #[cfg(not(target_os = "macos"))]
        {
            None
        }
    });
    status_records(home)
}

/// The helper diagnostics already recorded by the running host.
pub(super) fn status_records(home: &Path) -> Value {
    let read = |name: &str| {
        cmux_hub_host::identity::read_private(&super::dir(home).join(name))
            .ok()
            .flatten()
            .and_then(|bytes| serde_json::from_slice::<Value>(&bytes).ok())
    };
    json!({
        "joinInstall": installed(home),
        "lastResolved": read(RESOLVED_RECORD),
        "permissions": read(GRANTS_RECORD),
    })
}

/// The System Settings item `executable`'s grants are listed under: its innermost app bundle's
/// name (`cmux NIGHTLY Screen Sharing.app/Contents/MacOS/cmux-screen-sharing` is "cmux NIGHTLY
/// Screen Sharing"), else "cmux Computer Use".
pub(crate) fn listed_as(executable: &Path) -> String {
    executable
        .ancestors()
        .filter_map(|p| p.file_name()?.to_str()?.strip_suffix(".app"))
        .next()
        .unwrap_or("cmux Computer Use")
        .to_owned()
}

/// The record of the helper's own grant reading (`<helper> permissions` printed `printed`), as
/// `cmux remote-host grants` reads it: the item that actually captures, named.
pub(crate) fn grants_record(executable: &Path, printed: &str, at_ms: u64) -> Option<Value> {
    let reading: Value = serde_json::from_str(printed.trim()).ok()?;
    let flag = |key: &str| reading.get(key).and_then(Value::as_bool);
    Some(json!({
        "screen_recording": flag("screen_recording")?,
        "accessibility": flag("accessibility")?,
        "listed_as": listed_as(executable),
        "at": at_ms,
    }))
}

/// [`read_grants`] for the helper `find` names, once per `home` in this process and only while no
/// reading is kept: a share's own read (session start) refreshes it after. A second caller waits
/// for the first, so a status right after the daemon starts answers with the reading, not null.
pub(crate) fn read_grants_once(home: &Path, find: impl FnOnce() -> Option<PathBuf>) {
    static TRIED: std::sync::Mutex<Vec<PathBuf>> = std::sync::Mutex::new(Vec::new());
    let mut tried = TRIED.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
    if tried.iter().any(|h| h == home) || super::dir(home).join(GRANTS_RECORD).exists() {
        return;
    }
    tried.push(home.to_path_buf());
    if let Some(executable) = find() {
        read_grants(home, &executable);
    }
}

/// Runs `<helper> permissions` as its own responsible process (macOS checks the helper's grants,
/// as when it captures) and keeps what it read for `share-host status`. A helper too old to
/// answer, or one that fails, leaves the last reading as it was.
pub(crate) fn read_grants(home: &Path, executable: &Path) {
    let _ = probe_grants(home, executable);
}

/// A fresh reading for readiness. A failed probe never reuses a previous grant result.
pub(super) fn probe_grants(home: &Path, executable: &Path) -> Result<Value, &'static str> {
    let mut command = cmux_process::Command::new(executable);
    command.arg("permissions");
    #[cfg(target_os = "macos")]
    command.disclaim_responsibility().new_session();
    let output = command
        .output_within(std::time::Duration::from_secs(10))
        .map_err(|_| "the permission check could not run or timed out")?;
    if !output.status.success() {
        return Err("the permission check exited unsuccessfully");
    }
    let printed = String::from_utf8_lossy(&output.stdout);
    let record = grants_record(executable, &printed, crate::store::now_ms())
        .ok_or("the permission check returned no grant result")?;
    let file = super::dir(home).join(GRANTS_RECORD);
    let _ = write_record_if_changed(&file, &record);
    Ok(record)
}

#[cfg(all(test, acpmux_tests_rest))]
mod record_write_tests {
    use super::*;

    #[test]
    fn write_record_if_changed_skips_unchanged_rewrite_and_writes_on_change() -> std::io::Result<()>
    {
        let dir = tempfile::tempdir()?;
        let file = dir.path().join(GRANTS_RECORD);
        let first = json!({
            "screen_recording": true,
            "accessibility": false,
            "listed_as": "cmux NIGHTLY Helper",
            "at": 100,
        });
        assert!(write_record_if_changed(&file, &first));

        // Only the timestamp changed: skip disk write and keep the original file intact.
        let same_later = json!({
            "screen_recording": true,
            "accessibility": false,
            "listed_as": "cmux NIGHTLY Helper",
            "at": 200,
        });
        assert!(!write_record_if_changed(&file, &same_later));
        let stored: Value = serde_json::from_slice(
            &cmux_hub_host::identity::read_private(&file).ok().flatten().unwrap_or_default(),
        )
        .unwrap_or(Value::Null);
        assert_eq!(stored.get("at"), Some(&json!(100)));

        // A grant flipped: rewrite with the updated record.
        let granted = json!({
            "screen_recording": true,
            "accessibility": true,
            "listed_as": "cmux NIGHTLY Helper",
            "at": 300,
        });
        assert!(write_record_if_changed(&file, &granted));
        let stored_after: Value = serde_json::from_slice(
            &cmux_hub_host::identity::read_private(&file).ok().flatten().unwrap_or_default(),
        )
        .unwrap_or(Value::Null);
        assert_eq!(stored_after.get("accessibility"), Some(&json!(true)));
        assert_eq!(stored_after.get("at"), Some(&json!(300)));
        Ok(())
    }
}
