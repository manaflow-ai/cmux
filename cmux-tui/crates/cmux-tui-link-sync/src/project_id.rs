//! Project identity helpers shared by `cmux link start-chat` and `cmux link memory`.
//!
//! Project identity is independent of workspace, transport, branch and send.
//! Local-only folders include a persisted installation ID, so equal paths on
//! different computers do not accidentally choose the same paid machine.

use std::io::Write as _;
use std::os::unix::fs::{DirBuilderExt as _, OpenOptionsExt as _};
use std::path::{Path, PathBuf};

use anyhow::Context as _;
use sha2::{Digest as _, Sha256};

const LEDGER_FILE: &str = "destinations.json";

/// The start-chat ledger this Mac keeps, if it has a state folder.
pub fn default_ledger() -> Option<PathBuf> {
    Some(
        cmux_tui_platform::platform::workspace_state_dir()?
            .join("cloud-start-chat")
            .join(LEDGER_FILE),
    )
}

/// Project identity for `folder` using `ledger` (when provided) or the repo's `origin` URL.
pub fn memory_project_id(ledger: Option<&Path>, folder: &Path) -> anyhow::Result<Option<String>> {
    let Some(local) = folder.to_str() else { return Ok(None) };
    match ledger {
        Some(ledger) => folder_key(ledger, local),
        None => Ok(git_common_dir(folder)
            .and_then(|dir| std::fs::read_to_string(dir.join("config")).ok())
            .and_then(|config| origin_url(&config))
            .and_then(|remote| remote_key(&remote))),
    }
}

pub fn normalize_key(key: &str) -> Option<String> {
    if let Some(remote) = key.strip_prefix("git:") {
        return remote_key(&format!("https://{remote}"));
    }
    let id = key.strip_prefix("folder:")?;
    (!id.is_empty()
        && id.len() <= 1024
        && id.bytes().all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_')))
    .then(|| key.to_string())
}

/// Normalize network remotes only. Nonstandard ports and unsupported remotes
/// fall back to a folder ID rather than aliasing distinct servers.
pub fn remote_key(remote: &str) -> Option<String> {
    let remote = remote.trim();
    if remote.is_empty() || remote.chars().any(|c| c.is_control() || c.is_whitespace()) {
        return None;
    }
    let (host, path) = if let Some((scheme, rest)) = remote.split_once("://") {
        let standard_port = match scheme.to_ascii_lowercase().as_str() {
            "https" => "443",
            "http" => "80",
            "ssh" | "git+ssh" => "22",
            _ => return None,
        };
        let (authority, path) = rest.split_once('/')?;
        let authority = authority.rsplit('@').next()?;
        let host = match authority.split_once(':') {
            Some((host, port)) if port == standard_port => host,
            Some(_) => return None,
            None => authority,
        };
        (host, path)
    } else {
        let (authority, path) = remote.split_once(':')?;
        (authority.rsplit('@').next()?, path)
    };
    if host.is_empty()
        || !host.bytes().all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'.'))
        || host.split('.').any(|part| part.is_empty())
    {
        return None;
    }
    let path = path.trim_end_matches('/').to_ascii_lowercase();
    let path = path.strip_suffix(".git").unwrap_or(&path);
    if path.split('/').count() < 2
        || path.split('/').any(|part| {
            part.is_empty()
                || matches!(part, "." | "..")
                || !part
                    .bytes()
                    .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.'))
        })
    {
        return None;
    }
    let key = format!("git:{}/{path}", host.to_ascii_lowercase());
    (key.len() <= 2048).then_some(key)
}

pub fn folder_key(ledger: &Path, local: &str) -> anyhow::Result<Option<String>> {
    let folder = Path::new(local);
    if !folder.is_absolute() || !folder.is_dir() {
        return Ok(None);
    }
    let folder = folder.canonicalize().context("cannot resolve project folder")?;
    let common = git_common_dir(&folder);
    if let Some(key) = common
        .as_ref()
        .and_then(|dir| std::fs::read_to_string(dir.join("config")).ok())
        .and_then(|config| origin_url(&config))
        .and_then(|remote| remote_key(&remote))
    {
        return Ok(Some(key));
    }
    // Worktrees of a local repository still share its common directory.
    let identity =
        common.unwrap_or(folder).canonicalize().context("cannot resolve project identity")?;
    let installation = with_ledger_lock(ledger, || installation_id(ledger))??;
    let mut hash = Sha256::new();
    hash.update(installation.as_bytes());
    hash.update([0]);
    hash.update(identity.as_os_str().as_encoded_bytes());
    Ok(Some(format!("folder:{:x}", hash.finalize())))
}

/// Acquires the same lock file as `start_chat_cli::ledger::Ledger::update`.
fn with_ledger_lock<T>(path: &Path, run: impl FnOnce() -> T) -> anyhow::Result<T> {
    let dir = path.parent().context("the ledger has no folder")?;
    std::fs::DirBuilder::new()
        .recursive(true)
        .mode(0o700)
        .create(dir)
        .with_context(|| format!("cannot make {}", dir.display()))?;
    let lock = std::fs::OpenOptions::new()
        .read(true)
        .write(true)
        .create(true)
        .truncate(false)
        .mode(0o600)
        .custom_flags(libc::O_NOFOLLOW)
        .open(path.with_extension("lock"))
        .with_context(|| format!("cannot open the lock of {}", path.display()))?;
    lock.lock().context("cannot lock the ledger")?;
    let value = run();
    drop(lock);
    Ok(value)
}

/// Called only while holding the ledger's lock. Keep the ID in its own file so
/// older clients rewriting their ledger cannot silently drop it.
fn installation_id(ledger: &Path) -> anyhow::Result<String> {
    let path = ledger.with_file_name("project-installation-id");
    match std::fs::read_to_string(&path) {
        Ok(id) => {
            uuid::Uuid::parse_str(&id).context("invalid project installation ID")?;
            Ok(id)
        }
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
            let id = uuid::Uuid::new_v4().to_string();
            let part = path.with_extension(format!("{id}.part"));
            let mut file = std::fs::OpenOptions::new()
                .write(true)
                .create_new(true)
                .mode(0o600)
                .custom_flags(libc::O_NOFOLLOW)
                .open(&part)?;
            file.write_all(id.as_bytes())?;
            file.sync_all()?;
            std::fs::rename(&part, &path)?;
            Ok(id)
        }
        Err(error) => Err(error).context("cannot read project installation ID"),
    }
}

/// Config dir of `folder`'s repo: nearest `.git`, via `gitdir:` and `commondir`.
pub fn git_common_dir(folder: &Path) -> Option<PathBuf> {
    let dot_git =
        folder.ancestors().map(|dir| dir.join(".git")).find(|dot_git| dot_git.exists())?;
    if dot_git.is_dir() {
        return Some(dot_git);
    }
    let link = std::fs::read_to_string(&dot_git).ok()?;
    let gitdir = link.lines().find_map(|line| line.strip_prefix("gitdir:"))?.trim();
    let gitdir = dot_git.parent()?.join(gitdir);
    match std::fs::read_to_string(gitdir.join("commondir")) {
        Ok(common) => Some(gitdir.join(common.trim())),
        Err(_) => Some(gitdir),
    }
}

/// Origin's `url` (last wins, as git).
pub fn origin_url(config: &str) -> Option<String> {
    let mut in_origin = false;
    let mut url = None;
    for line in config.lines().map(str::trim) {
        if let Some(section) = line.strip_prefix('[') {
            let section = section.split(']').next().unwrap_or("");
            let (name, sub) = section.split_once(char::is_whitespace).unwrap_or((section, ""));
            in_origin = name.eq_ignore_ascii_case("remote") && sub.trim() == "\"origin\"";
        } else if in_origin
            && let Some((key, value)) = line.split_once('=')
            && key.trim().eq_ignore_ascii_case("url")
        {
            url = Some(value.trim().trim_matches('"').to_string());
        }
    }
    url
}
