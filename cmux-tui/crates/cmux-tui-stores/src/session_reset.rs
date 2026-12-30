// Persistent workspace-state reset, fingerprint, and checked-delete helpers.
use anyhow::Context;
use sha2::{Digest, Sha256};
use std::borrow::Cow;
use std::collections::HashSet;
use std::fs::{self, File, OpenOptions};
use std::io::Read;
use std::path::{Path, PathBuf};

#[cfg(any(test, feature = "test-support"))]
use crate::panic_free::RecoverPoison;
use crate::platform;
use crate::sqlite_open::{
    RESET_DIR_HEAD, RESET_DIR_TAIL, SESSION_WRITER_LOCK_FILE, TERMINAL_HOST_PUBLICATION_LOCK_FILE,
    hex_sha256, session_storage_component, try_new_uuid_v4,
};

#[cfg(not(any(test, feature = "test-support")))]
pub const MAX_RESET_CONFIRMATION_FINGERPRINT_ENTRIES: usize = 100_000;
#[cfg(any(test, feature = "test-support"))]
pub const MAX_RESET_CONFIRMATION_FINGERPRINT_ENTRIES: usize = 64;
#[cfg(not(any(test, feature = "test-support")))]
pub const MAX_RESET_CONFIRMATION_FINGERPRINT_BYTES: u64 = 512 * 1024 * 1024;
#[cfg(any(test, feature = "test-support"))]
pub const MAX_RESET_CONFIRMATION_FINGERPRINT_BYTES: u64 = 2 * 1024 * 1024;
#[cfg(not(any(test, feature = "test-support")))]
pub const MAX_RESET_CONFIRMATION_FINGERPRINT_MANIFEST_BYTES: usize = 16 * 1024 * 1024;
#[cfg(any(test, feature = "test-support"))]
pub const MAX_RESET_CONFIRMATION_FINGERPRINT_MANIFEST_BYTES: usize = 1024;

#[cfg(any(test, feature = "test-support"))]
pub static RESET_RENAME_SYNC_FAILURE_ROOT: std::sync::Mutex<Option<PathBuf>> =
    std::sync::Mutex::new(None);
#[cfg(any(test, feature = "test-support"))]
pub static RESET_DELETE_AFTER_MANIFEST_FILE: std::sync::Mutex<Option<(PathBuf, PathBuf)>> =
    std::sync::Mutex::new(None);
#[cfg(any(test, feature = "test-support"))]
pub static RESET_DELETE_AFTER_CHILD_VERIFY_FILE: std::sync::Mutex<Option<PathBuf>> =
    std::sync::Mutex::new(None);
#[cfg(any(test, feature = "test-support"))]
pub static RESET_UNSUPPORTED_CHECKED_DELETION_ROOT: std::sync::Mutex<Option<PathBuf>> =
    std::sync::Mutex::new(None);
#[cfg(any(test, feature = "test-support"))]
pub static RESET_RECREATE_SESSION_DIR_AFTER_STAGING: std::sync::Mutex<Option<PathBuf>> =
    std::sync::Mutex::new(None);

pub fn persistent_session_state_dir(root: &Path, session_name: &str) -> PathBuf {
    platform::normalize_filesystem_path(root.join(session_storage_component(session_name)))
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PendingSessionResetKind {
    Session,
    TerminalHosts,
}

pub fn pending_session_reset_kind(rest: &str) -> Option<PendingSessionResetKind> {
    let (kind, reset_id) = if let Some(reset_id) = rest.strip_prefix("session-") {
        (PendingSessionResetKind::Session, reset_id)
    } else {
        let reset_id = rest.strip_prefix("terminal-hosts-")?;
        (PendingSessionResetKind::TerminalHosts, reset_id)
    };
    is_canonical_reset_uuid_v4(reset_id).then_some(kind)
}

pub fn is_canonical_reset_uuid_v4(value: &str) -> bool {
    let Ok(bytes): Result<&[u8; 36], _> = value.as_bytes().try_into() else {
        return false;
    };
    let [
        _,
        _,
        _,
        _,
        _,
        _,
        _,
        _,
        b'-',
        _,
        _,
        _,
        _,
        b'-',
        b'4',
        _,
        _,
        _,
        b'-',
        variant,
        _,
        _,
        _,
        b'-',
        ..,
    ] = *bytes
    else {
        return false;
    };
    matches!(variant, b'8' | b'9' | b'a' | b'b')
        && bytes.iter().enumerate().all(|(index, byte)| {
            matches!(index, 8 | 13 | 18 | 23) || matches!(*byte, b'0'..=b'9' | b'a'..=b'f')
        })
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PendingSessionResetDir {
    pub path: PathBuf,
    pub kind: PendingSessionResetKind,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ResetConfirmationSnapshot {
    pub confirm_reset: String,
    pub session_fingerprint: String,
    pub terminal_host_fingerprint: String,
    pub pending_reset_dir_fingerprints: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ResetDirectoryManifest {
    fingerprint: String,
    entries: HashSet<String>,
}

pub fn pending_session_reset_dirs(
    root: &Path,
    session_name: &str,
) -> anyhow::Result<Vec<PendingSessionResetDir>> {
    if !workspace_state_root_exists(root)? {
        return Ok(Vec::new());
    }

    let root_device = reset_root_device(root)?;
    let storage_component = session_storage_component(session_name);
    let prefix = format!("{RESET_DIR_HEAD}{storage_component}-");
    let mut reset_dirs = Vec::new();
    for entry in fs::read_dir(root)
        .with_context(|| format!("read workspace state root {}", root.display()))?
    {
        let entry = entry?;
        let file_name = entry.file_name();
        let Some(file_name) = file_name.to_str() else {
            continue;
        };
        let Some(rest) =
            file_name.strip_prefix(&prefix).and_then(|s| s.strip_suffix(RESET_DIR_TAIL))
        else {
            continue;
        };
        let Some(kind) = pending_session_reset_kind(rest) else {
            continue;
        };
        let path = platform::normalize_filesystem_path(entry.path());
        let metadata = fs::symlink_metadata(&path)
            .with_context(|| format!("inspect private reset path {}", path.display()))?;
        if !metadata.file_type().is_dir() {
            anyhow::bail!("private reset path is not a directory: {}", path.display());
        }
        ensure_reset_device_boundary(&path, root_device, reset_metadata_device(&metadata))?;
        reset_dirs.push(PendingSessionResetDir { path, kind });
    }
    reset_dirs.sort_by(|left, right| left.path.cmp(&right.path));
    Ok(reset_dirs)
}

pub fn workspace_state_root_exists(root: &Path) -> anyhow::Result<bool> {
    let metadata = match fs::symlink_metadata(root) {
        Ok(metadata) => metadata,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(false),
        Err(error) => {
            return Err(error)
                .with_context(|| format!("inspect workspace state root {}", root.display()));
        }
    };
    if metadata.file_type().is_symlink() {
        anyhow::bail!("workspace state root must not be a symbolic link: {}", root.display());
    }
    if !metadata.file_type().is_dir() {
        anyhow::bail!("workspace state root is not a directory: {}", root.display());
    }
    Ok(true)
}

pub fn validate_session_reset_dir(path: &Path) -> anyhow::Result<bool> {
    validate_reset_child_dir(path, "workspace session state path")
}

pub fn validate_terminal_host_reset_dir(path: &Path) -> anyhow::Result<bool> {
    validate_reset_child_dir(path, "terminal host state path")
}

pub fn validate_reset_child_dir(path: &Path, label: &str) -> anyhow::Result<bool> {
    let metadata = match fs::symlink_metadata(path) {
        Ok(metadata) => metadata,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(false),
        Err(error) => {
            return Err(error).with_context(|| format!("inspect {label} {}", path.display()));
        }
    };
    if !metadata.file_type().is_dir() {
        anyhow::bail!("{label} is not a directory: {}", path.display());
    }
    Ok(true)
}

pub fn rename_session_dir_for_reset(
    root: &Path,
    session_name: &str,
    session_dir: &Path,
    expected_fingerprint: &str,
) -> anyhow::Result<PathBuf> {
    rename_reset_dir_for_deletion(
        root,
        session_name,
        "session",
        "workspace session state",
        session_dir,
        expected_fingerprint,
    )
}

pub fn rename_terminal_host_dir_for_reset(
    root: &Path,
    session_name: &str,
    terminal_host_root: &Path,
    expected_fingerprint: &str,
) -> anyhow::Result<PathBuf> {
    rename_reset_dir_for_deletion(
        root,
        session_name,
        "terminal-hosts",
        "terminal host state",
        terminal_host_root,
        expected_fingerprint,
    )
}

pub fn rename_reset_dir_for_deletion(
    root: &Path,
    session_name: &str,
    kind: &str,
    label: &str,
    source: &Path,
    expected_fingerprint: &str,
) -> anyhow::Result<PathBuf> {
    let storage_component = session_storage_component(session_name);
    for _ in 0..16 {
        let candidate = platform::normalize_filesystem_path(root.join(format!(
            "{RESET_DIR_HEAD}{storage_component}-{kind}-{}{RESET_DIR_TAIL}",
            try_new_uuid_v4()?
        )));
        ensure_reset_dir_fingerprint(source, kind, expected_fingerprint)?;
        match fs::rename(source, &candidate) {
            Ok(()) => {
                if let Err(error) =
                    ensure_reset_dir_fingerprint(&candidate, kind, expected_fingerprint)
                {
                    let _ = fs::rename(&candidate, source);
                    return Err(error);
                }
                sync_private_reset_rename(root, &candidate, label)?;
                return Ok(candidate);
            }
            Err(error) if error.kind() == std::io::ErrorKind::AlreadyExists => continue,
            Err(error) => {
                return Err(error).with_context(|| {
                    format!(
                        "move {label} {} to private reset path {}",
                        source.display(),
                        candidate.display()
                    )
                });
            }
        }
    }
    anyhow::bail!("could not allocate private reset path for {label} {}", source.display())
}

pub fn sync_private_reset_rename(root: &Path, candidate: &Path, label: &str) -> anyhow::Result<()> {
    #[cfg(any(test, feature = "test-support"))]
    {
        let mut failure_root = RESET_RENAME_SYNC_FAILURE_ROOT.lock().recover_poison();
        if failure_root.as_deref() == Some(root) {
            *failure_root = None;
            anyhow::bail!("injected private reset rename sync failure");
        }
    }
    platform::sync_directory(root)
        .with_context(|| format!("sync private reset path for {label} {}", candidate.display()))
}

pub fn ensure_reset_dir_fingerprint(
    path: &Path,
    fingerprint_label: &str,
    expected_fingerprint: &str,
) -> anyhow::Result<()> {
    let mut budget = ResetFingerprintBudget::default();
    let current = reset_dir_fingerprint(fingerprint_label, path, &mut budget)?;
    if current == expected_fingerprint {
        return Ok(());
    }
    anyhow::bail!("reset path changed during reset: {}", path.display());
}

pub fn require_reset_confirmation(
    state_root: &Path,
    session_name: &str,
    session_dir: &Path,
    terminal_host_root: &Path,
    pending_reset_dirs: &[PendingSessionResetDir],
    confirm_reset: Option<&str>,
) -> anyhow::Result<ResetConfirmationSnapshot> {
    let confirmation = reset_confirmation_snapshot(
        state_root,
        session_name,
        session_dir,
        terminal_host_root,
        pending_reset_dirs,
    )?;
    if confirm_reset == Some(confirmation.confirm_reset.as_str()) {
        return Ok(confirmation);
    }
    anyhow::bail!("reset confirmation is required");
}

pub fn reset_confirmation_snapshot(
    state_root: &Path,
    session_name: &str,
    session_dir: &Path,
    terminal_host_root: &Path,
    pending_reset_dirs: &[PendingSessionResetDir],
) -> anyhow::Result<ResetConfirmationSnapshot> {
    let mut hash = Sha256::new();
    let mut budget = ResetFingerprintBudget::default();
    update_reset_confirmation_part(&mut hash, "cmux-session-reset-v1");
    update_reset_confirmation_part(&mut hash, session_name);
    update_reset_confirmation_part(&mut hash, &canonical_reset_path_token(state_root));
    update_reset_confirmation_part(&mut hash, &canonical_reset_path_token(session_dir));
    update_reset_confirmation_part(&mut hash, &canonical_reset_path_token(terminal_host_root));
    let session_fingerprint = session_reset_target_fingerprint(session_dir, &mut budget)?;
    update_reset_confirmation_part(&mut hash, &session_fingerprint);
    let terminal_host_fingerprint =
        reset_dir_fingerprint("terminal-hosts", terminal_host_root, &mut budget)?;
    update_reset_confirmation_part(&mut hash, &terminal_host_fingerprint);
    let mut pending_reset_dir_fingerprints = Vec::with_capacity(pending_reset_dirs.len());
    for reset_dir in pending_reset_dirs {
        update_reset_confirmation_part(&mut hash, &canonical_reset_path_token(&reset_dir.path));
        let fingerprint = reset_dir_fingerprint("pending", &reset_dir.path, &mut budget)?;
        update_reset_confirmation_part(&mut hash, &fingerprint);
        pending_reset_dir_fingerprints.push(fingerprint);
    }
    let digest = hash.finalize();
    Ok(ResetConfirmationSnapshot {
        confirm_reset: crate::sqlite_open::hex_lower(digest.get(..12).unwrap_or_default()),
        session_fingerprint,
        terminal_host_fingerprint,
        pending_reset_dir_fingerprints,
    })
}

pub fn update_reset_confirmation_part(hash: &mut Sha256, value: &str) {
    hash.update(value.len().to_le_bytes());
    hash.update(value.as_bytes());
}

pub fn canonical_reset_path_token(path: &Path) -> String {
    let path = path.canonicalize().unwrap_or_else(|_| path.to_path_buf());
    reset_path_token(&path)
}

#[cfg(unix)]
pub fn reset_path_token(path: &Path) -> String {
    use std::os::unix::ffi::OsStrExt;

    let bytes = path.as_os_str().as_bytes();
    let mut out =
        String::with_capacity("unix-hex:".len().saturating_add(bytes.len().saturating_mul(2)));
    out.push_str("unix-hex:");
    crate::sqlite_open::push_hex_lower(&mut out, bytes);
    out
}

#[cfg(windows)]
pub fn reset_path_token(path: &Path) -> String {
    use std::os::windows::ffi::OsStrExt;

    let mut bytes = Vec::new();
    for unit in path.as_os_str().encode_wide() {
        bytes.extend_from_slice(&unit.to_le_bytes());
    }
    format!("windows-utf16le-hex:{}", hex_bytes(&bytes))
}

#[cfg(all(not(unix), not(windows)))]
pub fn reset_path_token(path: &Path) -> String {
    format!("display:{}", path.display())
}

pub fn hex_bytes(bytes: &[u8]) -> String {
    crate::sqlite_open::hex_lower(bytes)
}

pub fn reset_manifest_path_key(relative_path: &Path) -> String {
    reset_path_token(relative_path)
}

pub fn session_reset_target_fingerprint(
    session_dir: &Path,
    budget: &mut ResetFingerprintBudget,
) -> anyhow::Result<String> {
    reset_dir_fingerprint("session", session_dir, budget)
}

pub fn reset_dir_fingerprint(
    label: &str,
    path: &Path,
    budget: &mut ResetFingerprintBudget,
) -> anyhow::Result<String> {
    Ok(reset_dir_manifest(label, path, budget)?.fingerprint)
}

pub fn reset_dir_manifest(
    label: &str,
    path: &Path,
    budget: &mut ResetFingerprintBudget,
) -> anyhow::Result<ResetDirectoryManifest> {
    let mut entries = Vec::new();
    collect_reset_path_fingerprints(
        path,
        Path::new("."),
        reset_ignored_root_child(label),
        reset_stable_root_identity(label),
        None,
        budget,
        &mut entries,
    )?;
    entries.sort();
    let fingerprint = format!("{label}:{}", entries.join(","));
    Ok(ResetDirectoryManifest { fingerprint, entries: entries.into_iter().collect() })
}

pub fn reset_ignored_root_child(label: &str) -> Option<&'static str> {
    match label {
        "session" => Some(SESSION_WRITER_LOCK_FILE),
        "terminal-hosts" => Some(TERMINAL_HOST_PUBLICATION_LOCK_FILE),
        _ => None,
    }
}

pub fn reset_stable_root_identity(label: &str) -> bool {
    matches!(label, "session" | "terminal-hosts")
}

#[derive(Default)]
pub struct ResetFingerprintBudget {
    entries: usize,
    bytes: u64,
    manifest_bytes: usize,
}

impl ResetFingerprintBudget {
    fn add_entry(&mut self, path: &Path) -> anyhow::Result<()> {
        self.entries = self.entries.saturating_add(1);
        if self.entries > MAX_RESET_CONFIRMATION_FINGERPRINT_ENTRIES {
            return Err(reset_confirmation_scan_limit_error("paths", path));
        }
        Ok(())
    }

    fn add_manifest_bytes(&mut self, path: &Path, bytes: usize) -> anyhow::Result<()> {
        self.manifest_bytes = self.manifest_bytes.saturating_add(bytes);
        if self.manifest_bytes > MAX_RESET_CONFIRMATION_FINGERPRINT_MANIFEST_BYTES {
            return Err(reset_confirmation_scan_limit_error("manifest bytes", path));
        }
        Ok(())
    }

    fn check_queued_child(&self, queued_children: usize, path: &Path) -> anyhow::Result<()> {
        if self.entries.saturating_add(queued_children).saturating_add(1)
            > MAX_RESET_CONFIRMATION_FINGERPRINT_ENTRIES
        {
            return Err(reset_confirmation_scan_limit_error("paths", path));
        }
        Ok(())
    }

    fn add_file_bytes(&mut self, path: &Path, bytes: u64) -> anyhow::Result<()> {
        self.bytes = self.bytes.saturating_add(bytes);
        if self.bytes > MAX_RESET_CONFIRMATION_FINGERPRINT_BYTES {
            return Err(reset_confirmation_scan_limit_error("bytes", path));
        }
        Ok(())
    }
}

pub fn reset_confirmation_scan_limit_error(unit: &str, path: &Path) -> anyhow::Error {
    let limit = match unit {
        "paths" => MAX_RESET_CONFIRMATION_FINGERPRINT_ENTRIES.to_string(),
        "bytes" => MAX_RESET_CONFIRMATION_FINGERPRINT_BYTES.to_string(),
        "manifest bytes" => MAX_RESET_CONFIRMATION_FINGERPRINT_MANIFEST_BYTES.to_string(),
        _ => "configured".to_string(),
    };
    anyhow::anyhow!(
        "reset confirmation scan exceeds {limit} {unit}; scoped state is too large to reset safely: {}",
        path.display()
    )
}

pub fn collect_reset_path_fingerprints(
    path: &Path,
    relative_path: &Path,
    ignored_root_child: Option<&str>,
    stable_root_identity: bool,
    root_device: Option<u64>,
    budget: &mut ResetFingerprintBudget,
    entries: &mut Vec<String>,
) -> anyhow::Result<()> {
    let metadata = match fs::symlink_metadata(path) {
        Ok(metadata) => metadata,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
            push_reset_manifest_entry(
                entries,
                format!("{}=missing", reset_manifest_path_key(relative_path)),
                budget,
                path,
            )?;
            return Ok(());
        }
        Err(error) => {
            return Err(error).with_context(|| format!("inspect reset path {}", path.display()));
        }
    };
    let current_device = reset_metadata_device(&metadata);
    let root_device = root_device.or(current_device);
    ensure_reset_device_boundary(path, root_device, current_device)?;
    budget.add_entry(path)?;
    let entry = format!(
        "{}={}",
        reset_manifest_path_key(relative_path),
        reset_path_fingerprint(
            path,
            &metadata,
            budget,
            stable_root_identity && relative_path == Path::new("."),
        )?
    );
    push_reset_manifest_entry(entries, entry, budget, path)?;
    if !metadata.file_type().is_dir() {
        return Ok(());
    }
    let mut child_paths = Vec::new();
    for entry in
        fs::read_dir(path).with_context(|| format!("read reset path {}", path.display()))?
    {
        let child_path = entry?.path();
        let child_name = child_path.file_name().ok_or_else(|| {
            anyhow::anyhow!("reset path has no file name: {}", child_path.display())
        })?;
        if relative_path == Path::new(".")
            && ignored_root_child.is_some_and(|ignored| child_name == std::ffi::OsStr::new(ignored))
        {
            continue;
        }
        budget.check_queued_child(child_paths.len(), &child_path)?;
        child_paths.push(child_path);
    }
    child_paths.sort();
    for child_path in child_paths {
        let child_name = child_path.file_name().ok_or_else(|| {
            anyhow::anyhow!("reset path has no file name: {}", child_path.display())
        })?;
        collect_reset_path_fingerprints(
            &child_path,
            &relative_path.join(Path::new(child_name)),
            ignored_root_child,
            stable_root_identity,
            root_device,
            budget,
            entries,
        )?;
    }
    Ok(())
}

pub fn push_reset_manifest_entry(
    entries: &mut Vec<String>,
    entry: String,
    budget: &mut ResetFingerprintBudget,
    path: &Path,
) -> anyhow::Result<()> {
    budget.add_manifest_bytes(path, entry.len())?;
    entries.push(entry);
    Ok(())
}

pub fn ensure_reset_device_boundary(
    path: &Path,
    root_device: Option<u64>,
    current_device: Option<u64>,
) -> anyhow::Result<()> {
    if let (Some(root_device), Some(current_device)) = (root_device, current_device)
        && current_device != root_device
    {
        anyhow::bail!("reset path crosses filesystem boundary: {}", path.display());
    }
    Ok(())
}

#[cfg(unix)]
pub fn reset_metadata_device(metadata: &fs::Metadata) -> Option<u64> {
    use std::os::unix::fs::MetadataExt;

    Some(metadata.dev())
}

pub fn reset_root_device(root: &Path) -> anyhow::Result<Option<u64>> {
    let metadata = fs::metadata(root)
        .with_context(|| format!("inspect workspace state root {}", root.display()))?;
    Ok(reset_metadata_device(&metadata))
}

#[cfg(not(unix))]
pub fn reset_metadata_device(_metadata: &fs::Metadata) -> Option<u64> {
    None
}

#[cfg(unix)]
pub fn remove_reset_dir_all(
    path: &Path,
    label: &str,
    fingerprint_label: &str,
    expected_fingerprint: &str,
) -> anyhow::Result<()> {
    use std::os::unix::fs::{MetadataExt, OpenOptionsExt};

    let mut budget = ResetFingerprintBudget::default();
    let manifest = reset_dir_manifest(fingerprint_label, path, &mut budget)?;
    if manifest.fingerprint != expected_fingerprint {
        anyhow::bail!("reset path changed during reset: {}", path.display());
    }
    #[cfg(any(test, feature = "test-support"))]
    {
        let mut injected_file = RESET_DELETE_AFTER_MANIFEST_FILE.lock().recover_poison();
        if injected_file.as_ref().is_some_and(|(target, _)| target == path)
            && let Some((_, file_path)) = injected_file.take()
        {
            fs::write(&file_path, b"late")
                .with_context(|| format!("write injected reset file {}", file_path.display()))?;
        }
    }
    let directory = OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_CLOEXEC | libc::O_DIRECTORY | libc::O_NOFOLLOW)
        .open(path)
        .with_context(|| format!("open {label} {}", path.display()))?;
    let metadata =
        directory.metadata().with_context(|| format!("inspect {label} {}", path.display()))?;
    if !metadata.file_type().is_dir() {
        anyhow::bail!("{label} is not a directory: {}", path.display());
    }
    let root_device = metadata.dev();
    let root_inode = metadata.ino();
    remove_reset_dir_children_from_handle(
        &directory,
        path,
        Path::new("."),
        label,
        root_device,
        &manifest.entries,
        reset_ignored_root_child(fingerprint_label),
    )?;
    let current = fs::symlink_metadata(path)
        .with_context(|| format!("inspect {label} {}", path.display()))?;
    if !current.file_type().is_dir() || current.dev() != root_device || current.ino() != root_inode
    {
        anyhow::bail!("reset path changed during reset: {}", path.display());
    }
    fs::remove_dir(path).with_context(|| format!("remove {label} {}", path.display()))
}

#[cfg(unix)]
pub fn remove_reset_dir_children_from_handle(
    directory: &File,
    display_path: &Path,
    relative_path: &Path,
    label: &str,
    root_device: u64,
    expected_entries: &HashSet<String>,
    ignored_root_child: Option<&str>,
) -> anyhow::Result<()> {
    use std::os::fd::AsRawFd;
    use std::os::unix::fs::MetadataExt;

    let mut children = reset_dir_child_names(directory, display_path, label)?;
    children.sort();

    for child_name in children {
        let child_display = display_path.join(&child_name);
        let child_relative = relative_path.join(&child_name);
        let child_stat = match reset_child_stat(directory.as_raw_fd(), &child_name, &child_display)
        {
            Ok(child_stat) => child_stat,
            Err(error)
                if error
                    .downcast_ref::<std::io::Error>()
                    .is_some_and(|error| error.kind() == std::io::ErrorKind::NotFound) =>
            {
                continue;
            }
            Err(error) => return Err(error),
        };
        let child_device = reset_stat_device(&child_stat);
        ensure_reset_device_boundary(&child_display, Some(root_device), Some(child_device))?;
        ensure_reset_manifest_entry(
            directory.as_raw_fd(),
            &child_name,
            &child_relative,
            &child_display,
            &child_stat,
            expected_entries,
            ignored_root_child,
        )?;
        #[cfg(any(test, feature = "test-support"))]
        inject_reset_delete_child_replacement(&child_display)?;
        let staged_child = stage_reset_child_for_deletion(
            directory.as_raw_fd(),
            &child_name,
            &child_display,
            &child_stat,
        )?;
        if let Err(error) = ensure_reset_manifest_entry(
            directory.as_raw_fd(),
            &staged_child.name,
            &child_relative,
            &staged_child.display_path,
            &staged_child.stat,
            expected_entries,
            ignored_root_child,
        ) {
            return Err(restore_changed_reset_child(
                directory.as_raw_fd(),
                &staged_child.name,
                &child_name,
                &staged_child.display_path,
                &child_display,
                error,
            ));
        }
        if reset_stat_is_dir(&staged_child.stat) {
            let child_directory = open_reset_child_dir(
                directory.as_raw_fd(),
                &staged_child.name,
                &staged_child.display_path,
            )?;
            let opened = child_directory.metadata().with_context(|| {
                format!("inspect {label} {}", staged_child.display_path.display())
            })?;
            if !opened.file_type().is_dir()
                || opened.dev() != reset_stat_device(&staged_child.stat)
                || opened.ino() != reset_stat_inode(&staged_child.stat)
            {
                anyhow::bail!(
                    "reset path changed during reset: {}",
                    staged_child.display_path.display()
                );
            }
            remove_reset_dir_children_from_handle(
                &child_directory,
                &staged_child.display_path,
                &child_relative,
                label,
                root_device,
                expected_entries,
                ignored_root_child,
            )?;
            let current = reset_child_stat(
                directory.as_raw_fd(),
                &staged_child.name,
                &staged_child.display_path,
            )?;
            if !reset_stat_is_dir(&current)
                || reset_stat_device(&current) != reset_stat_device(&staged_child.stat)
                || reset_stat_inode(&current) != reset_stat_inode(&staged_child.stat)
            {
                anyhow::bail!(
                    "reset path changed during reset: {}",
                    staged_child.display_path.display()
                );
            }
            reset_unlink_child(
                directory.as_raw_fd(),
                &staged_child.name,
                &staged_child.display_path,
                libc::AT_REMOVEDIR,
            )?;
        } else {
            reset_unlink_child(
                directory.as_raw_fd(),
                &staged_child.name,
                &staged_child.display_path,
                0,
            )?;
        }
    }
    let remaining = reset_dir_child_names(directory, display_path, label)?;
    if !remaining.is_empty() {
        anyhow::bail!("reset path changed during reset: {}", display_path.display());
    }
    Ok(())
}

mod platform_fs;
pub use platform_fs::*;
