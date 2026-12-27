//! Where another machine's files (`acpmux session move --from HOST`) are put together.
//!
//! HOST sends them in parts: a commit, a pack, the uncommitted changes over it. Each part can be
//! harmless and the whole a git repository, whose settings name programs that a plain `git status`
//! runs. So nothing is judged by its parts, and nothing is written into the result later:
//!
//! 1. [`Private::make`]: a new folder that only this user reads and HOST has no name for, held as
//!    not trusted before the first byte.
//! 2. Every part goes into its [`Private::tree`].
//! 3. [`Private::publish`] looks at the complete tree on the disk ([`look`]), records its final
//!    place as not trusted, and puts it there with one rename.
//!
//! A refusal, or any other end before the rename, removes the folder.

use super::*;
use std::fs;

/// The folder in acpmux's home that holds the private folders.
const INCOMING: &str = "incoming";
/// Ends each refusal: what the person can do.
const ELSE: &str = "Nothing of it was kept here. Correct this on the other machine, or make a \
     folder here yourself and pass --cwd: the chat then comes without files.";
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

/// A folder in the making. Dropped before [`Self::publish`] ends, it is removed.
pub(super) struct Private {
    root: tempfile::TempDir,
}

/// The chat's folder in its final place.
pub(super) struct Published {
    /// The top of what came.
    pub(super) top: PathBuf,
    /// The chat's folder: the top, or a folder in it.
    pub(super) there: PathBuf,
    /// Names in it that make programs start.
    pub(super) starts: Vec<String>,
}

impl Private {
    /// Makes one on this machine, held as not trusted at its daemon `client`.
    pub(super) async fn make(client: &Client) -> Result<Self> {
        let made = tokio::task::spawn_blocking(|| {
            let base = crate::config::home().join(INCOMING);
            crate::home_fs::create_dirs(&base)?;
            let base = base.canonicalize()?;
            // Its name is random, and only this user can open it.
            let root = tempfile::Builder::new().prefix("").rand_bytes(24).tempdir_in(base)?;
            // What `git init` makes here, before anything of the other machine is.
            let blank = root.path().join("blank");
            let out = run_here(
                "read -r d || exit 2; git init -q -- \"$d\"",
                format!("{}\n", blank.display()).as_bytes(),
            )?;
            if !out.ok {
                bail!("git made no repository here: {}", out.stderr.trim());
            }
            Ok::<_, anyhow::Error>(Self { root })
        })
        .await?
        .context("no private folder was made for the other machine's files")?;
        untrusted(client, &made.tree()).await?;
        Ok(made)
    }

    /// Where the chat's files go. It is made with them.
    pub(super) fn tree(&self) -> PathBuf {
        self.root.path().join("tree")
    }

    /// Takes back the answers about the folder, which is gone when this one is dropped.
    pub(super) async fn forget(&self, client: &Client) {
        let _ = answer(client, &self.tree(), "unknown").await;
    }

    /// Looks at the complete tree and puts it in a new folder of `~/Projects/moved`, named after
    /// `theirs`. `there`: the chat's folder in the tree.
    pub(super) async fn publish(
        &self,
        client: &Client,
        there: &Path,
        theirs: &Path,
    ) -> Result<Published> {
        let tree = self.tree();
        let sub = there.strip_prefix(&tree).context("the chat's folder is not in its files")?;
        let (sub, name) = (sub.to_path_buf(), files::fresh_name(theirs));
        let blank = self.root.path().join("blank");
        let (starts, top) = tokio::task::spawn_blocking({
            let (tree, sub) = (tree.clone(), sub.clone());
            move || {
                let starts = look(&tree, &blank)?;
                chats_folder(&tree, &tree.join(&sub))?;
                use std::os::unix::fs::PermissionsExt as _;
                fs::set_permissions(&tree, fs::Permissions::from_mode(0o700))?;
                Ok::<_, anyhow::Error>((starts, free_place(&name)?))
            }
        })
        .await??;
        let there = top.join(&sub);
        // Before it is there: no program finds it with no answer.
        untrusted(client, &top).await?;
        untrusted(client, &there).await?;
        let moved = tokio::task::spawn_blocking({
            let (from, to) = (tree.clone(), top.clone());
            move || fs::rename(from, to)
        })
        .await?;
        let held = match moved {
            Ok(()) => held(client, &there).await,
            Err(e) => Err(anyhow!(e).context(format!(
                "the other machine's files were not put in {} (it must be on the same disk as \
                 {})",
                top.display(),
                crate::config::home().display()
            ))),
        };
        if let Err(e) = held {
            for folder in [&there, &top] {
                let _ = answer(client, folder, "unknown").await;
            }
            let _ = tokio::task::spawn_blocking(move || fs::remove_dir_all(top)).await;
            return Err(e);
        }
        Ok(Published { top, there, starts })
    }
}

/// The refusal `e` of the other machine's files, with what the person can do.
pub(super) fn refused(e: &anyhow::Error) -> anyhow::Error {
    anyhow!("{e:#}. {ELSE}")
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
pub(super) fn look(tree: &Path, blank: &Path) -> Result<Vec<String>> {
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
    let (mut starts, mut count, mut bytes) = (Vec::new(), 0usize, 0u64);
    let mut folders = vec![tree.clone()];
    while let Some(folder) = folders.pop() {
        if repository(&folder) || (folder != *tree && there(&folder.join(".git"))) {
            bail!("the other machine's files hold a git repository in {}", told(&folder));
        }
        starts.extend(STARTERS.iter().map(|n| folder.join(n)).filter(|p| there(p)));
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
            if kind.is_symlink() {
                if !stays(tree, &folder, &fs::read_link(&path)?) {
                    bail!("a link in the other machine's files leaves them: {}", told(&path));
                }
            } else if kind.is_dir() {
                if !(ours && path == own) {
                    folders.push(path);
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
    Ok(starts)
}

/// Refuses `there`, a folder in the looked-at `tree`, as the chat's: it is a real folder, not in
/// the repository made here, and git finds that repository in it, or none of the tree's.
fn chats_folder(tree: &Path, there: &Path) -> Result<()> {
    use std::os::unix::fs::MetadataExt as _;
    if there.canonicalize()? != there {
        bail!("the chat's subfolder is a link in the other machine's files");
    }
    // By what the folder is, not by its name: the disk may read `.GIT` as `.git`.
    let id = |path: &Path| path.symlink_metadata().map(|m| (m.dev(), m.ino())).ok();
    let own = id(&tree.join(".git"));
    if own.is_some() && there.ancestors().take_while(|at| *at != tree).any(|at| id(at) == own) {
        bail!("the chat's subfolder is in git's own folder");
    }
    let found = git(there, &["-c", "safe.bareRepository=explicit", "rev-parse", "--show-toplevel"])
        .map(PathBuf::from);
    let right = match &found {
        Some(top) if own.is_some() => top == tree,
        Some(top) => !top.starts_with(tree),
        None => own.is_none(),
    };
    if !right {
        bail!("git takes the chat's subfolder for a repository of its own");
    }
    Ok(())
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

/// Whether the link `to`, read in `folder`, stays in `tree`, with every link on its way. A name
/// that is not there yet is taken as it is written.
fn stays(tree: &Path, folder: &Path, to: &Path) -> bool {
    use std::path::Component;
    let mut at = folder.to_path_buf();
    for part in to.components() {
        match part {
            Component::CurDir => {}
            Component::ParentDir => {
                at.pop();
            }
            Component::Normal(name) => {
                at.push(name);
                if at.symlink_metadata().is_ok_and(|m| m.is_symlink()) {
                    // A link to nothing can become a link to anything.
                    let Ok(real) = at.canonicalize() else { return false };
                    at = real;
                }
            }
            Component::RootDir | Component::Prefix(_) => return false,
        }
        if !at.starts_with(tree) {
            return false;
        }
    }
    // The repository made here is not theirs to point into.
    !at.starts_with(tree.join(".git"))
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
