//! `_acpmux/release_to_watch {sessionId}`: a chat hands its conversation to a terminal (Claude
//! Code, Codex, Antigravity: every family with a resume command, [`resume_argv`]), the inverse of
//! `_acpmux/watch_take_over` (`watch.rs`). Toggle Terminal and Chat
//! sends it from the terminal it opens (`acpmux resume-here`, `cli/resume_here.rs`), so the
//! person sees the terminal at once, even mid-turn (Leo, 2026-11-12: terminal and GUI are two
//! live views of one session, instant both ways, mid-turn).
//!
//! - The turn is never cut off: the release waits until the chat is idle as a conditional stop
//!   reads it (`stop_if_idle.rs` `busy_with`: the turn, queued prompts, a pending permission or
//!   question, a tool call, background work), under the same leases. A prompt already queued
//!   runs first, here. A new prompt sent meanwhile is refused with `watch.releasing`, so it is
//!   never lost: the person sends it in the terminal.
//! - Work the agent runs in the background (a process it started, a subagent) ends with the
//!   harness, so the release waits for it too, unless the caller passes the person's word that
//!   it may end (`stopsBackground`: the app asks first, `acpmux resume-here --stop-background`).
//! - Then, with no turn able to start in between (`turn_lock` held through it), the harness
//!   stops as the idle pass stops it (`detach_child`: the record and the agent session id stay)
//!   and the SAME chat becomes a watch of its own transcript from the transcript's current end.
//!   So nothing the chat already shows is read again, and what the terminal appends shows once.
//!   The open chat keeps its history and scroll: no new tab, no reload.
//! - The chat stays writable (Leo, 2026-11-14, on the chat writable in both directions: "this
//!   is obviously what we need"). `resume-here` names its own process (`terminalPid`, checked
//!   against the kernel's peer pid), which becomes the harness; the watch records it
//!   (`Watching::terminal`) and tags the chat `via: terminal`, and the chat's prompts go into
//!   that harness (`bridge.rs`) while it runs.
//! - The answer is the chat's summary (with `watching`) and `resume {argv, cwd, env}`: the
//!   harness's own resume command (`claude --resume ID`, `codex resume ID`), the folder it runs
//!   in, and the store variable the chat's profile sets (`CLAUDE_CONFIG_DIR`, `CODEX_HOME`).
//! - A chat that already watches its conversation answers at once, unless another app still runs
//!   it (`adopt.live`, as Take Over reads it): two terminals never both resume it. A second
//!   release while one waits is refused (`watch.release_pending`).
//!
//! Codex: a stopped codex-acp lets go of the thread's writer lock (`adoption.rs` `check_resumed`
//! names it), so `codex resume` in the terminal is its only writer.
//!
//! A family whose transcript acpmux does not read (Antigravity: `adopt::reads_transcript`) hands
//! over the same way, but its chat cannot follow the terminal: it keeps what it shows, takes no
//! prompt (two processes must never both run the conversation), and no prompt of it goes into
//! the terminal. The terminal's process is recorded as the conversation's owner instead
//! (`Watching::owner`, `terminal_owner.rs`): once it exits, or Switch to Chat ends it, the chat
//! loads the conversation again, and the turns the terminal ran show then (`load_history.rs`
//! `show_loaded`).

use super::*;
use crate::store::Watching;

/// Listed in `initialize`'s `_meta.acpmux.features`: this daemon takes `_acpmux/release_to_watch`.
pub(crate) const FEATURE: &str = "releaseToWatch";
/// A prompt sent while the chat waits to hand its conversation to a terminal.
pub(crate) const RELEASING: &str = "watch.releasing";
/// A second release of a chat whose first one still waits.
pub(crate) const PENDING: &str = "watch.release_pending";
/// The terminal that waited for the chat is gone (its `acpmux resume-here` was interrupted, or
/// its tab closed) before the chat was idle: nothing is handed over.
pub(crate) const REQUESTER_GONE: &str = "watch.requester_gone";
/// What keeps a chat from ever being handed off: refused at once, never waited on.
const NEVER: &[&str] = &["unstored", "unadopted_host", "moving"];
/// How often a release that waits on work no record reports (a background process) looks again.
const RECHECK: std::time::Duration = std::time::Duration::from_secs(1);

/// The saved `terminalChatWritable` (`chat-settings.json`), off when there is none.
pub(super) fn saved_setting() -> bool {
    crate::chats::ChatSettings::load(&crate::config::home().join("chat-settings.json"))
        .terminal_chat_writable
}

/// What a prompt gets while the chat waits to hand its conversation to a terminal.
pub(super) fn releasing_error() -> RpcError {
    RpcError::new(
        -32000,
        "watch.releasing: this chat is moving to a terminal, which runs it once the current turn \
         ends; send this there",
    )
    .with_data(json!({"reason": RELEASING}))
}

/// Who takes the conversation, and on what terms.
#[derive(Clone, Copy)]
struct Hand {
    /// The terminal process the chat's prompts go into (`Watching::terminal`).
    terminal: Option<u32>,
    /// The terminal process that owns a conversation the chat cannot follow (`Watching::owner`).
    owner: Option<u32>,
    /// Background work does not hold the release.
    stops_background: bool,
}

/// One look at the chat.
enum Look {
    /// Handed off: the answer.
    Released(Value),
    /// The turn lock is held: wake on its release.
    Locked,
    /// Busy with this: wake on its next record.
    Busy(&'static str),
}

/// Clears `Session::releasing` however the release ends (answered, refused, or its request
/// dropped), so the chat takes prompts again unless it was handed off.
struct Releasing<'a>(&'a Session);

impl Drop for Releasing<'_> {
    fn drop(&mut self) {
        self.0.releasing.store(false, Ordering::SeqCst);
    }
}

impl Hub {
    /// `_acpmux/release_to_watch`: waits until `session` is idle, then stops its harness and makes
    /// it watch its own transcript (module docs).
    /// `terminal`: the process of the terminal that takes the conversation (`acpmux resume-here`,
    /// which becomes the harness), proven the caller's own. For a family the chat follows, the
    /// chat's prompts go into that harness while it runs (`bridge.rs`), instead of the chat
    /// turning View Only. For a family it cannot follow, that process is the conversation's
    /// owner (`terminal_owner.rs`).
    /// `stops_background`: work the agent runs in the background (a process it started, a
    /// subagent) does not hold the release. That work ends with the harness, so only a caller
    /// with the person's word passes it; without it the release waits for that work.
    pub async fn release_to_watch(
        self: &Arc<Self>,
        session: &Arc<Session>,
        terminal: Option<u32>,
        stops_background: bool,
    ) -> Result<Value, RpcError> {
        let (family, id) = self.releasable(session).await?;
        let follows = crate::adopt::reads_transcript(&family);
        let requester = terminal;
        // A chat that cannot follow its terminal's transcript sends it no prompt: it could show
        // no answer. The terminal owns the conversation until it exits.
        let owner = terminal.filter(|_| !follows);
        // Write to a chat a terminal runs is off: the chat is a View Only watch, as before.
        let terminal = terminal.filter(|_| self.terminal_chat_writable() && follows);
        let watches = session.read_meta(|m| m.watching.clone()).is_some();
        // A chat that only shows a conversation hands over nothing another app still runs. And
        // only one process runs a conversation acpmux cannot follow: while a terminal outside
        // acpmux still runs it (resumed there by hand), the chat's agent is not stopped for a
        // second one.
        if (watches || !follows)
            && let Some(live) = self.live_holder(session, &family, &id).await?
        {
            return Err(RpcError::invalid_params(live.refusal(&family, &id))
                .with_data(json!({"reason": "adopt.live", "details": live.details(&family)})));
        }
        if watches {
            if let Some(pid) = terminal {
                let (_, root) = self.harness_transcript(session, &family, &id).await?;
                // Under the watch's turn gate: a watched batch writes its state back whole.
                let _turn = session.turn_lock.lock().await;
                if let Some(w) =
                    session.meta.lock().unwrap_or_else(|e| e.into_inner()).watching.as_mut()
                {
                    w.terminal = Some(driver(pid, root));
                    // A new terminal: what the last one had queued is not its own.
                    w.queued.clear();
                }
                self.save_meta(session);
                self.mark_terminal_driven(session, &family);
                drop(_turn);
                self.follow_terminal(session);
            }
            if let Some(pid) = owner {
                let (_, root) = self.harness_transcript(session, &family, &id).await?;
                self.bind_owner(session, driver(pid, root)).await;
            }
            return Ok(self.released(session, &family, &id).await);
        }
        if session.releasing.swap(true, Ordering::SeqCst) {
            return Err(RpcError::new(
                -32000,
                "watch.release_pending: another terminal is already taking this chat",
            )
            .with_data(json!({"reason": PENDING})));
        }
        let _releasing = Releasing(session);
        let mut closed = session.closed.subscribe();
        loop {
            // Subscribed before the look, so a record that comes between them still wakes it.
            let mut events = self.subscribe_control();
            // The terminal can go while it waits (the person interrupted it, or closed its tab).
            // The chat's agent is not stopped for a process that is gone: the chat would be
            // held by nothing, and load its conversation again for no reason.
            if requester.is_some_and(|pid| !crate::adopt_live::pid_exists(pid)) {
                return Err(RpcError::invalid_params(
                    "the terminal that waited for this chat is gone; the chat keeps its conversation",
                )
                .with_data(json!({"reason": REQUESTER_GONE})));
            }
            let hand = Hand { terminal, owner, stops_background };
            let look = self.try_release(session, &family, &id, hand).await?;
            let wait_lock = match look {
                Look::Released(answer) => return Ok(answer),
                Look::Locked => true,
                Look::Busy(what) if NEVER.contains(&what) => {
                    return Err(super::stop_if_idle::refusal(
                        session,
                        super::stop_if_idle::BUSY,
                        Some(what),
                        Self::revision(session),
                    ));
                }
                Look::Busy(_) => false,
            };
            let own = session.id.clone();
            let record = async move {
                loop {
                    match events.recv().await {
                        Ok(ev) if ev.session_id != own => continue,
                        // Any record of its own, or records missed: look again.
                        Ok(_) | Err(tokio::sync::broadcast::error::RecvError::Lagged(_)) => {
                            return;
                        }
                        Err(tokio::sync::broadcast::error::RecvError::Closed) => {
                            std::future::pending::<()>().await;
                        }
                    }
                }
            };
            tokio::select! {
                () = record => {}
                // A turn may end its records before it lets go of the lock.
                _ = session.turn_lock.lock(), if wait_lock => {}
                _ = closed.changed() => {}
                () = tokio::time::sleep(RECHECK) => {}
            }
            if session.purged.load(Ordering::SeqCst) {
                return Err(RpcError::invalid_params("the chat was deleted"));
            }
        }
    }

    /// The chat's store family (one with a resume command) and its conversation id, or why it
    /// cannot be handed to a terminal.
    async fn releasable(&self, session: &Session) -> Result<(String, String), RpcError> {
        let meta = session.meta();
        let stores = super::adoption::store_families(&*self.config.read().await);
        let family = super::adoption::session_store(&stores, &meta).unwrap_or_default();
        if resume_argv(&family, "").is_none() {
            return Err(RpcError::invalid_params(format!(
                "only Claude Code, Codex and Antigravity chats resume in a terminal, not {}",
                if family.is_empty() { meta.harness.as_str() } else { family.as_str() }
            )));
        }
        let Some(id) = meta.agent_session_id.filter(|id| crate::adopt::is_bare_id(id)) else {
            return Err(RpcError::invalid_params(
                "this chat has no conversation to resume yet: send it a prompt first",
            ));
        };
        if session.moving().is_some() {
            return Err(RpcError::invalid_params(
                "this chat is moving to another machine: resume it in a terminal there",
            ));
        }
        Ok((family, id))
    }

    /// One try: when the chat is idle, the hand-off, under the leases a turn, a start and a
    /// conditional stop take (`stop_if_idle.rs`); else what it is busy with.
    async fn try_release(
        self: &Arc<Self>,
        session: &Arc<Session>,
        family: &str,
        id: &str,
        hand: Hand,
    ) -> Result<Look, RpcError> {
        let Hand { terminal, owner, stops_background } = hand;
        let Ok(_turn) = session.turn_lock.try_lock() else { return Ok(Look::Locked) };
        let Ok(using) = session.harness_use.try_write() else { return Ok(Look::Busy("starting")) };
        let Ok(_spawning) = session.spawn_lock.try_lock() else {
            return Ok(Look::Busy("starting"));
        };
        let has_child = session.child.lock().await.is_some();
        if has_child {
            Self::drain_inbound(session).await;
        }
        let busy = if stops_background {
            self.busy_beyond_background(session)
        } else {
            self.busy_with(session)
        };
        if let Some(what) = busy {
            return Ok(Look::Busy(what));
        }
        if !has_child
            && session.status() != SessionStatus::Closed
            && Self::read_live_host_sessions().is_none_or(|live| live.contains(&session.id))
        {
            return Ok(Look::Busy("unadopted_host"));
        }
        // The transcript the watch follows; none yet refuses with nothing stopped.
        let (file, root) = self.harness_transcript(session, family, id).await?;
        // Ended as the idle pass ends it: the record and the conversation id stay. Idle first:
        // the hand-off stops this agent on purpose, so its exit is logged `stopped`, never
        // `exited` ("agent exited unexpectedly" in the terminal that takes the conversation).
        if has_child {
            self.set_status(session, NotWaiting::Idle);
            self.detach_child(session).await;
        }
        drop(using);
        if session.status() == SessionStatus::Closed {
            let stops = session.stops.load(Ordering::SeqCst);
            self.reopen(session, stops);
        }
        // Read after the harness ended, so its last lines count as shown. A store that is no
        // transcript (Antigravity's database) is never read: the watch follows nothing.
        let codex = family == "codex";
        let start = file.clone();
        let (offset, codex_items) = if crate::adopt::reads_transcript(family) {
            tokio::task::spawn_blocking(move || transcript_end(&start, codex))
                .await
                .map_err(|e| RpcError::internal(e.to_string()))?
        } else {
            (0, false)
        };
        let driven = terminal.is_some();
        let watching = Watching {
            family: family.to_owned(),
            file,
            offset,
            codex_items,
            open: None,
            terminal: terminal.map(|pid| driver(pid, root.clone())),
            owner: owner.map(|pid| driver(pid, root)),
            queued: Vec::new(),
            unshown: std::collections::VecDeque::new(),
        };
        session.meta.lock().unwrap_or_else(|e| e.into_inner()).watching = Some(watching);
        self.save_meta(session);
        if driven {
            self.mark_terminal_driven(session, family);
        }
        if !crate::adopt::reads_transcript(family) {
            self.mark_held(session);
        }
        // Watchers hear it as `_acpmux/session_changed`, with the summary that has `watching`.
        self.append(
            session,
            "mux",
            "watch_started",
            json!({"family": family, "released": true, "offset": offset}),
        );
        self.start_watch(session);
        Ok(Look::Released(self.released(session, family, id).await))
    }

    /// Tags `session` as a chat whose prompts go into the terminal that runs its conversation: a
    /// client keeps its composer on and shows no View Only banner (webviews `bridgedWatch`). The
    /// tags only say so; what lets a prompt through is the daemon's own `Watching::terminal`.
    /// Follows the terminal `session`'s watch is bound to: once its process exits, the chat is a
    /// watch as any other again (`terminal_ended`), Take Over and Continue in New Chat back. One
    /// thread per terminal-driven chat, blocked on the kernel's exit event (pidfd, kqueue), no
    /// timer; none where the kernel has no such event (that terminal is then found gone when the
    /// chat next sends, `bridge.rs`).
    pub(super) fn follow_terminal(self: &Arc<Self>, session: &Arc<Session>) {
        let Some(driver) = session.read_meta(|m| m.watching.clone()).and_then(|w| w.terminal)
        else {
            return;
        };
        let Ok(runtime) = tokio::runtime::Handle::try_current() else { return };
        // A binding a restarted daemon found while the setting is off: let go of it, never follow.
        if !self.terminal_chat_writable() {
            let (hub, session) = (self.clone(), session.clone());
            runtime.spawn(async move { hub.terminal_ended(&session, &driver).await });
            return;
        }
        let (hub, session) = (self.clone(), session.clone());
        let pid = driver.pid;
        let spawned =
            std::thread::Builder::new().name("acpmux-terminal-exit".into()).spawn(move || {
                // A later process under the same pid is not the terminal: its start time says so.
                let ours = || crate::adopt_live::pid_start_ms(pid) == driver.started;
                match crate::owner_exit::wait_process_exit(pid, ours) {
                    Ok(()) => {
                        runtime.spawn(async move { hub.terminal_ended(&session, &driver).await });
                    }
                    Err(error) => {
                        tracing::debug!(pid, %error, "the terminal's exit is not followed")
                    }
                }
            });
        if let Err(error) = spawned {
            tracing::warn!(pid, %error, "cannot follow the terminal's exit");
        }
    }

    /// The terminal `gone` a chat's watch was bound to ended: the binding, what it had queued and
    /// its tags go, so the chat is a watch as any other (read-only, Take Over). Only that very
    /// binding (pid and start time) goes: a later terminal's stays. Under the watch's turn gate,
    /// since a watched batch writes its state back whole.
    pub(super) async fn terminal_ended(
        &self,
        session: &Session,
        gone: &crate::store::TerminalDriver,
    ) {
        let _turn = session.turn_lock.lock().await;
        let cleared = {
            let mut m = session.meta.lock().unwrap_or_else(|e| e.into_inner());
            match m.watching.as_mut() {
                Some(w) if w.terminal.as_ref() == Some(gone) => {
                    w.queued.clear();
                    w.terminal = None;
                    true
                }
                _ => false,
            }
        };
        if cleared {
            self.save_meta(session);
            self.unmark_terminal_driven(session);
        }
    }

    /// Whether a chat handed to a cmux terminal stays writable (`agents.chats.terminalChatWritable`).
    pub(crate) fn terminal_chat_writable(&self) -> bool {
        self.terminal_chat_writable.load(Ordering::SeqCst)
    }

    /// The app's `agents.chats.terminalChatWritable`. Turned off (at any time, mid-turn too),
    /// every chat a terminal drives is a View Only watch again at once: its binding and its
    /// `bridge`/`via` tags go, so the pane draws View Only and a send is refused as
    /// `watch.read_only`. Nothing is cut: the terminal's turn runs on and the watch keeps
    /// showing it, and a prompt already delivered into the terminal's harness (its inbox or
    /// queue: the harness holds it, not acpmux) runs and shows there as sent. What the watch
    /// showed of the terminal's own queue stays, so none of it shows twice.
    pub async fn set_terminal_chat_writable(self: &Arc<Self>, on: bool) {
        self.terminal_chat_writable.store(on, Ordering::SeqCst);
        if on {
            return;
        }
        for session in self.sessions() {
            let bound = session.read_meta(|m| m.watching.clone()).and_then(|w| w.terminal);
            if let Some(driver) = bound {
                self.unbind_terminal(&session, &driver).await;
            }
        }
    }

    /// Lets go of the binding `driver` (only that very one) and its tags, keeping the watch.
    async fn unbind_terminal(
        self: &Arc<Self>,
        session: &Arc<Session>,
        driver: &crate::store::TerminalDriver,
    ) {
        let _turn = session.turn_lock.lock().await;
        let ours = session.read_meta(|m| m.watching.clone()).and_then(|w| w.terminal).as_ref()
            == Some(driver);
        if ours {
            // What acpmux itself still held to type into the terminal goes first, with why: once
            // off, nothing is written into that terminal. Before the binding clears, or the
            // typing loop, woken in between, fails it as "the terminal stopped running this chat".
            self.drop_typed(session);
        }
        let cleared = {
            let mut m = session.meta.lock().unwrap_or_else(|e| e.into_inner());
            match m.watching.as_mut() {
                Some(w) if w.terminal.as_ref() == Some(driver) => {
                    w.terminal = None;
                    true
                }
                _ => false,
            }
        };
        if cleared {
            self.save_meta(session);
            self.unmark_terminal_driven(session);
        }
    }

    /// Takes off what `mark_terminal_driven` put on, once no terminal drives the chat.
    pub(super) fn unmark_terminal_driven(&self, session: &Session) {
        let driven = session
            .read_meta(|m| m.tags.clone())
            .get(TERMINAL_TAG)
            .is_some_and(|t| t.value == TERMINAL_TAG_VALUE);
        if driven {
            self.set_tags(session, None, &["bridge".to_owned(), TERMINAL_TAG.to_owned()], None);
        }
    }

    fn mark_terminal_driven(&self, session: &Session, family: &str) {
        let mut tags = serde_json::Map::new();
        tags.insert("bridge".into(), json!(family));
        tags.insert(TERMINAL_TAG.into(), json!(TERMINAL_TAG_VALUE));
        self.set_tags(session, Some(&tags), &[], None);
    }

    /// The answer of a release: the summary and the harness's resume command.
    async fn released(&self, session: &Session, family: &str, id: &str) -> Value {
        let meta = session.meta();
        let (_, profile_env) = self.harness_env(&meta).await;
        // The variable that names the family's store, where it has one.
        let var = match family {
            "codex" => Some("CODEX_HOME"),
            "claude" => Some("CLAUDE_CONFIG_DIR"),
            _ => None,
        };
        let mut env = serde_json::Map::new();
        if let Some(var) = var {
            if let Some(store) = meta.chat_store.as_ref() {
                env.insert(var.into(), json!(store));
            } else if let Some(home) = profile_env.get(var) {
                env.insert(var.into(), json!(home));
            }
        }
        // `releasable` let only a family with a resume command through.
        let mut argv = resume_argv(family, id).unwrap_or_default();
        let effort = super::model_options::resolve_config_id(&meta, "effort");
        let effort = super::model_options::current_option(&meta, &effort);
        argv.extend(resume_model_argv(
            family,
            super::model_options::current_model(&meta).as_deref(),
            effort.as_deref(),
        ));
        let mut resume = json!({"argv": argv, "cwd": meta.cwd, "env": env});
        if let Some(report) = resume_report(family, id, &meta.cwd)
            && let Some(fields) = resume.as_object_mut()
        {
            fields.insert("report".into(), report);
        }
        json!({"session": self.session_summary(session), "resume": resume})
    }

    /// The transcript of `family` conversation `id` and the store it is in, as Take Over and
    /// adopt find it: the chat's own store, else its profile's home.
    async fn harness_transcript(
        &self,
        session: &Session,
        family: &str,
        id: &str,
    ) -> Result<(std::path::PathBuf, std::path::PathBuf), RpcError> {
        let meta = session.meta();
        let (_, env) = self.harness_env(&meta).await;
        let homes = self.harness_homes().with_env(&[&env]);
        let others: Vec<_> = meta.chat_store.clone().into_iter().collect();
        let (fam, sid) = (family.to_owned(), id.to_owned());
        let found = tokio::task::spawn_blocking(move || {
            crate::adopt::find_any(&fam, &sid, &homes, &others)
                .map(|(found, store)| (found.file, store.unwrap_or_else(|| homes.of(&fam))))
        })
        .await
        .map_err(|e| RpcError::internal(e.to_string()))?;
        found.map_err(|_| {
            RpcError::invalid_params(format!(
                "this chat's {family} conversation {id} is not in its store yet: send it a \
                 prompt first"
            ))
        })
    }

    /// The process that still runs `family` conversation `id`, as Take Over reads it.
    async fn live_holder(
        &self,
        session: &Session,
        family: &str,
        id: &str,
    ) -> Result<Option<crate::adopt_live::LiveUse>, RpcError> {
        let (_, root) = match self.harness_transcript(session, family, id).await {
            Ok(found) => found,
            Err(_) => return Ok(None),
        };
        let (fam, sid) = (family.to_owned(), id.to_owned());
        tokio::task::spawn_blocking(move || crate::adopt_live::live_use(&fam, &sid, &root))
            .await
            .map_err(|e| RpcError::internal(e.to_string()))
    }
}

/// The tag a terminal-driven chat carries (`mark_terminal_driven`), and its value.
pub(crate) const TERMINAL_TAG: &str = "via";
pub(crate) const TERMINAL_TAG_VALUE: &str = "terminal";

/// The binding of terminal process `pid` (its start time read now) whose conversation is in `store`.
/// The cmux terminal it runs in comes from the environment the kernel recorded for its exec
/// (`hub/terminal_input.rs` `of_process`), never from what a caller sends.
fn driver(pid: u32, store: std::path::PathBuf) -> crate::store::TerminalDriver {
    let started = crate::adopt_live::pid_start_ms(pid);
    let input = super::terminal_input::of_process(pid);
    crate::store::TerminalDriver { pid, started, store, input }
}

/// The harness's own command that resumes `family` conversation `id` in a terminal (each
/// checked against the CLI's own help, as cmux-tui's `session_ledger.rs` lists them); None for a
/// family acpmux hands to no terminal.
pub(crate) fn resume_argv(family: &str, id: &str) -> Option<Vec<String>> {
    let command: &[&str] = match family {
        "claude" => &["claude", "--resume"],
        "codex" => &["codex", "resume"],
        "antigravity" => &["agy", "--conversation"],
        _ => return None,
    };
    Some(command.iter().map(|word| (*word).to_owned()).chain([id.to_owned()]).collect())
}

/// The words after a resume command that keep a chat's model and effort in its terminal. Codex
/// and Antigravity resume a conversation on their default model, not on the one the chat ran on,
/// so a chat on a small model would go on with a large one (found live, 2026-12-03). None for a
/// family whose resume keeps them itself (Claude Code reads them from the conversation), and none
/// for a value that is not one plain word (it is a command's argument).
pub(crate) fn resume_model_argv(
    family: &str,
    model: Option<&str>,
    effort: Option<&str>,
) -> Vec<String> {
    fn word(value: Option<&str>) -> Option<&str> {
        value.filter(|v| {
            !v.is_empty()
                && !v.starts_with('-')
                && v.chars().all(|c| c.is_ascii_alphanumeric() || "._:/-".contains(c))
        })
    }
    let effort = word(effort).filter(|e| *e != "default");
    let (model_flag, effort_words): (&str, Option<[String; 2]>) = match family {
        "codex" => ("-m", effort.map(|e| ["-c".to_owned(), format!("model_reasoning_effort={e}")])),
        "antigravity" => ("--model", effort.map(|e| ["--effort".to_owned(), e.to_owned()])),
        _ => return Vec::new(),
    };
    let model = word(model).map(|m| [model_flag.to_owned(), m.to_owned()]);
    model.into_iter().flatten().chain(effort_words.into_iter().flatten()).collect()
}

/// What tells the cmux terminal a resume runs in which `family` conversation it runs, for a
/// harness whose own start hook names none on a resume (Antigravity fires no hook until its
/// first turn): `{agent, payload}`, the hook agent and the payload its `session-start` takes
/// (cmux-tui `classic_hooks.rs`, `agent_hooks.rs`). Without it that terminal names no session,
/// and nothing can switch from it back to its chat. None for a family whose resume reports
/// itself.
pub(crate) fn resume_report(family: &str, id: &str, cwd: &std::path::Path) -> Option<Value> {
    match family {
        "antigravity" => {
            Some(json!({"agent": "antigravity", "payload": {"conversation_id": id, "cwd": cwd}}))
        }
        _ => None,
    }
}

/// `file`'s length, and for a Codex rollout whether it is a current one whose message items are
/// its turns (`adopt_replay.rs` `record_steps`), read from its newest part. A file that is gone
/// reads as empty.
fn transcript_end(file: &std::path::Path, codex: bool) -> (u64, bool) {
    use std::io::{Read, Seek, SeekFrom};
    let Ok(mut f) = std::fs::File::open(file) else { return (0, false) };
    let len = f.metadata().map(|m| m.len()).unwrap_or(0);
    if !codex {
        return (len, false);
    }
    const TAIL: u64 = 4 << 20;
    let mut tail = Vec::new();
    if f.seek(SeekFrom::Start(len.saturating_sub(TAIL))).is_err()
        || f.take(TAIL).read_to_end(&mut tail).is_err()
    {
        return (len, false);
    }
    let mut items = false;
    for line in tail.split(|b| *b == b'\n') {
        if let Ok(record) = serde_json::from_slice::<Value>(line) {
            crate::adopt_replay::record_steps("codex", &record, &mut items);
            if items {
                break;
            }
        }
    }
    (len, items)
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "release_to_watch_tests.rs"]
mod tests;
