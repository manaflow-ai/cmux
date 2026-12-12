//! `acpmux register NAME`: a Claude Code session acpmux did not start (the Claude desktop app's
//! Code tab, a Claude Code terminal) takes a stable acpmux name from its own shell,
//! so `acpmux send NAME` from any machine that peers this one reaches it, through the outbox's
//! queue, retries and `--status` like any other session (Leo, 2026-11-09: "how formalized/
//! productionized is this rn, and how much further do we need to take things?").
//!
//! Who registers is what the kernel says, never what the caller types: the unix socket peer's
//! ancestry (`sender_harness::ancestors`) must hold the live Claude Code process the registry
//! lists (`claude_peers.rs`), and when the caller passes the inbox it runs under
//! (`CLAUDE_CODE_MESSAGING_SOCKET`), that process's own inbox. The nearest such ancestor is the
//! one registered. A Codex desktop thread does not register: nothing the kernel shows ties a
//! caller to its thread (a process named `codex` with `CODEX_THREAD_ID` set is anyone's to
//! make), so it is reached through the bridge setting, or started with acpmux instead. Claude Code's documented per-session token (`CLAUDE_CODE_MESSAGING_TOKEN`)
//! is kept beside the daemon (`claude_peers::save_token`) and opens each later delivery while
//! the same process runs.
//!
//! The name goes on the chat that shows the conversation: the bridge's watched chat (made here
//! when there is none), or the session itself when acpmux runs it. The watched chat is tagged
//! `bridge=<family>` and `bridge.registered=true`; while it carries that tag, `bridge.rs` delivers
//! into it and `desktop_bridge.rs` binds its shell's sends to it, with the bridge setting
//! (`agents.desktopBridge.enabled`) on or off. A name another session has is refused.

use super::{Hub, Session};
use crate::rpc::RpcError;
use serde_json::{Value, json};
use std::collections::HashSet;
use std::path::PathBuf;
use std::sync::Arc;

#[path = "register_auto.rs"]
mod auto;

#[path = "register_list.rs"]
mod list;

/// The tag a registered chat carries.
pub const REGISTERED_TAG: &str = "bridge.registered";

/// The daemon takes `auto` on `_acpmux/register` (`register_auto.rs`): a CLI asks for it only
/// when the daemon lists this, since an older one ignores `auto` and delivers a code each time.
pub const AUTO_FEATURE: &str = "registerAuto";

/// The chats `acpmux register` registered, kept by the daemon alone (`bridge-registered.json` in
/// its home, owner-only): the tag shows it, but a client can set tags (`_acpmux/tag`), so the tag
/// alone never makes a chat deliverable. Read once, at the first use.
///
/// This lock guards memory only, never a disk read or write (RFD 0124 R6): [`is_registered`] is
/// asked under the hub's sessions lock (`renewed_name`), so a write held here on a stalled or
/// full disk held every `ls` behind it.
static REGISTERED: std::sync::LazyLock<crate::worker_lock::Mutex<Option<HashSet<String>>>> =
    std::sync::LazyLock::new(Default::default);

/// Held across the file's write, so writes go one at a time, each with the set as of its start:
/// a later write never loses to an older set.
static WRITING: std::sync::LazyLock<crate::worker_lock::Mutex<()>> =
    std::sync::LazyLock::new(Default::default);

fn registered_file() -> PathBuf {
    crate::config::home().join("bridge-registered.json")
}

fn read_registered_file() -> HashSet<String> {
    crate::qos::off_worker(|| std::fs::read(registered_file()))
        .ok()
        .and_then(|b| serde_json::from_slice::<Vec<String>>(&b).ok())
        .map(|ids| ids.into_iter().collect())
        .unwrap_or_default()
}

fn with_registered<T>(f: impl FnOnce(&mut HashSet<String>) -> T) -> T {
    let loaded = {
        let kept = REGISTERED.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        kept.is_some()
    };
    // The first use reads the file with no lock held; a racing first use reads it too, and the
    // first to land keeps its copy.
    let read = (!loaded).then(read_registered_file);
    let mut kept = REGISTERED.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
    let set = kept.get_or_insert_with(|| read.unwrap_or_default());
    f(set)
}

/// Reads the registered set now, at the daemon's start, so no request is the first use that
/// reads the file.
pub(crate) fn load_registered() {
    with_registered(|_| ());
}

/// Keeps chat `id` registered, across a daemon restart. The set is changed in memory, then
/// written with only [`WRITING`] held, off the runtime's workers: a stalled disk holds this
/// registration alone, never a reader of the set.
fn mark_registered(id: &str) -> anyhow::Result<()> {
    with_registered(|set| set.insert(id.to_owned()));
    let _one = WRITING.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
    let bytes = with_registered(|set| {
        let mut ids: Vec<&String> = set.iter().collect();
        ids.sort();
        serde_json::to_vec(&ids)
    })?;
    crate::qos::off_worker(|| crate::agent_tools::write_private(&registered_file(), &bytes))
}

/// Marks chat `id` registered for this process only (tests, which must not write the home).
#[cfg(test)]
pub(super) fn mark_registered_for_test(id: &str) {
    with_registered(|set| set.insert(id.to_owned()));
}

/// Whether `session` is a chat its own session registered: the daemon's record alone. The
/// `bridge.registered` tag only shows it; tags are a client's to edit (set, remove, or pass at
/// creation), so neither adding nor removing one changes what is registered.
pub(crate) fn is_registered(session: &Session) -> bool {
    with_registered(|set| set.contains(&session.id))
}

/// What `acpmux register` sends (`_acpmux/register`).
#[derive(Debug, Default)]
pub struct RegisterRequest {
    pub name: String,
    /// `CLAUDE_CODE_MESSAGING_SOCKET` in the caller's environment.
    pub socket: Option<PathBuf>,
    /// `CLAUDE_CODE_MESSAGING_TOKEN` in the caller's environment.
    pub token: Option<String>,
    /// The one-time code acpmux delivered into the session's inbox (`--code`): the second step.
    pub code: Option<String>,
    /// `acpmux send` from an unregistered chat's shell asks (`cli/reply_address.rs`): the first
    /// step only when it is needed. A chat already registered with the caller's inbox and token,
    /// or with a code still waiting for its echo, gets none (the answer says which); otherwise
    /// the code goes as `acpmux register NAME` sends it, with why it came.
    pub auto: bool,
    /// `acpmux register --renew`, run by a Claude Code hook in every session (SessionStart,
    /// Stop): the new token for a chat already registered, after its Claude Code restarted with
    /// `--resume` that conversation, with no code. Anything else gets nothing: no code is ever
    /// delivered for it, so a hook never wakes a session (`renewed_name`).
    pub renew: bool,
    /// What asked for an automatic first step (`origin`): `send` (`acpmux send`,
    /// `cli/reply_address.rs`), the only one a code goes for, or `hook` (`acpmux register --auto`,
    /// which only asks whether the chat is reached). An ask that names none gets no code.
    pub origin: Option<Origin>,
    /// `acpmux register NAME` from a CLI that finishes in one step (`direct`): when the kernel
    /// shows the chat itself ran the command ([`chat_ran_it`]), the chat is registered at once
    /// and told so in its inbox, with no code to echo. Any other caller (a script, a program the
    /// chat started) still gets the code. An older CLI never asks, and keeps both steps.
    pub direct: bool,
}

/// What asked for an automatic first step.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Origin {
    Hook,
    Send,
}

impl RegisterRequest {
    pub fn from_params(params: &Value) -> Result<Self, RpcError> {
        let text = |k: &str| params.get(k).and_then(Value::as_str).filter(|s| !s.is_empty());
        let name = text("name").ok_or_else(|| RpcError::invalid_params("name is required"))?;
        crate::session_name::validate(name).map_err(RpcError::invalid_params)?;
        let token = text("token").map(str::to_owned);
        if token.as_ref().is_some_and(|t| t.len() > 4096 || t.contains(['\n', '\r'])) {
            return Err(RpcError::invalid_params("token is not a Claude Code messaging token"));
        }
        let code = text("code").map(str::to_owned);
        if code.as_ref().is_some_and(|c| c.len() > 128) {
            return Err(RpcError::invalid_params("code is not a register code"));
        }
        let auto = params.get("auto").and_then(Value::as_bool) == Some(true);
        if auto && code.is_some() {
            return Err(RpcError::invalid_params("auto is the first step only, never with a code"));
        }
        let renew = params.get("renew").and_then(Value::as_bool) == Some(true);
        if renew && code.is_some() {
            return Err(RpcError::invalid_params("renew takes no code"));
        }
        let origin = match text("origin") {
            Some("hook") => Some(Origin::Hook),
            Some("send") => Some(Origin::Send),
            _ => None,
        };
        let direct = params.get("direct").and_then(Value::as_bool) == Some(true)
            && !auto
            && !renew
            && code.is_none();
        Ok(Self {
            name: name.to_owned(),
            socket: text("socket").map(PathBuf::from),
            token,
            code,
            auto,
            renew,
            origin,
            direct,
        })
    }
}

/// The conversation the caller runs in.
enum Found {
    Claude(crate::claude_peers::Peer),
}

/// The process that asked, as the kernel shows it: what a code's message names, so the chat
/// can tell which of its commands sent (Lawrence, 2026-11-28, of 203 codes no one in the chat
/// asked for: "who is sending this message get them to stop").
#[derive(Debug, Default, Clone)]
pub(crate) struct Caller {
    pub pid: u32,
    /// Its command line, cut short.
    pub command: String,
    /// The processes between it and its Claude Code process, nearest first: each executable
    /// and command line.
    pub between: Vec<(u32, String, Vec<String>)>,
}

impl Caller {
    fn read(ancestry: &[u32], claude: u32) -> Self {
        let args = |pid: u32| crate::claude_peers::launch_args(pid).unwrap_or_default();
        let pid = ancestry.first().copied().unwrap_or_default();
        let upto = ancestry.iter().position(|p| *p == claude).unwrap_or(ancestry.len());
        let between = ancestry
            .get(1..upto)
            .unwrap_or_default()
            .iter()
            .map(|p| (*p, crate::sender_harness::exe(*p).unwrap_or_default(), args(*p)))
            .collect();
        Self { pid, command: short_command(&args(pid)), between }
    }

    /// `pid 51151 (`acpmux send ...`)`, and the process the chat started that runs it.
    fn named(&self) -> String {
        let mut out = format!("pid {} (`{}`)", self.pid, self.command);
        if let Some((top, _, args)) = self.between.last() {
            out.push_str(&format!(", under this chat's process {top} (`{}`)", short_command(args)));
        }
        out
    }
}

/// A command line for a message: its words, at most 100 characters.
fn short_command(args: &[String]) -> String {
    let line = args.join(" ").replace(['\n', '\r', '`'], " ");
    match line.char_indices().nth(100) {
        Some((at, _)) => format!("{}...", line.get(..at).unwrap_or_default()),
        None => line,
    }
}

/// Shells, by executable name.
const SHELLS: &[&str] = &["sh", "bash", "zsh", "dash", "ksh", "fish"];

/// acpmux's own launchers: `cmux acp ...` runs acpmux in the cmux binary.
const LAUNCHERS: &[&str] = &["acpmux", "cmux"];

/// Whether a send came from a command the chat ran itself: every process between the caller
/// and its Claude Code process is a shell running a command line (`-c`: how Claude Code runs
/// its Bash tool, and that shell's forks for a pipeline) or acpmux's own launcher. A script
/// file, an interpreter or any other program a command started is not the chat: it may run
/// for days with the chat's environment (a deploy loop), and the chat never saw it send.
pub(crate) fn chat_ran_it(between: &[(u32, String, Vec<String>)]) -> bool {
    between.iter().all(|(_, exe, args)| {
        let name = exe.rsplit('/').next().unwrap_or(exe);
        let command_line = || {
            args.iter()
                .skip(1)
                .take_while(|a| a.starts_with('-') && !a.starts_with("--"))
                .any(|a| a.contains('c'))
        };
        LAUNCHERS.contains(&name) || (SHELLS.contains(&name) && command_line())
    })
}

/// Whether `acpmux register NAME` finishes in one step: the CLI asked for it (`direct`) and
/// every process between the caller and its Claude Code process is the chat's own command line
/// ([`chat_ran_it`]), so the chat (or its person, at its prompt) typed this very command. The
/// code's echo proved the same thing with a round trip: that the chat chose to run `register`.
/// A script or any other program the chat started is not the chat, and keeps the code.
pub(crate) fn one_step(direct: bool, between: &[(u32, String, Vec<String>)]) -> bool {
    direct && chat_ran_it(between)
}

/// Why an automatic step sent no code: the send came from a process the chat did not run
/// itself ([`chat_ran_it`]).
pub const NOT_OWN_SEND: &str = "register.not_own_send";

/// Why an automatic step sent no code: nothing the chat sent asked for it (cmux's prompt hook,
/// or an older CLI that does not say what asked).
pub const NO_SEND: &str = "register.no_send";

/// What an automatic first step the proof passed gets, for what asked (`origin`) and the
/// processes `between` the caller and its Claude Code process: why a code goes (`host` this
/// machine, `by` the caller, [`Caller::named`]), or why none does.
fn auto_why(
    origin: Option<Origin>,
    between: &[(u32, String, Vec<String>)],
    host: String,
    by: String,
) -> Result<Why, &'static str> {
    match origin {
        Some(Origin::Send) if chat_ran_it(between) => Ok(Why::Send { host, by }),
        Some(Origin::Send) => Err(NOT_OWN_SEND),
        Some(Origin::Hook) | None => Err(NO_SEND),
    }
}

/// The nearest of `ancestry` that `live` lists, with `socket` its inbox when one is given.
pub(crate) fn nearest_claude(
    ancestry: &[u32],
    live: &[crate::claude_peers::Peer],
    socket: Option<&std::path::Path>,
) -> Option<crate::claude_peers::Peer> {
    ancestry.iter().find_map(|pid| {
        live.iter()
            .find(|p| p.pid == *pid && socket.is_none_or(|s| p.socket.as_deref() == Some(s)))
            .cloned()
    })
}

/// `ancestry` (the caller first) up to, not including, this daemon's own pid.
pub(crate) fn below_daemon(mut ancestry: Vec<u32>) -> Vec<u32> {
    let me = std::process::id();
    if let Some(at) = ancestry.iter().position(|p| *p == me) {
        ancestry.truncate(at);
    }
    ancestry
}

impl Hub {
    /// Registers the conversation the process `peer_pid` runs in under `req.name`. An automatic
    /// first step (`req.auto`) is answered first from what the daemon already holds, with no
    /// proof and no change (`register_auto.rs`), and proves the caller only when that holds
    /// nothing for its inbox and token.
    pub async fn register_caller(
        self: &Arc<Self>,
        peer_pid: u32,
        req: RegisterRequest,
    ) -> Result<Value, RpcError> {
        let (Some(socket), Some(token)) = (req.socket.clone(), req.token.clone()) else {
            return self.register_proven(peer_pid, req).await;
        };
        if !req.auto && !req.renew {
            return self.register_proven(peer_pid, req).await;
        }
        let reserved = match self.auto_answer(&crate::config::home(), &socket, &token) {
            auto::Step::Answer(answer) => return Ok(answer),
            auto::Step::Go(reserved) => reserved,
        };
        let out = self.register_proven(peer_pid, req).await;
        match &out {
            Err(e) => reserved.failed(&e.message),
            // Nothing to renew: kept like a failure, so a hook that asks on every turn is
            // answered from memory, never proven again, until it may have changed.
            Ok(v) if v.get("renewed").and_then(Value::as_bool) == Some(false) => {
                reserved.failed(NOT_RENEWABLE);
            }
            // No code went (one went before, or the send was not the chat's own): the next
            // asks are answered from memory, never proven again, for a while.
            Ok(v) if v.get("offered").and_then(Value::as_bool) == Some(true) => {
                reserved.failed(auto::OFFERED);
            }
            Ok(v) if v.get("offered").and_then(Value::as_bool) == Some(false) => {
                reserved.failed(v.get("reason").and_then(Value::as_str).unwrap_or(NOT_OWN_SEND));
            }
            Ok(_) => {}
        }
        out
    }

    async fn register_proven(
        self: &Arc<Self>,
        peer_pid: u32,
        req: RegisterRequest,
    ) -> Result<Value, RpcError> {
        let homes = self.harness_homes();
        let socket = req.socket.clone();
        let renew = req.renew;
        let found = tokio::task::spawn_blocking(move || {
            // Only the caller's own processes: never past this daemon, which a desktop shell may
            // have started.
            let ancestry = crate::sender_harness::ancestors(peer_pid);
            if renew && ancestry.is_empty() {
                // Its reply deadline may have passed before this worker ran. Leave the token
                // and the proof cache alone so the next hook can prove the session immediately.
                return Ok(None);
            }
            let live = crate::claude_peers::live(&homes.claude);
            let ancestry = below_daemon(ancestry);
            nearest_claude(&ancestry, &live, socket.as_deref())
                .map(|peer| {
                    let caller = Caller::read(&ancestry, peer.pid);
                    Some((Found::Claude(peer), caller))
                })
                .ok_or_else(not_found)
        })
        .await
        .map_err(|e| RpcError::internal(e.to_string()))??;
        let Some((found, caller)) = found else {
            return Ok(
                json!({"renewed": null, "reason": "renewal caller unavailable", "retryable": true}),
            );
        };
        // A registered Claude Code chat is delivered only with its session's own token (never the
        // undocumented peer key), so a shell that has none registers nothing.
        if req.token.is_none() || req.socket.is_none() {
            return Err(RpcError::invalid_params(
                "register.no_token: this shell has no CLAUDE_CODE_MESSAGING_SOCKET and CLAUDE_CODE_MESSAGING_TOKEN; run it in the Claude Code session's own Bash tool or hook",
            ));
        }
        // The registry entry is anyone's to write, naming any session id, so what it says is
        // taken only from a process the kernel proves is Claude Code (its code signature), that
        // listens on the inbox (peer credentials, this user), and is the only live claimant of
        // that conversation; and only once the session itself echoes the one-time code acpmux
        // delivered into that inbox with its token (`take_code`), which only that session's
        // model reads.
        let Found::Claude(claimed) = &found;
        let claude_home = self.harness_homes().claude;
        let inbox = req.socket.clone().unwrap_or_default();
        let token = req.token.clone().unwrap_or_default();
        let Some((started, launched_for)) =
            prove_claude(claimed, &claude_home, &inbox, renew).await?
        else {
            return Ok(
                json!({"renewed": null, "reason": "renewal inbox unavailable", "retryable": true}),
            );
        };
        // A chat registered before its Claude Code restarted takes the new process's token with
        // no code when the kernel's record of that process's launch names its conversation
        // (`--resume ID`): the code already went once, and the takeover rule below holds it to
        // the same proof. A hook asks this on every session's start.
        let renewed = if req.code.is_none() && (req.auto || req.renew) {
            self.renewed_name(claimed, launched_for.as_deref()).await
        } else {
            None
        };
        if req.renew && renewed.is_none() {
            return Ok(json!({"renewed": false, "reason": NOT_RENEWABLE}));
        }
        let direct =
            req.code.is_none() && renewed.is_none() && one_step(req.direct, &caller.between);
        if let Some(code) = req.code.as_deref() {
            take_code(claimed.pid, code, started, &inbox, &token, &req.name)?;
        } else if renewed.is_none() && !direct {
            let (name, why) = if req.auto {
                match self.auto_plan(claimed, &req.name).await {
                    auto::Plan::Reachable(name) => {
                        return Ok(json!({"reachable": true, "name": name}));
                    }
                    auto::Plan::Taken => {
                        return Err(RpcError::invalid_params(format!(
                            "session name {:?} is taken: run `acpmux register NAME` with another name",
                            req.name
                        ))
                        .with_data(json!({"reason": "register.name_taken"})));
                    }
                    auto::Plan::Code(name) => {
                        let home = crate::config::home();
                        let id = claimed.session_id.clone();
                        let now = auto::now_secs();
                        // One automatic code per chat a day, whatever restarts between: a
                        // chat that left it unanswered was not asking.
                        if crate::qos::off_worker(|| auto::offered_lately(&home, &id, now)) {
                            return Ok(json!({"offered": true, "name": name}));
                        }
                        let (host, by) = (crate::host_pressure::host_name(), caller.named());
                        let why = match auto_why(req.origin, &caller.between, host, by.clone()) {
                            Ok(why) => why,
                            Err(reason) => {
                                tracing::info!(chat = %id, by = %by, reason, "register: no automatic code");
                                return Ok(
                                    json!({"offered": false, "reason": reason, "name": name, "by": by}),
                                );
                            }
                        };
                        tracing::info!(chat = %id, by = %why.by(), "register: an automatic code goes");
                        let sent =
                            send_code(claimed, &claude_home, &token, &name, started, why).await?;
                        if let Err(e) =
                            crate::qos::off_worker(|| auto::note_offered(&home, &id, now))
                        {
                            tracing::warn!(chat = %id, "register: could not keep the offer: {e}");
                        }
                        return Ok(sent);
                    }
                }
            } else {
                let (host, by) = (crate::host_pressure::host_name(), caller.named());
                (req.name.clone(), Why::Asked { host, by })
            };
            return send_code(claimed, &claude_home, &token, &name, started, why).await;
        }
        let (family, agent_session_id, cwd, tags, pid) = match &found {
            Found::Claude(p) => (
                "claude",
                p.session_id.clone(),
                p.cwd.clone(),
                super::desktop_bridge::tags_of(p),
                Some(p.pid),
            ),
        };
        // A renewal keeps the chat's own name: it is the address senders use.
        let name = renewed.clone().unwrap_or_else(|| req.name.clone());
        // One registration at a time: the name check below and the rename after it are one step,
        // so two sessions registering the same name at once never both get it.
        static REGISTERING: tokio::sync::Mutex<()> = tokio::sync::Mutex::const_new(());
        let _one_at_a_time = REGISTERING.lock().await;
        let stores = super::adoption::store_families(&*self.config.read().await);
        let (shown, holder) = {
            let sessions = self.sessions.lock().unwrap_or_else(|e| e.into_inner());
            let shown = super::adoption::adopted_in(&sessions, &stores, family, &agent_session_id);
            let holder = sessions
                .values()
                .find(|s| {
                    s.read_meta(|m| m.name == name)
                        && shown.as_ref().is_none_or(|own| own.id != s.id)
                })
                .cloned();
            (shown, holder)
        };
        // A registered chat is taken over only by a process the kernel says was started for its
        // conversation (`--resume ID` in its launch arguments, which no file rewrites; a desktop
        // session's restart has it), and never while the process it is registered to still runs:
        // the registry's session id is anyone's to write.
        self.validate_registered_claim(
            shown.as_ref(),
            claimed,
            started,
            launched_for.as_deref(),
            &agent_session_id,
            &crate::config::home(),
            &claude_home,
        )?;
        // A one-step register the same process repeats says nothing more into the chat.
        let repeat = direct
            && shown.as_ref().is_some_and(|s| {
                is_registered(s) && s.read_meta(|m| m.name == name) && {
                    let (home, id) = (crate::config::home(), s.id.clone());
                    crate::qos::off_worker(|| crate::claude_peers::kept_token(&home, &id))
                        .is_some_and(|k| k.pid == claimed.pid && k.started == Some(started))
                }
            });
        // Validate the claimant before mutating the incumbent. A failed takeover must leave a
        // dead holder's address intact so its next registration can retry cleanly.
        if let Some(holder) = holder {
            self.yield_name_of_gone(&holder, &name, &crate::config::home(), &claude_home).await?;
        }
        let session = match shown {
            Some(s) => {
                if s.read_meta(|m| m.name.clone()) != name {
                    self.rename_as(&s, name.clone(), super::task_names::Naming::Address).await?;
                }
                s
            }
            None => {
                let listing = super::desktop_bridge::Listing {
                    harness: family,
                    agent_session_id: &agent_session_id,
                    cwd,
                    base: &name,
                    suffix: "",
                    tags: tags.clone(),
                };
                self.list_bridged_session(listing)
                    .await
                    .map_err(|e| RpcError::internal(format!("could not list the chat: {e}")))?
                    .ok_or_else(|| {
                        RpcError::internal(
                            "another chat showed it meanwhile, so it was not listed twice",
                        )
                    })?
            }
        };
        if session.read_meta(|m| m.name.clone()) != name {
            return Err(RpcError::invalid_params(format!(
                "session name {name:?} was taken meanwhile: pick another"
            ))
            .with_data(json!({"reason": "register.name_taken"})));
        }
        // A session acpmux runs itself is reached over ACP: the name is all it needs.
        let watched = session.read_meta(|m| m.watching.clone()).is_some();
        let mut token_kept = false;
        if watched {
            let mut tags = tags;
            if let Some(map) = tags.as_object_mut() {
                map.insert(REGISTERED_TAG.to_owned(), json!("true"));
            }
            mark_registered(&session.id).map_err(|e| {
                crate::recovery::write_error("could not keep the registration", e, None)
            })?;
            // A stale or contested registration this one replaces no longer holds
            // (`bridge.rs` `note_unreached`).
            // Nor is it view only any more (`desktop_bridge.rs`): its own token reaches it.
            let unreachable = [
                super::bridge::UNREACHABLE_TAG.to_owned(),
                crate::claude_peers::SEND_TAG.to_owned(),
            ];
            self.set_tags(&session, tags.as_object(), &unreachable, None);
            // Its row reads disconnected once this process exits (`app_exit.rs`).
            self.follow_app(&session, pid);
            let home = crate::config::home();
            match (&found, req.token, req.socket) {
                (Found::Claude(peer), Some(token), Some(socket)) => {
                    let kept = crate::claude_peers::ChildToken {
                        pid: peer.pid,
                        socket,
                        token,
                        started: Some(started),
                    };
                    crate::qos::off_worker(|| {
                        crate::claude_peers::save_token(&home, &session.id, &kept)
                    })
                    .map_err(|e| {
                        crate::recovery::write_error("could not keep the token", e, None)
                    })?;
                    token_kept = true;
                }
                _ => crate::qos::off_worker(|| {
                    crate::claude_peers::forget_token(&home, &session.id);
                }),
            }
        }
        self.append(
            &session,
            "mux",
            "registered",
            json!({"name": name, "family": family, "pid": pid, "token": token_kept}),
        );
        let mut out = json!({
            "sessionId": session.id,
            "name": name,
            "family": family,
            "agentSessionId": agent_session_id,
            "pid": pid,
            "bridged": watched,
            "token": if token_kept { "registered" } else { "none" },
        });
        if let (Some(_), Some(obj)) = (&renewed, out.as_object_mut()) {
            obj.insert("renewed".into(), json!(true));
        }
        if direct && watched && !repeat {
            // The chat is told who registered it and where it answers, through the inbox the
            // name now delivers to: the first delivery, so a token that opens nothing shows now.
            let host = crate::host_pressure::host_name();
            let text = registered_text(&host, &name, &caller.named());
            let uuid = uuid::Uuid::now_v7().to_string();
            let from = crate::claude_peers::from_address("register");
            let told = crate::claude_peers::deliver(
                &claude_home,
                claimed,
                text.as_str(),
                &uuid,
                &from,
                Some(token.as_str()),
            )
            .await;
            if let Some(obj) = out.as_object_mut() {
                obj.insert("oneStep".into(), json!(true));
                obj.insert("delivered".into(), json!(told.is_ok()));
                if let Err(e) = told {
                    obj.insert("deliveryError".into(), json!(e.to_string()));
                }
            }
        } else if let (true, Some(obj)) = (direct, out.as_object_mut()) {
            obj.insert("oneStep".into(), json!(true));
        }
        Ok(out)
    }

    /// Validates a takeover before the incumbent's address is changed. A failed claimant must
    /// leave a gone holder untouched so its own session can retry registration.
    fn validate_registered_claim(
        &self,
        shown: Option<&Arc<Session>>,
        claimed: &crate::claude_peers::Peer,
        started: u64,
        launched_for: Option<&str>,
        agent_session_id: &str,
        home: &std::path::Path,
        claude_home: &std::path::Path,
    ) -> Result<(), RpcError> {
        let Some(s) = shown.filter(|s| is_registered(s)) else { return Ok(()) };
        // Files: off the runtime's workers (RFD 0124 R6).
        let kept = crate::qos::off_worker(|| crate::claude_peers::kept_token(home, &s.id));
        let same =
            kept.as_ref().is_some_and(|k| k.pid == claimed.pid && k.started == Some(started));
        if same {
            return Ok(());
        }
        let recorded_live = kept.as_ref().is_some_and(|k| {
            k.started.is_some()
                && crate::qos::off_worker(|| crate::claude_peers::started_at(claude_home, k.pid))
                    == k.started
        });
        if recorded_live {
            return Err(unproven(format!(
                "chat {:?} is registered to process {}, which still runs",
                s.read_meta(|m| m.name.clone()),
                kept.as_ref().map_or(0, |k| k.pid)
            )));
        }
        if launched_for != Some(agent_session_id) {
            return Err(unproven(format!(
                "chat {:?} is registered to another process; only a session started with `--resume {agent_session_id}` takes it over",
                s.read_meta(|m| m.name.clone())
            )));
        }
        Ok(())
    }

    /// Frees `name` from `holder`, the chat that has it, when [`registered_chat_gone`]: renamed
    /// `NAME-gone-<short>`, so `acpmux register NAME` from the conversation's new process takes
    /// it. Any other holder keeps it: `register.name_taken`.
    async fn yield_name_of_gone(
        &self,
        holder: &Arc<Session>,
        name: &str,
        home: &std::path::Path,
        claude_home: &std::path::Path,
    ) -> Result<(), RpcError> {
        let registered = is_registered(holder);
        let (home, claude_home, id) = (home.to_owned(), claude_home.to_owned(), holder.id.clone());
        // Files: off the runtime's workers (RFD 0124 R6).
        let gone = crate::qos::off_worker(move || {
            let kept = crate::claude_peers::kept_token(&home, &id);
            // Its registry entry's start, or the kept start while that process still runs with
            // no entry: a live Claude Code never yields its name.
            let started_now = kept.as_ref().and_then(|k| {
                crate::claude_peers::started_at(&claude_home, k.pid).or_else(|| {
                    crate::adopt_live::registered_runs(k.pid, k.started)
                        .then_some(k.started)
                        .flatten()
                })
            });
            registered_chat_gone(registered, kept.as_ref(), started_now)
        });
        if !gone {
            return Err(RpcError::invalid_params(format!(
                "session name {name:?} is taken: pick another, or rename that session first"
            ))
            .with_data(json!({"reason": "register.name_taken"})));
        }
        let short: String = holder.id.chars().filter(char::is_ascii_alphanumeric).take(8).collect();
        // Leave room in an 80-byte address for the timestamp prefix and a collision suffix.
        let prefix = name.get(..name.floor_char_boundary(55)).unwrap_or(name);
        let renamed = self.unique_name(&format!("{prefix}-gone-{short}"));
        tracing::info!(session = %holder.id, %name, %renamed, "a gone registered chat yields its name");
        self.rename_as(holder, renamed, super::task_names::Naming::Address).await
    }

    /// The name of the registered chat that shows `claimed`'s conversation, when `claimed` was
    /// launched for that conversation (`launched_for`, from the kernel's record of its launch):
    /// such a chat takes the new process's token with no code ([`renewable`]).
    async fn renewed_name(
        &self,
        claimed: &crate::claude_peers::Peer,
        launched_for: Option<&str>,
    ) -> Option<String> {
        let stores = super::adoption::store_families(&*self.config.read().await);
        let sessions = self.sessions.lock().unwrap_or_else(|e| e.into_inner());
        let shown = super::adoption::adopted_in(&sessions, &stores, "claude", &claimed.session_id)?;
        let name = shown.read_meta(|m| m.name.clone());
        renewable(is_registered(&shown), launched_for, &claimed.session_id).then_some(name)
    }
}

/// Why `--renew` did nothing: the session is not a registered chat restarted for its own
/// conversation. Its first registration is `acpmux register NAME`, or its first `acpmux send`.
pub const NOT_RENEWABLE: &str = "register.not_renewable";

/// Whether a chat holding a name is a registered chat whose Claude Code process is gone: its
/// kept token names a process start (`startedAt`) that no live registry entry under that pid has
/// now. A chat with no such record is never taken as gone.
fn registered_chat_gone(
    registered: bool,
    kept: Option<&crate::claude_peers::ChildToken>,
    started_now: Option<u64>,
) -> bool {
    registered && kept.is_some_and(|k| k.started.is_some() && k.started != started_now)
}

/// Whether a chat (`registered` or not) renews to a process launched for `launched_for`, the
/// conversation `session_id` names: only a registered chat, and only for a launch that named its
/// own conversation. A launch that names none (a fresh `claude`, `--continue`) proves nothing.
fn renewable(registered: bool, launched_for: Option<&str>, session_id: &str) -> bool {
    registered && launched_for == Some(session_id)
}

/// Why a code goes to a session: `acpmux register NAME` asked, or `acpmux send` from the chat's
/// own shell, which has no reply address until it registers. Nothing else sends one: a code
/// arrives as a prompt in the chat, so it goes only when the chat did something that needs it
/// (Lawrence, 2026-11-28). `host` is this machine's name, `by` the process that sent
/// ([`Caller::named`]).
enum Why {
    Asked { host: String, by: String },
    Send { host: String, by: String },
}

impl Why {
    fn by(&self) -> &str {
        match self {
            Why::Asked { by, .. } | Why::Send { by, .. } => by,
        }
    }
}

/// The message that carries `code`.
fn code_text(name: &str, code: &str, why: &Why) -> String {
    match why {
        Why::Asked { host, by } => format!(
            "acpmux register: {by} asked to give this session the name {name}, so other sessions \
             can message it at {host}/{name}. To agree, run this one command in your shell: \
             acpmux register {name} --code {code}\n(If neither you nor the person asked to register \
             this session, ignore it. The code is good for ten minutes.)"
        ),
        Why::Send { host, by } => format!(
            "acpmux register: an `acpmux send` from this chat's shell, {by}, went out from a chat \
             acpmux cannot reach, so its receiver cannot answer you. Register this session as \
             {name} by running this in your shell: acpmux register {name} --code {code}\nThen \
             replies reach {host}/{name}, and every send from this chat names that address: send \
             again what still needs an answer. acpmux sends this chat no other code on its own. \
             (If this session ran no such send, ignore it. The code is good for ten minutes.)"
        ),
    }
}

/// What a chat registered in one step is told ([`one_step`]): its address, who asked (`by`,
/// [`Caller::named`]), how others reach it, and what keeps the name across a restart.
fn registered_text(host: &str, name: &str, by: &str) -> String {
    format!(
        "acpmux register: this session is now {host}/{name}, registered by {by}. Other sessions \
         reach it with `acpmux send {host}/{name} MESSAGE`, and its own `acpmux send` goes out \
         under that name. The name lasts until this Claude Code process exits: `acpmux register \
         --install-hook`, run once by the person in a terminal, keeps it across restarts. \
         Nothing to run now, and no reply is needed."
    )
}

/// A code `send_code` delivered, waiting for its session to echo it.
struct Pending {
    code: String,
    started: u64,
    socket: PathBuf,
    token: String,
    name: String,
    at: std::time::Instant,
}

/// How long a delivered code waits for its echo.
const CODE_TTL: std::time::Duration = std::time::Duration::from_secs(600);

/// The codes waiting, by the Claude Code process they went to.
static PENDING: std::sync::LazyLock<std::sync::Mutex<std::collections::HashMap<u32, Pending>>> =
    std::sync::LazyLock::new(Default::default);

/// The proof a registry entry's process gives before anything it says is taken: Claude Code by
/// its signature, the listener on `inbox` (this user's), the only live claimant of its
/// conversation, and, when the kernel's record of its launch names a conversation, that one. Its
/// proven `startedAt`, and the conversation its launch named. A renewal with no inbox
/// observation can retry immediately. An observed mismatch is always refused.
async fn prove_claude(
    claimed: &crate::claude_peers::Peer,
    claude_home: &std::path::Path,
    inbox: &std::path::Path,
    renew: bool,
) -> Result<Option<(u64, Option<String>)>, RpcError> {
    match crate::claude_peers::inbox_proof(inbox, claimed.pid).await {
        Ok(true) => {}
        Err(_) if renew => return Ok(None),
        _ => {
            return Err(unproven(format!(
                "the inbox {} is not process {}'s",
                inbox.display(),
                claimed.pid
            )));
        }
    }
    let (peer, home) = (claimed.clone(), claude_home.to_path_buf());
    tokio::task::spawn_blocking(move || {
        if !crate::claude_peers::is_claude_code(peer.pid) {
            return Err(format!("process {} is not signed as Claude Code", peer.pid));
        }
        if !crate::claude_peers::sole_claimant(&peer, &crate::claude_peers::live(&home)) {
            return Err(format!("another live process also claims session {}", peer.session_id));
        }
        let launched_for = crate::claude_peers::launch_args(peer.pid)
            .and_then(|a| crate::claude_peers::resumed_session(&a));
        if launched_for.as_ref().is_some_and(|id| *id != peer.session_id) {
            return Err(format!(
                "process {} was started for another conversation than its registry entry names",
                peer.pid
            ));
        }
        let started = crate::claude_peers::started_at(&home, peer.pid)
            .ok_or_else(|| format!("process {} has no live registry entry", peer.pid))?;
        Ok(Some((started, launched_for)))
    })
    .await
    .map_err(|e| RpcError::internal(e.to_string()))?
    .map_err(unproven)
}

/// The first step: a one-time code into the session's own inbox, opened with its token. Only a
/// genuine Claude Code session accepts that line; the echo must come from that same process tree.
async fn send_code(
    claimed: &crate::claude_peers::Peer,
    claude_home: &std::path::Path,
    token: &str,
    name: &str,
    started: u64,
    why: Why,
) -> Result<Value, RpcError> {
    let mut bytes = [0u8; 16];
    getrandom::fill(&mut bytes).map_err(|e| RpcError::internal(format!("no randomness: {e}")))?;
    let code = cmux_local_auth::frontend_proof::hex(&bytes);
    let text = code_text(name, &code, &why);
    let socket = claimed.socket.clone().unwrap_or_default();
    let pending = Pending {
        code: code.clone(),
        started,
        socket,
        token: token.to_owned(),
        name: name.to_owned(),
        at: std::time::Instant::now(),
    };
    {
        let mut codes = PENDING.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        // A code past its time is kept as the record that it went (`register_auto.rs`
        // `offered_name`), for a day.
        codes.retain(|_, p| p.at.elapsed() < auto::OFFER_TTL);
        codes.insert(claimed.pid, pending);
    }
    let uuid = uuid::Uuid::now_v7().to_string();
    let from = crate::claude_peers::from_address("register");
    crate::claude_peers::deliver(claude_home, claimed, text.as_str(), &uuid, &from, Some(token))
        .await
        .map_err(|e| unproven(format!("could not deliver the code: {e}")))?;
    Ok(json!({"pending": true, "name": name, "pid": claimed.pid}))
}

/// The second step: the code `send_code` delivered to this process, echoed within its time, for
/// the same name, inbox, token and process start. Used once, matched or not.
fn take_code(
    pid: u32,
    code: &str,
    started: u64,
    socket: &std::path::Path,
    token: &str,
    name: &str,
) -> Result<(), RpcError> {
    let pending = PENDING.lock().unwrap_or_else(std::sync::PoisonError::into_inner).remove(&pid);
    let ok = pending.is_some_and(|p| {
        p.code == code
            && p.started == started
            && p.socket == socket
            && p.token == token
            && p.name == name
            && p.at.elapsed() < CODE_TTL
    });
    if ok {
        Ok(())
    } else {
        Err(unproven(
            "that is not the code acpmux sent this session; run `acpmux register NAME` again"
                .to_owned(),
        ))
    }
}

/// The session the caller's process tree holds could not be proven to run the conversation its
/// registry entry names.
fn unproven(why: String) -> RpcError {
    RpcError::invalid_params(format!(
        "register.unproven: {why}; run `acpmux register NAME` from the Claude Code session's own Bash tool"
    ))
    .with_data(json!({"reason": "register.unproven"}))
}

fn not_found() -> RpcError {
    RpcError::invalid_params(
        "no Claude Code session runs this shell: run `acpmux register NAME` from a command the session itself runs (its Bash tool or a hook)",
    )
    .with_data(json!({"reason": "register.no_session"}))
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "register_name_tests.rs"]
mod name_tests;

#[cfg(all(test, acpmux_tests_hub))]
#[path = "register_tests.rs"]
mod tests;
