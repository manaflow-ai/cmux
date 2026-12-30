use super::*;

#[cfg(all(unix, any(test, feature = "test-support")))]
pub fn inject_reset_delete_child_replacement(path: &Path) -> anyhow::Result<()> {
    let mut replacement = RESET_DELETE_AFTER_CHILD_VERIFY_FILE.lock().recover_poison();
    if replacement.as_ref() != Some(&path.to_path_buf()) {
        return Ok(());
    }
    *replacement = None;
    fs::remove_file(path)
        .with_context(|| format!("remove injected reset file {}", path.display()))?;
    fs::write(path, b"replacement")
        .with_context(|| format!("write injected reset file {}", path.display()))?;
    Ok(())
}

#[cfg(any(test, feature = "test-support"))]
pub fn inject_reset_recreated_session_dir_after_staging(path: &Path) -> anyhow::Result<()> {
    let mut injected = RESET_RECREATE_SESSION_DIR_AFTER_STAGING.lock().recover_poison();
    let Some(session_dir) = injected.take() else {
        return Ok(());
    };
    if session_dir != path {
        *injected = Some(session_dir);
        return Ok(());
    }
    fs::create_dir_all(&session_dir)
        .with_context(|| format!("recreate injected session dir {}", session_dir.display()))?;
    fs::write(session_dir.join(SESSION_WRITER_LOCK_FILE), b"recreated")
        .with_context(|| format!("write injected session lock {}", session_dir.display()))?;
    fs::write(session_dir.join("recreated-sidecar"), b"new")
        .with_context(|| format!("write injected session sidecar {}", session_dir.display()))?;
    Ok(())
}

#[cfg(unix)]
pub struct ResetStagedChild {
    pub name: std::ffi::OsString,
    pub display_path: PathBuf,
    pub stat: libc::stat,
}

#[cfg(unix)]
pub fn stage_reset_child_for_deletion(
    parent_fd: std::os::fd::RawFd,
    name: &std::ffi::OsStr,
    display_path: &Path,
    expected: &libc::stat,
) -> anyhow::Result<ResetStagedChild> {
    for _ in 0..16 {
        let private_name =
            std::ffi::OsString::from(format!(".reset-delete-{}.entry", try_new_uuid_v4()?));
        let private_display = display_path.with_file_name(&private_name);
        match reset_rename_child_exclusive(
            parent_fd,
            name,
            &private_name,
            display_path,
            &private_display,
        ) {
            Ok(()) => {
                let stat = reset_child_stat(parent_fd, &private_name, &private_display)?;
                if reset_stat_device(&stat) != reset_stat_device(expected)
                    || reset_stat_inode(&stat) != reset_stat_inode(expected)
                    || reset_stat_kind(&stat) != reset_stat_kind(expected)
                {
                    let error = anyhow::anyhow!(
                        "reset path changed during reset: {}",
                        display_path.display()
                    );
                    return Err(restore_changed_reset_child(
                        parent_fd,
                        &private_name,
                        name,
                        &private_display,
                        display_path,
                        error,
                    ));
                }
                return Ok(ResetStagedChild {
                    name: private_name,
                    display_path: private_display,
                    stat,
                });
            }
            Err(error)
                if error
                    .downcast_ref::<std::io::Error>()
                    .is_some_and(|error| error.kind() == std::io::ErrorKind::AlreadyExists) =>
            {
                continue;
            }
            Err(error) => return Err(error),
        }
    }
    anyhow::bail!("could not allocate private reset path for {}", display_path.display())
}

#[cfg(unix)]
pub fn restore_changed_reset_child(
    parent_fd: std::os::fd::RawFd,
    private_name: &std::ffi::OsStr,
    original_name: &std::ffi::OsStr,
    private_display: &Path,
    original_display: &Path,
    verification_error: anyhow::Error,
) -> anyhow::Error {
    match reset_rename_child_exclusive(
        parent_fd,
        private_name,
        original_name,
        private_display,
        original_display,
    ) {
        Ok(()) => verification_error,
        Err(restore_error) => anyhow::anyhow!(
            "{verification_error:#}; failed to restore changed reset path {}: {restore_error:#}",
            original_display.display()
        ),
    }
}

#[cfg(unix)]
pub fn ensure_reset_manifest_entry(
    parent_fd: std::os::fd::RawFd,
    name: &std::ffi::OsStr,
    relative_path: &Path,
    display_path: &Path,
    stat: &libc::stat,
    expected_entries: &HashSet<String>,
    ignored_root_child: Option<&str>,
) -> anyhow::Result<()> {
    if let Some(ignored) = ignored_root_child
        && relative_path == Path::new(".").join(ignored)
    {
        return Ok(());
    }
    let mut budget = ResetFingerprintBudget::default();
    let entry = reset_child_fingerprint_entry(
        parent_fd,
        name,
        relative_path,
        display_path,
        stat,
        &mut budget,
    )?;
    if expected_entries.contains(&entry) {
        return Ok(());
    }
    anyhow::bail!("reset path changed during reset: {}", display_path.display());
}

#[cfg(unix)]
pub fn reset_child_fingerprint_entry(
    parent_fd: std::os::fd::RawFd,
    name: &std::ffi::OsStr,
    relative_path: &Path,
    display_path: &Path,
    stat: &libc::stat,
    budget: &mut ResetFingerprintBudget,
) -> anyhow::Result<String> {
    let mut fingerprint = reset_stat_metadata_fingerprint(stat);
    if reset_stat_is_file(stat) {
        fingerprint.push_str(";sha256=");
        fingerprint.push_str(&reset_child_file_content_sha256(
            parent_fd,
            name,
            display_path,
            stat,
            budget,
        )?);
    }
    Ok(format!("{}={fingerprint}", reset_manifest_path_key(relative_path)))
}

#[cfg(unix)]
pub fn reset_child_file_content_sha256(
    parent_fd: std::os::fd::RawFd,
    name: &std::ffi::OsStr,
    display_path: &Path,
    expected: &libc::stat,
    budget: &mut ResetFingerprintBudget,
) -> anyhow::Result<String> {
    let mut file = open_reset_child_file(parent_fd, name, display_path)?;
    let opened = file
        .metadata()
        .with_context(|| format!("inspect reset file {}", display_path.display()))?;
    if reset_metadata_fingerprint(&opened) != reset_stat_metadata_fingerprint(expected) {
        anyhow::bail!("reset path changed during fingerprint: {}", display_path.display());
    }
    let mut hash = Sha256::new();
    let mut buffer = [0_u8; 8192];
    loop {
        let read = file.read(&mut buffer).with_context(|| {
            format!("read reset file for fingerprint {}", display_path.display())
        })?;
        if read == 0 {
            break;
        }
        budget.add_file_bytes(display_path, read as u64)?;
        if let Some(chunk) = buffer.get(..read) {
            hash.update(chunk);
        }
    }
    let current = reset_child_stat(parent_fd, name, display_path)?;
    if reset_stat_metadata_fingerprint(&current) != reset_stat_metadata_fingerprint(expected) {
        anyhow::bail!("reset path changed during fingerprint: {}", display_path.display());
    }
    Ok(hex_sha256(hash.finalize().into()))
}

#[cfg(unix)]
pub struct ResetDirStream(*mut libc::DIR);

#[cfg(unix)]
impl Drop for ResetDirStream {
    fn drop(&mut self) {
        // SAFETY: fdopendir returned this DIR pointer and ownership belongs to this guard.
        unsafe {
            libc::closedir(self.0);
        }
    }
}

#[cfg(unix)]
pub fn reset_dir_child_names(
    directory: &File,
    display_path: &Path,
    label: &str,
) -> anyhow::Result<Vec<std::ffi::OsString>> {
    use std::os::fd::AsRawFd;
    use std::os::unix::ffi::OsStrExt;

    // SAFETY: dup only duplicates this valid directory file descriptor.
    let duplicate = unsafe { libc::dup(directory.as_raw_fd()) };
    if duplicate < 0 {
        return Err(std::io::Error::last_os_error())
            .with_context(|| format!("read {label} {}", display_path.display()));
    }
    // SAFETY: fdopendir takes ownership of the duplicated descriptor on success.
    let raw_stream = unsafe { libc::fdopendir(duplicate) };
    if raw_stream.is_null() {
        let error = std::io::Error::last_os_error();
        // SAFETY: fdopendir did not take ownership when it failed.
        unsafe {
            libc::close(duplicate);
        }
        return Err(error).with_context(|| format!("read {label} {}", display_path.display()));
    }
    let stream = ResetDirStream(raw_stream);
    // fdopendir takes a duplicated descriptor, but dup shares the directory
    // cursor with the original file description. Rewind every scan so repeated
    // safety passes cannot inherit an end-of-directory cursor.
    // SAFETY: stream owns a valid DIR pointer.
    unsafe {
        libc::rewinddir(stream.0);
    }
    let mut names = Vec::new();
    loop {
        set_reset_readdir_errno(0);
        // SAFETY: stream owns a valid DIR pointer for the duration of this loop.
        let entry = unsafe { libc::readdir(stream.0) };
        if entry.is_null() {
            let errno = reset_readdir_errno();
            if errno == 0 {
                break;
            }
            return Err(std::io::Error::from_raw_os_error(errno))
                .with_context(|| format!("read {label} {}", display_path.display()));
        }
        // SAFETY: d_name is a nul-terminated C string for a live dirent.
        let name = unsafe { std::ffi::CStr::from_ptr((*entry).d_name.as_ptr()) };
        let name = name.to_bytes();
        if name == b"." || name == b".." {
            continue;
        }
        names.push(std::ffi::OsStr::from_bytes(name).to_os_string());
    }
    Ok(names)
}

#[cfg(any(target_os = "linux", target_os = "android"))]
pub fn set_reset_readdir_errno(value: libc::c_int) {
    // SAFETY: libc returns this thread's writable errno location.
    unsafe { *libc::__errno_location() = value };
}

#[cfg(any(target_os = "linux", target_os = "android"))]
pub fn reset_readdir_errno() -> libc::c_int {
    // SAFETY: libc returns this thread's readable errno location.
    unsafe { *libc::__errno_location() }
}

#[cfg(any(target_vendor = "apple", target_os = "freebsd", target_os = "dragonfly"))]
pub fn set_reset_readdir_errno(value: libc::c_int) {
    // SAFETY: libc returns this thread's writable errno location.
    unsafe { *libc::__error() = value };
}

#[cfg(any(target_vendor = "apple", target_os = "freebsd", target_os = "dragonfly"))]
pub fn reset_readdir_errno() -> libc::c_int {
    // SAFETY: libc returns this thread's readable errno location.
    unsafe { *libc::__error() }
}

#[cfg(any(target_os = "netbsd", target_os = "openbsd"))]
pub fn set_reset_readdir_errno(value: libc::c_int) {
    // SAFETY: libc returns this thread's writable errno location.
    unsafe { *libc::__errno() = value };
}

#[cfg(any(target_os = "netbsd", target_os = "openbsd"))]
pub fn reset_readdir_errno() -> libc::c_int {
    // SAFETY: libc returns this thread's readable errno location.
    unsafe { *libc::__errno() }
}

#[cfg(any(target_os = "solaris", target_os = "illumos"))]
pub fn set_reset_readdir_errno(value: libc::c_int) {
    // SAFETY: libc returns this thread's writable errno location.
    unsafe { *libc::___errno() = value };
}

#[cfg(any(target_os = "solaris", target_os = "illumos"))]
pub fn reset_readdir_errno() -> libc::c_int {
    // SAFETY: libc returns this thread's readable errno location.
    unsafe { *libc::___errno() }
}

#[cfg(all(
    unix,
    not(any(
        target_os = "linux",
        target_os = "android",
        target_vendor = "apple",
        target_os = "freebsd",
        target_os = "dragonfly",
        target_os = "netbsd",
        target_os = "openbsd",
        target_os = "solaris",
        target_os = "illumos"
    ))
))]
pub fn set_reset_readdir_errno(_value: libc::c_int) {}

#[cfg(all(
    unix,
    not(any(
        target_os = "linux",
        target_os = "android",
        target_vendor = "apple",
        target_os = "freebsd",
        target_os = "dragonfly",
        target_os = "netbsd",
        target_os = "openbsd",
        target_os = "solaris",
        target_os = "illumos"
    ))
))]
pub fn reset_readdir_errno() -> libc::c_int {
    0
}

#[cfg(unix)]
pub fn open_reset_child_file(
    parent_fd: std::os::fd::RawFd,
    name: &std::ffi::OsStr,
    display_path: &Path,
) -> anyhow::Result<File> {
    use std::os::fd::FromRawFd;

    let name = reset_child_c_string(name, display_path)?;
    loop {
        // SAFETY: openat reads a nul-terminated child name relative to a valid parent directory fd.
        let fd = unsafe {
            libc::openat(
                parent_fd,
                name.as_ptr(),
                libc::O_RDONLY | libc::O_CLOEXEC | libc::O_NOFOLLOW,
            )
        };
        if fd >= 0 {
            // SAFETY: openat returned a new owned file descriptor.
            return Ok(unsafe { File::from_raw_fd(fd) });
        }
        let error = std::io::Error::last_os_error();
        if error.kind() == std::io::ErrorKind::Interrupted {
            continue;
        }
        return Err(error).with_context(|| format!("open reset file {}", display_path.display()));
    }
}

#[cfg(unix)]
pub fn open_reset_child_dir(
    parent_fd: std::os::fd::RawFd,
    name: &std::ffi::OsStr,
    display_path: &Path,
) -> anyhow::Result<File> {
    use std::os::fd::FromRawFd;

    let name = reset_child_c_string(name, display_path)?;
    loop {
        // SAFETY: openat reads a nul-terminated child name relative to a valid parent directory fd.
        let fd = unsafe {
            libc::openat(
                parent_fd,
                name.as_ptr(),
                libc::O_RDONLY | libc::O_CLOEXEC | libc::O_DIRECTORY | libc::O_NOFOLLOW,
            )
        };
        if fd >= 0 {
            // SAFETY: openat returned a new owned file descriptor.
            return Ok(unsafe { File::from_raw_fd(fd) });
        }
        let error = std::io::Error::last_os_error();
        if error.kind() == std::io::ErrorKind::Interrupted {
            continue;
        }
        return Err(error).with_context(|| format!("open reset dir {}", display_path.display()));
    }
}

#[cfg(unix)]
pub fn reset_child_stat(
    parent_fd: std::os::fd::RawFd,
    name: &std::ffi::OsStr,
    display_path: &Path,
) -> anyhow::Result<libc::stat> {
    let name = reset_child_c_string(name, display_path)?;
    loop {
        let mut stat = std::mem::MaybeUninit::<libc::stat>::uninit();
        // SAFETY: fstatat writes to stat and reads a nul-terminated child name relative to parent_fd.
        let result = unsafe {
            libc::fstatat(parent_fd, name.as_ptr(), stat.as_mut_ptr(), libc::AT_SYMLINK_NOFOLLOW)
        };
        if result == 0 {
            // SAFETY: fstatat initialized stat on success.
            return Ok(unsafe { stat.assume_init() });
        }
        let error = std::io::Error::last_os_error();
        if error.kind() == std::io::ErrorKind::Interrupted {
            continue;
        }
        return Err(error)
            .with_context(|| format!("inspect reset path {}", display_path.display()));
    }
}

#[cfg(unix)]
pub fn reset_unlink_child(
    parent_fd: std::os::fd::RawFd,
    name: &std::ffi::OsStr,
    display_path: &Path,
    flags: i32,
) -> anyhow::Result<()> {
    let name = reset_child_c_string(name, display_path)?;
    loop {
        // SAFETY: unlinkat reads a nul-terminated child name relative to a valid parent directory fd.
        let result = unsafe { libc::unlinkat(parent_fd, name.as_ptr(), flags) };
        if result == 0 {
            return Ok(());
        }
        let error = std::io::Error::last_os_error();
        if error.kind() == std::io::ErrorKind::Interrupted {
            continue;
        }
        return Err(error).with_context(|| format!("remove reset path {}", display_path.display()));
    }
}

#[cfg(any(target_os = "ios", target_os = "macos"))]
pub fn reset_rename_child_exclusive(
    parent_fd: std::os::fd::RawFd,
    from: &std::ffi::OsStr,
    to: &std::ffi::OsStr,
    from_display: &Path,
    to_display: &Path,
) -> anyhow::Result<()> {
    let from = reset_child_c_string(from, from_display)?;
    let to = reset_child_c_string(to, to_display)?;
    loop {
        // SAFETY: renameatx_np reads nul-terminated names relative to a valid parent directory fd.
        let result = unsafe {
            libc::renameatx_np(parent_fd, from.as_ptr(), parent_fd, to.as_ptr(), libc::RENAME_EXCL)
        };
        if result == 0 {
            return Ok(());
        }
        let error = std::io::Error::last_os_error();
        if error.kind() == std::io::ErrorKind::Interrupted {
            continue;
        }
        return Err(error).with_context(|| {
            format!(
                "move reset path {} to private path {}",
                from_display.display(),
                to_display.display()
            )
        });
    }
}

#[cfg(any(target_os = "linux", target_os = "android"))]
pub fn reset_rename_child_exclusive(
    parent_fd: std::os::fd::RawFd,
    from: &std::ffi::OsStr,
    to: &std::ffi::OsStr,
    from_display: &Path,
    to_display: &Path,
) -> anyhow::Result<()> {
    let from = reset_child_c_string(from, from_display)?;
    let to = reset_child_c_string(to, to_display)?;
    loop {
        // SAFETY: renameat2 reads nul-terminated names relative to a valid parent directory fd.
        let result = unsafe {
            libc::syscall(
                libc::SYS_renameat2,
                parent_fd,
                from.as_ptr(),
                parent_fd,
                to.as_ptr(),
                libc::RENAME_NOREPLACE,
            )
        };
        if result == 0 {
            return Ok(());
        }
        let error = std::io::Error::last_os_error();
        if error.kind() == std::io::ErrorKind::Interrupted {
            continue;
        }
        return Err(error).with_context(|| {
            format!(
                "move reset path {} to private path {}",
                from_display.display(),
                to_display.display()
            )
        });
    }
}

#[cfg(all(
    unix,
    not(any(target_os = "ios", target_os = "macos", target_os = "linux", target_os = "android"))
))]
pub fn reset_rename_child_exclusive(
    _parent_fd: std::os::fd::RawFd,
    _from: &std::ffi::OsStr,
    _to: &std::ffi::OsStr,
    from_display: &Path,
    _to_display: &Path,
) -> anyhow::Result<()> {
    unsupported_checked_reset_deletion(from_display, "saved state")
}

#[cfg(unix)]
pub fn reset_child_c_string(
    name: &std::ffi::OsStr,
    display_path: &Path,
) -> anyhow::Result<std::ffi::CString> {
    use std::os::unix::ffi::OsStrExt;

    std::ffi::CString::new(name.as_bytes())
        .with_context(|| format!("reset path has an invalid file name: {}", display_path.display()))
}

#[cfg(unix)]
pub fn reset_stat_is_dir(stat: &libc::stat) -> bool {
    stat.st_mode & libc::S_IFMT == libc::S_IFDIR
}

#[cfg(unix)]
pub fn reset_stat_is_file(stat: &libc::stat) -> bool {
    stat.st_mode & libc::S_IFMT == libc::S_IFREG
}

#[cfg(unix)]
pub fn reset_stat_kind(stat: &libc::stat) -> libc::mode_t {
    stat.st_mode & libc::S_IFMT
}

#[cfg(unix)]
pub fn reset_stat_metadata_fingerprint(stat: &libc::stat) -> String {
    let kind = if reset_stat_is_dir(stat) {
        "dir"
    } else if reset_stat_is_file(stat) {
        "file"
    } else if stat.st_mode & libc::S_IFMT == libc::S_IFLNK {
        "symlink"
    } else {
        "other"
    };
    format!(
        "{kind}:dev={},ino={},mode={},len={},mtime={}.{}",
        reset_stat_device(stat),
        reset_stat_inode(stat),
        stat.st_mode,
        stat.st_size,
        reset_stat_mtime_seconds(stat),
        reset_stat_mtime_nanoseconds(stat)
    )
}

#[cfg(all(unix, not(any(target_vendor = "apple", target_os = "aix", target_os = "hurd"))))]
pub fn reset_stat_mtime_seconds(stat: &libc::stat) -> i64 {
    stat.st_mtime
}

#[cfg(any(target_os = "aix", target_os = "hurd"))]
pub fn reset_stat_mtime_seconds(stat: &libc::stat) -> i64 {
    stat.st_mtim.tv_sec
}

#[cfg(all(unix, target_vendor = "apple"))]
pub fn reset_stat_mtime_seconds(stat: &libc::stat) -> i64 {
    // Rust libc exposes Darwin's st_mtimespec through these stable aliases.
    stat.st_mtime
}

#[cfg(all(unix, not(any(target_vendor = "apple", target_os = "aix", target_os = "hurd"))))]
pub fn reset_stat_mtime_nanoseconds(stat: &libc::stat) -> i64 {
    stat.st_mtime_nsec
}

#[cfg(any(target_os = "aix", target_os = "hurd"))]
pub fn reset_stat_mtime_nanoseconds(stat: &libc::stat) -> i64 {
    stat.st_mtim.tv_nsec
}

#[cfg(all(unix, target_vendor = "apple"))]
pub fn reset_stat_mtime_nanoseconds(stat: &libc::stat) -> i64 {
    // Rust libc exposes Darwin's st_mtimespec through these stable aliases.
    stat.st_mtime_nsec
}

#[cfg(unix)]
pub fn reset_stat_device(stat: &libc::stat) -> u64 {
    #[cfg(any(target_os = "linux", target_os = "android"))]
    {
        stat.st_dev
    }
    #[cfg(not(any(target_os = "linux", target_os = "android")))]
    {
        stat.st_dev as u64
    }
}

#[cfg(unix)]
pub fn reset_stat_inode(stat: &libc::stat) -> u64 {
    stat.st_ino
}

#[cfg(not(unix))]
pub fn remove_reset_dir_all(
    path: &Path,
    label: &str,
    _fingerprint_label: &str,
    _expected_fingerprint: &str,
) -> anyhow::Result<()> {
    unsupported_checked_reset_deletion(path, label)
}

pub fn ensure_checked_reset_deletion_supported(root: &Path) -> anyhow::Result<()> {
    #[cfg(any(test, feature = "test-support"))]
    {
        let mut unsupported_root = RESET_UNSUPPORTED_CHECKED_DELETION_ROOT.lock().recover_poison();
        if unsupported_root.as_deref() == Some(root) {
            *unsupported_root = None;
            return unsupported_checked_reset_deletion(root, "saved state");
        }
    }
    #[cfg(any(target_os = "ios", target_os = "macos", target_os = "linux", target_os = "android"))]
    {
        let _ = root;
        Ok(())
    }
    #[cfg(not(any(
        target_os = "ios",
        target_os = "macos",
        target_os = "linux",
        target_os = "android"
    )))]
    {
        unsupported_checked_reset_deletion(root, "saved state")
    }
}

#[cfg(any(
    test,
    feature = "test-support",
    not(any(target_os = "ios", target_os = "macos", target_os = "linux", target_os = "android"))
))]
pub fn unsupported_checked_reset_deletion(path: &Path, label: &str) -> anyhow::Result<()> {
    anyhow::bail!(
        "safe saved-state reset is not supported on this platform because cmux cannot verify {label} during deletion: {}",
        path.display()
    )
}

pub fn reset_path_fingerprint(
    path: &Path,
    metadata: &fs::Metadata,
    budget: &mut ResetFingerprintBudget,
    stable_directory_identity: bool,
) -> anyhow::Result<String> {
    let mut fingerprint = if stable_directory_identity && metadata.file_type().is_dir() {
        reset_stable_directory_identity_fingerprint(metadata)
    } else {
        reset_metadata_fingerprint(metadata)
    };
    if metadata.file_type().is_file() {
        fingerprint.push_str(";sha256=");
        fingerprint.push_str(&reset_file_content_sha256(path, metadata, budget)?);
    }
    Ok(fingerprint)
}

#[cfg(unix)]
pub fn reset_stable_directory_identity_fingerprint(metadata: &fs::Metadata) -> String {
    use std::os::unix::fs::MetadataExt;

    format!("dir:dev={},ino={},uid={}", metadata.dev(), metadata.ino(), metadata.uid())
}

#[cfg(not(unix))]
pub fn reset_stable_directory_identity_fingerprint(metadata: &fs::Metadata) -> String {
    reset_metadata_fingerprint(metadata)
}

pub fn reset_metadata_fingerprint(metadata: &fs::Metadata) -> String {
    let kind = if metadata.file_type().is_dir() {
        "dir"
    } else if metadata.file_type().is_file() {
        "file"
    } else if metadata.file_type().is_symlink() {
        "symlink"
    } else {
        "other"
    };
    format!("{kind}:{}", metadata_identity(metadata))
}

pub fn reset_file_content_sha256(
    path: &Path,
    expected: &fs::Metadata,
    budget: &mut ResetFingerprintBudget,
) -> anyhow::Result<String> {
    let mut file = open_reset_fingerprint_file(path)
        .with_context(|| format!("open reset file {}", path.display()))?;
    let opened =
        file.metadata().with_context(|| format!("inspect reset file {}", path.display()))?;
    if reset_metadata_fingerprint(&opened) != reset_metadata_fingerprint(expected) {
        anyhow::bail!("reset path changed during fingerprint: {}", path.display());
    }
    let mut hash = Sha256::new();
    let mut buffer = [0_u8; 8192];
    loop {
        let read = file
            .read(&mut buffer)
            .with_context(|| format!("read reset file for fingerprint {}", path.display()))?;
        if read == 0 {
            break;
        }
        budget.add_file_bytes(path, read as u64)?;
        if let Some(chunk) = buffer.get(..read) {
            hash.update(chunk);
        }
    }
    let current = fs::symlink_metadata(path)
        .with_context(|| format!("inspect reset file {}", path.display()))?;
    if reset_metadata_fingerprint(&current) != reset_metadata_fingerprint(expected) {
        anyhow::bail!("reset path changed during fingerprint: {}", path.display());
    }
    Ok(hex_sha256(hash.finalize().into()))
}

#[cfg(unix)]
pub fn open_reset_fingerprint_file(path: &Path) -> std::io::Result<File> {
    use std::os::unix::fs::OpenOptionsExt;

    OpenOptions::new().read(true).custom_flags(libc::O_CLOEXEC | libc::O_NOFOLLOW).open(path)
}

#[cfg(not(unix))]
pub fn open_reset_fingerprint_file(path: &Path) -> std::io::Result<File> {
    File::open(path)
}

#[cfg(unix)]
pub fn metadata_identity(metadata: &fs::Metadata) -> String {
    use std::os::unix::fs::MetadataExt;

    format!(
        "dev={},ino={},mode={},len={},mtime={}.{}",
        metadata.dev(),
        metadata.ino(),
        metadata.mode(),
        metadata.len(),
        metadata.mtime(),
        metadata.mtime_nsec()
    )
}

#[cfg(not(unix))]
pub fn metadata_identity(metadata: &fs::Metadata) -> String {
    let modified = metadata
        .modified()
        .ok()
        .and_then(|time| time.duration_since(std::time::UNIX_EPOCH).ok())
        .map(|duration| format!("{}.{}", duration.as_secs(), duration.subsec_nanos()))
        .unwrap_or_else(|| "unknown".into());
    format!(
        "readonly={},len={},modified={modified}",
        metadata.permissions().readonly(),
        metadata.len()
    )
}

pub fn sqlite_filesystem_path(path: &Path) -> anyhow::Result<Cow<'_, Path>> {
    #[cfg(windows)]
    {
        let parent =
            path.parent().ok_or_else(|| anyhow::anyhow!("workspace state path has no parent"))?;
        let file_name = path
            .file_name()
            .ok_or_else(|| anyhow::anyhow!("workspace state path has no file name"))?;
        let parent = fs::canonicalize(parent).context("resolve workspace state directory")?;
        Ok(Cow::Owned(parent.join(file_name)))
    }
    #[cfg(not(windows))]
    {
        Ok(Cow::Borrowed(path))
    }
}
