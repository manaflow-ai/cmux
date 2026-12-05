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
//! - A grant never covers the home folder itself or the root: a folder inside them, only.
//! - Each grant is read again for every call, so a revoked or expired grant stops the next call.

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
}

impl ReadGrant {
    fn live(&self, now: u64) -> bool {
        self.expires_at.is_none_or(|at| now < at)
    }
}

#[derive(Default, Serialize, Deserialize)]
struct File {
    #[serde(default)]
    grants: Vec<ReadGrant>,
}

/// The grants in `path`: none when it is missing or unreadable (default deny).
pub fn load(path: &Path) -> Vec<ReadGrant> {
    std::fs::read(path)
        .ok()
        .and_then(|bytes| serde_json::from_slice::<File>(&bytes).ok())
        .map(|file| file.grants)
        .unwrap_or_default()
}

/// Write `grants` to `path` (a temp file renamed over it), owner-only.
pub fn save(path: &Path, grants: &[ReadGrant]) -> std::io::Result<()> {
    let body = serde_json::to_vec_pretty(&File { grants: grants.to_vec() })?;
    let tmp = path.with_extension("json.tmp");
    std::fs::write(&tmp, body)?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&tmp, std::fs::Permissions::from_mode(0o600))?;
    }
    std::fs::rename(tmp, path)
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
    Ok(ReadGrant { id, machine: machine.to_owned(), folder, expires_at })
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
    let covered = grants
        .iter()
        .any(|g| g.machine == machine && g.live(now) && resolved.starts_with(&g.folder));
    if !covered {
        return Err(refused(format!(
            "no read grant covers {} for this machine: the person can grant a folder on that \
             machine",
            resolved.display()
        )));
    }
    let mut out = params.clone();
    if let Some(object) = out.as_object_mut() {
        object.insert(key.to_owned(), Value::String(resolved.to_string_lossy().into_owned()));
    }
    Ok(out)
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "machine_read_grant_tests.rs"]
mod tests;
