//! The GitHub minter: one thread beside the Cloud worker that answers
//! GitHub token asks (`github.rs`) and hand-off reports (`handoff.rs`), so
//! an API call (up to 20 s, plus a bearer refresh) never stalls the
//! worker's poll loop.
//!
//! The worker hands over each asking connection; the minter answers it
//! with one line and closes it. Asks are answered one at a time, in order;
//! any number may wait (each holds only its connection), and
//! [`MAX_QUEUE_WAIT`] keeps every reply within the CLI's timeout.
//! The minter has its own [`CloudClient`] (the same bound machine and
//! install key) from each bind on. Dropping the [`Minter`] (the worker
//! ending) stops it: asks still queued get `vm.agent_stopping`, and the
//! drop joins the thread, so it waits for the one mint in flight (bounded
//! by the API client's timeouts, as the worker's own requests are). The
//! stop flag is shared with the role, which sets it before it asks the
//! worker to stop: a token minted after that is never handed out, even
//! when the worker is stuck in a request and the role's deadline passes.
//!
//! Before each mint the minter checks the asker is still connected (a
//! client gone while queued costs no token) and that it has waited at
//! most [`MAX_QUEUE_WAIT`] (older asks get `busy`, so a reply always
//! comes within the CLI's timeout).

use std::io::{self, Read, Write};
use std::os::unix::net::UnixStream;
use std::sync::mpsc::{self, Receiver, Sender};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::thread::JoinHandle;
use std::time::{Duration, Instant};

use serde_json::Value;

use super::client::{CloudClient, Http};
use super::github::{self, TokenAsk};
use super::handoff::{self, HandoffReport};

/// An ask that waited longer than this is answered `busy`, not minted:
/// with one mint (at most three 20 s API calls, twice with a bearer
/// retry) after it, the reply comes within the CLI's 240 s.
pub const MAX_QUEUE_WAIT: Duration = Duration::from_secs(60);
/// A client that does not read its reply line within this is dropped.
const REPLY_WRITE_TIMEOUT: Duration = Duration::from_secs(2);

/// One connection's ask: a GitHub token or a hand-off report, each as
/// checked (`Err` names what was wrong with it).
pub enum Ask {
    Github(Result<TokenAsk, String>),
    Preview(Result<super::preview::PreviewAsk, String>),
    GithubRepos(Result<super::github_repos::ReposAsk, String>),
    /// Which GitHub account is connected (`github_status.rs`): no token.
    GithubStatus(Result<(), String>),
    /// The session host's relay Register ticket (`carrier_ticket.rs`).
    CarrierTicket(Result<(), String>),
    /// One apps route as this machine (`apps_call.rs`).
    /// Boxed, like the other large asks: the minter's queue moves `Ask`s by value.
    AppsCall(Box<Result<super::apps_call::AppsCall, String>>),
    /// The process on a port, for `cmux app publish --port` (`apps_call.rs`), read under the
    /// machine's `proc` directory.
    AppsListener(Result<u16, String>, std::path::PathBuf),
    /// Start, check or stop a published version as the app user (`apps_spawn.rs`).
    AppsRun(Box<(Result<super::apps_spawn::AppsRun, String>, super::apps_spawn::RunPaths)>),
    /// One MCP message to the platform's hosted MCP server as this machine (`mcp_call.rs`).
    McpCall(Box<Result<super::mcp_call::McpCall, String>>),
    /// `cmux machine request` as this machine (`machine_request.rs`).
    MachineRequest(Box<Result<super::machine_request::MachineAsk, String>>),
    /// `cmux machine resize` as this machine (`machine_resize.rs`).
    MachineResize(Box<Result<super::machine_resize::ResizeAsk, String>>),
    /// `cmux machine keep-warm` as this machine (`keep_warm.rs`).
    MachineKeepWarm(Box<Result<super::keep_warm::KeepWarmAsk, String>>),
    /// `cmux machine info`'s Cloud record of this machine (`machine_self.rs`).
    MachineSelf(Result<(), String>),
    /// `cmux machine preview PORT`: a share link to a port of this machine (`machine_preview.rs`).
    MachinePreview(Result<u16, String>),
    Handoff(Result<HandoffReport, String>),
    /// A fresh chat's agent home pull before its harness spawns (`agent_home_pull.rs`): answered
    /// at once from the person's last good pull when there is one ([`Minter::ask`], never queued),
    /// else here: the bearer is minted, the pull runs on its own thread, and the bind's pull
    /// (started at each [`Msg::Bound`]) answers it when it is running.
    AgentHomePull(Result<(), String>),
}

/// The ask of a socket line about this machine itself (`machine_self`, `machine_preview`,
/// `machine_keep_warm`, `machine_resize`, `machine_request`), checked, or `None` for any other line.
pub fn machine_ask(msg: &Value) -> Option<Ask> {
    if let Some(ask) = msg.get(super::machine_self::REQUEST_KEY) {
        return Some(Ask::MachineSelf(super::machine_self::check_ask(ask)));
    }
    if let Some(ask) = msg.get(super::machine_preview::REQUEST_KEY) {
        return Some(Ask::MachinePreview(super::machine_preview::check_ask(ask)));
    }
    if let Some(ask) = msg.get(super::keep_warm::REQUEST_KEY) {
        return Some(Ask::MachineKeepWarm(Box::new(super::keep_warm::check_ask(ask))));
    }
    if let Some(ask) = msg.get(super::machine_resize::REQUEST_KEY) {
        return Some(Ask::MachineResize(Box::new(super::machine_resize::check_ask(ask))));
    }
    let ask = msg.get(super::machine_request::REQUEST_KEY)?;
    Some(Ask::MachineRequest(Box::new(super::machine_request::check_ask(ask))))
}

impl From<Result<TokenAsk, String>> for Ask {
    fn from(ask: Result<TokenAsk, String>) -> Ask {
        Ask::Github(ask)
    }
}

impl From<Result<HandoffReport, String>> for Ask {
    fn from(report: Result<HandoffReport, String>) -> Ask {
        Ask::Handoff(report)
    }
}

impl From<Result<super::github_repos::ReposAsk, String>> for Ask {
    fn from(ask: Result<super::github_repos::ReposAsk, String>) -> Ask {
        Ask::GithubRepos(ask)
    }
}

enum Msg<H: Http> {
    Bound(Box<CloudClient<H>>),
    Ask(Ask, UnixStream, Instant),
    /// A start was answered from the last good agent home pull: mint and run a new pull behind it.
    PullHome,
}

/// The role's stop, shared with the minter. Setting it waits for a reply
/// being written, and a reply is written only while it is unset, so no
/// token is handed out once [`Stop::set`] returns.
#[derive(Default)]
pub struct Stop(Mutex<bool>);

impl Stop {
    pub fn set(&self) {
        *self.lock() = true;
    }

    pub(super) fn is_set(&self) -> bool {
        *self.lock()
    }

    pub(super) fn lock(&self) -> MutexGuard<'_, bool> {
        self.0.lock().unwrap_or_else(PoisonError::into_inner)
    }
}

/// The worker's handle on the minter thread.
pub struct Minter<H: Http> {
    tx: Option<Sender<Msg<H>>>,
    stop: Arc<Stop>,
    thread: Option<JoinHandle<()>>,
    /// The bound person's agent home pulls, shared with the thread (`agent_home_pull.rs`).
    home: Arc<super::agent_home_pull::Pulls>,
}

impl<H: Http> Drop for Minter<H> {
    fn drop(&mut self) {
        self.stop.set();
        self.tx = None;
        if let Some(thread) = self.thread.take() {
            let _ = thread.join();
        }
    }
}

impl<H: Http + Send + 'static> Minter<H> {
    /// Starts the thread. `now` is wall-clock milliseconds; `log` takes
    /// journal lines (repo, permissions and outcome; never a token). Once
    /// `stop` is set no token is handed out.
    pub fn spawn(now: fn() -> u64, log: fn(&str), stop: Arc<Stop>) -> io::Result<Minter<H>> {
        let (tx, rx) = mpsc::channel();
        let stopping = Arc::clone(&stop);
        let home = Arc::new(super::agent_home_pull::Pulls::default());
        let pulls = Arc::clone(&home);
        let thread = std::thread::Builder::new()
            .name("cmux-host-github".to_owned())
            .spawn(move || run(&rx, &stopping, now, log, &pulls))?;
        Ok(Minter { tx: Some(tx), stop, thread: Some(thread), home })
    }

    /// The machine is bound (again): mint as this client from now on.
    pub fn bound(&self, client: CloudClient<H>) {
        if let Some(tx) = self.tx.as_ref() {
            let _ = tx.send(Msg::Bound(Box::new(client)));
        }
    }

    /// Hands one asking connection to the minter; it waits its turn. An agent home ask with a
    /// last good pull is answered here instead, never behind another ask's mint, and only the
    /// pull behind it is queued (`agent_home_pull.rs`).
    pub fn ask(&self, ask: impl Into<Ask>, mut stream: UnixStream) {
        let ask = ask.into();
        let Some(tx) = self.tx.as_ref() else { return };
        if matches!(ask, Ask::AgentHomePull(Ok(()))) && !self.stop.is_set() {
            let write = |s: &mut UnixStream, v: &Value| write_reply(s, v, REPLY_WRITE_TIMEOUT);
            let waited = super::agent_home_pull::Waited::default();
            if super::agent_home_pull::answer_from_last(
                &self.home,
                waited,
                &mut stream,
                &self.stop,
                write,
            ) {
                let _ = tx.send(Msg::PullHome);
                return;
            }
        }
        let _ = tx.send(Msg::Ask(ask, stream, Instant::now()));
    }

    /// The bound person's agent home pulls, for a test that runs one.
    #[cfg(test)]
    pub(super) fn home_pulls(&self) -> &Arc<super::agent_home_pull::Pulls> {
        &self.home
    }
}

fn run<H: Http>(
    rx: &Receiver<Msg<H>>,
    stop: &Arc<Stop>,
    now: fn() -> u64,
    log: fn(&str),
    pulls: &Arc<super::agent_home_pull::Pulls>,
) {
    let mut client: Option<Box<CloudClient<H>>> = None;
    while let Ok(msg) = rx.recv() {
        match msg {
            Msg::PullHome => {
                if stop.is_set() {
                    continue;
                }
                match super::agent_home_pull::prepare(client.as_deref_mut(), Ok(()), now()) {
                    Ok(job) => {
                        pulls.start(job, log);
                    }
                    Err(_) => log("agent_home_pull: no pull behind the start (no bearer)"),
                }
            }
            Msg::Bound(next) => {
                // The bound person's agent home pulls (`agent_home_pull.rs`): the same person
                // keeps their last good pull; the first pull starts at the bind.
                let bound = next.bound();
                pulls.bind(&format!("{}/{}", bound.team, bound.user));
                client = Some(next);
                if !stop.is_set() {
                    match super::agent_home_pull::prepare(client.as_deref_mut(), Ok(()), now()) {
                        Ok(job) => {
                            pulls.start(job, log);
                        }
                        Err(_) => log("agent_home_pull: no pull at the bind (no bearer yet)"),
                    }
                }
            }
            Msg::Ask(ask, mut stream, queued) => {
                let stopping =
                    || github::refusal("vm.agent_stopping", "the Cloud agent is stopping");
                let mut reply = if stop.is_set() {
                    stopping()
                } else if queued.elapsed() > MAX_QUEUE_WAIT {
                    github::transient_refusal(
                        "busy",
                        "the ask waited over a minute behind other asks",
                    )
                } else if !connected(&stream) {
                    continue;
                } else {
                    match ask {
                        Ask::Github(ask) => answer(client.as_deref_mut(), ask, now(), log),
                        Ask::Preview(ask) => match (client.as_deref_mut(), ask) {
                            (_, Err(why)) => github::refusal("request.invalid", &why),
                            // Not bound yet: a later ask can pass. The preview CLI asks again
                            // (`preview::ask_agent`) before it shows this.
                            (None, _) => github::transient_refusal(
                                "vm.unbound",
                                "This machine is not bound to cmux Cloud yet.",
                            ),
                            (Some(client), Ok(ask)) => client.preview(&ask, now()),
                        },
                        Ask::GithubRepos(ask) => answer_repos(client.as_deref_mut(), ask, now()),
                        Ask::GithubStatus(ask) => answer_status(client.as_deref_mut(), ask, now()),
                        Ask::CarrierTicket(ask) => {
                            answer_carrier(client.as_deref_mut(), ask, now())
                        }
                        Ask::AppsCall(ask) => answer_apps(client.as_deref_mut(), *ask, now()),
                        Ask::McpCall(ask) => answer_mcp(client.as_deref_mut(), *ask, now()),
                        Ask::MachineRequest(ask) => {
                            answer_machine_request(client.as_deref_mut(), *ask, now())
                        }
                        Ask::MachineKeepWarm(ask) => {
                            answer_keep_warm(client.as_deref_mut(), *ask, now())
                        }
                        Ask::MachineResize(ask) => {
                            answer_machine_resize(client.as_deref_mut(), *ask, now())
                        }
                        Ask::MachineSelf(ask) => {
                            answer_machine_self(client.as_deref_mut(), ask, now())
                        }
                        Ask::MachinePreview(ask) => {
                            answer_machine_preview(client.as_deref_mut(), ask, now())
                        }
                        Ask::AppsListener(port, proc_root) => {
                            let peer = super::apps_call::peer_uid(&stream);
                            super::apps_call::listener_reply(&proc_root, port, peer)
                        }
                        Ask::AppsRun(run) => {
                            let (ask, paths) = *run;
                            let peer = super::apps_call::peer_uid(&stream);
                            super::apps_spawn::answer(
                                &paths,
                                ask,
                                peer,
                                &super::apps_spawn::SystemUsers,
                            )
                        }
                        Ask::Handoff(report) => {
                            answer_report(client.as_deref_mut(), report, now(), log)
                        }
                        Ask::AgentHomePull(ask) => {
                            use super::agent_home_pull as pull;
                            // The wait behind other asks and the bearer mint, both before the
                            // pull's own clock starts: the start's answer names them.
                            let waited = pull::Waited::since(queued);
                            let minting = Instant::now();
                            match pull::prepare(client.as_deref_mut(), ask, now()) {
                                Err(reply) => reply,
                                Ok(job) => match stream.try_clone() {
                                    Ok(asker) => {
                                        let write = |s: &mut UnixStream, v: &Value| {
                                            write_reply(s, v, REPLY_WRITE_TIMEOUT)
                                        };
                                        pull::answer(
                                            pulls,
                                            job,
                                            waited.minted(minting),
                                            asker,
                                            Arc::clone(stop),
                                            log,
                                            write,
                                        );
                                        continue;
                                    }
                                    Err(_) => github::transient_refusal(
                                        "busy",
                                        "the agent home pull could not take its connection",
                                    ),
                                },
                            }
                        }
                    }
                };
                // A stop during the mint (a park or shutdown): the token is
                // not handed out after it; the API keeps it in its ledger.
                // The check and the write hold the lock, so a stop is
                // either before both or after the write.
                let stopped = stop.lock();
                if *stopped {
                    reply = stopping();
                }
                let _ = write_reply(&mut stream, &reply, REPLY_WRITE_TIMEOUT);
                drop(stopped);
            }
        }
    }
}

/// The reply for one ask: a refusal before a bind or for a malformed ask,
/// else the API's answer.
pub fn answer<H: Http>(
    client: Option<&mut CloudClient<H>>,
    ask: Result<TokenAsk, String>,
    now_wall_ms: u64,
    log: fn(&str),
) -> Value {
    let ask = match ask {
        Ok(ask) => ask,
        Err(why) => return github::refusal("request.invalid", &why),
    };
    let Some(client) = client else {
        return github::refusal("vm.unbound", "this machine is not bound to cmux Cloud yet");
    };
    let reply = github::reply_for(&ask, &client.github_token(&ask, now_wall_ms));
    log(&github::note_for(&ask, &reply));
    reply
}

/// Catalog discovery shares the bounded worker, never the agent poll loop.
pub fn answer_repos<H: Http>(
    client: Option<&mut CloudClient<H>>,
    ask: Result<super::github_repos::ReposAsk, String>,
    now_wall_ms: u64,
) -> Value {
    let ask = match ask {
        Ok(ask) => ask,
        Err(why) => return github::refusal("request.invalid", &why),
    };
    let Some(client) = client else {
        return github::transient_refusal(
            "vm.unbound",
            "This machine is not bound to cmux Cloud yet.",
        );
    };
    client.github_repos(&ask, now_wall_ms)
}

/// The connected GitHub account, read off the agent poll loop like the repos.
pub fn answer_status<H: Http>(
    client: Option<&mut CloudClient<H>>,
    ask: Result<(), String>,
    now_wall_ms: u64,
) -> Value {
    if let Err(why) = ask {
        return github::refusal("request.invalid", &why);
    }
    let Some(client) = client else {
        return github::transient_refusal(
            "vm.unbound",
            "This machine is not bound to cmux Cloud yet.",
        );
    };
    client.github_status(now_wall_ms)
}

/// A relay Register ticket, asked off the agent poll loop like the status.
pub fn answer_carrier<H: Http>(
    client: Option<&mut CloudClient<H>>,
    ask: Result<(), String>,
    now_wall_ms: u64,
) -> Value {
    if let Err(why) = ask {
        return github::refusal("request.invalid", &why);
    }
    let Some(client) = client else {
        return github::refusal("vm.unbound", "this machine is not bound to cmux Cloud yet");
    };
    client.carrier_ticket(now_wall_ms)
}

/// One apps route, sent off the agent poll loop like the status read.
pub fn answer_apps<H: Http>(
    client: Option<&mut CloudClient<H>>,
    ask: Result<super::apps_call::AppsCall, String>,
    now_wall_ms: u64,
) -> Value {
    let call = match ask {
        Ok(call) => call,
        Err(why) => return github::refusal("request.invalid", &why),
    };
    let Some(client) = client else {
        return github::refusal("vm.unbound", "this machine is not bound to cmux Cloud yet");
    };
    client.apps_call(&call, now_wall_ms)
}

/// One machine request, sent off the agent poll loop like the apps routes.
pub fn answer_machine_request<H: Http>(
    client: Option<&mut CloudClient<H>>,
    ask: Result<super::machine_request::MachineAsk, String>,
    now_wall_ms: u64,
) -> Value {
    let ask = match ask {
        Ok(ask) => ask,
        Err(why) => return github::refusal("request.invalid", &why),
    };
    let Some(client) = client else {
        return github::refusal("vm.unbound", "this machine is not bound to cmux Cloud yet");
    };
    client.machine_request(&ask, now_wall_ms)
}

/// One keep-warm ask, sent off the agent poll loop like the machine request.
pub fn answer_keep_warm<H: Http>(
    client: Option<&mut CloudClient<H>>,
    ask: Result<super::keep_warm::KeepWarmAsk, String>,
    now_wall_ms: u64,
) -> Value {
    let ask = match ask {
        Ok(ask) => ask,
        Err(why) => return github::refusal("request.invalid", &why),
    };
    let Some(client) = client else {
        return github::refusal("vm.unbound", "this machine is not bound to cmux Cloud yet");
    };
    client.machine_keep_warm(&ask, now_wall_ms)
}

/// One resize of this machine, sent off the agent poll loop like the machine request. What the
/// machine uses now is read first: a target that does not hold it is refused here, unsent.
pub fn answer_machine_resize<H: Http>(
    client: Option<&mut CloudClient<H>>,
    ask: Result<super::machine_resize::ResizeAsk, String>,
    now_wall_ms: u64,
) -> Value {
    let ask = match ask {
        Ok(ask) => ask,
        Err(why) => return github::refusal("request.invalid", &why),
    };
    #[cfg(unix)]
    let usage = super::machine_resize::Usage::read(std::path::Path::new("/"));
    #[cfg(not(unix))]
    let usage = None;
    if let Some(refused) = super::machine_resize::preflight(&ask, usage) {
        return refused;
    }
    let Some(client) = client else {
        return github::refusal("vm.unbound", "this machine is not bound to cmux Cloud yet");
    };
    client.machine_resize(&ask, usage, now_wall_ms)
}

/// This machine's own Cloud record, read off the agent poll loop like the machine request.
pub fn answer_machine_self<H: Http>(
    client: Option<&mut CloudClient<H>>,
    ask: Result<(), String>,
    now_wall_ms: u64,
) -> Value {
    if let Err(why) = ask {
        return github::refusal("request.invalid", &why);
    }
    let Some(client) = client else {
        return github::refusal("vm.unbound", "this machine is not bound to cmux Cloud yet");
    };
    super::machine_self::read(client, now_wall_ms)
}

/// A share link to a port of this machine, sent off the agent poll loop like the apps routes.
pub fn answer_machine_preview<H: Http>(
    client: Option<&mut CloudClient<H>>,
    ask: Result<u16, String>,
    now_wall_ms: u64,
) -> Value {
    let port = match ask {
        Ok(port) => port,
        Err(why) => return github::refusal("request.invalid", &why),
    };
    let Some(client) = client else {
        return github::refusal("vm.unbound", "this machine is not bound to cmux Cloud yet");
    };
    let machine = client.bound().machine.clone();
    let [refresh, link] = super::machine_preview::calls(&machine, port);
    let refreshed = client.apps_call(&refresh, now_wall_ms);
    let linked = (refreshed.get("ok") == Some(&serde_json::json!(true))
        && refreshed
            .get("status")
            .and_then(Value::as_u64)
            .is_some_and(|s| (200..300).contains(&s)))
    .then(|| client.apps_call(&link, now_wall_ms));
    super::machine_preview::reply_for(port, &refreshed, linked.as_ref())
}

/// One hosted MCP message, sent off the agent poll loop like the apps routes.
pub fn answer_mcp<H: Http>(
    client: Option<&mut CloudClient<H>>,
    ask: Result<super::mcp_call::McpCall, String>,
    now_wall_ms: u64,
) -> Value {
    let call = match ask {
        Ok(call) => call,
        Err(why) => return github::refusal("request.invalid", &why),
    };
    let Some(client) = client else {
        return github::refusal("vm.unbound", "this machine is not bound to cmux Cloud yet");
    };
    client.mcp_call(&call, now_wall_ms)
}

/// The reply for one hand-off report: a refusal before a bind or for a
/// malformed report, else the API's answer.
pub fn answer_report<H: Http>(
    client: Option<&mut CloudClient<H>>,
    report: Result<HandoffReport, String>,
    now_wall_ms: u64,
    log: fn(&str),
) -> Value {
    let report = match report {
        Ok(report) => report,
        Err(why) => return handoff::refusal("request.invalid", &why),
    };
    let Some(client) = client else {
        return handoff::refusal("vm.unbound", "this machine is not bound to cmux Cloud yet");
    };
    let (id, answer) = client.handoff_report(&report, now_wall_ms);
    let reply = handoff::reply_for(&answer);
    log(&handoff::note_for(&id, &report, &reply));
    reply
}

/// Whether the asker is still there: its connection is not at EOF. It sent
/// its one line and waits, so anything it sends more is dropped.
pub fn connected(stream: &UnixStream) -> bool {
    let mut byte = [0_u8; 1];
    let mut reader = stream;
    if stream.set_nonblocking(true).is_err() {
        return false;
    }
    loop {
        match reader.read(&mut byte) {
            Ok(n) => return n > 0,
            Err(e) if e.kind() == io::ErrorKind::Interrupted => {}
            Err(e) => return e.kind() == io::ErrorKind::WouldBlock,
        }
    }
}

/// One reply line, blocking, bounded by `timeout`.
fn write_reply(stream: &mut UnixStream, reply: &Value, timeout: Duration) -> io::Result<()> {
    stream.set_nonblocking(false)?;
    stream.set_write_timeout(Some(timeout))?;
    stream.write_all(format!("{reply}\n").as_bytes())
}
