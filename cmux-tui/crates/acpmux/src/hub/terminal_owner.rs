//! One process at a time runs a conversation whose store acpmux does not read (Antigravity's
//! database: `adopt::reads_transcript` is false). A chat and a terminal hand such a conversation
//! over, they never share it:
//! - Chat to terminal: `release_to_watch.rs` stops the chat's harness and records the terminal
//!   process as the conversation's owner (`Watching::owner`). The chat keeps what it shows and
//!   takes no prompt, and its `held: terminal` tag says so to a client.
//! - Terminal to chat: the owner ends, then the chat loads the conversation (`session/load`) and
//!   shows the turns the terminal ran (`load_history.rs` `show_loaded`). The owner ends by itself
//!   (the person quits it: [`Hub::follow_owner`] takes the conversation back, nobody asks) or
//!   because the app asks: `endsTerminal` on an adopt and on `_acpmux/watch_take_over`, which is
//!   Switch to Chat on the terminal's tab ([`end_terminal_agent`]).
//!
//! A terminal agent is ended with the terminate signal, which the harness answers by saving and
//! exiting (Antigravity 1.5: exit code 0, the conversation file as it was). Only a process that
//! runs the family's own program is ever signalled, and never one acpmux started.

use super::*;
use crate::adopt_live::Proc;

/// The tag of a chat whose conversation a terminal holds: a client shows that, and Switch to Chat.
pub(crate) const HELD_TAG: &str = "held";
pub(crate) const HELD_TAG_VALUE: &str = "terminal";
/// `endsTerminal` names a process that does not run the conversation's harness.
pub(crate) const NOT_AGENT: &str = "terminal.not_agent";
/// The terminal's agent took the terminate signal and still runs.
pub(crate) const STILL_RUNS: &str = "terminal.still_runs";
/// The terminal's agent runs a process it started, and the person has not agreed to end it.
pub(crate) const WORKS_BELOW: &str = "terminal.works_below";
/// How long a terminal agent gets to save and exit after the terminate signal.
// timeout: SIGTERM grace for the agent to save and exit; past it the answer says it still runs
const EXIT_WAIT: std::time::Duration = std::time::Duration::from_secs(8);
/// How much later than the app saw it a process may have started and still be the one the app
/// saw (the clock granularity between the two reads).
const SEEN_SLACK_MS: u64 = 1_000;
/// How many leading words of a command line may name the program (`agy`, `node …/agy`, a path
/// with a space in it).
const PROGRAM_WORDS: usize = 4;
/// Programs that run a harness's script (a `#!/bin/sh` or `#!/usr/bin/env node` launcher shows as
/// `/bin/sh …/agy`): the first word after one, and its flags, names the program.
const RUNTIMES: [&str; 7] = ["sh", "bash", "zsh", "dash", "node", "bun", "deno"];

/// Whether command line `command` runs `program`: the command's own word names it, never one of
/// its arguments. `vim agy` and `brew upgrade codex` name the program and do not run it, and a
/// switch must never send them the terminate signal.
/// - The first word is the program (`agy`, `/Users/me/.local/bin/agy`).
/// - The first word is a runtime, and the first word after its flags is the program
///   (`node /opt/tools/agy`).
/// - The first word is the start of an absolute path with a space in it, and the program is the
///   end of that path (`/Applications/My Apps/bin/agy`): the first word is no file itself, the
///   later word holds a `/`, and no word between is a flag or another path.
fn runs(command: &str, program: &str) -> bool {
    let is =
        |word: &str| std::path::Path::new(word).file_name().is_some_and(|name| name == program);
    let mut words = command.split_whitespace().take(PROGRAM_WORDS);
    let Some(first) = words.next() else { return false };
    if is(first) {
        return true;
    }
    let name = std::path::Path::new(first).file_name().and_then(|name| name.to_str());
    if name.is_some_and(|name| RUNTIMES.contains(&name)) {
        return words.find(|word| !word.starts_with('-')).is_some_and(is);
    }
    first.starts_with('/')
        && !std::path::Path::new(first).is_file()
        && words
            .take_while(|word| !word.starts_with('-') && !word.starts_with('/'))
            .any(|word| word.contains('/') && is(word))
}

/// What to do about `pid`, which the app named as the terminal process that runs a `family`
/// conversation.
#[derive(Debug, PartialEq, Eq)]
pub(super) enum Target {
    /// No such process: the terminal's agent already ended.
    Gone,
    /// It runs the family's program outside acpmux: the one to end.
    Agent,
    /// Anything else: never signalled.
    Other(String),
}

/// Reads `pid` in process table `procs`: only the family's own program (`resume_argv`'s first
/// word), outside every acpmux process tree, is a terminal agent.
pub(super) fn target(family: &str, pid: u32, procs: &[Proc]) -> Target {
    let Some(process) = procs.iter().find(|p| p.pid == pid) else { return Target::Gone };
    let named: String = process.command.chars().take(120).collect();
    let Some(program) =
        super::release_to_watch::resume_argv(family, "").and_then(|argv| argv.into_iter().next())
    else {
        return Target::Other(named);
    };
    if !runs(&process.command, &program) || crate::adopt_live::acpmux_tree(procs).contains(&pid) {
        return Target::Other(named);
    }
    Target::Agent
}

/// A process the terminal agent `pid` started and still runs (its command line): work that ends,
/// or is left with no agent, when the agent ends. An idle Antigravity runs none.
///
/// A child in the agent's own session (`session_of`: the terminal's) is part of the agent: a
/// tool server it talks to over pipes, which it starts at its first turn, not as it starts
/// (Antigravity 1.5.23 started `cmux mcp serve` 21 s after itself). A command the agent runs for
/// the person is detached from that terminal, so it leads a session of its own (measured
/// 2026-12-03: Antigravity gives it a terminal, Claude Code 2.1 and Codex 0.173 none). Not the
/// process group: Codex gives each tool server its own group, in the terminal's session, so a
/// Codex agent with tool servers read as one that always runs work. One whose session cannot be
/// read counts as work: the person is asked rather than not.
pub(super) fn work_below(
    pid: u32,
    procs: &[Proc],
    session_of: impl Fn(u32) -> Option<u32>,
) -> Option<String> {
    let own = session_of(pid);
    procs
        .iter()
        // A process that already exited and waits to be reaped (`(name)`) is no work.
        .filter(|p| p.ppid == pid && !p.command.trim().is_empty() && !p.command.starts_with('('))
        .find(|p| match (own, session_of(p.pid)) {
            (Some(agent), Some(child)) => child != agent,
            _ => true,
        })
        .map(|p| p.command.chars().take(120).collect())
}

/// Whether a process that started at `started` took its pid after the app saw the agent at
/// `seen_ms`: then the agent is gone and this is another process.
fn took_the_pid(started: Option<u64>, seen_ms: u64) -> bool {
    started.is_some_and(|started| started > seen_ms.saturating_add(SEEN_SLACK_MS))
}

/// Ends the terminal agent `ends` names, of a `family` conversation, and answers once it exited.
/// A pid that names no process, or a process that started after the app saw the agent, is an
/// agent that already ended. Refused, with nothing signalled, for a process that is not the
/// family's program (`terminal.not_agent`), and for an agent that runs a process it started
/// unless the person agreed to end it (`terminal.works_below`, `stopsWork`); an error when it
/// does not exit in time (`terminal.still_runs`).
pub(super) async fn end_terminal_agent(
    family: &str,
    ends: crate::adopt::EndsTerminal,
) -> Result<(), RpcError> {
    let fam = family.to_owned();
    let crate::adopt::EndsTerminal { pid, seen_ms, stops_work } = ends;
    let (found, started, below) = tokio::task::spawn_blocking(move || {
        // The start time is read first: a process that takes this pid after the read is told
        // apart by it below, so the signal never goes to another process.
        let started = crate::adopt_live::pid_start_ms(pid);
        if took_the_pid(started, seen_ms) {
            return (Target::Gone, started, None);
        }
        let procs = crate::adopt_live::processes();
        let found = target(&fam, pid, &procs);
        let below = (found == Target::Agent && !stops_work)
            .then(|| work_below(pid, &procs, crate::adopt_live::process_session))
            .flatten();
        (found, started, below)
    })
    .await
    .map_err(|e| RpcError::internal(e.to_string()))?;
    match found {
        Target::Gone => return Ok(()),
        Target::Other(command) => {
            return Err(RpcError::invalid_params(format!(
                "process {pid} ({command}) does not run this {family} conversation; quit the \
                 agent in its terminal first"
            ))
            .with_data(json!({"reason": NOT_AGENT})));
        }
        Target::Agent => {}
    }
    if let Some(command) = below {
        return Err(RpcError::invalid_params(format!(
            "the terminal's agent (pid {pid}) still runs `{command}`; stop it there, or switch \
             again with stopsWork"
        ))
        .with_data(json!({"reason": WORKS_BELOW})));
    }
    let exited = tokio::task::spawn_blocking(move || {
        let ours = || crate::adopt_live::pid_start_ms(pid) == started;
        if !ours() {
            return Ok(());
        }
        terminate(pid)?;
        // Blocked on the kernel's exit event, no timer of its own.
        crate::owner_exit::wait_process_exit(pid, ours)
    });
    match tokio::time::timeout(EXIT_WAIT, exited).await {
        Ok(Ok(Ok(()))) => Ok(()),
        Ok(Ok(Err(error))) => Err(RpcError::internal(format!(
            "could not end the terminal's agent (pid {pid}): {error}"
        ))),
        Ok(Err(error)) => Err(RpcError::internal(error.to_string())),
        Err(_) => Err(RpcError::new(
            -32000,
            format!(
                "the terminal's agent (pid {pid}) did not stop; quit it in its terminal, then \
                 switch again"
            ),
        )
        .with_data(json!({"reason": STILL_RUNS}))),
    }
}

/// Sends `pid` the terminate signal. A process that is already gone is no error.
#[cfg(unix)]
fn terminate(pid: u32) -> std::io::Result<()> {
    let pid = libc::pid_t::try_from(pid)
        .ok()
        .filter(|pid| *pid > 1)
        .ok_or_else(|| std::io::Error::other("not a process id"))?;
    // SAFETY: kill only sends a signal to the process `pid` names; it has no memory effect here.
    if unsafe { libc::kill(pid, libc::SIGTERM) } == 0 {
        return Ok(());
    }
    let error = std::io::Error::last_os_error();
    if error.raw_os_error() == Some(libc::ESRCH) { Ok(()) } else { Err(error) }
}

#[cfg(not(unix))]
fn terminate(_pid: u32) -> std::io::Result<()> {
    Err(std::io::Error::other("a terminal's agent is not ended on this system"))
}

impl Hub {
    /// Whether `session` waits on a terminal that holds its conversation: a watch of a family
    /// whose transcript acpmux does not read.
    pub(super) fn held_by_terminal(session: &Session) -> bool {
        session.read_meta(|m| {
            m.watching.as_ref().is_some_and(|w| !crate::adopt::reads_transcript(&w.family))
        })
    }

    /// The terminal process recorded as the owner of `session`'s conversation, as a process to
    /// end: seen when it started, so a later process under its pid is never the one. None when no
    /// owner is recorded, or its start time was not read.
    pub(crate) fn recorded_owner(session: &Session) -> Option<crate::adopt::EndsTerminal> {
        let owner = session.read_meta(|m| m.watching.clone())?.owner?;
        Some(crate::adopt::EndsTerminal {
            pid: owner.pid,
            seen_ms: owner.started?,
            stops_work: false,
        })
    }

    /// A terminal that ran `session`'s conversation beside the chat (the person resumed it
    /// there by hand) ended: the chat's next load shows what the terminal ran
    /// (`load_history.rs`). A chat whose own agent is up and idle starts it again now, so that
    /// agent holds those turns too before the person sends anything. A chat at work keeps its
    /// agent: nothing of a turn is cut.
    pub(super) async fn reload_after_terminal(self: &Arc<Self>, session: &Arc<Session>) {
        session.terminal_ran.store(true, Ordering::SeqCst);
        // Held through the load: a prompt sent meanwhile is admitted after the terminal's turns
        // are logged, so they show before it and are placed by the prompts before them
        // (`load_history.rs` `show_loaded`).
        let Ok(_turn) = session.turn_lock.try_lock() else { return };
        {
            let Ok(using) = session.harness_use.try_write() else { return };
            let Ok(_spawning) = session.spawn_lock.try_lock() else { return };
            if session.child.lock().await.is_none() {
                return;
            }
            Self::drain_inbound(session).await;
            if self.busy_with(session).is_some() {
                return;
            }
            self.detach_child(session).await;
            drop(using);
        }
        if let Err(error) = self.child_for(session).await {
            tracing::debug!(session = %session.id, %error, "the chat's agent did not start again");
        }
    }

    /// Records terminal process `pid` as the owner of `session`'s conversation and follows it.
    /// Under the watch's turn gate, as every write of the watch's state.
    pub(super) async fn bind_owner(
        self: &Arc<Self>,
        session: &Arc<Session>,
        owner: crate::store::TerminalDriver,
    ) {
        {
            let _turn = session.turn_lock.lock().await;
            if let Some(w) =
                session.meta.lock().unwrap_or_else(|e| e.into_inner()).watching.as_mut()
            {
                w.owner = Some(owner);
            }
            self.save_meta(session);
        }
        self.follow_owner(session);
    }

    /// Tags `session` as a chat whose conversation a terminal holds.
    pub(super) fn mark_held(&self, session: &Session) {
        let mut tags = serde_json::Map::new();
        tags.insert(HELD_TAG.into(), json!(HELD_TAG_VALUE));
        self.set_tags(session, Some(&tags), &[], None);
    }

    /// Takes off what `mark_held` put on, once the chat runs its conversation again.
    pub(super) fn unmark_held(&self, session: &Session) {
        let held = session
            .read_meta(|m| m.tags.clone())
            .get(HELD_TAG)
            .is_some_and(|t| t.value == HELD_TAG_VALUE);
        if held {
            self.set_tags(session, None, &[HELD_TAG.to_owned()], None);
        }
    }

    /// Follows the owner of `session`'s conversation (`Watching::owner`): once that process
    /// exits, the chat takes the conversation back ([`Hub::owner_ended`]). One thread per such
    /// chat, blocked on the kernel's exit event, as `follow_terminal` follows a bridged
    /// terminal. An owner that exited while the daemon was down is found gone at once.
    pub(super) fn follow_owner(self: &Arc<Self>, session: &Arc<Session>) {
        let Some(owner) = session.read_meta(|m| m.watching.clone()).and_then(|w| w.owner) else {
            return;
        };
        let Ok(runtime) = tokio::runtime::Handle::try_current() else { return };
        let (hub, session) = (self.clone(), session.clone());
        let pid = owner.pid;
        let spawned =
            std::thread::Builder::new().name("acpmux-owner-exit".into()).spawn(move || {
                // A later process under the same pid is not the owner: its start time says so.
                let ours = || crate::adopt_live::pid_start_ms(pid) == owner.started;
                match crate::owner_exit::wait_process_exit(pid, ours) {
                    Ok(()) => {
                        runtime.spawn(async move { hub.owner_ended(&session, &owner).await });
                    }
                    Err(error) => {
                        tracing::debug!(pid, %error, "the conversation owner's exit is not followed")
                    }
                }
            });
        if let Err(error) = spawned {
            tracing::warn!(pid, %error, "cannot follow the conversation owner's exit");
        }
    }

    /// The terminal process `gone` that ran `session`'s conversation exited: the chat takes the
    /// conversation back, so it shows what the terminal ran and takes prompts again with no
    /// gesture. Only for that very owner: a later terminal's binding stays. A take over that is
    /// refused (another process names the conversation) leaves the chat as it was, with its
    /// Switch to Chat.
    pub(super) async fn owner_ended(
        self: &Arc<Self>,
        session: &Arc<Session>,
        gone: &crate::store::TerminalDriver,
    ) {
        let ours =
            session.read_meta(|m| m.watching.clone()).and_then(|w| w.owner).as_ref() == Some(gone);
        if !ours {
            return;
        }
        if let Err(error) = self.watch_take_over(session, crate::adopt::IfLive::Refuse, None).await
        {
            tracing::debug!(session = %session.id, %error, "the chat did not take its conversation back");
        }
    }
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "terminal_owner_tests.rs"]
mod tests;
