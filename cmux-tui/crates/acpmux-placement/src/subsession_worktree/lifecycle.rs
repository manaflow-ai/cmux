use super::*;

/// Removes a worktree [`make_worktree`] made, and its branch.
pub fn remove_worktree(folder: Dir<'_>, worktree: &Worktree) {
    // A worktree this made is removed through its held folder, never by path: whatever took its
    // path (renamed in, a copy of its `.git` file), before or during the removal, is left alone.
    #[cfg(unix)]
    if let Some(held) = &worktree.root_held {
        // Its own registration, found through the held folder and held before anything is
        // emptied: the one it names, in this repository, pointing back at it.
        let registration = held_registration(folder, held, &worktree.root);
        if let Err(e) = empty_held(held) {
            tracing::warn!(root = %worktree.root.display(), "worktree not removed: {e}");
            return;
        }
        #[cfg(test)]
        before_path_removal(&worktree.root);
        // The made folder, emptied, stays at its path while its registration and branch go:
        // nothing can be recreated there meanwhile (worktree care refuses a path that exists).
        // Another folder at its path keeps everything it names.
        if crate::cwd_pin::CwdPin::of(&worktree.root) != worktree.root_pin {
            tracing::warn!(root = %worktree.root.display(), "worktree registration kept: another folder is at its path");
            return;
        }
        let Some(registration) = registration else {
            tracing::warn!(root = %worktree.root.display(), "worktree registration kept: not found as its own");
            return;
        };
        // Under the repository's lock: a `worktree add` or `branch -D` in this process lists the
        // worktrees and fails on a registration half removed.
        if let Err(e) = with_repo_lock(folder, || registration.remove()) {
            tracing::warn!(registration = %registration.path.display(), "worktree registration kept: {e}");
            return;
        }
        if git_repo_write(folder, &["branch", "-D", &worktree.branch]).is_ok() {
            let _ = git_repo_write(
                folder,
                &["config", "--unset", &format!("branch.{}.cmuxBase", worktree.branch)],
            );
        }
        #[cfg(test)]
        before_root_rmdir(&worktree.root);
        // Last, and only an empty folder: one that took its place keeps its files.
        let _ = crate::home_fs::remove_dir(&worktree.root);
        return;
    }
    let root = worktree.root.to_string_lossy();
    let _ = git_repo_write(folder, &["worktree", "remove", "--force", &root]);
    let _ = git_repo_write(folder, &["branch", "-D", &worktree.branch]);
    let _ = git_repo_write(
        folder,
        &["config", "--unset", &format!("branch.{}.cmuxBase", worktree.branch)],
    );
}

/// The administrative folder the `.git` file in the open worktree folder `dir` names, read
/// through its handle; None when there is none.
#[cfg(unix)]
pub(super) fn held_gitdir(dir: &std::fs::File) -> Option<PathBuf> {
    use std::io::Read;
    use std::os::fd::{AsRawFd, FromRawFd, OwnedFd};
    let flags = libc::O_RDONLY | libc::O_NOFOLLOW | libc::O_CLOEXEC;
    // SAFETY: `dir` is open for the call; the descriptor opened is owned at once.
    let fd = unsafe { libc::openat(dir.as_raw_fd(), c".git".as_ptr(), flags) };
    if fd < 0 {
        return None;
    }
    let mut text = String::new();
    std::fs::File::from(unsafe { OwnedFd::from_raw_fd(fd) }).read_to_string(&mut text).ok()?;
    text.trim().strip_prefix("gitdir: ").map(PathBuf::from)
}

/// A worktree's own registration folder, held open with the `worktrees/` folder it is in.
#[cfg(unix)]
pub(super) struct HeldRegistration {
    worktrees: std::fs::File,
    name: std::ffi::CString,
    dir: std::fs::File,
    /// Where it was when it was found (for what is said about it).
    path: PathBuf,
}

#[cfg(unix)]
impl HeldRegistration {
    /// Empties the folder held, then removes its name only if that is an empty folder: one that
    /// took its place (another registration) is left alone.
    fn remove(&self) -> std::io::Result<()> {
        use std::os::fd::AsRawFd;
        empty_held(&self.dir)?;
        #[cfg(test)]
        before_registration_removal(&self.path);
        // SAFETY: `worktrees` is open for the call.
        let removed = unsafe {
            libc::unlinkat(self.worktrees.as_raw_fd(), self.name.as_ptr(), libc::AT_REMOVEDIR)
        };
        if removed != 0 {
            return Err(std::io::Error::last_os_error());
        }
        Ok(())
    }
}

/// The registration the `.git` file in the held worktree folder `held` names, opened through
/// `folder`'s repository's `worktrees/` folder, when its `gitdir` points back at `root`.
#[cfg(unix)]
pub(super) fn held_registration(
    folder: Dir<'_>,
    held: &std::fs::File,
    root: &Path,
) -> Option<HeldRegistration> {
    use std::io::Read;
    use std::os::fd::{AsRawFd, FromRawFd, OwnedFd};
    use std::os::unix::ffi::OsStrExt;
    let admin = held_gitdir(held)?;
    let common = ["rev-parse", "--path-format=absolute", "--git-common-dir"];
    let worktrees = std::fs::canonicalize(git(folder, &common).ok()?).ok()?.join("worktrees");
    // A relative one is relative to the folder its file is in (`worktree.useRelativePaths`).
    let admin = std::fs::canonicalize(root.join(admin)).ok()?;
    if admin.parent() != Some(worktrees.as_path()) {
        return None;
    }
    let path = admin.clone();
    let name = std::ffi::CString::new(admin.file_name()?.as_bytes()).ok()?;
    let worktrees = std::fs::File::open(&worktrees).ok()?;
    let flags = libc::O_RDONLY | libc::O_DIRECTORY | libc::O_NOFOLLOW | libc::O_CLOEXEC;
    // SAFETY: `worktrees` is open for the call; the descriptor opened is owned at once.
    let fd = unsafe { libc::openat(worktrees.as_raw_fd(), name.as_ptr(), flags) };
    if fd < 0 {
        return None;
    }
    let dir = std::fs::File::from(unsafe { OwnedFd::from_raw_fd(fd) });
    let flags = libc::O_RDONLY | libc::O_NOFOLLOW | libc::O_CLOEXEC;
    let fd = unsafe { libc::openat(dir.as_raw_fd(), c"gitdir".as_ptr(), flags) };
    if fd < 0 {
        return None;
    }
    let mut gitdir = String::new();
    std::fs::File::from(unsafe { OwnedFd::from_raw_fd(fd) }).read_to_string(&mut gitdir).ok()?;
    // Compared by its folder (resolved, as git may have spelled it through a link) and name.
    let spelled = |p: &Path| {
        let parent = p.parent().and_then(|d| std::fs::canonicalize(d).ok());
        (parent, p.file_name().map(std::ffi::OsStr::to_owned))
    };
    let git = path.join(gitdir.trim());
    let points_back = git.file_name() == Some(std::ffi::OsStr::new(".git"))
        && git.parent().is_some_and(|r| spelled(r) == spelled(root));
    points_back.then_some(HeldRegistration { worktrees, name, dir, path })
}

/// Removes everything in the open folder `dir` through its handle (`openat`/`unlinkat`, never a
/// path, links not followed), leaving it empty.
#[cfg(unix)]
pub(super) fn empty_held(dir: &std::fs::File) -> std::io::Result<()> {
    use std::ffi::{CStr, CString};
    use std::os::fd::{AsRawFd, FromRawFd, OwnedFd};
    let names: Vec<CString> = {
        // SAFETY: a close-on-exec copy of an open descriptor (no child spawned meanwhile
        // inherits it); fdopendir owns the copy and closedir closes it.
        let fd = unsafe { libc::fcntl(dir.as_raw_fd(), libc::F_DUPFD_CLOEXEC, 0) };
        if fd < 0 {
            return Err(std::io::Error::last_os_error());
        }
        #[cfg(test)]
        after_dup(fd);
        let stream = unsafe { libc::fdopendir(fd) };
        if stream.is_null() {
            let e = std::io::Error::last_os_error();
            unsafe { libc::close(fd) };
            return Err(e);
        }
        let mut names = Vec::new();
        // SAFETY: `stream` is open until closedir; each entry is read before the next readdir.
        unsafe {
            libc::rewinddir(stream);
            loop {
                let entry = libc::readdir(stream);
                if entry.is_null() {
                    break;
                }
                let name = CStr::from_ptr((*entry).d_name.as_ptr());
                if name.to_bytes() != b"." && name.to_bytes() != b".." {
                    names.push(name.to_owned());
                }
            }
            libc::closedir(stream);
        }
        names
    };
    let at = dir.as_raw_fd();
    for name in names {
        let flags = libc::O_RDONLY | libc::O_DIRECTORY | libc::O_NOFOLLOW | libc::O_CLOEXEC;
        // SAFETY: `at` is open for the call; a descriptor opened here is owned at once.
        let child = unsafe { libc::openat(at, name.as_ptr(), flags) };
        let removed = if child >= 0 {
            let child = std::fs::File::from(unsafe { OwnedFd::from_raw_fd(child) });
            empty_held(&child)?;
            unsafe { libc::unlinkat(at, name.as_ptr(), libc::AT_REMOVEDIR) }
        } else {
            unsafe { libc::unlinkat(at, name.as_ptr(), 0) }
        };
        if removed != 0 {
            return Err(std::io::Error::last_os_error());
        }
    }
    Ok(())
}

/// Lowercase ASCII letters and digits, every other run one `-`, at most 48
/// characters: `git_ops/worktree.rs`'s names.
pub fn slug(text: &str) -> String {
    let mut slug = String::new();
    for c in text.chars() {
        if c.is_ascii_alphanumeric() {
            slug.push(c.to_ascii_lowercase());
        } else if !slug.is_empty() && !slug.ends_with('-') {
            slug.push('-');
        }
        if slug.len() >= 48 {
            break;
        }
    }
    slug.trim_end_matches('-').to_owned()
}

/// A new worktree of `folder`'s repository at `~/.cmux/worktrees/<project>/<name>`
/// on a new branch `cmux/<name>` from the current branch (else HEAD), its
/// base recorded as `branch.<branch>.cmuxBase`, as `git.worktree.create`
/// makes one. A taken name gets the next free suffix. `worktrees.location`
/// and `worktrees.branchPrefix` name another folder and prefix ([`Names`]).
pub fn make_worktree(folder: Dir<'_>, title: &str) -> Result<Worktree, String> {
    make_worktree_in(folder, title, &home()?, &Names::read())
}

pub use names::Names;

pub(super) fn home() -> Result<PathBuf, String> {
    std::env::var_os("HOME").map(PathBuf::from).ok_or_else(|| "no home folder for worktrees".into())
}

/// Where a repository's worktrees go and what filling one needs.
pub(super) struct Layout {
    objects: PathBuf,
    /// The started-from folder's place in the repository (`rev-parse --show-prefix`).
    prefix: String,
    format: String,
    /// `~/.cmux/worktrees/<project>` (or `<worktrees.location>/<project>`).
    parent: PathBuf,
    /// `worktrees.branchPrefix`.
    branch_prefix: String,
}

pub(super) fn layout(folder: Dir<'_>, home: &Path, names: &Names) -> Result<Layout, String> {
    let common =
        PathBuf::from(git(folder, &["rev-parse", "--path-format=absolute", "--git-common-dir"])?);
    let objects = PathBuf::from(git(
        folder,
        &["rev-parse", "--path-format=absolute", "--git-path", "objects"],
    )?);
    let prefix = git(folder, &["rev-parse", "--show-prefix"])?;
    let format = git(folder, &["rev-parse", "--show-object-format"])?;
    let main = if common.file_name().is_some_and(|n| n == ".git") {
        common.parent().map(Path::to_path_buf)
    } else {
        None
    };
    let project = main
        .as_deref()
        .unwrap_or(&common)
        .file_name()
        .map(|n| n.to_string_lossy().into_owned())
        .unwrap_or_default();
    let project = Some(slug(project.strip_suffix(".git").unwrap_or(&project)))
        .filter(|p| !p.is_empty())
        .unwrap_or_else(|| "repository".into());
    // The app's `git.worktree.create` root (`git_ops/worktree.rs`), so its
    // Apply and Remove find these: the person's worktrees, not build state.
    let parent = match cmux_config::worktree_names::location(names.location.as_ref(), home) {
        // Made with the worktree's own folder (`home_fs::create_dirs`).
        Some(root) => root,
        None => cmux_git::worktree_root::worktree_root(home)
            .map_err(|e| format!("cannot prepare ~/.cmux/worktrees: {e}"))?,
    }
    .join(project);
    let branch_prefix = names.branch_prefix.clone();
    Ok(Layout { objects, prefix, format, parent, branch_prefix })
}

/// Fills the worktree git just added at `made.root` with `commit`'s files
/// and index and records its base; removes it when that fails, and its
/// branch too unless `kept_branch` (the branch was there before).
pub(super) fn fill(
    folder: Dir<'_>,
    layout: &Layout,
    mut made: Worktree,
    commit: &str,
    kept_branch: bool,
) -> Result<Worktree, String> {
    // Its files without the repository's config; then its index, which
    // `read-tree` (no `-u`) writes from the objects alone.
    let root = made.root.clone();
    // Through the folder made (held), never its path: a link put there writes nothing elsewhere.
    let held = made.root_held.clone();
    let at = Dir::held(&root, held.as_deref());
    // Automatic cleanup may take only what cmux made; without the record it keeps this one.
    if let Err(e) = git(at, &["rev-parse", "--absolute-git-dir"])
        .and_then(|dir| cmux_git::worktree_made::record(Path::new(&dir)).map_err(|e| e.to_string()))
    {
        tracing::warn!(root = %root.display(), "not recorded as made by cmux: {e}");
    }
    let filled = check_out_without_config(&layout.objects, &layout.format, at, commit, None)
        .and_then(|()| git(at, &["read-tree", commit]).map(drop))
        .and_then(|()| {
            let key = format!("branch.{}.cmuxBase", made.branch);
            git_repo_write(folder, &["config", &key, &made.base]).map(drop)
        });
    if let Err(e) = filled {
        if kept_branch {
            let remove = ["worktree", "remove", "--force", &root.to_string_lossy()];
            let _ = git_repo_write(folder, &remove);
        } else {
            remove_worktree(folder, &made);
        }
        return Err(e);
    }
    // The started-from folder exists in the worktree only once its
    // files are checked out.
    if !layout.prefix.is_empty() && root.join(&layout.prefix).is_dir() {
        made.cwd = root.join(&layout.prefix);
    }
    Ok(made)
}

/// [`make_worktree`] with `home` as the home folder and the default [`Names`].
#[cfg(test)]
pub(super) fn make_worktree_under(
    folder: Dir<'_>,
    title: &str,
    home: &Path,
) -> Result<Worktree, String> {
    make_worktree_in(folder, title, home, &Names::default())
}

/// [`make_worktree`] with `home` as the home folder and `names`.
pub(super) fn make_worktree_in(
    folder: Dir<'_>,
    title: &str,
    home: &Path,
    names: &Names,
) -> Result<Worktree, String> {
    let layout = layout(folder, home, names)?;
    let branch_prefix = layout.branch_prefix.as_str();
    let parent = layout.parent.clone();
    // The commit is resolved once; a branch name that reads as an option
    // (`-x`) is recorded as that commit instead.
    let commit = git(folder, &["rev-parse", "--verify", "--quiet", "HEAD^{commit}"])?;
    let base = current_base(folder, &commit);
    let name = Some(slug(title)).filter(|n| !n.is_empty()).unwrap_or_else(|| "task".into());
    let free = |candidate: &str| {
        !parent.join(candidate).exists()
            && !has_branch_ref(folder, &format!("{branch_prefix}{candidate}"))
    };
    crate::home_fs::create_dirs(&parent).map_err(|e| format!("{}: {e}", parent.display()))?;
    // Another start may take a free name before this one adds it: git then
    // says it already exists, and the next name is tried.
    for chosen in std::iter::once(name.clone()).chain((2..=99).map(|n| format!("{name}-{n}"))) {
        if !free(&chosen) {
            continue;
        }
        let root = parent.join(&chosen);
        // Held while it is added and filled, as `ensure_worktree` holds it.
        let lock = name_lock(&root);
        let _held = lock.lock().unwrap_or_else(|e| e.into_inner());
        // The worktree's folder is made here, empty, and its identity read before git fills it
        // (git adds into an empty folder): the folder at its path afterwards must be this one,
        // whatever took the path while git ran.
        match crate::home_fs::create_dir(&root, 0o777) {
            Ok(()) => {}
            Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => continue,
            Err(e) => return Err(format!("{}: {e}", root.display())),
        }
        // Held from here: its inode stays this folder's for as long as the worktree is in use.
        #[cfg(unix)]
        let (root_pin, root_held) = {
            use std::os::unix::fs::MetadataExt;
            let held =
                std::fs::File::open(&root).map_err(|e| format!("{}: {e}", root.display()))?;
            let m = held.metadata().map_err(|e| format!("{}: {e}", root.display()))?;
            let pin = crate::cwd_pin::CwdPin { dev: m.dev(), ino: m.ino() };
            (Some(pin), Some(std::sync::Arc::new(held)))
        };
        #[cfg(not(unix))]
        let (root_pin, root_held) = (None, None);
        let branch = format!("{branch_prefix}{chosen}");
        let add =
            ["worktree", "add", "--no-checkout", "-b", &branch, &root.to_string_lossy(), &commit];
        if let Err(e) = git_repo_write(folder, &add) {
            // Only an empty folder goes: never one something else filled.
            let _ = crate::home_fs::remove_dir(&root);
            if taken(&e) {
                continue;
            }
            return Err(e);
        }
        #[cfg(test)]
        after_add(&root);
        let made = Worktree {
            root: root.clone(),
            branch,
            base: base.clone(),
            cwd: root,
            root_pin,
            root_held,
        };
        return fill(folder, &layout, made, &commit, false);
    }
    Err(format!("every worktree name from {name} to {name}-99 is taken"))
}

#[cfg(test)]
thread_local! {
    /// Runs once on the next worktree [`make_worktree_under`] adds, right after `git worktree add`.
    pub(super) static AFTER_ADD: std::cell::RefCell<Option<Box<dyn FnOnce(&Path)>>> =
        const { std::cell::RefCell::new(None) };
}

#[cfg(test)]
thread_local! {
    /// Runs once on the next [`verify_made`], right after it checks the folder at `made.root`.
    pub(super) static AFTER_ROOT_CHECK: std::cell::RefCell<Option<Box<dyn FnOnce(&Path)>>> =
        const { std::cell::RefCell::new(None) };
}

#[cfg(test)]
fn after_root_check(root: &Path) {
    if let Some(f) = AFTER_ROOT_CHECK.with(|h| h.borrow_mut().take()) {
        f(root);
    }
}

#[cfg(test)]
thread_local! {
    /// Runs once on the next [`remove_worktree`], right before anything is removed by path.
    pub(super) static BEFORE_PATH_REMOVAL: std::cell::RefCell<Option<Box<dyn FnOnce(&Path)>>> =
        const { std::cell::RefCell::new(None) };
}

#[cfg(test)]
fn before_path_removal(root: &Path) {
    if let Some(f) = BEFORE_PATH_REMOVAL.with(|h| h.borrow_mut().take()) {
        f(root);
    }
}

#[cfg(test)]
thread_local! {
    /// Runs once on the next descriptor [`empty_held`] duplicates, right after it does.
    pub(super) static AFTER_DUP: std::cell::RefCell<Option<Box<dyn FnOnce(i32)>>> =
        const { std::cell::RefCell::new(None) };
}

#[cfg(all(test, unix))]
fn after_dup(fd: i32) {
    if let Some(f) = AFTER_DUP.with(|h| h.borrow_mut().take()) {
        f(fd);
    }
}

#[cfg(test)]
thread_local! {
    /// Runs once on the next registration [`remove_worktree`] removes, right before its folder
    /// is removed by name.
    pub(super) static BEFORE_REGISTRATION_REMOVAL: std::cell::RefCell<Option<Box<dyn FnOnce(&Path)>>> =
        const { std::cell::RefCell::new(None) };
}

#[cfg(all(test, unix))]
fn before_registration_removal(admin: &Path) {
    if let Some(f) = BEFORE_REGISTRATION_REMOVAL.with(|h| h.borrow_mut().take()) {
        f(admin);
    }
}

#[cfg(test)]
thread_local! {
    /// Runs once on the next [`remove_worktree`], right before it removes its emptied root.
    pub(super) static BEFORE_ROOT_RMDIR: std::cell::RefCell<Option<Box<dyn FnOnce(&Path)>>> =
        const { std::cell::RefCell::new(None) };
}

#[cfg(all(test, unix))]
fn before_root_rmdir(root: &Path) {
    if let Some(f) = BEFORE_ROOT_RMDIR.with(|h| h.borrow_mut().take()) {
        f(root);
    }
}

#[cfg(test)]
fn after_add(root: &Path) {
    if let Some(f) = AFTER_ADD.with(|h| h.borrow_mut().take()) {
        f(root);
    }
}

/// The identity of the folder `up` levels above the open folder `start`, walked by its handle
/// (`..` of each), never by path; None when one cannot be opened.
#[cfg(unix)]
fn ancestor_pin(start: &std::fs::File, up: usize) -> Option<crate::cwd_pin::CwdPin> {
    use std::os::fd::{AsRawFd, FromRawFd, OwnedFd};
    use std::os::unix::fs::MetadataExt;
    let mut dir: Option<std::fs::File> = None;
    for _ in 0..up {
        let from = dir.as_ref().unwrap_or(start).as_raw_fd();
        let flags = libc::O_RDONLY | libc::O_DIRECTORY | libc::O_CLOEXEC;
        // SAFETY: `from` is an open directory for the call; the new descriptor is owned below.
        let fd = unsafe { libc::openat(from, c"..".as_ptr(), flags) };
        if fd < 0 {
            return None;
        }
        // SAFETY: `fd` was just opened and nothing else owns it.
        dir = Some(std::fs::File::from(unsafe { OwnedFd::from_raw_fd(fd) }));
    }
    let m = dir.as_ref().unwrap_or(start).metadata().ok()?;
    Some(crate::cwd_pin::CwdPin { dev: m.dev(), ino: m.ino() })
}

/// Ok when `at` (a folder held open in the new worktree, its sub-session's start folder) is in the
/// very worktree [`make_worktree`] made of `source`'s repository: the folder at `made.root` is the
/// one git added (`root_pin`), `at` is inside it (its top level), it shares `source`'s repository,
/// and it is on `made.branch`. Else a folder that took the worktree's place after it was made
/// (renamed in, a copied `.git` file) would be checked as if it were acpmux's own.
pub fn verify_made(source: Dir<'_>, made: &Worktree, at: Dir<'_>) -> Result<(), String> {
    let moved = |what: &str| {
        Err(format!("{} is not the worktree that was made: {what}", made.root.display()))
    };
    let canonical = |p: &str| std::fs::canonicalize(p).ok();
    // Off unix there is no identity to compare (`CwdPin`); the git checks below still hold.
    if cfg!(unix)
        && (made.root_pin.is_none() || crate::cwd_pin::CwdPin::of(&made.root) != made.root_pin)
    {
        return moved("another folder is at its path");
    }
    #[cfg(test)]
    after_root_check(&made.root);
    // The held start folder itself, not whatever is at a path now: the folder as many levels up
    // from it as made.cwd is below made.root must be the folder made.
    #[cfg(unix)]
    {
        let up = match made.cwd.strip_prefix(&made.root) {
            Ok(rest) => rest.components().count(),
            Err(_) => return moved("its start folder is outside it"),
        };
        let held = match at.held {
            Some(held) => ancestor_pin(held, up),
            None => std::fs::File::open(at.path).ok().and_then(|f| ancestor_pin(&f, up)),
        };
        if held.is_none() || held != made.root_pin {
            return moved("the start folder is not in the folder that was made");
        }
    }
    let top = git(at, &["rev-parse", "--path-format=absolute", "--show-toplevel"])?;
    if canonical(&top) != std::fs::canonicalize(&made.root).ok() {
        return moved("the start folder is not inside it");
    }
    let common = ["rev-parse", "--path-format=absolute", "--git-common-dir"];
    if canonical(&git(at, &common)?) != canonical(&git(source, &common)?) {
        return moved("it belongs to another repository");
    }
    let head = git(at, &["symbolic-ref", "--quiet", "HEAD"])?;
    if head != format!("refs/heads/{}", made.branch) {
        return moved("it is on another branch");
    }
    Ok(())
}

/// The current branch, else `commit` (detached, or a name that reads as an option).
fn current_base(folder: Dir<'_>, commit: &str) -> String {
    git(folder, &["symbolic-ref", "--quiet", "--short", "HEAD"])
        .ok()
        .filter(|b| !b.is_empty() && !b.starts_with('-'))
        .unwrap_or_else(|| commit.to_owned())
}

fn has_branch_ref(folder: Dir<'_>, branch: &str) -> bool {
    git(folder, &["rev-parse", "--verify", "--quiet", &format!("refs/heads/{branch}")]).is_ok()
}

/// Git refused an add because another start took that path or branch first.
fn checked_out_elsewhere(error: &str) -> bool {
    error.contains("is already checked out") || error.contains("is already used by worktree")
}

fn taken(error: &str) -> bool {
    error.contains("already exists") || error.contains("is already checked out")
}

/// What [`ensure_worktree`] found or made.
pub struct Ensured {
    pub worktree: Worktree,
    /// `worktree` (it was there), `branch` (its branch was, the folder is
    /// new) or None (both are new).
    pub reused: Option<&'static str>,
}

/// Ensures `~/.cmux/worktrees/<project>/<slug>` on `cmux/<slug>` (reusing an existing worktree
/// or branch, else starting from `base` / current branch); idempotent across repeated runs.
pub fn ensure_worktree(folder: &Path, name: &str, base: Option<&str>) -> Result<Ensured, String> {
    ensure_worktree_in(folder, name, base, &home()?, None, &Names::read())
}

/// Ensure a worktree while preserving a caller-provided branch name.
pub fn ensure_worktree_with_branch(
    folder: &Path,
    name: &str,
    base: Option<&str>,
    branch: &str,
) -> Result<Ensured, String> {
    if branch.is_empty() || branch.starts_with('-') || branch.ends_with('/') {
        return Err("the branch must be a non-empty git branch name".into());
    }
    ensure_worktree_in(folder, name, base, &home()?, Some(branch), &Names::read())
}

pub(super) type Lock = std::sync::Arc<std::sync::Mutex<()>>;
pub(super) type WeakLock = std::sync::Weak<std::sync::Mutex<()>>;
pub(super) type LockMap =
    std::sync::OnceLock<std::sync::Mutex<std::collections::HashMap<PathBuf, WeakLock>>>;

/// One add/ensure at a time per worktree folder (weak-interned so idle entries are pruned).
pub(super) fn name_lock(root: &Path) -> Lock {
    static LOCKS: LockMap = std::sync::OnceLock::new();
    let mut locks = LOCKS.get_or_init(Default::default).lock().unwrap_or_else(|e| e.into_inner());
    if let Some(lock) = locks.get(root).and_then(WeakLock::upgrade) {
        return lock;
    }
    locks.retain(|_, w| w.strong_count() > 0);
    let lock = Lock::default();
    locks.insert(root.to_path_buf(), std::sync::Arc::downgrade(&lock));
    lock
}

#[cfg(test)]
pub(super) fn ensure_worktree_under(
    folder: &Path,
    name: &str,
    base: Option<&str>,
    home: &Path,
    explicit_branch: Option<&str>,
) -> Result<Ensured, String> {
    ensure_worktree_in(folder, name, base, home, explicit_branch, &Names::default())
}

pub(super) fn ensure_worktree_in(
    folder: &Path,
    name: &str,
    base: Option<&str>,
    home: &Path,
    explicit_branch: Option<&str>,
    names: &Names,
) -> Result<Ensured, String> {
    let chosen = slug(name);
    if chosen.is_empty() {
        return Err(format!("{name:?} has no letters or digits to name a worktree"));
    }
    if base.is_some_and(|b| b.is_empty() || b.starts_with('-')) {
        return Err("the base must be a ref or commit, not an option".into());
    }
    let layout = layout(folder.into(), home, names)?;
    let root = layout.parent.join(&chosen);
    let branch = explicit_branch
        .map(str::to_owned)
        .unwrap_or_else(|| format!("{}{chosen}", layout.branch_prefix));
    let lock = name_lock(&root);
    let _held = lock.lock().unwrap_or_else(|e| e.into_inner());
    // A second pass covers another process adding it meanwhile.
    for _ in 0..2 {
        if root.exists() {
            // Under the repository's lock: another worktree half added fails the listing.
            let listed = with_repo_lock(folder.into(), || listed_worktree(folder, &root));
            let listed = listed.ok_or_else(|| {
                format!("{} exists but is not a worktree of this repository", root.display())
            })?;
            if let Some(requested) = explicit_branch
                && listed.as_deref() != Some(requested)
            {
                return Err(format!(
                    "{} already uses branch {:?}, not requested {:?}",
                    root.display(),
                    listed.as_deref().unwrap_or("(detached)"),
                    requested
                ));
            }
            let branch = listed.unwrap_or_else(|| branch.clone());
            let base =
                git(folder, &["config", &format!("branch.{branch}.cmuxBase")]).unwrap_or_default();
            let cwd = Some(root.join(&layout.prefix))
                .filter(|c| !layout.prefix.is_empty() && c.is_dir())
                .unwrap_or_else(|| root.clone());
            let worktree =
                Worktree { root: root.clone(), branch, base, cwd, root_pin: None, root_held: None };
            return Ok(Ensured { worktree, reused: Some("worktree") });
        }
        crate::home_fs::create_dirs(&layout.parent)
            .map_err(|e| format!("{}: {e}", layout.parent.display()))?;
        let path = root.to_string_lossy().into_owned();
        let (added, commit, base, reused) = if has_branch_ref(folder.into(), &branch) {
            let commit = git(
                folder,
                &["rev-parse", "--verify", "--quiet", &format!("refs/heads/{branch}^{{commit}}")],
            )?;
            let base = git(folder, &["config", &format!("branch.{branch}.cmuxBase")])
                .unwrap_or_else(|_| commit.clone());
            let added =
                git_repo_write(folder, &["worktree", "add", "--no-checkout", &path, &branch]);
            (added, commit, base, Some("branch"))
        } else {
            let commit = match base {
                Some(b) => {
                    git(folder, &["rev-parse", "--verify", "--quiet", &format!("{b}^{{commit}}")])
                        .map_err(|_| format!("no commit {b:?} in {}", folder.display()))?
                }
                None => git(folder, &["rev-parse", "--verify", "--quiet", "HEAD^{commit}"])?,
            };
            let label = base
                .filter(|b| *b != "HEAD")
                .map(str::to_owned)
                .unwrap_or_else(|| current_base(folder.into(), &commit));
            let add = ["worktree", "add", "--no-checkout", "-b", &branch, &path, &commit];
            let added = git_repo_write(folder, &add);
            (added, commit, label, None)
        };
        match added {
            Ok(_) => {}
            // Its branch in another folder: no rerun fixes that, so git's
            // words (which name the folder) are the error.
            Err(e) if checked_out_elsewhere(&e) => {
                return Err(format!("{branch} is checked out in another worktree: {e}"));
            }
            Err(e) if taken(&e) => continue,
            Err(e) => return Err(e),
        }
        let made = Worktree {
            root: root.clone(),
            branch: branch.clone(),
            base,
            cwd: root.clone(),
            root_pin: None,
            root_held: None,
        };
        let worktree = fill(folder.into(), &layout, made, &commit, reused.is_some())?;
        return Ok(Ensured { worktree, reused });
    }
    Err(format!(
        "{} kept being added and removed while this ran (another process makes worktrees there)",
        root.display()
    ))
}

/// `root` as a worktree of `folder`'s repository: Some(its branch, None
/// when detached), None when the repository lists no worktree there.
pub(super) fn listed_worktree(folder: &Path, root: &Path) -> Option<Option<String>> {
    let want = std::fs::canonicalize(root).ok()?;
    let listed = git(folder, &["worktree", "list", "--porcelain"]).ok()?;
    let mut found = false;
    for line in listed.lines() {
        if let Some(path) = line.strip_prefix("worktree ") {
            if found {
                return Some(None);
            }
            found = std::fs::canonicalize(path).is_ok_and(|p| p == want);
        } else if found && let Some(b) = line.strip_prefix("branch refs/heads/") {
            return Some(Some(b.to_owned()));
        }
    }
    found.then_some(None)
}
