//! Folder trust (`acp.trust.get` / `acp.trust.set`), owned by acpmux.
//!
//! `get` is a read-only projection: each agent's own level for the folder,
//! read from Claude Code's `~/.claude.json` (`projects[cwd].hasTrustDialogAccepted`)
//! and Codex's `~/.codex/config.toml` (`[projects."<cwd>"] trust_level`), and
//! acpmux's own decision for the folder. Those agent files keep their one
//! writer; acpmux never writes them. `set` records the user's decision in
//! acpmux's own per-folder record (`<home>/trust.json`); level `unknown`
//! clears it, so each agent's own level answers again.
//!
//! A folder in a git repository (`repository`) with no decision of its own takes its linked
//! worktree's decision, else its repository's, and that answers it as its own would (before
//! each agent's level): "Trust this repo" answers every worktree of it once, Not now holds in
//! every one, and a worktree cmux makes for a chat is never asked about again.
//! Nothing else is inherited: a decision for a plain folder covers that folder alone, and a
//! repository at or above home (or with home unknown) is never answered as a whole.
//!
//! A folder the app made for a new chat (agent-home, `made_by_cmux`), and a worktree cmux made
//! (`~/.cmux/worktrees/<project>/<name>`, `cmux_worktree`), is trusted by construction when
//! acpmux has no record for it: nobody is asked. An agent's own untrusted level, for the
//! worktree or its repository, still holds a cmux worktree, and for a Web client it counts as
//! an auto-trust rule does: no person's answer.
//! A folder this daemon made itself for a proven peer's chat with no folder (the owner's own
//! daemon on another machine: the app's Remote chat with "No folder", `server/remote_guard.rs`
//! `peer_scratch`) is the host's agent-home: an empty, owner-only folder under this process's
//! scratch root, holding the same marker. It is trusted the way a cmux worktree is: nobody is
//! asked, a person's own answer or an agent's own untrusted level still wins, and for a Web
//! client it counts as an auto-trust rule does (no person's answer), so a Web caller that names
//! such a folder still waits for one (cmux#13742).
//! A folder under the person's project roots, or in a repository whose remotes are all the
//! person's own organizations, is trusted the same way (`trust_auto.rs`, switchable in Settings);
//! an explicit "Don't trust" or an agent's own untrusted level still wins.
//! These rules serve `get` and the trust gate (`session_level`) alike.

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};

use serde_json::{Value, json};

/// A folder's trust: what the pane shows and asks about.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Level {
    Trusted,
    Untrusted,
    Unknown,
}

impl Level {
    pub fn parse(text: &str) -> Option<Self> {
        match text {
            "trusted" => Some(Self::Trusted),
            "untrusted" => Some(Self::Untrusted),
            "unknown" => Some(Self::Unknown),
            _ => None,
        }
    }

    pub fn as_str(self) -> &'static str {
        match self {
            Self::Trusted => "trusted",
            Self::Untrusted => "untrusted",
            Self::Unknown => "unknown",
        }
    }

    /// The stricter of two levels: untrusted over unknown over trusted.
    pub fn stricter(self, other: Self) -> Self {
        let rank = |level: Self| match level {
            Self::Untrusted => 0,
            Self::Unknown => 1,
            Self::Trusted => 2,
        };
        if rank(self) <= rank(other) { self } else { other }
    }
}

/// Where the agents' files and acpmux's record live.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Paths {
    pub claude_json: PathBuf,
    pub codex_config: PathBuf,
    pub record: PathBuf,
    /// The folder that holds cmux's agent-home folders (`agent_home_root`): the private folder
    /// cmux makes for each new chat in a workspace without a folder. None: no such folder.
    pub agent_home: Option<PathBuf>,
    /// The folder cmux makes its worktrees in (`cmux_worktrees_root`): a linked worktree at
    /// `<root>/<project>/<name>` is one cmux made. None: no such folder.
    pub cmux_worktrees: Option<PathBuf>,
    /// The folder this daemon makes its proven peers' folderless chats in (`peer_scratch_root`):
    /// a direct child holding the marker is one acpmux made. None: no such folder.
    pub peer_scratch: Option<PathBuf>,
}

impl Paths {
    /// The user's files and this daemon's record (`config::home()`).
    pub fn current() -> Option<Self> {
        let user = dirs::home_dir()?;
        Some(Self {
            claude_json: user.join(".claude.json"),
            codex_config: user.join(".codex").join("config.toml"),
            record: crate::config::home().join("trust.json"),
            agent_home: agent_home_root(),
            cmux_worktrees: cmux_worktrees_root(),
            peer_scratch: Some(peer_scratch_root()),
        })
    }
}

/// `~/Library/Application Support/cmux-next/agent-home` on macOS (the app's
/// `AgentHome.standard`; `<data dir>/cmux/agent-home` elsewhere): the app makes each workspace's
/// agent-home folder there.
pub fn agent_home_root() -> Option<PathBuf> {
    dirs::data_dir().map(|data| data.join(cmux_config::NEXT_DIR).join("agent-home"))
}

/// `~/.cmux/worktrees` (`cmux_git::worktree_root`), where cmux makes the worktrees for its chats
/// and lanes, on every host.
pub fn cmux_worktrees_root() -> Option<PathBuf> {
    dirs::home_dir().map(|home| cmux_git::worktree_root::worktree_root_path(&home))
}

/// `<temp>/acpmux-peer-scratch-<uid>-<id>`: where this process makes the folder of a proven
/// peer's chat that names none (`server/remote_guard.rs` makes it, owner-only, on first use).
/// The id is new for each process, so the name is not one another user can make first.
pub fn peer_scratch_root() -> PathBuf {
    static ROOT: std::sync::OnceLock<PathBuf> = std::sync::OnceLock::new();
    ROOT.get_or_init(|| {
        #[cfg(unix)]
        let uid = unsafe { libc::getuid() }.to_string();
        #[cfg(not(unix))]
        let uid = "user".to_owned();
        std::env::temp_dir()
            .join(format!("acpmux-peer-scratch-{uid}-{}", uuid::Uuid::now_v7().simple()))
    })
    .clone()
}

/// The file the app writes in each agent-home folder it makes (`AgentHome.ensure`), and acpmux
/// in each peer scratch folder it makes (`peer_scratch_root`) and each Cloud peer chat folder
/// (`~/chats/<name>`, which `hub/remote_cwd.rs` then takes as a remote session's scratch).
pub const AGENT_HOME_MARKER: &str = ".cmux-agent-home";

/// A folder path the record can key: absolute, without a trailing slash.
/// The path is resolved (symlinks, `.` and `..`, /tmp vs /private/tmp) when it exists,
/// so one folder has one key.
pub fn normalize_cwd(cwd: &str) -> Result<String, String> {
    if cwd.is_empty() || !Path::new(cwd).is_absolute() {
        return Err(format!("cwd must be an absolute path, got {cwd:?}"));
    }
    let resolved = std::fs::canonicalize(cwd).map(|path| path.to_string_lossy().into_owned());
    let path = resolved.unwrap_or_else(|_| cwd.to_owned());
    let without_slash = path.trim_end_matches('/');
    Ok(if without_slash.is_empty() { "/".to_owned() } else { without_slash.to_owned() })
}

/// A recorded key as its folder's key now (`normalize_cwd`, the form every lookup uses): the
/// key is the folder's spelling when the decision was made, and the folder may since have moved
/// behind a link, been made under a link, or (on a volume that ignores case) been renamed to
/// another letter case. A key that is not an absolute path stays as written.
fn current_key(key: &str) -> String {
    normalize_cwd(key).unwrap_or_else(|_| key.to_owned())
}

/// The record as lookups read it: each key as its folder's key now (`current_key`). When two
/// keys name one folder the stricter decision holds, so a no is never hidden by a yes recorded
/// under another spelling.
fn canonical_record(record: BTreeMap<String, String>) -> BTreeMap<String, String> {
    let mut out: BTreeMap<String, String> = BTreeMap::new();
    for (key, level) in record {
        let key = current_key(&key);
        let merged = match (out.get(&key).and_then(|l| Level::parse(l)), Level::parse(&level)) {
            (Some(held), Some(new)) => held.stricter(new).as_str().to_owned(),
            (Some(held), None) => held.as_str().to_owned(),
            (None, _) => level,
        };
        out.insert(key, merged);
    }
    out
}

/// `cwd` and its parent folders, nearest first: an agent that trusts a folder
/// trusts what is inside it.
fn ancestors(cwd: &str) -> impl Iterator<Item = &str> {
    Path::new(cwd).ancestors().filter_map(Path::to_str).filter(|path| !path.is_empty())
}

/// Claude Code's level: trusted once its trust dialog was accepted for the folder.
pub fn claude_level(claude_json: &str, cwd: &str) -> Level {
    claude_level_of(serde_json::from_str::<Value>(claude_json).ok().as_ref(), cwd)
}

/// `claude_level` from the parsed file (None: absent or never whole).
fn claude_level_of(claude_json: Option<&Value>, cwd: &str) -> Level {
    let Some(projects) = claude_json.and_then(|value| value.get("projects")) else {
        return Level::Unknown;
    };
    let accepted = |path: &str| {
        projects
            .get(path)
            .and_then(|project| project.get("hasTrustDialogAccepted"))
            .and_then(Value::as_bool)
            == Some(true)
    };
    if ancestors(cwd).any(accepted) { Level::Trusted } else { Level::Unknown }
}

/// Waits between reads of a file that did not parse: a bounded 150 ms in all, then the torn
/// read stands.
const SETTLE_WAITS_MS: [u64; 4] = [10, 20, 40, 80];

/// Claude Code's `~/.claude.json`, parsed. Claude Code rewrites it in place on its start and
/// exit, so a read can land between the truncate and the write (an empty or truncated file);
/// one that does not parse is read again (`read_settled`) rather than taken as "no answer".
fn read_claude_json(path: &Path) -> Option<Value> {
    read_settled(
        || std::fs::read_to_string(path),
        |text| serde_json::from_str::<Value>(text).ok(),
        std::thread::sleep,
    )
}

/// The file `read` returns, once `parse` takes it; a file that does not parse is read again
/// after each of `SETTLE_WAITS_MS`, then given up on (None). A read error (no file) is None at
/// once, with no wait.
fn read_settled<T>(
    mut read: impl FnMut() -> std::io::Result<String>,
    parse: impl Fn(&str) -> Option<T>,
    mut wait: impl FnMut(std::time::Duration),
) -> Option<T> {
    let mut text = read().ok()?;
    for ms in SETTLE_WAITS_MS {
        if let Some(parsed) = parse(&text) {
            return Some(parsed);
        }
        wait(std::time::Duration::from_millis(ms));
        text = read().ok()?;
    }
    parse(&text)
}

/// Codex's level from `[projects."<path>"] trust_level = "…"` in its config.toml,
/// for the folder or its nearest parent that has one.
pub fn codex_level(config_toml: &str, cwd: &str) -> Level {
    let Ok(config) = config_toml.parse::<toml::Table>() else { return Level::Unknown };
    let Some(projects) = config.get("projects").and_then(toml::Value::as_table) else {
        return Level::Unknown;
    };
    ancestors(cwd)
        .find_map(|path| projects.get(path)?.get("trust_level")?.as_str().and_then(Level::parse))
        .unwrap_or(Level::Unknown)
}

/// Serializes `set`'s read, change and write of the record within this daemon.
static RECORD_LOCK: std::sync::Mutex<()> = std::sync::Mutex::new(());

/// Why a trust call failed: a bad request, or the record could not be read or written.
#[derive(Debug, PartialEq, Eq)]
pub enum Failure {
    Invalid(String),
    Record(String),
}

/// acpmux's record; a missing file is empty, an unreadable one is an error, so a
/// damaged record is never overwritten with a fresh one.
fn read_record(path: &Path) -> Result<BTreeMap<String, String>, Failure> {
    let bytes = match crate::state_read_cache::read(path) {
        Ok(bytes) => bytes,
        Err(error)
            if error
                .downcast_ref::<std::io::Error>()
                .is_some_and(|e| e.kind() == std::io::ErrorKind::NotFound) =>
        {
            return Ok(BTreeMap::new());
        }
        Err(error) => {
            return Err(Failure::Record(format!("trust record {}: {error:#}", path.display())));
        }
    };
    let text = std::str::from_utf8(&bytes)
        .map_err(|e| Failure::Record(format!("trust record {}: {e}", path.display())))?;
    serde_json::from_str(text)
        .map_err(|e| Failure::Record(format!("trust record {} is damaged: {e}", path.display())))
}

/// The git repository that holds a folder: its main working tree's root, and for a linked
/// worktree that worktree's own root.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Repository {
    pub root: PathBuf,
    /// The linked worktree's root; None in the main working tree.
    pub worktree: Option<PathBuf>,
}

/// The repository holding `cwd` (canonical), from what git wrote: a `.git` folder, or a linked
/// worktree's `.git` file whose gitdir is `<repository>/.git/worktrees/<name>`, names the file
/// back (`<gitdir>/gitdir`) and has a `commondir` resolving to that same `.git`. Everything
/// checked lives in the repository's own `.git`, so a `.git` file written by hand to point at a
/// trusted repository (or at a gitdir of its own whose `commondir` names one) proves nothing,
/// and neither does a submodule's (no `commondir`) or a bare repository's worktree. Relative
/// paths (`worktree.useRelativePaths`) resolve against the file that holds them.
pub fn repository(cwd: &Path) -> Option<Repository> {
    for folder in cwd.ancestors() {
        let dot_git = folder.join(".git");
        let Ok(meta) = std::fs::symlink_metadata(&dot_git) else { continue };
        if meta.is_dir() {
            return Some(Repository { root: folder.to_path_buf(), worktree: None });
        }
        if !meta.is_file() {
            return None;
        }
        let text = std::fs::read_to_string(&dot_git).ok()?;
        let gitdir =
            std::fs::canonicalize(folder.join(text.trim().strip_prefix("gitdir:")?.trim())).ok()?;
        let back = std::fs::read_to_string(gitdir.join("gitdir")).ok()?;
        if std::fs::canonicalize(gitdir.join(back.trim())).ok()?
            != std::fs::canonicalize(&dot_git).ok()?
        {
            return None;
        }
        let common = std::fs::read_to_string(gitdir.join("commondir")).ok()?;
        let common = std::fs::canonicalize(gitdir.join(common.trim())).ok()?;
        if common.file_name()? != ".git" || gitdir.parent()? != common.join("worktrees") {
            return None;
        }
        let root = common.parent()?.to_path_buf();
        return Some(Repository { root, worktree: Some(folder.to_path_buf()) });
    }
    None
}

/// Whether a repository at `root` may be answered as a whole: never the home folder or above
/// it (a dotfiles repository at home holds every folder in it), and never with home unknown.
fn answerable_whole(root: &Path, home: Option<&Path>) -> bool {
    home.is_some_and(|home| !home.starts_with(root))
}

/// acpmux's decision for `cwd` and the folder it was made for: the folder's own; else its
/// linked worktree's, else its repository's (`answerable_whole`). A person made each of them
/// in cmux for this folder or the repository holding it, so it answers before any agent's own
/// level, which may come from any folder above.
fn decision(
    record: &BTreeMap<String, String>,
    cwd: &str,
    repo: Option<&Repository>,
    home: Option<&Path>,
) -> Option<(String, Level)> {
    let at = |folder: &Path| {
        let folder = folder.to_str()?;
        Some((folder.to_owned(), Level::parse(record.get(folder)?)?))
    };
    at(Path::new(cwd)).or_else(|| {
        let repo = repo.filter(|repo| answerable_whole(&repo.root, home))?;
        repo.worktree.as_deref().and_then(at).or_else(|| at(&repo.root))
    })
}

/// The folder that holds what moves put here (`trust_auto::MOVED`), when `cwd` is below it.
fn moved_top(cwd: &str, home: Option<&Path>) -> Option<PathBuf> {
    let top = std::fs::canonicalize(home?.join(crate::trust_auto::MOVED)).ok()?;
    (Path::new(cwd) != top && Path::new(cwd).starts_with(&top)).then_some(top)
}

/// The decision for `cwd`, a folder below `top` that another machine's files are in: the nearest
/// answer for it or a folder above it there, else Don't trust. An agent's own level is none: it
/// can come from a folder above, which the person trusted before these files came.
fn moved_decision(record: &BTreeMap<String, String>, cwd: &str, top: &Path) -> (String, Level) {
    Path::new(cwd)
        .ancestors()
        .take_while(|at| *at != top)
        .filter_map(Path::to_str)
        .find_map(|at| Some((at.to_owned(), Level::parse(record.get(at)?)?)))
        .unwrap_or_else(|| (cwd.to_owned(), Level::Untrusted))
}

/// `acp.trust.get {cwd}` → `{cwd, level, harnesses: {claude, codex}, decided, via?, repo?}`.
pub fn get(paths: &Paths, cwd: &str) -> Result<Value, Failure> {
    let home = dirs::home_dir().and_then(|home| std::fs::canonicalize(home).ok());
    get_at(paths, cwd, home.as_deref())
}

/// `get` with the home folder named (tests use their own).
fn get_at(paths: &Paths, cwd: &str, home: Option<&Path>) -> Result<Value, Failure> {
    let cwd = normalize_cwd(cwd).map_err(Failure::Invalid)?;
    let claude = claude_level_of(read_claude_json(&paths.claude_json).as_ref(), &cwd);
    let codex =
        codex_level(&std::fs::read_to_string(&paths.codex_config).unwrap_or_default(), &cwd);
    let repo = repository(Path::new(&cwd));
    let record = canonical_record(read_record(&paths.record)?);
    let found = match moved_top(&cwd, home) {
        Some(top) => Some(moved_decision(&record, &cwd, &top)),
        None => decision(&record, &cwd, repo.as_ref(), home),
    };
    let decided = found.as_ref().map(|(_, level)| *level);
    // The folder the decision was made for, when it is not this one: Undo forgets it there.
    let via = found.map(|(folder, _)| folder).filter(|folder| *folder != cwd);
    // A worktree cmux made, unless an agent already holds it, or its repository, as untrusted.
    let worktree = claude.stricter(codex) != Level::Untrusted
        && paths.cmux_worktrees.as_deref().is_some_and(|root| cmux_worktree(root, repo.as_ref()))
        && repo.as_ref().is_some_and(|repo| agents_level(paths, &repo.root) != Level::Untrusted);
    // The repository the pane offers to trust as a whole.
    let repo = repo.filter(|repo| answerable_whole(&repo.root, home));
    let agent_home = paths.agent_home.as_deref().is_some_and(|root| made_by_cmux(root, &cwd));
    // A folder acpmux made for a proven peer's chat with no folder (the host's agent-home).
    // On a Cloud machine a paired device's is `~/chats/device-<32 hex>`, which only acpmux names.
    let device_chat = Path::new(&cwd).file_name().and_then(|n| n.to_str()).is_some_and(|name| {
        crate::hub::worktree_care::scratch::is_device_chat_name(name)
            && home.is_some_and(|home| made_by_cmux(&home.join("chats"), &cwd))
    });
    let scratch =
        device_chat || paths.peer_scratch.as_deref().is_some_and(|root| made_by_cmux(root, &cwd));
    // The person's own folders (project roots, own organizations) need no question, unless an
    // agent already holds the folder as untrusted: the rule widens an unknown, never a refusal.
    // A worktree cmux made is answered the same way: like a rule, it is no person's answer for a
    // Web client (`level_in`), since it holds its repository's content.
    let auto = (decided.is_none() && !agent_home && claude.stricter(codex) != Level::Untrusted)
        .then(|| {
            if worktree {
                Some(WORKTREE)
            } else if scratch {
                Some(PEER_SCRATCH)
            } else {
                crate::trust_auto::AutoTrust::current().reason(&cwd).map(|r| r.label())
            }
        })
        .flatten();
    // acpmux's own decision answers first; then a folder cmux made (for a chat, or a worktree)
    // or one of the person's own (trusted by construction); then the stricter of the agents'
    // levels.
    let level = decided.unwrap_or_else(|| {
        if agent_home || auto.is_some() { Level::Trusted } else { claude.stricter(codex) }
    });
    Ok(json!({
        "cwd": cwd,
        "level": level.as_str(),
        "harnesses": {"claude": claude.as_str(), "codex": codex.as_str()},
        // acpmux answered (its record, its rule for folders cmux made, or an auto-trust rule):
        // `level` holds for every agent.
        "decided": decided.is_some() || agent_home || auto.is_some(),
        // Why no question was asked (`root`, `org`, `worktree` or `scratch`); absent otherwise.
        "auto": auto,
        // The folder acpmux's decision was made for (a worktree's root, or its repository).
        "via": via,
        // The repository holding the folder: what "Trust this repo" records.
        "repo": repo.map(|repo| json!({
            "root": repo.root.to_string_lossy(),
            "worktree": repo.worktree.is_some(),
        })),
    }))
}

/// Whether acpmux's record answers Don't trust for `cwd` (its own decision, its worktree's or
/// its repository's), or may: one that cannot be read can hold that answer.
pub fn untrusted(paths: &Paths, cwd: &str) -> bool {
    get(paths, cwd).map_or(true, |trust| {
        trust.get("decided").and_then(Value::as_bool) == Some(true)
            && trust.get("level").and_then(Value::as_str) == Some("untrusted")
    })
}

/// Records Don't trust for the new folder `cwd`, and for the checkout that holds it, when its
/// content came with another machine's chat and no answer for it or its repository is recorded
/// yet. What an agent trusts, and a rule, were made before that machine chose the content, so they
/// are no answer. One record, for the whole checkout, so that one answer changes it.
pub fn hold_new(paths: &Paths, cwd: &str) -> Result<(), Failure> {
    let cwd = &normalize_cwd(cwd).map_err(Failure::Invalid)?;
    let home = dirs::home_dir().and_then(|home| std::fs::canonicalize(home).ok());
    let record = canonical_record(read_record(&paths.record)?);
    if decision(&record, cwd, repository(Path::new(cwd)).as_ref(), home.as_deref()).is_some() {
        return Ok(());
    }
    let top = repository(Path::new(cwd)).map(|repo| repo.worktree.unwrap_or(repo.root));
    for folder in top.as_deref().and_then(Path::to_str).into_iter().chain([cwd.as_str()]) {
        if !untrusted(paths, cwd) {
            set(paths, folder, Level::Untrusted.as_str())?;
        }
    }
    Ok(())
}

/// The person's own decision for `cwd` in acpmux's record, or None: never an
/// agent's level, and never the agent-home rule.
pub fn person_decision(paths: &Paths, cwd: &str) -> Result<Option<Level>, Failure> {
    let cwd = normalize_cwd(cwd).map_err(Failure::Invalid)?;
    let record = canonical_record(read_record(&paths.record)?);
    Ok(record.get(&cwd).and_then(|level| Level::parse(level)))
}

/// Whether `cwd` (normalized: canonical when it exists) is an agent-home folder the app made: a
/// real folder that is a direct child of the canonical `root`, holding the app's marker as a
/// regular file. A symlink in agent-home resolves to its target, which is then no child of the
/// root; a folder inside an agent-home folder is not one either.
fn made_by_cmux(root: &Path, cwd: &str) -> bool {
    let Ok(root) = std::fs::canonicalize(root) else { return false };
    let path = Path::new(cwd);
    if path.parent() != Some(root.as_path()) {
        return false;
    }
    // The path is its own canonical spelling and a folder, never a symlink to one.
    let canonical = std::fs::canonicalize(path).is_ok_and(|resolved| resolved == path);
    let folder = std::fs::symlink_metadata(path).is_ok_and(|meta| meta.file_type().is_dir());
    let marker = std::fs::symlink_metadata(path.join(AGENT_HOME_MARKER))
        .is_ok_and(|meta| meta.file_type().is_file());
    canonical && folder && marker
}

/// `get`'s `auto` for a worktree cmux made (`cmux_worktree`).
pub const WORKTREE: &str = "worktree";

/// `get`'s `auto` for a folder acpmux made for a proven peer's chat with no folder
/// (`peer_scratch_root`).
pub const PEER_SCRATCH: &str = "scratch";

/// The stricter of the agents' own levels for `folder`.
fn agents_level(paths: &Paths, folder: &Path) -> Level {
    let folder = folder.to_string_lossy();
    let read = |path: &Path| std::fs::read_to_string(path).unwrap_or_default();
    claude_level_of(read_claude_json(&paths.claude_json).as_ref(), &folder)
        .stricter(codex_level(&read(&paths.codex_config), &folder))
}

/// Whether `repo` is a linked worktree cmux made: one git wrote (`repository`) directly at
/// `<root>/<project>/<name>`, the canonical `root` being cmux's worktree folder. A plain folder
/// there is not one, nor is a folder inside a repository's main working tree.
fn cmux_worktree(root: &Path, repo: Option<&Repository>) -> bool {
    let Ok(root) = std::fs::canonicalize(root) else { return false };
    repo.and_then(|repo| repo.worktree.as_deref())
        .and_then(Path::parent)
        .and_then(Path::parent)
        .is_some_and(|parent| parent == root)
}

/// A folder's trust for a session of one agent, read once: with the auto-trust rules
/// (`trust_auto.rs`) and without them.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SessionTrust {
    /// The folder's record key (`normalize_cwd`).
    pub cwd: String,
    /// The level the app's pane goes by ([`session_level`]): an auto-trust rule answers.
    pub level: Level,
    /// The level without the auto-trust rules ([`web_session_level`]): acpmux's record (a
    /// person's answer), a folder cmux made for a chat, or the agent's own level.
    pub decided: Level,
}

impl SessionTrust {
    /// Trusted by an auto-trust rule alone: no person (nor cmux) decided it.
    pub fn by_rule_only(&self) -> bool {
        self.level == Level::Trusted && self.decided != Level::Trusted
    }
}

/// The folder's level for a session of the agent `family`, with and without the auto-trust
/// rules (see [`session_level`]).
pub fn session_trust(paths: &Paths, cwd: &str, family: &str) -> Result<SessionTrust, Failure> {
    let reply = get(paths, cwd)?;
    Ok(SessionTrust {
        cwd: reply["cwd"].as_str().unwrap_or_default().to_owned(),
        level: level_in(&reply, family, true),
        decided: level_in(&reply, family, false),
    })
}

/// The folder's level for a session of the agent `family`: acpmux's own
/// decision first; without one, that agent's own level (Claude Code's or
/// Codex's), or the stricter of both for any other agent. The pane reads the
/// same rule from `get` (`decided`, `harnesses`), so its question and the
/// trust gate (`server/trust_gate.rs`) agree.
pub fn session_level(paths: &Paths, cwd: &str, family: &str) -> Result<(String, Level), Failure> {
    session_trust(paths, cwd, family).map(|t| (t.cwd, t.level))
}

/// `session_level` for a Web client (or a peer forwarding for one): an auto-trust rule
/// (`trust_auto.rs`) is no answer here. A Web client cannot answer the question itself, so a
/// folder it starts in needs a decision a person made: in the app, the CLI, or an agent's own.
pub fn web_session_level(
    paths: &Paths,
    cwd: &str,
    family: &str,
) -> Result<(String, Level), Failure> {
    session_trust(paths, cwd, family).map(|t| (t.cwd, t.decided))
}

/// The level `get`'s `reply` gives an agent of `family`; `auto_answers`: whether an auto-trust
/// rule counts.
fn level_in(reply: &Value, family: &str, auto_answers: bool) -> Level {
    let level_at = |pointer: &str| {
        reply
            .pointer(pointer)
            .and_then(Value::as_str)
            .and_then(Level::parse)
            .unwrap_or(Level::Unknown)
    };
    let agent = |name: &str| level_at(&format!("/harnesses/{name}"));
    if !auto_answers && reply["auto"].is_string() {
        // Without the rule nothing decided: each agent's own level answers.
        return match family {
            "claude" | "codex" => agent(family),
            _ => agent("claude").stricter(agent("codex")),
        };
    }
    if reply["decided"].as_bool() == Some(true) {
        return level_at("/level");
    }
    match family {
        "claude" | "codex" => agent(family),
        _ => level_at("/level"),
    }
}

/// `acp.trust.set {cwd, level}`: records the decision; `unknown` forgets it.
pub fn set(paths: &Paths, cwd: &str, level: &str) -> Result<Value, Failure> {
    let cwd = normalize_cwd(cwd).map_err(Failure::Invalid)?;
    let level = Level::parse(level).ok_or_else(|| {
        Failure::Invalid(format!("level must be trusted, untrusted or unknown, got {level:?}"))
    })?;
    let _serialized = RECORD_LOCK.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
    let mut record = read_record(&paths.record)?;
    // Every key that names this folder now (`canonical_record`) gives way to the new decision,
    // so `unknown` forgets the folder under every spelling it was recorded under.
    record.retain(|key, _| current_key(key) != cwd);
    if level != Level::Unknown {
        record.insert(cwd.clone(), level.as_str().to_owned());
    }
    if let Some(parent) = paths.record.parent() {
        crate::home_fs::create_dirs(parent)
            .map_err(|e| Failure::Record(format!("trust record: {e}")))?;
    }
    let bytes = serde_json::to_vec_pretty(&record).map_err(|e| Failure::Record(e.to_string()))?;
    crate::config::write_atomic(&paths.record, &bytes)
        .map_err(|e| Failure::Record(format!("trust record: {e}")))?;
    Ok(json!({"cwd": cwd, "level": level.as_str()}))
}

#[cfg(all(test, acpmux_tests_rest, unix))]
mod security_tests {
    use super::*;

    #[test]
    fn acpmux_trust_record_never_follows_a_link() {
        let root = std::env::temp_dir().join(format!(
            "acpmux-trust-link-{}-{}",
            std::process::id(),
            uuid::Uuid::now_v7()
        ));
        let cwd = root.join("work");
        std::fs::create_dir_all(&cwd).unwrap();
        let target = root.join("planted.json");
        std::fs::write(&target, format!(r#"{{"{}":"trusted"}}"#, cwd.display())).unwrap();
        let record = root.join("trust.json");
        std::os::unix::fs::symlink(&target, &record).unwrap();
        let paths = Paths {
            claude_json: root.join("claude.json"),
            codex_config: root.join("config.toml"),
            record,
            agent_home: None,
            cmux_worktrees: None,
            peer_scratch: None,
        };
        let error =
            get(&paths, &cwd.to_string_lossy()).expect_err("a linked trust decision loaded");
        assert!(matches!(error, Failure::Record(_)), "{error:?}");
        let _ = std::fs::remove_dir_all(&root);
    }
}

#[cfg(all(test, acpmux_tests_rest, unix))]
mod scope_tests {
    use super::*;

    /// A scratch folder (canonical) with `home/` in it and the trust files under `state/`.
    fn scratch(tag: &str) -> (PathBuf, Paths) {
        let root = std::env::temp_dir().join(format!(
            "acpmux-trust-scope-{tag}-{}-{}",
            std::process::id(),
            uuid::Uuid::now_v7()
        ));
        std::fs::create_dir_all(root.join("home")).unwrap();
        std::fs::create_dir_all(root.join("state")).unwrap();
        let root = std::fs::canonicalize(root).unwrap();
        let paths = Paths {
            claude_json: root.join("state/claude.json"),
            codex_config: root.join("state/config.toml"),
            record: root.join("state/trust.json"),
            agent_home: None,
            cmux_worktrees: None,
            peer_scratch: None,
        };
        (root, paths)
    }

    /// A repository at `main` and a linked worktree of it at `tree`, laid out as git writes them.
    fn repo_with_worktree(main: &Path, tree: &Path) {
        std::fs::create_dir_all(main.join("src")).unwrap();
        let gitdir = main.join(".git/worktrees/w");
        std::fs::create_dir_all(&gitdir).unwrap();
        std::fs::create_dir_all(tree.join("src")).unwrap();
        std::fs::write(tree.join(".git"), format!("gitdir: {}\n", gitdir.display())).unwrap();
        std::fs::write(gitdir.join("gitdir"), format!("{}\n", tree.join(".git").display()))
            .unwrap();
        std::fs::write(gitdir.join("commondir"), "../..\n").unwrap();
    }

    fn read(paths: &Paths, cwd: &Path, home: &Path) -> Value {
        get_at(paths, &cwd.to_string_lossy(), Some(home)).unwrap()
    }

    /// A device chat's own folder on a Cloud machine asks no question, as its scratch folder in
    /// the temp dir did; another folder there still does.
    #[test]
    fn a_device_chat_folder_is_acpmuxs_own() {
        let (root, paths) = scratch("device-chat");
        let home = root.join("home");
        for (name, level) in [
            (crate::hub::worktree_care::scratch::device_chat_name(), "trusted"),
            ("chat-1".into(), "unknown"),
        ] {
            let cwd = home.join("chats").join(name);
            std::fs::create_dir_all(&cwd).unwrap();
            std::fs::write(cwd.join(AGENT_HOME_MARKER), "").unwrap();
            assert_eq!(read(&paths, &cwd, &home)["level"], level, "{}", cwd.display());
        }
        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn a_worktree_of_a_trusted_repo_is_trusted_with_no_question() {
        let (root, paths) = scratch("worktree");
        let home = root.join("home");
        let main = home.join("Projects/app");
        let tree = home.join(".cmux/worktrees/app/fix-retry");
        repo_with_worktree(&main, &tree);
        // Unknown until the repository is trusted, and the reply names the repository to trust.
        let before = read(&paths, &tree.join("src"), &home);
        assert_eq!(before["level"], "unknown", "{before}");
        assert_eq!(before["repo"]["root"], main.to_string_lossy().as_ref(), "{before}");
        assert_eq!(before["repo"]["worktree"], true, "{before}");
        set(&paths, &main.to_string_lossy(), "trusted").unwrap();
        for folder in [tree.clone(), tree.join("src"), main.join("src")] {
            let reply = read(&paths, &folder, &home);
            assert_eq!(reply["level"], "trusted", "{folder:?}: {reply}");
            assert_eq!(reply["decided"], true, "{folder:?}: {reply}");
            assert_eq!(reply["via"], main.to_string_lossy().as_ref(), "{folder:?}: {reply}");
        }
        // The worktree's own answer wins over its repository's, and Undo there brings it back.
        set(&paths, &tree.to_string_lossy(), "untrusted").unwrap();
        assert_eq!(read(&paths, &tree.join("src"), &home)["level"], "untrusted");
        set(&paths, &tree.to_string_lossy(), "unknown").unwrap();
        assert_eq!(read(&paths, &tree.join("src"), &home)["level"], "trusted");
        // Forgetting the repository's answer asks again everywhere.
        set(&paths, &main.to_string_lossy(), "unknown").unwrap();
        assert_eq!(read(&paths, &tree, &home)["level"], "unknown");
        let _ = std::fs::remove_dir_all(&root);
    }

    /// A worktree cmux made (`~/.cmux/worktrees/<project>/<name>`) is trusted by construction,
    /// whatever its repository's answer is, unless a person or an agent said Don't trust. Only a
    /// linked worktree git wrote at that depth is one: a plain folder there is not.
    #[test]
    fn a_worktree_cmux_made_is_trusted_with_no_question() {
        let (root, mut paths) = scratch("cmux-worktree");
        let home = root.join("home");
        let worktrees = home.join(".cmux/worktrees");
        paths.cmux_worktrees = Some(worktrees.clone());
        let main = home.join("Projects/app");
        let tree = worktrees.join("app/directional-motion");
        repo_with_worktree(&main, &tree);
        for folder in [tree.clone(), tree.join("src")] {
            let reply = read(&paths, &folder, &home);
            assert_eq!(reply["level"], "trusted", "{folder:?}: {reply}");
            assert_eq!(reply["decided"], true, "{folder:?}: {reply}");
            assert_eq!(
                session_level(&paths, &folder.to_string_lossy(), "codex").unwrap().1,
                Level::Trusted
            );
            // A Web client still needs a person's answer: the worktree holds the repository's
            // content.
            assert_eq!(
                web_session_level(&paths, &folder.to_string_lossy(), "claude").unwrap().1,
                Level::Unknown
            );
        }
        // The repository itself is still asked about.
        assert_eq!(read(&paths, &main, &home)["level"], "unknown");
        // A plain folder under the root is no worktree cmux made.
        let plain = worktrees.join("app/plain");
        std::fs::create_dir_all(&plain).unwrap();
        assert_eq!(read(&paths, &plain, &home)["level"], "unknown");
        // A person's Don't trust, for the repository or the worktree, still wins.
        set(&paths, &main.to_string_lossy(), "untrusted").unwrap();
        assert_eq!(read(&paths, &tree, &home)["level"], "untrusted");
        set(&paths, &main.to_string_lossy(), "unknown").unwrap();
        set(&paths, &tree.to_string_lossy(), "untrusted").unwrap();
        assert_eq!(read(&paths, &tree.join("src"), &home)["level"], "untrusted");
        set(&paths, &tree.to_string_lossy(), "unknown").unwrap();
        // So does an agent's own untrusted level, for the repository or the worktree.
        std::fs::write(
            &paths.codex_config,
            format!("[projects.\"{}\"]\ntrust_level = \"untrusted\"\n", main.display()),
        )
        .unwrap();
        assert_eq!(read(&paths, &tree, &home)["level"], "unknown");
        std::fs::write(
            &paths.codex_config,
            format!("[projects.\"{}\"]\ntrust_level = \"untrusted\"\n", tree.display()),
        )
        .unwrap();
        assert_eq!(
            session_level(&paths, &tree.to_string_lossy(), "codex").unwrap().1,
            Level::Untrusted
        );
        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn a_git_file_that_its_repository_does_not_name_back_inherits_nothing() {
        let (root, paths) = scratch("forged");
        let home = root.join("home");
        let main = home.join("Projects/app");
        let tree = home.join("elsewhere/tree");
        repo_with_worktree(&main, &tree);
        // Somebody's own folder points its .git file at the trusted repository's worktree entry.
        let forged = home.join("downloads/forged");
        std::fs::create_dir_all(&forged).unwrap();
        std::fs::write(
            forged.join(".git"),
            format!("gitdir: {}\n", main.join(".git/worktrees/w").display()),
        )
        .unwrap();
        set(&paths, &main.to_string_lossy(), "trusted").unwrap();
        let reply = read(&paths, &forged, &home);
        assert_eq!(reply["level"], "unknown", "{reply}");
        assert!(reply["repo"].is_null(), "{reply}");
        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn a_git_file_with_its_own_gitdir_naming_a_trusted_repository_inherits_nothing() {
        let (root, paths) = scratch("own-gitdir");
        let home = root.join("home");
        let main = home.join("Projects/app");
        std::fs::create_dir_all(main.join(".git")).unwrap();
        set(&paths, &main.to_string_lossy(), "trusted").unwrap();
        // An extracted archive: its .git file names a gitdir of its own that names the file back
        // and whose commondir is the trusted repository's .git.
        let forged = home.join("Downloads/forged");
        std::fs::create_dir_all(forged.join("meta")).unwrap();
        std::fs::write(forged.join(".git"), "gitdir: meta\n").unwrap();
        std::fs::write(forged.join("meta/gitdir"), format!("{}\n", forged.join(".git").display()))
            .unwrap();
        std::fs::write(forged.join("meta/commondir"), format!("{}\n", main.join(".git").display()))
            .unwrap();
        let reply = read(&paths, &forged, &home);
        assert_eq!(reply["level"], "unknown", "{reply}");
        assert!(reply["via"].is_null(), "{reply}");
        assert!(reply["repo"].is_null(), "{reply}");
        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn a_worktree_git_wrote_with_relative_paths_inherits_too() {
        let (root, paths) = scratch("relative");
        let home = root.join("home");
        let main = home.join("Projects/app");
        let tree = home.join("Projects/app-fix");
        let gitdir = main.join(".git/worktrees/app-fix");
        std::fs::create_dir_all(&gitdir).unwrap();
        std::fs::create_dir_all(&tree).unwrap();
        // As `git -c worktree.useRelativePaths=true worktree add` writes them.
        std::fs::write(tree.join(".git"), "gitdir: ../app/.git/worktrees/app-fix\n").unwrap();
        std::fs::write(gitdir.join("gitdir"), "../../../../app-fix/.git\n").unwrap();
        std::fs::write(gitdir.join("commondir"), "../..\n").unwrap();
        set(&paths, &main.to_string_lossy(), "trusted").unwrap();
        let reply = read(&paths, &tree, &home);
        assert_eq!(reply["level"], "trusted", "{reply}");
        assert_eq!(reply["via"], main.to_string_lossy().as_ref(), "{reply}");
        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn a_decision_holds_and_is_forgotten_under_every_spelling_of_its_folder() {
        let (root, paths) = scratch("spelling");
        let home = root.join("home");
        let real = root.join("real");
        std::fs::create_dir_all(&real).unwrap();
        std::os::unix::fs::symlink(&real, root.join("link")).unwrap();
        // Recorded under an old spelling (a record written before keys were canonical), and a
        // stricter decision under the real one: the no holds for both spellings.
        let old = root.join("link/app");
        std::fs::create_dir_all(real.join("app")).unwrap();
        let app = real.join("app");
        let raw = json!({(old.to_string_lossy()): "trusted", (app.to_string_lossy()): "untrusted"});
        std::fs::write(&paths.record, raw.to_string()).unwrap();
        for cwd in [&old, &app] {
            assert_eq!(read(&paths, cwd, &home)["level"], "untrusted", "{}", cwd.display());
            let own = person_decision(&paths, &cwd.to_string_lossy()).unwrap();
            assert_eq!(own, Some(Level::Untrusted), "{}", cwd.display());
        }
        // Forgetting it under one spelling forgets every key that names the folder.
        set(&paths, &old.to_string_lossy(), "unknown").unwrap();
        assert_eq!(read_record(&paths.record).unwrap(), BTreeMap::new());
        // A decision for a folder that does not exist yet, under a link, keys the folder it will be.
        set(&paths, &root.join("link/later").to_string_lossy(), "untrusted").unwrap();
        std::fs::create_dir_all(real.join("later")).unwrap();
        assert_eq!(read(&paths, &real.join("later"), &home)["level"], "untrusted");
    }

    #[test]
    fn a_decision_for_a_plain_folder_covers_only_that_folder() {
        let (root, paths) = scratch("plain");
        let home = root.join("home");
        let project = home.join("Projects/notes");
        std::fs::create_dir_all(project.join("2026/october")).unwrap();
        set(&paths, &project.to_string_lossy(), "trusted").unwrap();
        assert_eq!(read(&paths, &project, &home)["level"], "trusted");
        let inside = read(&paths, &project.join("2026/october"), &home);
        assert_eq!(inside["level"], "unknown", "{inside}");
        assert!(inside["via"].is_null(), "{inside}");
        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn a_repository_answer_holds_over_agents_levels_from_folders_above() {
        let (root, paths) = scratch("agent-above");
        let home = root.join("home");
        let main = home.join("Projects/app");
        let tree = home.join(".cmux/worktrees/app/fix-retry");
        repo_with_worktree(&main, &tree);
        // Claude Code trusts every folder under home; Not now on the repository still holds in
        // its worktrees, and no auto-trust rule answers over it.
        std::fs::write(
            &paths.claude_json,
            format!(
                r#"{{"projects": {{"{}": {{"hasTrustDialogAccepted": true}}}}}}"#,
                home.display()
            ),
        )
        .unwrap();
        set(&paths, &main.to_string_lossy(), "untrusted").unwrap();
        let reply = read(&paths, &tree, &home);
        assert_eq!(reply["level"], "untrusted", "{reply}");
        assert_eq!(reply["decided"], true, "{reply}");
        assert!(reply["auto"].is_null(), "{reply}");
        // Codex holds home untrusted; Trust repo answers the worktree for every agent.
        std::fs::write(&paths.claude_json, "").unwrap();
        std::fs::write(
            &paths.codex_config,
            format!("[projects.\"{}\"]\ntrust_level = \"untrusted\"\n", home.display()),
        )
        .unwrap();
        set(&paths, &main.to_string_lossy(), "trusted").unwrap();
        let reply = read(&paths, &tree, &home);
        assert_eq!(reply["level"], "trusted", "{reply}");
        assert_eq!(reply["decided"], true, "{reply}");
        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn no_home_folder_no_repository_answer() {
        let (root, paths) = scratch("no-home");
        let main = root.join("home/Projects/app");
        let tree = root.join("home/.cmux/worktrees/app/fix-retry");
        repo_with_worktree(&main, &tree);
        set(&paths, &main.to_string_lossy(), "trusted").unwrap();
        let reply = get_at(&paths, &tree.to_string_lossy(), None).unwrap();
        assert_eq!(reply["level"], "unknown", "{reply}");
        assert!(reply["repo"].is_null(), "{reply}");
        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn a_repository_at_home_is_never_offered_as_a_whole() {
        let (root, paths) = scratch("dotfiles");
        let home = root.join("home");
        std::fs::create_dir_all(home.join(".git")).unwrap();
        std::fs::create_dir_all(home.join("scratch")).unwrap();
        let reply = read(&paths, &home.join("scratch"), &home);
        assert!(reply["repo"].is_null(), "{reply}");
        let _ = std::fs::remove_dir_all(&root);
    }
}

#[cfg(all(test, acpmux_tests_rest, unix))]
#[path = "trust_torn_tests.rs"]
mod torn_tests;
