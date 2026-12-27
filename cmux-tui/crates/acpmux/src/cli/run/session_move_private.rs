//! Where another machine's files (`acpmux session move --from HOST`) are put together.
//!
//! HOST sends them in parts: a commit, a pack, the uncommitted changes over it. Each part can be
//! harmless and the whole a git repository, whose settings name programs that a plain `git status`
//! runs. So nothing is judged by its parts, and nothing is written into the result later:
//!
//! 1. [`Private::make`]: a new folder that only this user reads and HOST has no name for, held as
//!    not trusted before the first byte. git runs in it as [`quiet::alone`] says.
//! 2. Every part goes into its [`Private::tree`].
//! 3. [`Private::publish`] looks at the complete tree on the disk ([`look`]), records its final
//!    place as not trusted, and puts it there with one rename.
//!
//! A refusal removes the folder ([`Private::discard`]). A move that was killed leaves it, and the
//! next one removes it: only a running move holds its folder's lock.

use super::remove::remove;
use super::*;
use crate::machine_record::HeldLock;
use std::fs;

/// The folder in acpmux's home that holds the private folders.
const INCOMING: &str = "incoming";
/// The files in one of them.
const TREE: &str = "tree";
/// Held in each of them while its move runs.
const LOCK: &str = "lock";
/// The letters and digits in the name of one of them.
const NAME: usize = 24;
/// Ends each refusal: what the person can do.
const ELSE: &str = "Correct this on the other machine, or make a folder here yourself and pass \
     --cwd: the chat then comes without files.";
/// Files and folders that make agents, shells and editors start programs.
const STARTERS: [&str; 13] = [
    ".mcp.json",
    ".claude",
    ".codex",
    ".cursor",
    ".gemini",
    ".opencode",
    "opencode.json",
    "opencode.jsonc",
    ".envrc",
    "mise.toml",
    ".mise.toml",
    ".vscode",
    crate::config::folder_profiles::PROJECT_DIR,
];
/// What git itself writes in the repository made here; all else in it is as `git init` left it.
const WRITTEN: [&str; 9] = [
    "HEAD",
    "ORIG_HEAD",
    "FETCH_HEAD",
    "index",
    "logs",
    "objects",
    "packed-refs",
    "refs",
    // `git apply` and `reset` leave this one empty, or not at all.
    "COMMIT_EDITMSG",
];

/// A folder in the making.
pub(super) struct Private {
    root: tempfile::TempDir,
    /// The final place, until the files are there and held.
    placed: Option<PathBuf>,
    _lock: HeldLock,
}

/// The chat's folder in its final place.
pub(super) struct Published {
    /// The top of what came.
    pub(super) top: PathBuf,
    /// The chat's folder: the top, or a folder in it.
    pub(super) there: PathBuf,
    /// Names in it that make programs start.
    pub(super) starts: Vec<String>,
    /// Whether it has files that its repository wants in another text encoding ([`usual`]).
    pub(super) encoded: bool,
}

/// What [`look`] found in files that may stay.
#[derive(Debug)]
pub(super) struct Looked {
    /// Names in them that make programs start.
    pub(super) starts: Vec<String>,
    /// Whether a `.gitattributes` in them names `working-tree-encoding`.
    pub(super) encoded: bool,
}

impl Private {
    /// Makes one on this machine, held as not trusted at its daemon `client`.
    pub(super) async fn make(client: &Client) -> Result<Self> {
        let (made, old) = tokio::task::spawn_blocking(|| {
            let base = incoming(&crate::config::home())?;
            // One move at a time looks for old ones and makes its own.
            let turn = fs::File::create(base.with_extension(LOCK))?;
            turn.lock()?;
            let old = sweep(&base)?;
            // Its name is random, and only this user can open it.
            let root = tempfile::Builder::new().prefix("").rand_bytes(NAME).tempdir_in(base)?;
            let lock = fs::File::create(root.path().join(LOCK))?;
            let lock = HeldLock::take(lock, "another move has it")?;
            let made = Self { root, placed: None, _lock: lock };
            // What `git init` makes here, before anything of the other machine is.
            let blank = made.root.path().join("blank");
            let out = run_here(
                &quiet::alone(
                    "read -r d || exit 2; git init -q -- \"$d\" && acpmux_as_kept \"$d\"",
                ),
                format!("{}\n", blank.display()).as_bytes(),
            )?;
            if !out.ok {
                bail!("git made no repository here: {}", out.stderr.trim());
            }
            Ok::<_, anyhow::Error>((made, old))
        })
        .await?
        .context("no private folder was made for the other machine's files")?;
        for folder in old {
            if there(&folder) {
                tell!("move: an earlier move left {}: remove it", folder.display());
            } else {
                let _ = answer(client, &folder.join(TREE), "unknown").await;
            }
        }
        untrusted(client, &made.tree()).await?;
        Ok(made)
    }

    /// Where the chat's files go. It is made with them.
    pub(super) fn tree(&self) -> PathBuf {
        self.root.path().join(TREE)
    }

    /// Removes what is here of the files, but for those in their final place, and takes back the
    /// answers about it. Returns what could not be removed: it stays not trusted.
    pub(super) async fn discard(self, client: &Client) -> Vec<PathBuf> {
        let mut left = Vec::new();
        for (folder, held) in [(self.root.path().to_path_buf(), self.tree())]
            .into_iter()
            .chain(self.placed.clone().map(|top| (top.clone(), top)))
        {
            let gone = tokio::task::spawn_blocking({
                let folder = folder.clone();
                move || remove(&folder)
            });
            if matches!(gone.await, Ok(Ok(()))) {
                let _ = answer(client, &held, "unknown").await;
            } else {
                left.push(folder);
            }
        }
        left
    }

    /// Looks at the complete tree and puts it in a new folder of `~/Projects/moved`, named after
    /// `theirs`. `there`: the chat's folder in the tree.
    pub(super) async fn publish(
        &mut self,
        client: &Client,
        there: &Path,
        theirs: &Path,
    ) -> Result<Published> {
        let tree = self.tree();
        let sub = there.strip_prefix(&tree).context("the chat's folder is not in its files")?;
        let (sub, name) = (sub.to_path_buf(), files::fresh_name(theirs));
        let blank = self.root.path().join("blank");
        let (starts, encoded, top) = tokio::task::spawn_blocking({
            let (tree, sub) = (tree.clone(), sub.clone());
            move || {
                let Looked { starts, encoded } = look(&tree, &blank)?;
                chats_folder(&tree, &tree.join(&sub))?;
                usual(&tree, encoded)?;
                use std::os::unix::fs::PermissionsExt as _;
                fs::set_permissions(&tree, fs::Permissions::from_mode(0o700))?;
                Ok::<_, anyhow::Error>((starts, encoded, free_place(&name)?))
            }
        })
        .await??;
        // Its parts anew: a join with an empty path ends in a slash, and the chat keeps the name.
        let there: PathBuf = top.join(&sub).components().collect();
        self.placed = Some(top.clone());
        // Before it is there: no program finds it with no answer. Each folder in it has this one.
        untrusted(client, &top).await?;
        tokio::task::spawn_blocking({
            let (from, to) = (tree.clone(), top.clone());
            move || fs::rename(from, to)
        })
        .await?
        .with_context(|| {
            format!(
                "the other machine's files were not put in {} (it must be on the same disk as {})",
                top.display(),
                crate::config::home().display()
            )
        })?;
        held(client, &there).await?;
        self.placed = None;
        Ok(Published { top, there, starts, encoded })
    }
}

/// The refusal `e` of the other machine's files, of which `left` is still here, with what the
/// person can do.
pub(super) fn refused(e: &anyhow::Error, left: &[PathBuf]) -> anyhow::Error {
    if left.is_empty() {
        return anyhow!("{e:#}. Nothing of it was kept here. {ELSE}");
    }
    let left: Vec<_> = left.iter().map(|p| p.display().to_string()).collect();
    anyhow!(
        "{e:#}. Files of it are still here, not trusted, and could not be removed: {}. Remove \
         them yourself. {ELSE}",
        pack::some(left.iter())
    )
}

/// The folder in `home` that holds the private folders: one of this user, and no link.
fn incoming(home: &Path) -> Result<PathBuf> {
    use std::os::unix::fs::MetadataExt as _;
    let base = home.join(INCOMING);
    crate::home_fs::create_dirs(&base)?;
    let meta = base.symlink_metadata()?;
    // SAFETY: it reads this process's own user and cannot fail.
    if !meta.is_dir() || meta.uid() != unsafe { libc::geteuid() } {
        bail!("{} is no folder of yours: remove it", base.display());
    }
    Ok(home.canonicalize()?.join(INCOMING))
}

/// Removes the folders in `base` whose move no longer runs. Returns them, removed or not. Only a
/// folder with a name that a move gives, whose lock this can take.
fn sweep(base: &Path) -> Result<Vec<PathBuf>> {
    use std::os::unix::fs::OpenOptionsExt as _;
    let mut old = Vec::new();
    for entry in fs::read_dir(base)? {
        let entry = entry?;
        let name = entry.file_name();
        let ours =
            name.len() == NAME && name.as_encoded_bytes().iter().all(u8::is_ascii_alphanumeric);
        if !ours || !entry.file_type()?.is_dir() {
            continue;
        }
        let folder = entry.path();
        // A running move made its lock before this one could look. One with no lock was cut before
        // anything came into it, so it goes only when it is empty.
        let lock = fs::OpenOptions::new()
            .read(true)
            .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
            .open(folder.join(LOCK));
        match lock {
            Ok(lock) => {
                if HeldLock::take(lock, "it runs").is_err() {
                    continue;
                }
                let _ = remove(&folder);
            }
            Err(_) => {
                let _ = fs::remove_dir(&folder);
            }
        }
        old.push(folder);
    }
    Ok(old)
}

async fn answer(client: &Client, folder: &Path, level: &str) -> Result<()> {
    client.request(method::ACP_TRUST_SET, json!({"cwd": folder, "level": level})).await?;
    Ok(())
}

async fn untrusted(client: &Client, folder: &Path) -> Result<()> {
    answer(client, folder, "untrusted").await
}

/// The daemon reads back that it holds the chat in `there`: the app asks before the chat goes on,
/// and Claude Code starts without the folder's settings and MCP servers (`hub/restricted.rs`).
async fn held(client: &Client, there: &Path) -> Result<()> {
    let trust = client.request(method::ACP_TRUST_GET, json!({"cwd": there})).await?;
    if trust.get("level").and_then(Value::as_str) != Some("untrusted") {
        bail!("{} was not held as not trusted", there.display());
    }
    Ok(())
}

/// A path in `~/Projects/moved` that names nothing yet.
fn free_place(name: &str) -> Result<PathBuf> {
    let home = dirs::home_dir().context("this machine has no home folder")?;
    let moved = home.join(crate::trust_auto::MOVED);
    fs::create_dir_all(&moved)?;
    // Made and removed: the rename needs a name that is free, and a guess of it is no use.
    let made = tempfile::Builder::new()
        .prefix(&format!("{name}."))
        .rand_bytes(8)
        .tempdir_in(moved.canonicalize()?)?;
    let at = made.path().to_path_buf();
    made.close()?;
    Ok(at)
}

/// Looks at the complete `tree` on this disk, which decides which names are the same: the only
/// repository in it is the one made here (like `blank`), no link leaves it, and all else is files
/// and folders. Returns the names in it that make programs start.
pub(super) fn look(tree: &Path, blank: &Path) -> Result<Looked> {
    let tree = &tree.canonicalize()?;
    let own = tree.join(".git");
    let ours = own.symlink_metadata().is_ok();
    if ours {
        same(&own, &blank.join(".git"), &WRITTEN)
            .context("the repository made here is not as it was made")?;
    }
    let told = |path: &Path| {
        let name = path.strip_prefix(tree).unwrap_or(path).to_string_lossy();
        if name.is_empty() { ".".to_owned() } else { name.escape_debug().to_string() }
    };
    let (mut starts, mut encoded, mut count, mut bytes) = (Vec::new(), false, 0usize, 0u64);
    // What git keeps of them is counted too, and not looked at again.
    let mut folders = vec![(tree.clone(), false)];
    while let Some((folder, gits)) = folders.pop() {
        if !gits {
            if repository(&folder) || (folder != *tree && there(&folder.join(".git"))) {
                bail!("the other machine's files hold a git repository in {}", told(&folder));
            }
            encoded = encoded || names_encoding(&folder.join(".gitattributes"));
            starts.extend(STARTERS.iter().map(|n| folder.join(n)).filter(|p| there(p)));
        }
        let entries =
            fs::read_dir(&folder).with_context(|| format!("{} was not read", told(&folder)))?;
        for entry in entries {
            let path = entry?.path();
            count = count.saturating_add(1);
            if count > pack::MAX_ENTRIES {
                bail!("the other machine's files are more than {}", pack::MAX_ENTRIES);
            }
            let meta = path.symlink_metadata()?;
            let kind = meta.file_type();
            // A folder's own size is not the same on each disk.
            bytes = bytes.saturating_add(if kind.is_file() { meta.len() } else { 0 });
            if bytes > pack::MAX_UNPACKED {
                bail!("the other machine's files are more than {} GiB", pack::MAX_UNPACKED >> 30);
            }
            if kind.is_dir() {
                let gits = gits || (ours && path == own);
                folders.push((path, gits));
            } else if gits {
                // As git wrote it.
            } else if kind.is_symlink() {
                if !stays(tree, &folder, &fs::read_link(&path)?) {
                    bail!("a link in the other machine's files leaves them: {}", told(&path));
                }
            } else if !kind.is_file() {
                bail!("{} is no file, folder or link", told(&path));
            }
        }
    }
    // As they are: `pack::some` escapes them where they are told.
    let mut starts: Vec<String> = starts
        .iter()
        .map(|p| p.strip_prefix(tree).unwrap_or(p).to_string_lossy().into_owned())
        .collect();
    starts.sort();
    Ok(Looked { starts, encoded })
}

/// Whether the `.gitattributes` at `path` may name `working-tree-encoding`. One that is no plain
/// file, or that is large, may.
fn names_encoding(path: &Path) -> bool {
    const LARGE: u64 = 1 << 20;
    match path.symlink_metadata() {
        Err(_) => false,
        Ok(meta) if !meta.is_file() || meta.len() > LARGE => true,
        Ok(_) => fs::read(path).map_or(true, |text| {
            let name = b"working-tree-encoding";
            text.windows(name.len()).any(|at| at == name)
        }),
    }
}

/// Gives the looked-at `tree` git's usual attributes back. Its files are as git keeps them, which
/// git takes for unchanged, but for those of another text encoding: these stay as they are kept.
fn usual(tree: &Path, encoded: bool) -> Result<()> {
    let attributes = tree.join(quiet::ATTRIBUTES);
    if !there(&attributes) {
        return Ok(());
    }
    if encoded {
        return Ok(fs::write(attributes, quiet::UTF8)?);
    }
    Ok(fs::remove_file(attributes)?)
}

/// Refuses `there`, a folder in the looked-at `tree`, as the chat's: it is a real folder, not in
/// the repository made here, and git finds that repository in it, or none of the tree's.
fn chats_folder(tree: &Path, there: &Path) -> Result<()> {
    if there.canonicalize()? != there {
        bail!("the chat's subfolder is a link in the other machine's files");
    }
    if in_our_repository(tree, there) {
        bail!("the chat's subfolder is in git's own folder");
    }
    let own = self::there(&tree.join(".git"));
    let found = run_here(
        &quiet::alone(
            "read -r d || exit 2\n\
             git -c safe.bareRepository=explicit -C \"$d\" rev-parse --show-toplevel",
        ),
        format!("{}\n", there.display()).as_bytes(),
    )?;
    let found = found.ok.then(|| PathBuf::from(found.stdout.trim_end_matches('\n')));
    let right = match &found {
        Some(top) if own => top == tree,
        Some(top) => !top.starts_with(tree),
        None => !own,
    };
    if !right {
        bail!("git takes the chat's subfolder for a repository of its own");
    }
    Ok(())
}

/// Whether `at` is the repository made in `tree`, or in it: by what each folder is, not by its
/// name, since the disk may read `.GIT` as `.git`.
fn in_our_repository(tree: &Path, at: &Path) -> bool {
    use std::os::unix::fs::MetadataExt as _;
    let id = |path: &Path| path.symlink_metadata().map(|m| (m.dev(), m.ino())).ok();
    let own = id(&tree.join(".git"));
    own.is_some() && at.ancestors().take_while(|at| *at != tree).any(|at| id(at) == own)
}

fn there(path: &Path) -> bool {
    path.symlink_metadata().is_ok()
}

/// Whether git takes `folder` itself for a repository, or would with one more part: it holds a
/// `HEAD`, or two of the others. A part counts only as what git reads: a file, a folder, or a link.
fn repository(folder: &Path) -> bool {
    let is = |name: &str, dir: bool| {
        let found = folder.join(name).symlink_metadata();
        found.is_ok_and(|m| m.is_symlink() || m.is_dir() == dir)
    };
    let others = [("config", false), ("commondir", false), ("objects", true), ("refs", true)];
    is("HEAD", false) || others.iter().filter(|(name, dir)| is(name, *dir)).count() >= 2
}

/// Whether the link `to`, read in `folder`, stays in `tree`, with every link on its way. Each step
/// is known to be in `tree` before the disk is asked about it: asking can already mean something
/// outside (a network folder is mounted when it is named). A name that is not there yet is taken
/// as it is written.
fn stays(tree: &Path, folder: &Path, to: &Path) -> bool {
    use std::path::Component;
    /// The parts of `to`, the next one last; none for a whole path.
    fn parts(to: &Path) -> Option<Vec<Option<std::ffi::OsString>>> {
        let mut parts = Vec::new();
        for part in to.components() {
            match part {
                Component::CurDir => {}
                Component::ParentDir => parts.push(None),
                Component::Normal(name) => parts.push(Some(name.to_owned())),
                Component::RootDir | Component::Prefix(_) => return None,
            }
        }
        parts.reverse();
        Some(parts)
    }
    let Some(mut left) = parts(to) else { return false };
    let (mut at, mut links) = (folder.to_path_buf(), 0);
    while let Some(part) = left.pop() {
        match &part {
            None => {
                at.pop();
            }
            Some(name) => at.push(name),
        }
        // The repository made here is not theirs to point into.
        if !at.starts_with(tree) || in_our_repository(tree, &at) {
            return false;
        }
        if part.is_some() && at.symlink_metadata().is_ok_and(|m| m.is_symlink()) {
            links += 1;
            // As many as a disk follows.
            let next = fs::read_link(&at).ok().filter(|_| links <= 40);
            let Some(next) = next.and_then(|to| parts(&to)) else { return false };
            at.pop();
            left.extend(next);
        }
    }
    true
}

/// Refuses `made` unless it holds what `blank` does, byte for byte, but for the names in `but`.
fn same(made: &Path, blank: &Path, but: &[&str]) -> Result<()> {
    let names = |dir: &Path| -> Result<std::collections::BTreeSet<std::ffi::OsString>> {
        let mut names = std::collections::BTreeSet::new();
        for entry in fs::read_dir(dir)? {
            names.insert(entry?.file_name());
        }
        names.retain(|name| !but.iter().any(|b| name.to_str() == Some(*b)));
        Ok(names)
    };
    let (theirs, ours) = (names(made)?, names(blank)?);
    if let Some(name) = theirs.symmetric_difference(&ours).next() {
        bail!("{} differs", name.to_string_lossy().escape_debug());
    }
    for name in ours {
        let (a, b) = (made.join(&name), blank.join(&name));
        let (kind, was) = (a.symlink_metadata()?.file_type(), b.symlink_metadata()?.file_type());
        if kind != was {
            bail!("{} differs", name.to_string_lossy().escape_debug());
        }
        if kind.is_dir() {
            same(&a, &b, &[])?;
        } else if kind.is_symlink() {
            if fs::read_link(&a)? != fs::read_link(&b)? {
                bail!("{} differs", name.to_string_lossy().escape_debug());
            }
        } else if fs::read(&a)? != fs::read(&b)? {
            bail!("{} differs", name.to_string_lossy().escape_debug());
        }
    }
    if there(&made.join("objects/info/alternates")) {
        bail!("objects/info/alternates is there");
    }
    Ok(())
}

impl Published {
    /// What the person is told.
    pub(super) fn notice(&self, name: &str, theirs: &Path, checkout: bool) -> String {
        let mut said = format!(
            "{} came from {name} and is not trusted yet: trust it in the app, or with \
             `cmux setup trust`, before the chat goes on there.",
            self.top.display()
        );
        if !self.starts.is_empty() {
            let names = pack::some(self.starts.iter());
            said.push_str(&format!(" These files in it can start programs: {names}."));
        }
        if self.encoded {
            said.push_str(
                " Its repository wants some files in another text encoding (working-tree-encoding): \
                 here they are UTF-8. To have them as there, remove .git/info/attributes and check \
                 them out again.",
            );
        }
        said.push_str(&format!(" The original stays on {name} in {}.", theirs.display()));
        if checkout {
            said.push_str(
                " It is a repository of its own here, with no remote. Files that git ignores, \
                 files that can hold secrets, submodules, and the data that a checkout has \
                 registered for its lanes did not come.",
            );
        }
        said
    }
}

#[cfg(all(test, acpmux_tests_cli))]
#[path = "session_move_private_tests.rs"]
mod tests;
