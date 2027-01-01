//! Part of `Hub`; see `hub/mod.rs`. Adopting a harness's own session on
//! `session/new` (`_meta.acpmux.adopt`): the id is checked against the
//! harness store before anything is created, the session runs in the
//! conversation's recorded cwd, one id gets one session, and an agent that
//! started fresh instead of resuming fails creation. A conversation live in
//! another process is refused (`adopt.live`) unless `ifLive` forks it or
//! opens it anyway (`adopt_live.rs`); a Claude Code that this acpmux's own
//! agent host runs for one of its sessions is not another process: that
//! session opens.

use super::*;
use crate::adopt::{AdoptRequest, IfLive};
use cmux_json::JsonSet as _;
use std::collections::BTreeMap;

/// A temporary load failure is not evidence that a conversation is gone. Keep its id
/// so the next explicit retry can load it, instead of creating a replacement conversation.
/// ACP adapters may carry the provider's cause in data.details under "Internal error",
/// or mark transient failures explicitly with `data.retryable: true`.
pub(super) fn unavailable_resume(error: &RpcError) -> Option<RpcError> {
    let retryable = error
        .data
        .as_ref()
        .and_then(|data| data.get("retryable"))
        .and_then(Value::as_bool)
        .unwrap_or(false);
    let detail = error
        .data
        .as_ref()
        .and_then(|data| data.get("details").or_else(|| data.get("message")))
        .and_then(Value::as_str)
        .filter(|detail| !detail.is_empty());
    let cause = match detail {
        Some(detail) if detail != error.message => format!("{}: {detail}", error.message),
        _ => error.message.clone(),
    };
    if !retryable && super::turn_errors::transient_cause(&cause).is_none() {
        return None;
    }
    let mut error = error.clone();
    error.message =
        format!("Could not resume the conversation: {cause}. Retry when the service is available.");
    Some(error)
}

/// What adopting resolved to before a session is created.
pub(super) enum Adoption {
    /// A session already adopted this id; `session/new` returns it.
    Existing(Arc<Session>),
    /// Create a session, in the adopted conversation's recorded cwd if any;
    /// `fork`: a new conversation forked from it (`--fork-session`).
    /// `file`: the adopted conversation's transcript, replayed as history (`adopt_replay`).
    /// `store`: the chat index's store that holds it when the profile's
    /// store does not (cx-vx54).
    Found { cwd: Option<PathBuf>, fork: bool, file: Option<PathBuf>, store: Option<PathBuf> },
}

impl Hub {
    /// Resolve the recorded folder for a prospective adoption before a session
    /// is created. The folder-trust gate uses this to block harness startup.
    pub(crate) async fn adopted_cwd_for_trust(
        &self,
        family: &str,
        agent_session_id: &str,
        remote: bool,
    ) -> Result<Option<String>, RpcError> {
        if family.is_empty() {
            return Ok(None);
        }
        // A profile name (`claude-sr2`) reads its store family's store, as `new_session` does.
        let family = {
            let cfg = self.config.read().await;
            cfg.resolve_harness(family)
                .ok()
                .and_then(|name| {
                    cfg.harnesses.get(&name).map(|p| crate::config::store_family(&name, p))
                })
                .unwrap_or_else(|| family.to_owned())
        };
        let homes = self.harness_homes.lock().unwrap().clone();
        let id = agent_session_id.to_owned();
        let index = self.chats.get().filter(|_| !remote).cloned();
        let (found, _) = tokio::task::spawn_blocking(move || {
            let others = indexed_stores(index.as_deref(), &family, &id);
            crate::adopt::find_any(&family, &id, &homes, &others)
        })
        .await
        .map_err(|e| RpcError::internal(e.to_string()))?
        .map_err(RpcError::invalid_params)?;
        Ok(found.cwd.map(|cwd| cwd.to_string_lossy().into_owned()))
    }

    /// Checks `adopt` against the resolved harness and its store (`family`: the store family,
    /// `config::store_family`). No adopt resolves to `Found(None)`. `remote` (a Web-class
    /// connection) adopts only from a profile's store, never from another store of the index.
    pub(super) async fn adoption(
        self: &Arc<Self>,
        adopt: Option<&AdoptRequest>,
        agent: &str,
        family: &str,
        env: &[&BTreeMap<String, String>],
        remote: bool,
    ) -> Result<Adoption, RpcError> {
        let Some(a) = adopt else {
            return Ok(Adoption::Found { cwd: None, fork: false, file: None, store: None });
        };
        if let Some(asked) = &a.harness
            && asked != agent
            && asked != family
        {
            return Err(RpcError::invalid_params(format!(
                "adopt names harness {asked} but the session resolves to {agent}"
            )));
        }
        if a.if_live == IfLive::Fork && family != "claude" {
            return Err(RpcError::invalid_params(format!(
                "only Claude Code chats fork on adopt; open this {family} chat anyway or close it where it runs"
            )));
        }
        // Only one process runs a conversation acpmux cannot follow: the terminal that runs it
        // ends before anything here loads it (`terminal_owner.rs`). A watch runs nothing.
        let ends = a.ends_terminal.filter(|_| !a.watch && !crate::adopt::reads_transcript(family));
        let stores = store_families(&*self.config.read().await);
        // A fork is a new conversation, never the chat that already adopted (or views) this one.
        let existing = (a.if_live != IfLive::Fork)
            .then(|| self.adopted_session(&stores, family, &a.agent_session_id))
            .flatten();
        if let Some(ends) = ends {
            // Nothing ends for a conversation that cannot open here: a chat holds it, or its
            // store does. An id that names none is refused with the terminal's agent running.
            if existing.is_none() {
                self.in_store(family, &a.agent_session_id, env, remote).await?;
            }
            super::terminal_owner::end_terminal_agent(family, ends).await?;
        }
        if let Some(existing) = existing {
            // The chat that handed the conversation to that terminal takes it back. Its owner's
            // exit does the same (`owner_ended`), so whichever comes second finds nothing to do.
            if ends.is_some() && Self::held_by_terminal(&existing) {
                let taken = self.watch_take_over(&existing, IfLive::Refuse, None).await;
                if let Err(error) = taken {
                    tracing::debug!(session = %existing.id, %error, "adopt: the chat did not take its conversation back");
                }
            } else if ends.is_some() {
                // The terminal ran the conversation beside a chat that never handed it over.
                self.reload_after_terminal(&existing).await;
            }
            return Ok(Adoption::Existing(existing));
        }
        // The store the resuming harness reads: its spawn env's home, else
        // the daemon's, else a store the chat index holds the chat in. The
        // store walk, the record read and the holder check are blocking I/O.
        let homes = self.harness_homes.lock().unwrap().with_env(env);
        let index = self.chats.get().filter(|_| !remote).cloned();
        // A watch follows a transcript acpmux reads itself.
        if a.watch && !crate::adopt::reads_transcript(family) {
            return Err(RpcError::invalid_params(format!(
                "only Claude Code and Codex chats can be watched, not {family}"
            )));
        }
        // A watch forks nothing: Take Over chooses that, for a chat still live in its app.
        if a.watch && a.if_live == IfLive::Fork {
            return Err(RpcError::invalid_params(
                "a watched chat is forked by Take Over, not when it opens",
            ));
        }
        // Watching starts nothing on the conversation, so it may watch one that runs elsewhere.
        let check = a.if_live == IfLive::Refuse && !a.watch;
        let (fam, id) = (family.to_owned(), a.agent_session_id.clone());
        let ((found, store), live, own) = tokio::task::spawn_blocking(move || {
            let others = indexed_stores(index.as_deref(), &fam, &id);
            let (mut found, mut store) = crate::adopt::find_any(&fam, &id, &homes, &others)?;
            // The holder the harness records in the store that holds the chat; one that has
            // exited does not count (hq#2569 item 7).
            let live = check
                .then(|| match fam.as_str() {
                    // Neither records a holder: a process that names the chat is the signal.
                    "opencode" | "antigravity" => {
                        crate::adopt_live::named_use(&id, &crate::adopt_live::processes())
                    }
                    "claude" => {
                        let root = store.clone().unwrap_or_else(|| homes.claude.clone());
                        crate::adopt_live::holder(&fam, &id, &root)
                    }
                    "codex" => {
                        let root = store.clone().unwrap_or_else(|| homes.codex.clone());
                        crate::adopt_live::holder(&fam, &id, &root)
                    }
                    _ => None,
                })
                .flatten();
            // A Claude Code that one of this home's agent hosts runs is this acpmux's own
            // harness, not the chat open elsewhere (every acpmux home shares the registry).
            let own = match &live {
                Some(crate::adopt_live::LiveUse::Registered { pid }) => {
                    crate::adopt_live::own_host_session(
                        *pid,
                        &own_hosts(),
                        &crate::adopt_live::processes(),
                    )
                }
                _ => None,
            };
            // Antigravity Desktop conversations live in `~/.gemini/antigravity` while `agy acp`
            // reads `~/.gemini/antigravity-cli`. Clone once into the CLI store (WAL-safe backup +
            // isolated brain copy) after liveness checks pass, leaving Desktop untouched and
            // clearing `store` so the session runs against its own CLI store, not Desktop.
            if live.is_none()
                && fam == "antigravity"
                && let Some(source_store) = store.take()
            {
                let outcome = crate::adopt_antigravity::clone_desktop_conversation(
                    &source_store,
                    &homes.antigravity,
                    &id,
                )?;
                found.file = outcome.db().to_path_buf();
            }
            Ok::<_, String>(((found, store), live, own))
        })
        .await
        .map_err(|e| RpcError::internal(e.to_string()))?
        .map_err(RpcError::invalid_params)?;
        // This acpmux's own Claude Code session runs the chat: it opens, as for an adopt of
        // the id it records (one chat, one session).
        if let Some(existing) = own
            .and_then(|own| self.session_get(&own))
            .filter(|s| session_store(&stores, &s.meta()).is_some_and(|f| f == "claude"))
        {
            return Ok(Adoption::Existing(existing));
        }
        // Any other holder (another home's, a host whose session is gone but whose harness
        // still runs) may still write the chat: refused.
        if let Some(live) = live {
            return Err(RpcError::invalid_params(live.refusal(family, &a.agent_session_id))
                .with_data(json!({"reason": "adopt.live", "details": live.details(family)})));
        }
        Ok(Adoption::Found {
            cwd: found.cwd,
            fork: a.if_live == IfLive::Fork,
            file: Some(found.file),
            store,
        })
    }

    /// Refuses a `family` conversation `id` that no store the adopt reads holds (`adoption`).
    async fn in_store(
        &self,
        family: &str,
        id: &str,
        env: &[&BTreeMap<String, String>],
        remote: bool,
    ) -> Result<(), RpcError> {
        let homes = self.harness_homes.lock().unwrap().with_env(env);
        let index = self.chats.get().filter(|_| !remote).cloned();
        let (fam, id) = (family.to_owned(), id.to_owned());
        tokio::task::spawn_blocking(move || {
            let others = indexed_stores(index.as_deref(), &fam, &id);
            crate::adopt::find_any(&fam, &id, &homes, &others).map(|_| ())
        })
        .await
        .map_err(|e| RpcError::internal(e.to_string()))?
        .map_err(RpcError::invalid_params)
    }

    /// The session that already adopted `agent_session_id` in store `family`, so
    /// adopting twice opens the same session instead of two resuming one.
    /// Any profile that reads the store counts, and so does a chat that continued on a copy
    /// of the conversation since (`adopted_or_continued_in`).
    fn adopted_session(
        &self,
        stores: &StoreFamilies,
        family: &str,
        agent_session_id: &str,
    ) -> Option<Arc<Session>> {
        adopted_or_continued_in(&self.sessions.lock().unwrap(), stores, family, agent_session_id)
    }

    /// An agent that could not load the adopted session started a fresh one
    /// instead; with no acpmux history to rehydrate, that would be a new
    /// conversation posing as the adopted one, so the session is removed.
    ///
    /// A chat on another id resumed the asked conversation in one case only: its transcript
    /// was past the size bound, so acpmux continued it on a copy as the agent started
    /// (`transcript_rollover.rs` `rollover_at_start`) and the chat recorded that copy as the
    /// asked conversation's continuation. An id the chat did not record that way is refused as
    /// before, and the copy its start made, used by nothing, goes with the chat.
    pub(super) async fn check_resumed(
        &self,
        session: &Arc<Session>,
        adopt: &AdoptRequest,
        agent: &str,
    ) -> Result<(), RpcError> {
        super::titles::keep_adopted_title(
            &mut session.meta.lock().unwrap_or_else(|e| e.into_inner()),
        );
        let asked = adopt.agent_session_id.as_str();
        let now = session.read_meta(|m| m.agent_session_id.clone());
        if now.as_deref() == Some(asked) {
            return Ok(());
        }
        let rollovers = self.rollovers(session);
        if now.as_deref().is_some_and(|now| {
            super::surgery::transcript_rollover::continues(&rollovers, asked, now)
        }) {
            return Ok(());
        }
        // Another Codex still writing the thread (classic cmux's terminal, a bare `codex` the
        // live check cannot tie to it) refuses the load: say so, not "could not resume" (cx-l7g6k).
        let held = self.load_error(session).is_some_and(|e| e.contains("active writer"));
        let _ = self.kill(session, true).await;
        self.remove_unused_continuations(session, &rollovers);
        if held {
            return Err(RpcError::invalid_params(format!(
                "{agent} session {} is still open in another app, such as classic cmux: \
                 quit it there, then open it again",
                adopt.agent_session_id
            )));
        }
        Err(RpcError::internal(format!(
            "{agent} could not resume session {}",
            adopt.agent_session_id
        )))
    }

    /// Records that `session`'s agent refused its `session/load`, with the error's `data`, where
    /// codex-acp says why (its message is "Internal error").
    pub(super) fn note_load_failed(&self, session: &Session, e: &RpcError) {
        let failed = json!({"error": e.message, "data": e.data});
        self.append(session, "mux", "resume_failed", failed);
    }

    /// Why `session`'s agent refused its `session/load`, if it did: the error's message and its
    /// `data` (where codex-acp puts the reason), as one text.
    fn load_error(&self, session: &Session) -> Option<String> {
        let events = self.events(&session.id, 0, 1_000).ok()?;
        let failed = events.iter().rev().find(|e| e.dir == "mux" && e.kind == "resume_failed")?;
        let message = failed.msg.get("error").and_then(Value::as_str).unwrap_or_default();
        Some(format!("{message} {}", failed.msg.get("data").unwrap_or(&Value::Null)))
    }
}

/// This home's agent hosts that may still run (a live or unproven liveness
/// lock), for `adopt_live::own_host_session`.
fn own_hosts() -> Vec<crate::adopt_live::OwnHost> {
    use crate::agent_host::{self, Liveness};
    let dir = agent_host::hosts_dir();
    let Ok((good, _)) = agent_host::load_records(&dir) else { return Vec::new() };
    good.into_iter()
        .filter(|(_, r)| {
            agent_host::liveness(&dir, &r.session_id, &r.start_nonce) != Liveness::Dead
        })
        .map(|(_, r)| crate::adopt_live::OwnHost {
            session_id: r.session_id,
            host_pid: r.host_pid,
            harness_pid: r.harness_pid,
        })
        .collect()
}

/// The stores acpmux's chat index holds the `family` chat `id` in (none
/// before the index starts): a subrouter account home or a root the person
/// added, which adopt may resume from though no profile's store is one.
fn indexed_stores(
    index: Option<&crate::chats::ChatService>,
    family: &str,
    id: &str,
) -> Vec<PathBuf> {
    let harness = match family {
        "claude" => cmux_chat_index::AdapterKind::ClaudeCode,
        "codex" => cmux_chat_index::AdapterKind::Codex,
        "opencode" => cmux_chat_index::AdapterKind::OpenCode,
        "antigravity" => cmux_chat_index::AdapterKind::Antigravity,
        _ => return Vec::new(),
    };
    let key = cmux_chat_index::ChatKey { harness, session_id: id.to_owned() };
    index
        .and_then(|index| index.get(&key))
        .map(|chat| crate::chats::store_dirs(&chat))
        .unwrap_or_default()
}

/// The new session's cwd: the one given, else the adopted conversation's
/// recorded one, else home; made absolute and required to be a directory.
/// The second value is the recorded cwd when it is gone and the session runs
/// in the given folder instead (`remapped_cwd`).
pub(super) fn session_cwd(
    cwd: Option<PathBuf>,
    recorded: Option<PathBuf>,
    family: &str,
    cwd_map: &[(PathBuf, PathBuf)],
) -> Result<(PathBuf, Option<PathBuf>), RpcError> {
    let mut remapped_from = None;
    let cwd = match (cwd, recorded) {
        // Claude keeps a conversation under its cwd's project; resuming elsewhere finds nothing.
        // The client's folder is only its default (the page's private agent-home folder), so the
        // conversation's own folder wins while it exists (nxdog93: "cwd mismatch" on an
        // agent-home chat). A gone folder needs the person's pick (`needsFolder`), which must
        // stand in for it: a chat moved from another machine records that machine's folder.
        (Some(given), Some(recorded)) if family == "claude" && !same_dir(&given, &recorded) => {
            if recorded.is_dir() {
                recorded
            } else {
                let home = dirs::home_dir();
                remapped_cwd(&given, &recorded, cwd_map, home.as_deref()).map_err(|why| {
                    RpcError::invalid_params(format!(
                        "cwd {} does not match the adopted session's {}, which is gone: {why}",
                        given.display(),
                        recorded.display()
                    ))
                })?;
                remapped_from = Some(recorded);
                given
            }
        }
        (Some(given), _) => given,
        (None, Some(recorded)) => recorded,
        // Never the home folder by default: an agent there reads every
        // privacy-protected folder in it (LAUNCH-NO-TCC-PROMPTS). The app
        // gives a folder (the workspace's, or agent-home).
        (None, None) => {
            return Err(RpcError::invalid_params(
                "no folder for this session: pass a cwd (the workspace folder or an agent-home folder)",
            ));
        }
    };
    let cwd =
        if cwd.is_absolute() { cwd } else { std::env::current_dir().unwrap_or_default().join(cwd) };
    if !cwd.is_dir() {
        return Err(RpcError::invalid_params(format!("cwd {} is not a directory", cwd.display())));
    }
    Ok((cwd, remapped_from))
}

/// `session_cwd` and that folder's git branch and HEAD as the session starts
/// (`git_state.rs`). Both read the disk, so `session/new` runs this off the
/// async runtime.
pub(super) fn start_folder(
    cwd: Option<PathBuf>,
    recorded: Option<PathBuf>,
    family: &str,
    cwd_map: &[(PathBuf, PathBuf)],
) -> Result<(PathBuf, Option<PathBuf>, crate::git_state::GitState), RpcError> {
    let (cwd, remapped_from) = session_cwd(cwd, recorded, family, cwd_map)?;
    let git = crate::git_state::GitState::read(&cwd);
    Ok((cwd, remapped_from, git))
}

/// Ok when `given` stands in for the gone `recorded` folder of a chat moved
/// from another machine; else why not. `recorded` maps here through the first
/// `cwd_map` entry (`FROM=TO`) that holds it, else through a home swap
/// (`/home/<user>/…` or `/Users/<user>/…` onto `home`). An explicit map
/// accepts the folder it maps to; either way `given` may be another checkout
/// of that folder's repository: the same remote and the same path below the
/// repository root. Another repository or folder is refused.
pub(super) fn remapped_cwd(
    given: &Path,
    recorded: &Path,
    cwd_map: &[(PathBuf, PathBuf)],
    home: Option<&Path>,
) -> Result<(), String> {
    let explicit = cwd_map
        .iter()
        .find_map(|(from, to)| recorded.strip_prefix(from).ok().map(|rest| to.join(rest)));
    let (mapped, explicit) = match explicit {
        Some(mapped) => (mapped, true),
        None => match home.and_then(|home| home_swap(recorded, home)) {
            Some(mapped) => (mapped, false),
            None => return Err("no cwd map (FROM=TO) maps it onto this machine".into()),
        },
    };
    if !mapped.is_dir() {
        return Err(format!("{}, where it maps here, is not a folder either", mapped.display()));
    }
    if explicit && same_dir(&mapped, given) {
        return Ok(());
    }
    match (repo_identity(&mapped), repo_identity(given)) {
        (Some(want), Some(have)) if want == have => Ok(()),
        (Some((want_remote, want_path)), Some((have_remote, have_path))) => Err(format!(
            "{} is {have_remote} at {:?}, not {want_remote} at {:?} as {} is",
            given.display(),
            have_path,
            want_path,
            mapped.display()
        )),
        (None, _) => Err(format!(
            "{} is no git checkout with a remote; pass a cwd map (FROM=TO) to open it",
            mapped.display()
        )),
        (_, None) => Err(format!("{} is no git checkout with a remote", given.display())),
    }
}

/// `recorded` under another machine's home (`/home/<user>`, `/Users/<user>`)
/// moved under `home`.
fn home_swap(recorded: &Path, home: &Path) -> Option<PathBuf> {
    use std::path::Component;
    let mut parts = recorded.components();
    match (parts.next(), parts.next(), parts.next()) {
        (Some(Component::RootDir), Some(Component::Normal(top)), Some(Component::Normal(_)))
            if top == "home" || top == "Users" =>
        {
            Some(home.join(parts.as_path()))
        }
        _ => None,
    }
}

/// A folder's repository: its `origin` remote (else its first remote),
/// normalized, and its path below the repository root. `None` outside a git
/// checkout or without a remote.
fn repo_identity(dir: &Path) -> Option<(String, PathBuf)> {
    let git = |args: &[&str]| -> Option<String> {
        let out = std::process::Command::new("git")
            .arg("-C")
            .arg(dir)
            .args(args)
            // An inherited repository would answer for every folder.
            .env_remove("GIT_DIR")
            .env_remove("GIT_WORK_TREE")
            .stderr(std::process::Stdio::null())
            .output()
            .ok()?;
        let text = String::from_utf8_lossy(&out.stdout).trim().to_owned();
        (out.status.success() && !text.is_empty()).then_some(text)
    };
    let top = std::fs::canonicalize(git(&["rev-parse", "--show-toplevel"])?).ok()?;
    let remote = git(&["remote", "get-url", "origin"]).or_else(|| {
        let first = git(&["remote"])?.lines().next()?.to_owned();
        git(&["remote", "get-url", &first])
    })?;
    let path = std::fs::canonicalize(dir).ok()?.strip_prefix(&top).ok()?.to_path_buf();
    Some((normalize_remote(&remote), path))
}

/// `scheme://[user@]host[:port]/path`, `[user@]host:path` and a local path
/// as `host/path`, the host lowercased, without a trailing `/` or `.git`:
/// `git@github.com:o/r.git` and `https://github.com/o/r` are one remote.
fn normalize_remote(url: &str) -> String {
    let url = url.trim();
    let host_of = |authority: &str| {
        let host = authority.rsplit('@').next().unwrap_or(authority);
        host.split(':').next().unwrap_or(host).to_ascii_lowercase()
    };
    let (host, path) = if let Some((_, rest)) = url.split_once("://") {
        let (authority, path) = rest.split_once('/').unwrap_or((rest, ""));
        (host_of(authority), path)
    } else if let Some((authority, path)) = url.split_once(':').filter(|(a, _)| !a.contains('/')) {
        (host_of(authority), path)
    } else {
        (String::new(), url)
    };
    let path = path.trim_end_matches('/');
    let path = path.strip_suffix(".git").unwrap_or(path).trim_matches('/');
    format!("{host}/{path}")
}

/// Each configured profile's store family (`config::store_family`), for `adopted_in`.
pub(super) type StoreFamilies = BTreeMap<String, String>;

pub(super) fn store_families(cfg: &crate::config::Config) -> StoreFamilies {
    cfg.harnesses
        .iter()
        .map(|(name, p)| (name.clone(), crate::config::store_family(name, p)))
        .collect()
}

/// The store a session's conversation lives in: its profile's, else its recorded family when
/// that names a store, else unknown (a profile gone from this config, such as a refused user
/// file): such a session is never the one an adopt opens.
pub(super) fn session_store(stores: &StoreFamilies, m: &SessionMeta) -> Option<String> {
    stores
        .get(&m.harness)
        .cloned()
        .or_else(|| m.family.clone().filter(|f| crate::adopt::has_store(f)))
}

/// The session in `sessions` that adopted or ran `agent_session_id` in store `family`, on
/// whichever profile: adopting the chat again opens it, on the profile it recorded (a
/// `claude-sr2` chat adopted as `claude` stays on `claude-sr2`).
pub(super) fn adopted_in(
    sessions: &HashMap<String, Arc<Session>>,
    stores: &StoreFamilies,
    family: &str,
    agent_session_id: &str,
) -> Option<Arc<Session>> {
    sessions
        .values()
        .find(|s| {
            let m = s.meta();
            m.agent_session_id.as_deref() == Some(agent_session_id)
                && session_store(stores, &m).is_some_and(|f| f == family)
        })
        .cloned()
}

/// The session an adopt of `agent_session_id` opens instead of making one: the session on
/// that id now ([`adopted_in`]), else the Claude chat that ran on it and moved on. A chat
/// whose transcript continued on a copy (`transcript_rollover.rs`) runs on the copy's id and
/// stays one conversation, its first id kept in `previous_agent_session_ids`: opening that id
/// again opens the chat, never a second one that resumes the same transcript beside it.
pub(super) fn adopted_or_continued_in(
    sessions: &HashMap<String, Arc<Session>>,
    stores: &StoreFamilies,
    family: &str,
    agent_session_id: &str,
) -> Option<Arc<Session>> {
    adopted_in(sessions, stores, family, agent_session_id).or_else(|| {
        sessions
            .values()
            .filter(|_| family == "claude")
            .filter(|s| {
                s.read_meta(|m| {
                    // A chat with no conversation now starts a fresh one: it holds none.
                    m.agent_session_id.is_some()
                        && m.claude_session_ids().any(|id| id == agent_session_id)
                        && session_store(stores, m).is_some_and(|f| f == family)
                })
            })
            // One chat records an id; were there two, the same one opens every time.
            .min_by(|a, b| a.id.cmp(&b.id))
            .cloned()
    })
}

/// True when both paths name one directory (`/tmp` and `/private/tmp`,
/// a trailing slash, a relative path).
fn same_dir(a: &Path, b: &Path) -> bool {
    match (std::fs::canonicalize(a), std::fs::canonicalize(b)) {
        (Ok(a), Ok(b)) => a == b,
        _ => a == b,
    }
}

impl Hub {
    /// An adopted Claude Code chat shows its past before its harness starts: the newest turns are
    /// read from the transcript alone ([`Hub::replay_adopted`]) and Claude Code's resume replays
    /// nothing, so a client that reads the chat while `claude` starts already has its rows. A
    /// start that fails removes the session, and these records with it. `early` is the adopt and
    /// its transcript, None for a fork. Codex replays after its load
    /// ([`Hub::replay_adopted_own`]): a harness that sends its own history then keeps it.
    pub(super) async fn show_adopted_early(
        &self,
        session: &Arc<Session>,
        family: &str,
        early: Option<(&AdoptRequest, &PathBuf)>,
        (shown, kind): (Option<&AdoptShown>, crate::config::HarnessKind),
    ) -> bool {
        // Claude Code itself only (`claude-stdio`): another agent on Claude's store keeps the
        // replay after its load, which leaves out a history that agent sent.
        let claude = family == "claude" && kind == crate::config::HarnessKind::ClaudeStdio;
        let Some((adopt, file)) = early.filter(|_| claude) else { return false };
        // A transcript that gave no turn shows nothing: nobody is told, and the start replays it.
        if !self.replay_adopted(session, family, file.clone()).await {
            return false;
        }
        // The creating connection learns the session's id here (`_acpmux/adopt_shown`): its
        // `session/new` answers only once the harness runs, and the chat reads from now on.
        if let Some(shown) = shown {
            shown.tell(json!({
                "sessionId": session.id,
                "harness": family,
                "agentSessionId": adopt.agent_session_id,
            }));
        }
        true
    }

    /// The adopted chat shows its past once its harness resumed it: Claude Code's resume replays
    /// nothing, and a Codex session/load's history is logged as `.replay` records no client shows,
    /// so both replay their own transcript (a store acpmux cannot read as turns showed what its
    /// agent replayed on the load: `load_history.rs`). A
    /// Claude Code chat shown early ([`Hub::show_adopted_early`], `shown_early`) has its past
    /// already and is not replayed again: [`Hub::replay_adopted`]'s own check reads messages
    /// only, and a past of tool calls alone has none.
    pub(super) async fn replay_adopted_own(
        &self,
        session: &Arc<Session>,
        family: &str,
        file: Option<PathBuf>,
        shown_early: bool,
    ) {
        let reads = crate::adopt::reads_transcript(family);
        if let (false, true, Some(file)) = (shown_early, reads, file) {
            self.replay_adopted(session, family, file).await;
        }
    }

    /// Appends the adopted conversation's past turns (`adopt_replay::read`) as this session's
    /// history, unless the session already shows some (a harness that sent history after its load).
    /// True when it wrote turns.
    pub(super) async fn replay_adopted(
        &self,
        session: &Arc<Session>,
        family: &str,
        file: PathBuf,
    ) -> bool {
        if self.shows_history(session) {
            return false;
        }
        let fam = family.to_owned();
        // A Claude Code transcript is read from its end, one page (`adopt_replay_page.rs`): it can
        // be hundreds of megabytes, and the chat shows its newest turns first.
        let read = tokio::task::spawn_blocking(move || {
            if fam == "claude" {
                let Ok(mut input) = std::fs::File::open(&file) else {
                    return (Vec::new(), 0, None, Default::default());
                };
                // A forked transcript starts with what it copied from its parent: that shows from the
                // parent, so the seed starts at the fork's own work (`fork_lineage.rs`), and the
                // cursor goes on there even when the whole fork fits in this page.
                let floor = super::fork_lineage::own_floor(&file);
                let page = crate::adopt_replay::claude_page_with_turns_from(
                    &mut input,
                    None,
                    crate::adopt_replay::PAGE_TURNS,
                    floor,
                );
                let before = if page.start == 0 { floor } else { page.start };
                let mark = super::native_history::mark(&mut input, before);
                // Its subagents' files, so each Agent call shows as its subagent
                // (`adopt_subagents.rs`).
                let agents = crate::adopt_subagents::AgentFiles::beside(&file);
                (page.turns, before, mark, agents)
            } else {
                (crate::adopt_replay::read(&fam, &file), 0, None, Default::default())
            }
        })
        .await;
        let Ok((turns, before, mark, agents)) = read else { return false };
        if turns.is_empty() {
            return false;
        }
        // Older turns stay in the transcript: `before` is where the next older page ends.
        if before > 0 && mark.is_some() {
            self.append(
                session,
                "mux",
                "native_history",
                json!({"family": family, "before": before, "mark": mark, "turns": turns.len()}),
            );
        }
        self.count_past_turns(session, turns.iter().map(|t| t.prompt.as_str()));
        let agent_sid = session.read_meta(|m| m.agent_session_id.clone()).unwrap_or_default();
        for (i, turn) in turns.iter().enumerate() {
            let ids = (format!("adopted-{i}"), format!("adopted-prompt-{i}"));
            // Each record keeps the transcript's time, so a fork through it cuts Claude's
            // transcript there (`fork_at.rs`) and the turn shows its real time.
            let subagents = (family == "claude").then_some((session.id.as_str(), &agents));
            let records = super::native_history::turn_records_with(
                turn, &agent_sid, &ids.0, &ids.1, subagents,
            );
            self.append_past_turn(session, records);
        }
        true
    }

    /// Whether `session`'s log already shows a message, of the person or the agent. Stops at the
    /// first one; no other record is parsed.
    pub(super) fn shows_history(&self, session: &Session) -> bool {
        let mut has_history = false;
        let _ = self.store.scan_kinds(
            &session.id,
            &["user_message", "agent_message_chunk"],
            &mut |_| {
                has_history = true;
                false
            },
        );
        has_history
    }

    /// The chat's title and counts come from its past turns' `prompts` (oldest first, one per
    /// turn, empty for a turn with none), as live turns set them (turns.rs).
    pub(super) fn count_past_turns<'a>(
        &self,
        session: &Session,
        prompts: impl DoubleEndedIterator<Item = &'a str> + Clone,
    ) {
        {
            let mut m = session.meta.lock().unwrap_or_else(|e| e.into_inner());
            if m.title.is_none()
                && let Some(first) =
                    prompts.clone().find_map(|p| p.lines().find(|l| !l.trim().is_empty()))
            {
                m.title = Some(short_text(first.trim(), 80));
            }
            if let Some(last) = prompts.clone().rev().find(|p| !p.is_empty()) {
                let line = super::prompt_line::prompt_line(last, "adopt", None);
                m.last_prompt = Some(short_text(&line, 200));
            }
            m.turn_count += prompts.count() as u64;
        }
        self.save_meta(session);
    }

    /// Appends one past turn's `records` (`turn_started` first): its `turn_end` and
    /// `turn_result` name the seq its `turn_started` got.
    pub(super) fn append_past_turn(
        &self,
        session: &Session,
        records: Vec<super::native_history::TurnRecord>,
    ) {
        let mut turn_seq = 0;
        let mut subagents = false;
        let running_before =
            session.subagents.lock().unwrap_or_else(|e| e.into_inner()).running_count();
        for record in records {
            let mut msg = record.msg;
            if record.names_turn {
                msg.set("turnSeq", json!(turn_seq));
            }
            // A past subagent's records carry the subagent model a live one's do (`tap.rs`), so
            // every client draws it; past, they never change what runs in the background.
            if matches!(
                record.kind,
                "subagent_spawned" | "subagent_state_update" | "subagent_progress"
            ) && let Some(params) = msg.get_mut("params")
            {
                self.annotate_past_subagent(session, params, record.at);
                subagents = true;
            }
            let seq = self.append_at(session, record.dir, record.kind, msg, None, record.at).0.seq;
            if record.kind == "turn_started" {
                turn_seq = seq;
            }
        }
        if subagents {
            let running =
                session.subagents.lock().unwrap_or_else(|e| e.into_inner()).running_count();
            if running != running_before {
                self.subagents_running(session, running);
            }
            self.refresh_work_below(session);
        }
    }

    /// Annotates one past subagent record of `session` as the tap annotates a live one.
    fn annotate_past_subagent(&self, session: &Session, params: &mut Value, at: Option<u64>) {
        let (own, retired) = session
            .read_meta(|m| (m.agent_session_id.clone(), m.retired_agent_session_ids.clone()));
        let mut tree = session.subagents.lock().unwrap_or_else(|e| e.into_inner());
        tree.set_own(own.as_deref());
        tree.set_chat(&session.id);
        tree.set_roots(own.iter().chain(&retired).map(String::as_str));
        tree.annotate_at(params, false, at.unwrap_or_else(crate::store::now_ms));
    }
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "adoption_page_tests.rs"]
mod page_tests;

#[cfg(all(test, acpmux_tests_hub))]
#[path = "adoption_profile_tests.rs"]
mod profile_tests;

#[cfg(all(test, acpmux_tests_hub))]
#[path = "adoption_rollover_tests.rs"]
mod rollover_tests;

#[cfg(all(test, acpmux_tests_hub))]
#[path = "adoption_subagents_tests.rs"]
mod subagents_tests;

#[cfg(all(test, acpmux_tests_hub))]
mod unavailable_resume_tests {
    use super::*;

    #[test]
    fn temporary_load_errors_keep_the_provider_cause() {
        for cause in ["Selected model is at capacity.", "connection reset by peer"] {
            let original =
                RpcError::new(-32603, "Internal error").with_data(json!({"details": cause}));
            let explained = unavailable_resume(&original).unwrap();
            assert!(explained.message.contains(cause));
            assert_eq!(explained.code, original.code);
            assert_eq!(explained.data, original.data);
        }
    }

    #[test]
    fn missing_conversation_and_auth_errors_keep_their_existing_handling() {
        for cause in [
            "no rollout found for session",
            "401 authentication_failed",
            "This Cloud chat no longer exists. Start a new chat to go on.",
            "no session cv2_1234",
        ] {
            let error =
                RpcError::new(-32603, "Internal error").with_data(json!({"details": cause}));
            assert!(unavailable_resume(&error).is_none(), "{cause}");
        }
    }

    #[test]
    fn cloud_timeouts_outages_and_retryable_data_preserve_the_session() {
        for msg in [
            "Cloud did not answer within 20 s (the chat's log). Try again.",
            "Cloud is not available right now",
            "Cloud is not reachable at http://127.0.0.1:4791",
        ] {
            let original = RpcError::new(-32603, msg);
            let explained = unavailable_resume(&original).expect(msg);
            assert!(explained.message.contains(msg), "{}", explained.message);
            assert_eq!(explained.code, original.code);
        }
        let structured = RpcError::new(-32603, "bridge busy")
            .with_data(json!({"retryable": true, "code": "cloud_timeout"}));
        let explained = unavailable_resume(&structured).expect("retryable flag");
        assert!(explained.message.contains("bridge busy"));
        assert_eq!(explained.data, structured.data);
    }
}

// The tests name Unix paths of another machine.
#[cfg(all(test, acpmux_tests_hub, unix))]
mod tests {
    use super::*;
    use std::process::Command;

    /// A fresh folder for one test, canonical (macOS's temp dir is a symlink).
    fn scratch(name: &str) -> PathBuf {
        let dir = std::env::temp_dir()
            .join(format!("acpmux-adopt-cwd-remap-{}-{name}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::canonicalize(dir).unwrap()
    }

    /// A git checkout at `dir` with a `sub` folder and `remote` as origin.
    fn checkout(dir: &Path, remote: &str) {
        std::fs::create_dir_all(dir.join("sub")).unwrap();
        for args in [&["init", "-q"][..], &["remote", "add", "origin", remote]] {
            let ok = Command::new("git")
                .arg("-C")
                .arg(dir)
                .args(args)
                .env_remove("GIT_DIR")
                .env_remove("GIT_WORK_TREE")
                .status()
                .unwrap()
                .success();
            assert!(ok, "git {args:?}");
        }
    }

    /// Another machine's home, gone here.
    const GONE: &str = "/acpmux-gone-host/leo";

    fn map_to(root: &Path) -> Vec<(PathBuf, PathBuf)> {
        vec![(PathBuf::from(GONE), root.to_path_buf())]
    }

    #[test]
    fn adopt_cwd_remap_explicit_map_opens_the_mapped_folder() {
        let root = scratch("explicit");
        let given = root.join("Projects");
        std::fs::create_dir_all(&given).unwrap();
        let recorded = PathBuf::from(GONE).join("Projects");
        let got =
            session_cwd(Some(given.clone()), Some(recorded.clone()), "claude", &map_to(&root))
                .unwrap();
        assert_eq!(got, (given, Some(recorded)));
    }

    #[test]
    fn adopt_cwd_remap_accepts_another_checkout_of_the_same_repo() {
        let root = scratch("same-repo");
        checkout(&root.join("a"), "git@github.com:manaflow-ai/cmux.git");
        checkout(&root.join("b"), "https://GitHub.com/manaflow-ai/cmux/");
        let recorded = PathBuf::from(GONE).join("a/sub");
        let given = root.join("b/sub");
        let got =
            session_cwd(Some(given.clone()), Some(recorded.clone()), "claude", &map_to(&root))
                .unwrap();
        assert_eq!(got, (given, Some(recorded)));
    }

    #[test]
    fn adopt_cwd_remap_refuses_another_repo() {
        let root = scratch("other-repo");
        checkout(&root.join("a"), "git@github.com:manaflow-ai/cmux.git");
        checkout(&root.join("b"), "git@github.com:manaflow-ai/other.git");
        let recorded = PathBuf::from(GONE).join("a/sub");
        let err = session_cwd(Some(root.join("b/sub")), Some(recorded), "claude", &map_to(&root))
            .unwrap_err();
        assert!(err.message.contains("which is gone"), "{}", err.message);
    }

    #[test]
    fn adopt_cwd_remap_refuses_another_folder_of_the_same_repo() {
        let root = scratch("other-folder");
        checkout(&root.join("a"), "git@github.com:manaflow-ai/cmux.git");
        checkout(&root.join("b"), "git@github.com:manaflow-ai/cmux.git");
        let recorded = PathBuf::from(GONE).join("a/sub");
        let err = session_cwd(Some(root.join("b")), Some(recorded), "claude", &map_to(&root))
            .unwrap_err();
        assert!(err.message.contains("which is gone"), "{}", err.message);
    }

    #[test]
    fn adopt_cwd_remap_home_swap_needs_the_same_repo() {
        let root = scratch("home-swap");
        checkout(&root.join("a"), "git@github.com:manaflow-ai/cmux.git");
        std::fs::create_dir_all(root.join("Projects")).unwrap();
        // Another machine's home maps onto this one's, for a checkout of one repo.
        let swapped =
            remapped_cwd(&root.join("a/sub"), Path::new("/home/leo/a/sub"), &[], Some(&root));
        assert_eq!(swapped, Ok(()));
        // A folder that is no checkout needs an explicit map.
        let plain =
            remapped_cwd(&root.join("Projects"), Path::new("/home/leo/Projects"), &[], Some(&root));
        assert!(plain.is_err());
        // A folder under no home maps nowhere.
        assert!(
            remapped_cwd(&root.join("a/sub"), Path::new("/srv/a/sub"), &[], Some(&root)).is_err()
        );
    }

    #[test]
    fn adopt_cwd_remap_gone_folder_without_a_map_is_refused() {
        let root = scratch("no-map");
        let err = session_cwd(
            Some(root.clone()),
            Some(PathBuf::from("/srv/acpmux-gone/x")),
            "claude",
            &[],
        )
        .unwrap_err();
        assert!(err.message.contains("which is gone"), "{}", err.message);
    }

    #[test]
    fn adopt_cwd_remap_reads_the_adopt_cwd_map() {
        let meta =
            json!({"adopt": {"agentSessionId": "abc", "cwdMap": ["/home/leo=/Users/leoli"]}});
        let adopt = AdoptRequest::from_meta(Some(&meta)).unwrap().unwrap();
        assert_eq!(
            adopt.cwd_map,
            vec![(PathBuf::from("/home/leo"), PathBuf::from("/Users/leoli"))]
        );
        let bad = json!({"adopt": {"agentSessionId": "abc", "cwdMap": ["home=/Users/leoli"]}});
        assert!(AdoptRequest::from_meta(Some(&bad)).is_err());
    }
}
