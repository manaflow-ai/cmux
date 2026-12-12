//! Materializes Cloud environment files staged beside `machine.env`
//! (written by `cmux-platform`'s `writeMachineFilesInput`) into a Cloud
//! chat's project root under `$HOME/work/<project>` before an agent starts.
//!
//! Covers local-folder Cloud chats (`--from-folder`, synced into `$HOME/work/<name>-<6hex>`
//! after machine boot with local `.env*` skipped) and repo chats cloned during bootstrap.

use std::path::{Path, PathBuf};

#[cfg(unix)]
use base64::Engine as _;
#[cfg(unix)]
use std::io::{Read as _, Write as _};

#[cfg(unix)]
const MAX_MANIFEST_BYTES: u64 = 1 << 20;
#[cfg(unix)]
const MAX_FILE_BYTES: u64 = 1 << 20;

/// Restores `machine.env` values on `cmd` and materializes staged Cloud environment files into `cwd`.
pub(crate) fn apply_with_machine_env(cmd: &mut tokio::process::Command, cwd: &Path) {
    crate::login_env::restore_machine_tokio(cmd);
    apply(cwd);
}

/// Applies any staged Cloud environment files into `cwd`'s project root under `$HOME/work`.
/// Best-effort: returns silently when no manifest exists or `cwd` is outside `$HOME/work`.
pub(crate) fn apply(cwd: &Path) {
    let Some(home) = std::env::var_os("HOME")
        .map(PathBuf::from)
        .filter(|path| path.is_absolute())
        .or_else(dirs::home_dir)
        .filter(|path| path.is_absolute())
    else {
        return;
    };
    apply_in(&home, cwd);
}

#[cfg(not(unix))]
pub(crate) fn apply_in(_home: &Path, _cwd: &Path) {}

#[cfg(unix)]
pub(crate) fn apply_in(home: &Path, cwd: &Path) {
    use std::os::unix::fs::{MetadataExt as _, OpenOptionsExt as _};

    let Some(config_dir) = crate::login_env::machine_env_path(home).parent().map(Path::to_path_buf)
    else {
        return;
    };
    let manifest_path = config_dir.join("environment-files.manifest");
    let stage_dir = config_dir.join("environment-files");

    let euid = unsafe { libc::geteuid() };

    let mut manifest_opts = std::fs::OpenOptions::new();
    manifest_opts.read(true).custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK);
    let Ok(manifest_file) = manifest_opts.open(&manifest_path) else {
        return;
    };
    let Ok(manifest_meta) = manifest_file.metadata() else { return };
    if !manifest_meta.is_file()
        || manifest_meta.len() > MAX_MANIFEST_BYTES
        || manifest_meta.uid() != euid
        || manifest_meta.mode() & 0o077 != 0
    {
        return;
    }

    let Ok(stage_meta) = std::fs::symlink_metadata(&stage_dir) else { return };
    if !stage_meta.is_dir() || stage_meta.uid() != euid || stage_meta.mode() & 0o077 != 0 {
        return;
    }
    let Ok(stage_root) = std::fs::canonicalize(&stage_dir) else { return };

    let Some(project_root) = resolve_project_root(home, cwd) else { return };

    let mut manifest_bytes = Vec::new();
    if manifest_file.take(MAX_MANIFEST_BYTES + 1).read_to_end(&mut manifest_bytes).is_err()
        || manifest_bytes.len() as u64 > MAX_MANIFEST_BYTES
    {
        return;
    }
    let Ok(manifest_text) = std::str::from_utf8(&manifest_bytes) else { return };

    for line in manifest_text.lines() {
        let encoded = line.trim();
        if encoded.is_empty() {
            continue;
        }
        let Ok(decoded) = base64::engine::general_purpose::STANDARD.decode(encoded) else {
            continue;
        };
        let Ok(rel) = String::from_utf8(decoded) else { continue };
        if !valid_relative_path(&rel) {
            continue;
        }
        let staged = stage_root.join(&rel);
        let Ok(staged_canon) = std::fs::canonicalize(&staged) else { continue };
        if !staged_canon.starts_with(&stage_root) {
            continue;
        }
        let mut staged_opts = std::fs::OpenOptions::new();
        staged_opts.read(true).custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK);
        let Ok(staged_file) = staged_opts.open(&staged) else { continue };
        let Ok(staged_meta) = staged_file.metadata() else { continue };
        if !staged_meta.is_file()
            || staged_meta.len() > MAX_FILE_BYTES
            || staged_meta.uid() != euid
            || staged_meta.mode() & 0o077 != 0
        {
            continue;
        }
        let mut content = zeroize::Zeroizing::new(Vec::new());
        if staged_file.take(MAX_FILE_BYTES + 1).read_to_end(&mut content).is_err()
            || content.len() as u64 > MAX_FILE_BYTES
        {
            continue;
        }
        let _ = write_file_safely(&project_root, &rel, &content);
    }
}

/// Resolves the project root under `$HOME/work`:
/// - `$HOME/work` -> `$HOME/work`
/// - `$HOME/work/<top>` or `$HOME/work/<top>/...` -> `$HOME/work/<top>`
/// - Anything outside `$HOME/work` -> `None`
#[cfg(unix)]
fn resolve_project_root(home: &Path, cwd: &Path) -> Option<PathBuf> {
    let work_root = std::fs::canonicalize(home.join("work")).ok()?;
    let canon_cwd = std::fs::canonicalize(cwd).ok()?;
    let rel = canon_cwd.strip_prefix(&work_root).ok()?;
    match rel.components().next() {
        None => Some(work_root),
        Some(first) => {
            let candidate = work_root.join(first.as_os_str());
            let canon = std::fs::canonicalize(&candidate).ok()?;
            canon.starts_with(&work_root).then_some(canon)
        }
    }
}

/// Mirrors `cmux-platform`'s `fileProblem` path rules: relative, no empty/`.`/`..`,
/// no backslash or control characters, and never under `.git`.
pub(crate) fn valid_relative_path(rel: &str) -> bool {
    if rel.is_empty()
        || rel.starts_with('/')
        || rel.starts_with('~')
        || rel.contains('\\')
        || rel.bytes().any(|b| b < 0x20 || b == 0x7f)
    {
        return false;
    }
    let mut parts = rel.split('/');
    let Some(first) = parts.next() else { return false };
    if first.is_empty() || first == "." || first == ".." || first.eq_ignore_ascii_case(".git") {
        return false;
    }
    parts.all(|part| !part.is_empty() && part != "." && part != "..")
}

#[cfg(unix)]
fn write_file_safely(project_root: &Path, rel: &str, content: &[u8]) -> std::io::Result<()> {
    use std::os::unix::fs::{OpenOptionsExt as _, PermissionsExt as _};

    // Walk every existing prefix component to ensure no symlink redirects outside `project_root`.
    let mut cursor = project_root.to_path_buf();
    let segments: Vec<&str> = rel.split('/').collect();
    for segment in &segments[..segments.len() - 1] {
        cursor.push(segment);
        match std::fs::symlink_metadata(&cursor) {
            Ok(meta) => {
                if meta.file_type().is_symlink() || !meta.is_dir() {
                    return Ok(());
                }
            }
            Err(err) if err.kind() == std::io::ErrorKind::NotFound => {
                std::fs::create_dir(&cursor)?;
            }
            Err(err) => return Err(err),
        }
    }

    let parent_canon = std::fs::canonicalize(&cursor)?;
    if !parent_canon.starts_with(project_root) {
        return Ok(());
    }

    let file_name = segments[segments.len() - 1];
    let target = parent_canon.join(file_name);
    if let Ok(meta) = std::fs::symlink_metadata(&target) {
        if meta.file_type().is_symlink() || !meta.is_file() {
            return Ok(());
        }
        if meta.len() == content.len() as u64
            && std::fs::read(&target).is_ok_and(|existing| existing == content)
        {
            return Ok(());
        }
    }

    let pid = std::process::id();
    for attempt in 0u32..16 {
        let tmp = parent_canon.join(format!(".cmux-envfile.{pid}.{attempt}.tmp"));
        let opened = std::fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .custom_flags(libc::O_NOFOLLOW)
            .open(&tmp);
        match opened {
            Ok(mut f) => {
                if let Err(err) = f
                    .write_all(content)
                    .and_then(|()| f.set_permissions(std::fs::Permissions::from_mode(0o600)))
                {
                    let _ = std::fs::remove_file(&tmp);
                    return Err(err);
                }
                drop(f);
                if let Err(err) = std::fs::rename(&tmp, &target) {
                    let _ = std::fs::remove_file(&tmp);
                    return Err(err);
                }
                return Ok(());
            }
            Err(err) if err.kind() == std::io::ErrorKind::AlreadyExists => continue,
            Err(err) => return Err(err),
        }
    }
    Ok(())
}

#[cfg(all(test, acpmux_tests_rest, unix))]
#[path = "machine_env_files_tests.rs"]
mod tests;
