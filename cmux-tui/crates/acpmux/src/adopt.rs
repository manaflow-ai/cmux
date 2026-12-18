//! Adopting a harness's own session (`session/new` with
//! `_meta.acpmux.adopt = {harness, agentSessionId}`): a Claude Code, Codex,
//! OpenCode or Antigravity conversation started outside acpmux becomes an
//! acpmux session that resumes it (`claude --resume <id>`, or ACP `session/load`).
//!
//! The id comes from a client, so it is checked before it names a file: a
//! bare id only, found in the harness's own store, or the request fails.
//! The store's record also gives the conversation's working directory,
//! which a resumed harness needs (Claude keys its projects by cwd).

use serde_json::Value;
use std::io::{BufRead, BufReader};
use std::path::{Path, PathBuf};

/// What `_meta.acpmux.adopt` asks for.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AdoptRequest {
    /// The harness (profile or family) whose session this is.
    pub harness: Option<String>,
    /// The harness's own session id.
    pub agent_session_id: String,
    /// What to do when the session is live in another process (`adopt_live`).
    pub if_live: IfLive,
    /// `adopt.cwdMap` (`FROM=TO`): where another machine's folders are here,
    /// for a chat whose recorded folder is gone (`hub/adoption.rs`).
    pub cwd_map: Vec<(PathBuf, PathBuf)>,
    /// `adopt.watch`: show the conversation and follow its transcript without starting a harness
    /// on it, until a client takes it over (`hub/watch.rs`).
    pub watch: bool,
    /// `endsTerminal` beside `adopt`: the terminal process that runs the conversation now. A family only
    /// one process may run (Antigravity) ends it before the chat loads the conversation
    /// (`hub/terminal_owner.rs`); a family the chat can follow ignores it.
    pub ends_terminal: Option<EndsTerminal>,
}

/// `endsTerminal: {pid, seenMs, stopsWork?}` on an adopt and on `_acpmux/watch_take_over`: a terminal
/// process the app saw running a conversation, which acpmux ends so the chat is the only process
/// on it (`hub/terminal_owner.rs`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct EndsTerminal {
    pub pid: u32,
    /// When the app saw the process (ms since the epoch). A process that started after that took
    /// the pid of one that is gone: it is another process and is never signalled. So a request
    /// sent again later (the page adopts again after Trust, or after a reload) ends nothing new.
    pub seen_ms: u64,
    /// `stopsWork: true`: the person agreed that work the agent runs below it (a process it
    /// started) ends with it. Without it such an agent is not ended (`terminal.works_below`).
    pub stops_work: bool,
}

impl EndsTerminal {
    /// Reads `{pid, seenMs}`; `None` when absent, an error when malformed: a request that names
    /// a process acpmux cannot read is refused whole, never run as if it named none.
    pub fn parse(value: Option<&Value>) -> Result<Option<Self>, String> {
        let Some(value) = value.filter(|v| !v.is_null()) else { return Ok(None) };
        let pid = value.get("pid").and_then(Value::as_u64).and_then(|p| u32::try_from(p).ok());
        let seen_ms = value.get("seenMs").and_then(Value::as_u64);
        match (pid, seen_ms) {
            (Some(pid), Some(seen_ms)) if pid > 1 => {
                let stops_work = value.get("stopsWork").and_then(Value::as_bool).unwrap_or(false);
                Ok(Some(Self { pid, seen_ms, stops_work }))
            }
            _ => Err(format!("endsTerminal {value} is not {{pid, seenMs}}")),
        }
    }
}

/// `adopt.ifLive`: a chat live in another process is refused (the
/// default), forked into a new chat (Claude Code only), or opened anyway.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub enum IfLive {
    #[default]
    Refuse,
    Fork,
    Open,
}

impl IfLive {
    /// `ifLive` as `adopt` and `_acpmux/watch_take_over` take it: absent is `refuse`.
    pub fn parse(value: Option<&str>) -> Result<Self, String> {
        match value {
            None | Some("refuse") => Ok(IfLive::Refuse),
            Some("fork") => Ok(IfLive::Fork),
            Some("open") => Ok(IfLive::Open),
            Some(other) => Err(format!("ifLive {other:?} is not refuse, fork or open")),
        }
    }
}

impl AdoptRequest {
    /// Reads `adopt: {harness, agentSessionId, ifLive?, cwdMap?, watch?}`; `None` when absent, an
    /// error when malformed. The terminal agent it ends is `endsTerminal` beside `adopt`, never
    /// in it: the app's host writes that key, and a chat page cannot (the page's frames keep
    /// `adopt` whole and lose every key the page policy does not list), so no page names a
    /// process for acpmux to signal.
    pub fn from_meta(meta: Option<&Value>) -> Result<Option<Self>, String> {
        let Some(adopt) = meta.and_then(|m| m.get("adopt")) else { return Ok(None) };
        let id = adopt
            .get("agentSessionId")
            .and_then(Value::as_str)
            .ok_or("adopt needs agentSessionId")?;
        let harness = adopt.get("harness").and_then(Value::as_str).map(str::to_owned);
        let if_live = IfLive::parse(adopt.get("ifLive").and_then(Value::as_str))
            .map_err(|e| format!("adopt {e}"))?;
        let cwd_map = match adopt.get("cwdMap") {
            None | Some(Value::Null) => Vec::new(),
            Some(Value::Array(items)) => items
                .iter()
                .map(|item| {
                    item.as_str().and_then(parse_cwd_map).ok_or_else(|| {
                        format!("adopt cwdMap entry {item} is not FROM=TO with absolute folders")
                    })
                })
                .collect::<Result<_, _>>()?,
            Some(other) => return Err(format!("adopt cwdMap {other} is not a list of FROM=TO")),
        };
        let watch = adopt.get("watch").and_then(Value::as_bool).unwrap_or(false);
        let ends_terminal = EndsTerminal::parse(meta.and_then(|m| m.get("endsTerminal")))
            .map_err(|e| format!("adopt {e}"))?;
        Ok(Some(Self {
            harness,
            agent_session_id: id.to_owned(),
            if_live,
            cwd_map,
            watch,
            ends_terminal,
        }))
    }
}

/// One `FROM=TO` cwd map entry; both folders absolute.
pub fn parse_cwd_map(text: &str) -> Option<(PathBuf, PathBuf)> {
    let (from, to) = text.split_once('=')?;
    let (from, to) = (PathBuf::from(from), PathBuf::from(to));
    (from.is_absolute() && to.is_absolute()).then_some((from, to))
}

/// Where the harnesses keep their sessions: `CLAUDE_CONFIG_DIR` (else
/// `~/.claude`) and `CODEX_HOME` (else `~/.codex`), from the daemon's
/// environment, else the imported login shell environment. Antigravity's
/// CLI uses `~/.gemini/antigravity-cli` (or `$GEMINI_HOME/antigravity-cli`
/// when pinned by a profile's spawn env), while Antigravity Desktop stores
/// its conversations read-only under `~/.gemini/antigravity`.
#[derive(Debug, Clone)]
pub struct HarnessHomes {
    pub claude: PathBuf,
    pub codex: PathBuf,
    pub antigravity: PathBuf,
    pub antigravity_desktop: PathBuf,
}

impl HarnessHomes {
    pub fn from_env() -> Self {
        let home = dirs::home_dir().unwrap_or_default();
        let dir = |key: &str, default: &str| {
            crate::chats::login_var(key).map(PathBuf::from).unwrap_or_else(|| home.join(default))
        };
        Self {
            claude: dir("CLAUDE_CONFIG_DIR", ".claude"),
            codex: dir("CODEX_HOME", ".codex"),
            antigravity: home.join(ANTIGRAVITY_STORE),
            antigravity_desktop: home.join(ANTIGRAVITY_DESKTOP_STORE),
        }
    }

    /// The store of `family` (`codex`, `antigravity`; any other family reads Claude Code's, as
    /// every Claude Code profile does).
    pub fn of(&self, family: &str) -> PathBuf {
        match family {
            "codex" => self.codex.clone(),
            "antigravity" => self.antigravity.clone(),
            _ => self.claude.clone(),
        }
    }

    /// These homes with the `CLAUDE_CONFIG_DIR` / `CODEX_HOME` / `GEMINI_HOME`
    /// of spawn env layers on top, later layers winning: the store a profile's
    /// harness really uses. A value that is not an absolute path (a `${...}`
    /// template, a relative path) is skipped.
    pub fn with_env(&self, layers: &[&std::collections::BTreeMap<String, String>]) -> Self {
        let mut out = self.clone();
        for env in layers {
            let path = |key: &str| {
                env.get(key)
                    .filter(|v| !v.contains('$'))
                    .map(PathBuf::from)
                    .filter(|p| p.is_absolute())
            };
            if let Some(claude) = path("CLAUDE_CONFIG_DIR") {
                out.claude = claude;
            }
            if let Some(codex) = path("CODEX_HOME") {
                out.codex = codex;
            }
            if let Some(gemini_home) = path("GEMINI_HOME") {
                out.antigravity = gemini_home.join("antigravity-cli");
            }
        }
        out
    }
}

/// Antigravity CLI's store under the person's home folder (`conversations/<id>.db`).
const ANTIGRAVITY_STORE: &str = ".gemini/antigravity-cli";
/// Antigravity Desktop's store under the person's home folder (`conversations/<id>.db`).
const ANTIGRAVITY_DESKTOP_STORE: &str = ".gemini/antigravity";

/// Whether acpmux can find `family`'s own sessions in a store, so one adopts by its id
/// (`find`): the families whose chat an adopt may open.
pub fn has_store(family: &str) -> bool {
    matches!(family, "claude" | "codex" | "opencode" | "antigravity")
}

/// Whether acpmux reads `family`'s transcript itself (`adopt_replay.rs`): such a chat shows its
/// past from the file and can be watched while another process writes it (`hub/watch.rs`). Any
/// other family's past is what its agent replays on `session/load` (`hub/load_history.rs`), and
/// only one process may run its conversation at a time.
pub fn reads_transcript(family: &str) -> bool {
    matches!(family, "claude" | "codex")
}

/// A session found in a harness store.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Adoptable {
    pub file: PathBuf,
    /// The working directory the store recorded for it, if any.
    pub cwd: Option<PathBuf>,
}

/// True for an id that can only name one file: letters, digits, `-` and
/// `_`, at most 128 of them (UUIDs and Codex's UUIDv7 ids qualify).
pub fn is_bare_id(id: &str) -> bool {
    !id.is_empty()
        && id.len() <= 128
        && id.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
}

/// Finds `id` in the store of harness `family` (`claude`, `codex`, `opencode` or
/// `antigravity`). OpenCode's store is its data dir, where the chat index looks.
pub fn find(family: &str, id: &str, homes: &HarnessHomes) -> Result<Adoptable, String> {
    if !is_bare_id(id) {
        return Err(format!("agentSessionId {id:?} is not a session id"));
    }
    let stores = match family {
        "claude" => vec![homes.claude.clone()],
        "codex" => vec![homes.codex.clone()],
        "opencode" => opencode_stores(),
        "antigravity" => vec![homes.antigravity.clone()],
        other => return Err(format!("adopt is not supported for {other} sessions")),
    };
    for store in &stores {
        if let Some(found) = find_in_checked(family, id, store)? {
            return Ok(found);
        }
    }
    Err(format!("no {family} session {id}"))
}

/// `id` in the one store `store` of `family`, propagating safety refusals (e.g. symlinks).
fn find_in_checked(family: &str, id: &str, store: &Path) -> Result<Option<Adoptable>, String> {
    let file = match family {
        "claude" => match find_claude(store, id) {
            Some(file) => file,
            None => return Ok(None),
        },
        "codex" => match find_codex(store, id) {
            Some(file) => file,
            None => return Ok(None),
        },
        "opencode" => {
            // One DB holds every OpenCode chat; it records the folder in the session row.
            return Ok(cmux_chat_index::find_opencode_session(store, id)
                .map(|(db, cwd)| Adoptable { file: db, cwd: cwd.map(PathBuf::from) }));
        }
        "antigravity" => {
            // One file per conversation. Refuses symlinked directories or databases.
            return Ok(crate::adopt_antigravity::find_conversation_db(store, id)?
                .map(|db| Adoptable { file: db, cwd: None }));
        }
        _ => return Ok(None),
    };
    let cwd = recorded_cwd(family, &file);
    Ok(Some(Adoptable { file, cwd }))
}

/// OpenCode's data dirs, as the chat index finds them (`$XDG_DATA_HOME/opencode`, then the
/// platform's defaults).
fn opencode_stores() -> Vec<PathBuf> {
    let home = dirs::home_dir().unwrap_or_default();
    cmux_chat_index::default_roots(
        cmux_chat_index::AdapterKind::OpenCode,
        cmux_chat_index::Platform::current(),
        &home,
        &crate::chats::login_var,
    )
    .into_iter()
    .map(|(root, _)| root)
    .collect()
}

/// `find` in `homes`, else in one of `others`: the stores acpmux's own chat
/// index holds the chat in (cx-vx54), never a path from a request. For
/// Antigravity, also checks `homes.antigravity_desktop` so Desktop conversations
/// can be cloned into the CLI store on adopt. The second value names the other
/// store the session was found in.
pub fn find_any(
    family: &str,
    id: &str,
    homes: &HarnessHomes,
    others: &[PathBuf],
) -> Result<(Adoptable, Option<PathBuf>), String> {
    if !is_bare_id(id) {
        return Err(format!("agentSessionId {id:?} is not a session id"));
    }
    let missing = format!("no {family} session {id}");
    match find(family, id, homes) {
        Ok(found) => return Ok((found, None)),
        // Propagate unsupported family or safety refusals immediately.
        Err(error) if error != missing => return Err(error),
        Err(_) => {}
    }
    let mut fallbacks: Vec<&Path> = others.iter().map(PathBuf::as_path).collect();
    if family == "antigravity"
        && !fallbacks.iter().any(|p| *p == homes.antigravity_desktop.as_path())
    {
        fallbacks.push(homes.antigravity_desktop.as_path());
    }
    for store in fallbacks {
        if let Some(found) = find_in_checked(family, id, store)? {
            return Ok((found, Some(store.to_path_buf())));
        }
    }
    Err(missing)
}

/// Whether the Claude store at `root` (a CLAUDE_CONFIG_DIR) has session `id`.
pub fn claude_session_exists(root: &Path, id: &str) -> bool {
    is_bare_id(id) && find_claude(root, id).is_some()
}

/// `claude_session_exists`, looking in the one project folder `cwd` names
/// before any walk: `find_claude` reads every folder under `projects/` (over
/// 1400 of them on a busy host), which no start of a chat should pay for. A
/// cwd whose folder name Claude wrote differently only falls back to the walk.
pub fn claude_session_exists_near(root: &Path, id: &str, cwd: &Path) -> bool {
    if !is_bare_id(id) {
        return false;
    }
    let scoped = root.join("projects").join(project_dir_name(cwd)).join(format!("{id}.jsonl"));
    scoped.is_file() || find_claude(root, id).is_some()
}

/// Claude Code's `projects/` folder name for a chat's `cwd`: every character
/// that is not a letter or a digit becomes `-` (`/Users/me/fun` is
/// `-Users-me-fun`).
pub(crate) fn project_dir_name(cwd: &Path) -> String {
    cwd.to_string_lossy().chars().map(|c| if c.is_ascii_alphanumeric() { c } else { '-' }).collect()
}

/// `<claude>/projects/<project>/<id>.jsonl`.
pub(crate) fn find_claude(root: &Path, id: &str) -> Option<PathBuf> {
    let name = format!("{id}.jsonl");
    std::fs::read_dir(root.join("projects"))
        .ok()?
        .flatten()
        .map(|project| project.path().join(&name))
        .find(|file| file.is_file())
}

/// `<codex>/sessions/YYYY/MM/DD/rollout-<time>-<id>.jsonl`.
pub(crate) fn find_codex(root: &Path, id: &str) -> Option<PathBuf> {
    let suffix = format!("-{id}.jsonl");
    let mut dirs = vec![(root.join("sessions"), 0)];
    while let Some((dir, depth)) = dirs.pop() {
        for entry in std::fs::read_dir(&dir).into_iter().flatten().flatten() {
            let path = entry.path();
            let Ok(kind) = entry.file_type() else { continue };
            if kind.is_dir() && depth < 3 {
                dirs.push((path, depth + 1));
            } else if kind.is_file()
                && path
                    .file_name()
                    .and_then(|n| n.to_str())
                    .is_some_and(|n| n.starts_with("rollout-") && n.ends_with(&suffix))
            {
                return Some(path);
            }
        }
    }
    None
}

/// The cwd in the first records that carry one: a Claude line's `cwd`, or
/// Codex's `session_meta` payload. Reads at most 200 lines.
fn recorded_cwd(family: &str, file: &Path) -> Option<PathBuf> {
    let reader = BufReader::new(std::fs::File::open(file).ok()?);
    for line in reader.lines().take(200).map_while(Result::ok) {
        let Ok(record) = serde_json::from_str::<Value>(&line) else { continue };
        let cwd = match family {
            "codex" => (record.get("type").and_then(Value::as_str) == Some("session_meta"))
                .then(|| record.pointer("/payload/cwd"))
                .flatten(),
            _ => record.get("cwd"),
        };
        if let Some(cwd) = cwd.and_then(Value::as_str).filter(|c| !c.is_empty()) {
            return Some(PathBuf::from(cwd));
        }
    }
    None
}
