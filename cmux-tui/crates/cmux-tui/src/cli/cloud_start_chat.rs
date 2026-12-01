//! `cmux cloud start-chat [--prompt TEXT] [--agent claude] [--cwd DIR | --from-folder PATH]
//! [--environment E] [--name MACHINE | --target machine:ID] [--wait] [--timeout SECONDS]`: one command takes a
//! Cloud chat from nothing to a reply, for a person, a script or the Chief (Leo, 2026-11-02: "we need to improve
//! the docs/instructions/commands and guidance and whatnot to make this all smoother faster more
//! efficient more exposed / cuz chief will be using this kind of flow").
//!
//! It runs the app's own verbs in turn, each as this binary with `--json`, so every step keeps
//! that verb's checks, keys and deadlines:
//!
//! 1. `cloud list-machines`: refuses at once when the app is signed out of cmux. A list the app has not
//!    loaded yet (just launched) is read again until it is, for at most `LIST_LOAD_WAIT` and `--timeout`
//!    (`cmux_cloud_start_core::list_wait`, which the app's own start asks too).
//!    With `--environment`, `cloud new-machine --environment E` first makes the chat's machine in it.
//! 2. `cloud start-session (--name N | --target T) --agent A [--cwd D | --from-folder P]`: takes
//!    the machine (or creates it) and opens the chat's tab in the machine's workspace, a real chat in the app.
//!    With `--from-folder` (an existing folder on this Mac) the app copies that folder to the machine the
//!    way the agent pane composer's Cloud start copies one, and the chat starts in the copy; a retry on the
//!    same machine reuses the finished copy.
//!    Without `--name` or `--target` it creates a new small machine with a new name, so the chat
//!    never lands on a machine another workspace uses (leo-workspace `design/cloud.md`, "One
//!    workspace per small machine").
//!    With no prompt the command answers here: the chat's ids, `ready_ms` and the follow-ups.
//! 3. `cloud exec` on that machine: hands the prompt to the chat's session in the machine's own
//!    acpmux (`cmux-tui acp send --no-wait`), which the chat's tab shows like any send. A prompt
//!    of any length works: one too long to go in one command goes to a file on the machine first,
//!    in pieces, and the send reads it from there ([`upload_prompt`]).
//! 4. With `--wait`, the turn's end: pushed over the machine's link for a chat this run started, else
//!    `cloud exec` until the turn ends (`cmux-tui acp wait --until running`, then `acp wait`, under the
//!    exec's own 25 s limit each time), then the turn's last reply (`cmux-tui acp last`). A send to a
//!    running chat (`cmux chat send --wait`) waits inside the send's own exec first.
//!    `--timeout` counts from the command's start: a new machine and the start spend it too.
//!
//! Output: one JSON object (`--json`): the reply text with `machine_id`, `session_id`,
//! `workspace_id`, `tab_id` and the follow-up commands. A failure names what
//! to do next: sign in, run the same command again for a machine still starting, or answer
//! the question the app is asking the person.

use std::io::Read as _;
use std::time::{Duration, Instant};

use cmux_cloud_start_core::list_wait::{ListWait, list_wait};
use cmux_json::JsonSet as _;
use serde_json::{Value, json};

use super::{GlobalArgs, OutputMode, UsageError};

/// The longest `--wait` takes by default, and at most.
const DEFAULT_TIMEOUT: Duration = Duration::from_secs(900);
const MAX_TIMEOUT: Duration = Duration::from_secs(4 * 60 * 60);
/// `cmux-tui acp wait`'s own timeout inside one `cloud exec` (the exec stops after 25 s).
const WAIT_SLICE_SECONDS: u64 = 20;
/// The pause before asking again when the machine's acpmux had not started the turn yet.
const NOT_STARTED_PAUSE: Duration = Duration::from_secs(2);
/// The machine's own binary: the guest `cmux` wrapper takes no `acp`. `cmux-tui` on `PATH` is a
/// link to the daemon's own `~/.cmux/bin/cmux-tui` on a NEXT image; the script prefers that one, so
/// the client is the build the machine's acpmux runs.
const GUEST_CMUX: &str = "cmux-tui";
/// An exec may run without a login profile: the work user's home holds the acpmux socket
/// (`~/.acpmux/acpmux.sock`).
pub(super) const GUEST_PRELUDE: &str = "export HOME=\"${HOME:-/home/cmux}\"; c=cmux-tui; \
    [ -x \"$HOME/.cmux/bin/cmux-tui\" ] && c=\"$HOME/.cmux/bin/cmux-tui\"; ";

/// The send's read of where the chat runs on the machine (support.rs `session_cwd`), in the same
/// exec as the send, bounded so it never holds it: the answer's `cwd`, a folderless chat's too.
const SESSION_CWD: &str = "echo @@cwd; timeout 5 \"$c\" acp ls --live --machine local --json --fields sessionId,cwd 2>/dev/null; ";

/// The most of a prompt that goes inside the send's own command, quoted. Longer prompts go to a
/// file on the machine first. The cmux API takes a command of at most 64 KiB, and this one has
/// the script around it.
const INLINE_PROMPT_BYTES: usize = 60 * 1024;
/// One upload piece of a long prompt, as raw bytes; it travels as base64, a third larger. Its
/// `cloud exec` stays well inside this Mac's room for a child's arguments (1 MiB).
const PROMPT_PIECE_BYTES: usize = 384 * 1024;
/// The piece once a route refuses the large one as too long a command (a cmux API that takes
/// at most 64 KiB per command): its base64 and the script around it fit there.
const SMALL_PROMPT_PIECE_BYTES: usize = 45 * 1024;

/// This command's flags that take the next word as their value.
const TAKES_VALUE: &[&str] = &[
    "--prompt",
    "-p",
    "--agent",
    "--model",
    "--effort",
    "--mode",
    "--cwd",
    "--from-folder",
    "--environment",
    "--provider",
    "--size",
    "--snapshot",
    "--team",
    "--account",
    "--connection",
    "--name",
    "--chat-name",
    "--target",
    "--timeout",
    "--repo",
    "--ref",
    "--topic",
];

/// Which machine the chat starts on.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(super) enum Machine {
    /// `--name`: that machine, created when none has the name.
    Named(String),
    /// `--target machine:ID`.
    Target(String),
    /// Neither: a new machine, named when the command runs.
    New,
}

impl Request {
    /// The chat's machine is a new one made to a configuration: `--environment`, `--provider`, `--size` or
    /// `--snapshot`. Such a run makes its machine before `cloud start-session`, never reuses one.
    pub(super) fn configures_machine(&self) -> bool {
        self.environment.is_some()
            || self.provider.is_some()
            || self.size.is_some()
            || self.snapshot.is_some()
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub(super) struct Request {
    /// `None`: start the chat and send nothing (`ready_ms` and `follow_up.send` in the answer).
    pub prompt: Option<String>,
    pub agent: String,
    /// `--model MODEL` (or `--agent HARNESS/MODEL`): the model the machine's agent starts on, as
    /// `cloud start-session --model` takes it (acpmux's `session/new` model); `None` leaves the
    /// harness's default there.
    pub model: Option<String>,
    /// `--effort EFFORT` (low, medium, high, xhigh, max…): the thinking effort the machine's agent
    /// runs at, as the composer's effort picker sets it on a Cloud start; set on the new session
    /// before its first prompt ([`apply_settings`]). `None` keeps the harness's default.
    pub effort: Option<String>,
    /// `--mode MODE`: the harness permission mode the chat starts in (the composer's mode pick),
    /// set like `effort`; the machine's acpmux decides whether it may.
    pub mode: Option<String>,
    pub cwd: Option<String>,
    /// `--from-folder`: a folder on this Mac, canonical; the chat starts in its copy on the machine.
    pub from_folder: Option<String>,
    /// `--environment ID|NAME`: the Cloud environment (`env_…`, or its name) a new machine boots in
    /// (`cloud new-machine --environment`).
    pub environment: Option<String>,
    /// `--provider gcp|own-host|freestyle`: the infrastructure provider for a new machine.
    pub provider: Option<String>,
    /// `--size sm|md|lg|xl|2xl`: the Cloud size ladder's size a new machine is made at (the composer's Cloud
    /// options; `cloud new-machine --size VCPUxGIB`). The plan refuses one past it (`cloud.size.locked`).
    pub size: Option<String>,
    /// `--snapshot ID`: the chat's machine is a new one restored from that snapshot (`cloud restore-machine`).
    pub snapshot: Option<String>,
    /// `--team ID`: nothing starts unless the app's active team is that team (switch teams in the app first).
    pub team: Option<String>,
    /// `--account user:ID|team:ID` (or `user:ID|personal`, `cmux_cloud_api::sandbox::account_scope`):
    /// nothing starts unless the app is signed in to that account, and the prompt goes only to a
    /// machine that account's list shows. The daemon's sandboxed Runs pass the Run's own.
    pub account: Option<String>,
    pub connection: Option<String>,
    pub machine: Machine,
    pub wait: bool,
    pub timeout: Duration,
    /// `--timeout` was given: it bounds every step, with or without a prompt and `--wait`, so a caller that bounds
    /// the command gets the answer naming the step it stopped in, never a kill with nothing said.
    pub bounded: bool,
    /// `--make-room`: at a machine cap, free the machine the refusal offers (cap.rs [`cap::room`])
    /// and start again once.
    pub make_room: bool,
    /// `--topic T`: the address (`topic:T`) it claims once started (chat_start/topic.rs).
    pub topic: Option<String>,
    /// A deadline a caller already holds (the carrier fault drill's one `--timeout`): every step is bounded by it,
    /// with or without a prompt and `--wait`. `None`: [`Deadline::of`] reads `--timeout` from the run's start.
    pub until: Option<Instant>,
    /// `--allow-large`: copy `from_folder` even past the copy's limits (link/sync_cli/size_cap.rs).
    pub allow_large: bool,
    /// `--timings`: the answer's `stages` as a table on stderr (start_stages.rs).
    pub timings: bool,
    /// `--no-focus` (the CLI's word for it: `workspace create`, `agent start`, `app open`): every app
    /// step runs with `focus: false`, so the start never shows its workspace, selects its tab, raises a
    /// window or moves focus in the person's app; the steps and their timings are the same. An agent's
    /// or a probe's start passes it (Leo: "you guys kept fighting focus"). Without it nothing changes.
    pub no_focus: bool,
    /// `--repo OWNER/NAME [--ref REF]`: the machine clones it for the chat (its Add repository,
    /// chat_cd.rs) and the chat goes on in the clone before its first prompt is sent.
    pub repo: Option<(String, Option<String>)>,
    /// `--chat-name NAME [--force]`: the chat's own name on the machine (its row in every list,
    /// `cmux chat send NAME`), apart from `--name`, which names the machine.
    pub chat_name: Option<ChatName>,
}

// One `Parsed` is made per command line and taken apart at once, so the size gap between `Help`
// and `Run` costs nothing; boxing `Run` would only add `*` at its two dozen match sites.
#[allow(clippy::large_enum_variant)]
#[derive(Debug, PartialEq, Eq)]
pub(super) enum Parsed {
    Help,
    Run(Box<Request>),
}

/// `Some(exit code)` when `args` is `cloud start-chat …`.
pub(super) fn run_if_requested(args: &[String]) -> Option<i32> {
    let (mut global, command_args) = super::parse_globals(args).ok()?;
    let [cloud, verb, rest @ ..] = command_args.as_slice() else { return None };
    if cloud != "cloud" || verb != "start-chat" {
        return None;
    }
    if let Some(code) = fault::run_if_requested(&global, rest) {
        return Some(code);
    }
    // `--wait --json`: the global scan takes `--json` as `--wait`'s value.
    let words = lift_output(rest, &mut global.output);
    let parsed = parse(&words, || {
        let mut text = String::new();
        std::io::stdin().read_to_string(&mut text).map(|_| text).map_err(|e| e.to_string())
    });
    let request = match parsed {
        Ok(Parsed::Help) => {
            print!("{}", super::cloud_help::START_CHAT_USAGE);
            return Some(0);
        }
        Ok(Parsed::Run(request)) => *request,
        // A folder refused for what it is: its reason and what to do, not the whole help.
        Err(error) => {
            if let Some(code) = folder_refused(&error, global.output) {
                return Some(code);
            }
            return Some(super::app::failure(
                "usage.invalid",
                &format!("cmux: {}\n{}", error.0, super::cloud_help::START_CHAT_USAGE),
                global.output,
                2,
            ));
        }
    };
    Some(start(&global, &request))
}

/// A `--from-folder` refused for what the folder is (home, a key folder, gone), printed as its
/// reason and what to do with [`folder::REFUSED_CODE`], never with the whole help; exit 2. None
/// for any other usage error.
pub(super) fn folder_refused(error: &UsageError, output: OutputMode) -> Option<i32> {
    let reason = folder::refusal(error)?;
    Some(super::app::failure(folder::REFUSED_CODE, &format!("cmux: {reason}"), output, 2))
}

/// Runs `request` with this binary's own app verbs and prints the answer: `cloud start-chat`
/// and `cmux chat --on vm:…` (chat_start.rs) are the same run.
pub(super) fn start(global: &GlobalArgs, request: &Request) -> i32 {
    // `--allow-large`: the copy of this folder sends it whole, whichever surface runs it.
    if request.allow_large
        && let Some(dir) = &request.from_folder
        && let Err(error) = crate::link::sync_cli::size_cap::allow(std::path::Path::new(dir))
    {
        let message = format!("cmux: {error:#}");
        return super::app::failure(folder::REFUSED_CODE, &message, global.output, 2);
    }
    // A folder's size never stops a start: one past what a copy sends whole goes as a first pass
    // (`size_cap`; Leo, 2026-11-15: "why are you guys still blocking on these?").
    // The machine list the caller just read (`cmux chat --on vm:NAME`, chat_start.rs) is this start's first read.
    let listed = recent_list(&mut lock_list(), Instant::now(), true);
    let mut runner = SelfRunner::new(global).listed(listed);
    // No app named and a cmux credential in the environment: the cmux API answers the app's
    // verbs (direct.rs), so a machine with no signed-in app starts the same chat.
    let outcome = match direct::Route::choose(global, |key| std::env::var(key).ok()) {
        direct::Route::App => run(&mut runner, request),
        direct::Route::Direct => match direct::Api::from_env(|key| std::env::var(key).ok()) {
            Ok(mut api) => {
                run(&mut direct::DirectRunner { inner: &mut runner, cloud: &mut api }, request)
            }
            Err(error) => Outcome::Failed { error, exit: 2 },
        },
    };
    if let Outcome::Done(answer) = &outcome {
        super::start_stages::print_table(request.timings, answer);
    }
    report(&outcome, global.output)
}

/// `cmux chat send SESSION` for a chat on a Cloud VM (chat_send.rs): the prompt to the chat
/// `session` already running on machine `machine_id`, and with `wait` its reply.
pub(super) fn send_existing(
    global: &GlobalArgs,
    machine_id: &str,
    session: &str,
    prompt: String,
    wait: bool,
    timeout: Option<Duration>,
) -> i32 {
    let request = Request {
        prompt: Some(prompt),
        agent: String::new(),
        model: None,
        effort: None,
        mode: None,
        cwd: None,
        from_folder: None,
        environment: None,
        provider: None,
        size: None,
        snapshot: None,
        team: None,
        account: None,
        connection: None,
        machine: Machine::Target(machine_id.to_owned()),
        wait,
        timeout: timeout.unwrap_or(DEFAULT_TIMEOUT).min(MAX_TIMEOUT),
        make_room: false,
        topic: None,
        bounded: false,
        until: None,
        allow_large: false,
        timings: false,
        no_focus: false,
        repo: None,
        chat_name: None,
    };
    let mut runner = SelfRunner::new(global);
    // With CMUX_CLOUD_ACCESS_TOKEN and no app named, the exec goes through the cmux API (direct.rs).
    let outcome = direct::on_route(global, &mut runner, |runner| {
        send_to(runner, &request, machine_id, session)
    });
    report(&outcome, global.output)
}

/// The newest records `cmux chat read` reads of a chat on a Cloud VM, in one exec.
pub(super) const READ_EVENTS: u64 = 2000;

/// `cmux chat read SESSION` for a chat on a Cloud VM (chat_send.rs): its transcript after `after`, at most
/// `limit` items, in `cmux chat read`'s page shape, from the records the machine's acpmux prints.
pub(super) fn read_existing(
    global: &GlobalArgs,
    machine_id: &str,
    session: &str,
    after: u64,
    limit: usize,
) -> i32 {
    let mut runner = SelfRunner::new(global);
    let outcome = direct::on_route(global, &mut runner, |runner| {
        read_on(runner, machine_id, session, after, limit)
    });
    match outcome {
        Outcome::Done(page) => super::wire::print_local_success(&page, global.output),
        Outcome::Failed { error, exit } => {
            super::wire::print_local_error(&error, global.output, exit)
        }
    }
}

/// [`read_existing`]'s read: `acp tail SESSION --last N` on the machine (one record per line, no attach,
/// so reading never marks the chat seen), turned into a page here.
pub(super) fn read_on(
    runner: &mut dyn Runner,
    machine_id: &str,
    session: &str,
    after: u64,
    limit: usize,
) -> Outcome {
    let script = format!(
        "{GUEST_PRELUDE}echo @@events; \"$c\" acp tail {sid} --last {READ_EVENTS} 2>&1; echo \"@@exit $?\"",
        sid = shell_quote(session),
    );
    let stdout = match exec(runner, machine_id, &script) {
        Ok(stdout) => stdout,
        Err(error) => return Outcome::Failed { error, exit: 1 },
    };
    let found = sections(&stdout);
    let text = found.get("events").map_or("", String::as_str);
    if found.get("exit").map(|code| code.trim()) != Some("0") {
        return failed(
            "chat.read_failed",
            format!(
                "chat {session} on vm:{machine_id} could not be read: {}",
                super::wire::sanitize_remote_text(text.trim())
            ),
            json!({"machine_id": machine_id, "session_id": session}),
            1,
        );
    }
    let events: Vec<Value> = text
        .lines()
        .filter_map(|line| serde_json::from_str::<Value>(line.trim()).ok())
        .filter(|event| event.get("seq").and_then(Value::as_u64).is_some())
        .collect();
    let first = events.first().and_then(|event| event.get("seq")).and_then(Value::as_u64);
    let more_before = events.len() as u64 >= READ_EVENTS && first.is_some_and(|seq| seq > 1);
    let mut page = super::agents::chat::page_of_events(session, &events, after, limit, more_before);
    page.set("machine_id", json!(machine_id));
    Outcome::Done(page)
}

/// `cmux chat wait SESSION` for a chat on a Cloud VM (chat_send.rs): waits until its turn ends and answers its
/// reply, as `cmux chat send SESSION TEXT --wait` does after its send (the same exec wait, [`wait_turn`]).
pub(super) fn wait_existing(
    global: &GlobalArgs,
    machine_id: &str,
    session: &str,
    timeout: Duration,
) -> i32 {
    let mut runner = SelfRunner::new(global);
    let outcome = direct::on_route(global, &mut runner, |runner| {
        wait_on(runner, machine_id, session, timeout)
    });
    report(&outcome, global.output)
}

/// [`wait_existing`]'s wait: the newest turn (any seq after 0), within `timeout`.
pub(super) fn wait_on(
    runner: &mut dyn Runner,
    machine_id: &str,
    session: &str,
    timeout: Duration,
) -> Outcome {
    let request = Request {
        prompt: None,
        agent: String::new(),
        model: None,
        effort: None,
        mode: None,
        cwd: None,
        from_folder: None,
        environment: None,
        provider: None,
        size: None,
        snapshot: None,
        team: None,
        machine: Machine::Target(machine_id.to_owned()),
        wait: true,
        timeout: timeout.min(MAX_TIMEOUT),
        make_room: false,
        topic: None,
        account: None,
        connection: None,
        bounded: false,
        until: None,
        allow_large: false,
        timings: false,
        no_focus: false,
        repo: None,
        chat_name: None,
    };
    let answer = json!({
        "machine_id": machine_id,
        "target": format!("machine:{machine_id}"),
        "session_id": session,
        "follow_up": follow_ups(machine_id, session),
    });
    let began = runner.now();
    let deadline = Deadline(Some(began.checked_add(request.timeout).unwrap_or(began)));
    wait_turn(runner, &request, machine_id, session, (0, None, None), answer, deadline)
}

/// [`send_existing`]'s run: the prompt (step 4) and, with `--wait`, the turn (step 5), in one `--timeout`
/// deadline from its start; a step that answered after it is that phase's timeout, as in [`run`].
fn send_to(runner: &mut dyn Runner, request: &Request, machine_id: &str, session: &str) -> Outcome {
    super::last_chat::remember(session, Some(machine_id));
    let answer = json!({
        "machine_id": machine_id,
        "target": format!("machine:{machine_id}"),
        "session_id": session,
        "follow_up": follow_ups(machine_id, session),
    });
    let Some(prompt) = request.prompt.as_deref() else { return Outcome::Done(answer) };
    let deadline = Deadline::of(request, runner.now());
    let mut progress = Progress {
        machine: Some(Machine::Target(machine_id.to_owned())),
        chat: Some((machine_id.to_owned(), session.to_owned(), answer.clone())),
        again: Some(send_again(request, machine_id, session)),
        ..Progress::default()
    };
    let outcome = send_prompt(
        runner,
        request,
        machine_id,
        session,
        (prompt, answer, None, true),
        deadline,
        &mut progress,
    );
    if deadline.passed(runner) && !waited_out(&outcome) { progress.late(request) } else { outcome }
}

/// Whether `outcome` is the wait's own `chat.wait_timeout`: it holds what the wait learned (a capacity wait, the
/// failed turn the next status read starts after), which [`Progress::late`]'s copy from before the wait lacks.
fn waited_out(outcome: &Outcome) -> bool {
    matches!(outcome, Outcome::Failed { error, .. } if error["code"] == "chat.wait_timeout")
}

/// The command that sends to `session` on `machine_id` again (`cmux chat send`): never a start, which would
/// make another session. The prompt may be private, so the command holds a placeholder for it.
fn send_again(request: &Request, machine_id: &str, session: &str) -> String {
    let mut words = vec![
        "cmux chat send".to_owned(),
        shell_quote(session),
        format!("--on vm:{}", shell_quote(machine_id)),
    ];
    if request.wait {
        words.push("--wait".to_owned());
        if !request.timeout.is_zero() {
            words.push(format!("--timeout {}", request.timeout.as_secs()));
        }
    }
    words.extend(["--json".to_owned(), "TEXT".to_owned()]);
    words.join(" ")
}

/// Whether the app is signed in to cmux Cloud now, as its own machine list answers
/// (`cloud list-machines`, the first step of every start). An unreadable answer is signed out.
pub(super) fn app_signed_in(global: &GlobalArgs) -> bool {
    app_machines(global)
        .is_ok_and(|listed| listed.pointer("/account/signed_in") != Some(&Value::Bool(false)))
}

/// The app's `cloud list-machines` answer, or its error. A list this process read within [`LIST_REUSE`] answers
/// again (`cmux chat --on cloud` asks whether it is signed in, then for its VMs: one read).
pub(super) fn app_machines(global: &GlobalArgs) -> Result<Value, Value> {
    let now = Instant::now();
    if let Some(ran) = recent_list(&mut lock_list(), now, false) {
        return step_result(&ran);
    }
    let mut runner = SelfRunner::new(global);
    let ran = runner.cmux(&list_machines());
    if ran.code == 0 {
        *lock_list() = Some((now, ran.clone()));
    }
    step_result(&ran)
}

/// When the provider reported machine `id` running, epoch ms: its row's `running_since_ms` in the app's list. None
/// when the list has no such row or the row no such time (an app that does not send it, a machine not running).
fn running_since_ms(runner: &mut dyn Runner, id: &str) -> Option<u64> {
    let listed = step_result(&runner.cmux(&list_machines())).ok()?;
    listed
        .get("machines")?
        .as_array()?
        .iter()
        .find(|row| row.get("machine_id").and_then(Value::as_str) == Some(id))?
        .get("running_since_ms")?
        .as_u64()
}

/// `cloud list-machines --json`, the step every start reads first.
fn list_machines() -> Vec<String> {
    words(&["cloud", "list-machines", "--json"])
}

/// The app's machine list this process read last with [`app_machines`], and when it asked.
static LAST_LIST: std::sync::Mutex<Option<(Instant, Ran)>> = std::sync::Mutex::new(None);

/// How long a list [`app_machines`] read stands for the app's list: `cmux chat --on vm:NAME` reads it to find the
/// VM and starts at once, and that start takes it as its own first read ([`start`]) instead of a second
/// `cloud list-machines` child (up to 1.7 s measured). The app's list moves on a refresh, which this short a reuse
/// races no more than a second read would.
pub(super) const LIST_REUSE: Duration = Duration::from_secs(2);

fn lock_list() -> std::sync::MutexGuard<'static, Option<(Instant, Ran)>> {
    LAST_LIST.lock().unwrap_or_else(std::sync::PoisonError::into_inner)
}

/// The list `kept` holds when it was asked within [`LIST_REUSE`] of `now`; `take` leaves none behind, so it
/// answers one start once.
pub(super) fn recent_list(
    kept: &mut Option<(Instant, Ran)>,
    now: Instant,
    take: bool,
) -> Option<Ran> {
    let fresh =
        kept.as_ref().is_some_and(|(asked, _)| now.saturating_duration_since(*asked) < LIST_REUSE);
    match (fresh, take) {
        (false, _) => None,
        (true, true) => kept.take().map(|(_, ran)| ran),
        (true, false) => kept.as_ref().map(|(_, ran)| ran.clone()),
    }
}

/// One app Cloud verb run as this binary's own `--json` step: its `result`, or its error object
/// (`cmux vm exec dev -- CMD` reads `exit_code`, `stdout` and `stderr` from it).
pub(super) fn app_step(global: &GlobalArgs, args: &[String]) -> Result<Value, Value> {
    app_step_with_options(global, args, false)
}

/// Runs one app verb, optionally asking `action.run` to join an existing keyed run without
/// claiming a missing key.
pub(super) fn app_step_with_options(
    global: &GlobalArgs,
    args: &[String],
    join_only: bool,
) -> Result<Value, Value> {
    let mut globals = forwarded_globals(global);
    // One step, so the caller's key is this step's: a retry with it does not run it twice.
    if let Some(key) = &global.idempotency_key {
        globals.extend(["--idempotency-key".to_owned(), key.clone()]);
    }
    let mut runner = SelfRunner { globals, ..SelfRunner::new(global) };
    let mut args = args.to_vec();
    if join_only {
        args.push("--join-only".to_owned());
    }
    args.push("--json".to_owned());
    step_result(&runner.cmux(&args))
}

/// One app Cloud verb run as this binary's own `--json` step with every one of the caller's globals (`--session` and
/// `--machine` too, so the step reaches the app the caller named or is refused as the caller would be), as it ran.
pub(super) fn app_step_as_caller(global: &GlobalArgs, args: &[String]) -> Ran {
    let mut runner = SelfRunner { globals: caller_globals(global), ..SelfRunner::new(global) };
    let mut args = args.to_vec();
    args.push("--json".to_owned());
    runner.cmux(&args)
}

/// Every global a step run as the caller is given: [`forwarded_globals`], `--session`, `--machine` and the key.
pub(super) fn caller_globals(global: &GlobalArgs) -> Vec<String> {
    let mut globals = forwarded_globals(global);
    if let Some(session) = &global.session {
        globals.extend(["--session".to_owned(), session.clone()]);
    }
    if let Some(machine) = &global.machine {
        globals.extend(["--machine".to_owned(), machine.clone()]);
    }
    if let Some(key) = &global.idempotency_key {
        globals.extend(["--idempotency-key".to_owned(), key.clone()]);
    }
    globals
}

/// `rest` without the output flags the global scan left in it, which set `output`. A value of
/// one of this command's own flags (`--prompt --json`) stays a value.
pub(super) fn lift_output(rest: &[String], output: &mut OutputMode) -> Vec<String> {
    lift_output_of(rest, output, TAKES_VALUE)
}

/// [`lift_output`] for a command whose flags in `takes_value` take the next word as their value.
/// Every word from `--` on is text (`cmux chat send S -- --json` sends "--json").
pub(super) fn lift_output_of(
    rest: &[String],
    output: &mut OutputMode,
    takes_value: &[&str],
) -> Vec<String> {
    let mut words = Vec::new();
    let mut value_next = false;
    let mut text = false;
    for word in rest {
        if text || value_next {
            value_next = false;
            words.push(word.clone());
            continue;
        }
        match word.as_str() {
            "--json" => *output = OutputMode::Json,
            "--jsonl" => *output = OutputMode::JsonLines,
            "--quiet" => *output = OutputMode::Quiet,
            _ => {
                text = word == "--";
                value_next = takes_value.contains(&word.as_str());
                words.push(word.clone());
            }
        }
    }
    words
}

/// The words after `cloud start-chat`. `stdin` reads the prompt for `--prompt -`.
pub(super) fn parse(
    words: &[String],
    stdin: impl FnOnce() -> Result<String, String>,
) -> Result<Parsed, UsageError> {
    let mut prompt = None;
    let mut agent = None;
    let mut model = None;
    let mut cwd = None;
    let mut from_folder = None;
    let mut environment = None;
    let mut provider = None;
    let (mut size, mut snapshot, mut team) = (None, None, None);
    let mut account = None;
    let mut connection = None;
    let mut name = None;
    let mut target = None;
    let mut wait = false;
    let mut make_room = false;
    let mut topic = None;
    let mut allow_large = false;
    let mut timings = false;
    let mut no_focus = false;
    let (mut chat_name, mut force) = (None, false);
    let mut timeout = DEFAULT_TIMEOUT;
    let mut timeout_given = false;
    let (mut effort, mut mode, mut no_folder) = (None, None, false);
    let (mut repo, mut reference) = (None, None);
    // The prompt came after `--`: text, so `-- -` is "-", not stdin.
    let mut literal = false;
    let mut index = 0;
    while index < words.len() {
        let Some(word) = words.get(index).map(String::as_str) else { break };
        let (flag, inline) = match word.split_once('=') {
            Some((flag, value)) if flag.starts_with("--") => (flag, Some(value.to_owned())),
            _ => (word, None),
        };
        let mut value = || -> Result<String, UsageError> {
            if let Some(value) = inline.clone() {
                return Ok(value);
            }
            index += 1;
            words
                .get(index)
                .cloned()
                .ok_or_else(|| UsageError::new(format!("{flag} needs a value")))
        };
        match flag {
            "-h" | "--help" => return Ok(Parsed::Help),
            "--prompt" | "-p" => prompt = Some(value()?),
            "--agent" => agent = Some(value()?),
            "--model" => model = Some(value()?),
            "--effort" => effort = Some(setting_word("--effort", &value()?)?),
            "--mode" => mode = Some(setting_word("--mode", &value()?)?),
            "--no-folder" => no_folder = true,
            "--cwd" => cwd = Some(value()?),
            "--from-folder" => from_folder = Some(value()?),
            "--environment" => environment = Some(value()?),
            "--provider" => provider = Some(provider_word(&value()?)?),
            "--size" => size = Some(size_word(&value()?)?),
            "--snapshot" => snapshot = Some(option_id("--snapshot", &value()?)?),
            "--team" => team = Some(option_id("--team", &value()?)?),
            "--account" => account = Some(value()?),
            "--connection" => connection = Some(connection_word(value()?)?),
            "--name" => name = Some(value()?),
            "--chat-name" => chat_name = Some(value()?),
            "--force" => force = true,
            "--target" => target = Some(value()?),
            "--topic" => topic = Some(super::chat_start::topic::address(&value()?)?),
            "--timeout" => {
                timeout = super::chat_send::timeout_value(&value()?)?.min(MAX_TIMEOUT);
                timeout_given = true;
            }
            "--wait" => wait = true,
            "--make-room" => make_room = true,
            "--allow-large" => allow_large = true,
            "--timings" => timings = true,
            "--no-focus" => no_focus = true,
            "--repo" => repo = Some(value()?.trim().to_owned()),
            "--ref" => reference = Some(value()?.trim().to_owned()),
            "--no-wait" => wait = false,
            // `-- TEXT`: the prompt, read as text even when it starts with `-`.
            "--" if inline.is_none() => match words.get(index.saturating_add(1)..) {
                Some([text]) if prompt.is_none() => {
                    prompt = Some(text.clone());
                    literal = true;
                    break;
                }
                _ => return Err(UsageError::new("-- takes one prompt, in place of --prompt")),
            },
            _ => return Err(UsageError::new(format!("unexpected argument {word:?}"))),
        }
        index += 1;
    }
    let prompt = match prompt.as_deref() {
        Some("-") if !literal => {
            Some(stdin().map_err(|error| UsageError::new(format!("--prompt -: {error}")))?)
        }
        Some(text) => Some(text.to_owned()),
        None => None,
    };
    if prompt.as_deref().is_some_and(|text| text.trim().is_empty()) {
        return Err(UsageError::new("--prompt is empty"));
    }
    let agent = agent.unwrap_or_else(|| "claude".to_owned());
    // `--agent claude/claude-haiku-5-5` is the claude harness on that model, as `acp ensure -m` reads it.
    let (agent, model) = match agent.split_once('/') {
        Some(_) if model.is_some() => {
            return Err(UsageError::new(format!(
                "--agent {agent:?} names a model, and so does --model: give one"
            )));
        }
        Some((harness, named)) => (harness.to_owned(), Some(named.to_owned())),
        None => (agent, model),
    };
    let model = model.map(|word| model_word(&word)).transpose()?;
    if agent.is_empty()
        || !agent
            .chars()
            .all(|ch| ch.is_ascii_lowercase() || ch.is_ascii_digit() || "._-".contains(ch))
    {
        return Err(UsageError::new(format!(
            "--agent {agent:?}: a harness id such as claude or codex"
        )));
    }
    if let Some(dir) = &cwd
        && !dir.starts_with('/')
    {
        return Err(UsageError::new(format!("--cwd {dir}: an absolute folder on the machine")));
    }
    // `--no-folder`: the composer's No folder, said outright: a fresh folder of the chat's own on
    // the machine (`~/chats/<chat>`), nothing copied. It is also what neither folder flag means.
    if no_folder && (cwd.is_some() || from_folder.is_some()) {
        return Err(UsageError::new(NO_FOLDER_WITH_FOLDER));
    }
    let repo = repo_ask(repo, reference, cwd.is_some() || from_folder.is_some() || no_folder)?;
    let from_folder = from_folder.map(|dir| local_folder(&dir, cwd.is_some())).transpose()?;
    let environment = match environment.map(|word| word.trim().to_owned()) {
        Some(word) if word.is_empty() => return Err(UsageError::new("--environment is empty")),
        environment => environment,
    };
    if account.as_deref().is_some_and(|scope| !scope.starts_with("user:")) {
        return Err(UsageError::new("--account user:ID|team:ID or user:ID|personal"));
    }
    if environment.is_some() && target.is_some() {
        return Err(UsageError::new(
            "--environment makes a new machine; not with --target, whose environment is set",
        ));
    }
    if provider.is_some() && target.is_some() {
        return Err(UsageError::new(
            "--provider makes a new machine; not with --target, whose provider cannot be verified",
        ));
    }
    if size.is_some() && target.is_some() {
        return Err(UsageError::new(
            "--size makes a new machine; not with --target, whose size is set (cmux vm resize)",
        ));
    }
    if snapshot.is_some()
        && (target.is_some()
            || name.is_some()
            || environment.is_some()
            || provider.is_some()
            || size.is_some())
    {
        return Err(UsageError::new(
            "--snapshot makes a new machine from that snapshot, with its size and disk: not with \
             --target, --name, --environment, --provider or --size",
        ));
    }
    let chat_name = match chat_name.map(|word| word.trim().to_owned()) {
        Some(name) => {
            acpmux::session_name::validate(&name)
                .map_err(|why| UsageError::new(format!("--chat-name {name:?}: {why}")))?;
            Some(ChatName { name, force })
        }
        None if force => {
            return Err(UsageError::new(
                "--force takes a chat name another chat holds: give it with --chat-name NAME",
            ));
        }
        None => None,
    };
    let machine = match (name, target) {
        (Some(_), Some(_)) => return Err(UsageError::new("give --name or --target, not both")),
        (Some(name), None) if name.trim().is_empty() => {
            return Err(UsageError::new("--name is empty"));
        }
        (Some(name), None) => Machine::Named(name.trim().to_owned()),
        (None, Some(target)) => {
            let id = super::vm_words::bare_id(&target);
            if id.is_empty() {
                return Err(UsageError::new("--target vm:VM_ID"));
            }
            Machine::Target(id.to_owned())
        }
        (None, None) => Machine::New,
    };
    Ok(Parsed::Run(Box::new(Request {
        prompt,
        agent,
        model,
        effort,
        mode,
        cwd,
        from_folder,
        environment,
        provider,
        size,
        snapshot,
        team,
        account,
        connection,
        machine,
        wait,
        timeout,
        make_room,
        topic,
        bounded: timeout_given,
        until: None,
        allow_large,
        timings,
        no_focus,
        repo,
        chat_name,
    })))
}

/// Refused: `--no-folder` with a folder.
pub(super) use setting_words::{
    NO_FOLDER_WITH_FOLDER, connection_word, model_word, setting_word, shell_quote,
};

/// One run of this binary: its exit code and what it printed.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub(super) struct Ran {
    pub code: i32,
    pub stdout: String,
    pub stderr: String,
}

/// How the steps run: this binary in a child process, or a fake in tests.
pub(super) trait Runner {
    fn cmux(&mut self, args: &[String]) -> Ran;
    fn pause(&mut self, duration: Duration);
    fn now(&mut self) -> Instant;
    /// Up to `max` for `id`'s pushed state to settle (vm_ready/state_push.rs): its status, else None. A runner
    /// that hears no pushes pauses `max`.
    fn wait_state(&mut self, id: &str, team: Option<&str>, max: Duration) -> Option<String> {
        let _ = (id, team);
        self.pause(max);
        None
    }
    /// A new machine's name: the run's prefix and 16 hex characters from the OS's random source, so it is another
    /// machine's only by a negligible chance ([`unused_name`] still refuses one that is).
    fn fresh_name(&mut self) -> String;
    /// [`Runner::cmux`], ended at `until` too (as well as at [`Runner::until`]): a child still running then is killed
    /// and answers `internal::bounded::PAST_DEADLINE` ([`fresh::START_BOUND`]). A runner that cannot bound a step
    /// runs it as [`Runner::cmux`].
    fn cmux_by(&mut self, args: &[String], until: Instant) -> Ran {
        let _ = until;
        self.cmux(args)
    }
    /// [`Runner::cmux_by`], whose `until` may move: when it comes with the child still running, `later` is asked
    /// (with this runner, for steps of its own), and a later instant it names is the child's new end, asked again
    /// when that one comes ([`fresh::Boot`]: a new machine still booting is waited on). A runner that cannot keep a
    /// child running while it asks runs it as [`Runner::cmux_by`].
    fn cmux_by_unless(
        &mut self,
        args: &[String],
        until: Instant,
        later: &mut dyn FnMut(&mut dyn Runner) -> Option<Instant>,
    ) -> Ran {
        let _ = later;
        self.cmux_by(args, until)
    }
    /// One line of progress while the run goes on (on stderr: never part of the answer), so a start that gives up a
    /// machine and tries another is never a silent wait.
    fn say(&mut self, _line: &str) {}
    /// The run reached the start mark `name` (start_stages.rs [`super::start_stages::MARKS`]); a runner that times
    /// nothing ignores it.
    fn stage(&mut self, _name: &str) {}
    /// The dial's own split of `machine`'s connect since this run began: the wait for the machine's daemon apart
    /// from the link ([`crate::carrier::link_split`]). None for a runner with no connect log (a test's).
    fn link_split(&mut self, _machine: &str) -> Option<crate::carrier::link_split::Split> {
        None
    }
    /// The wall clock, epoch ms: what a machine record's own times are read against. None for a runner whose clock
    /// is its own (a test's).
    fn wall_ms(&mut self) -> Option<u64> {
        None
    }
    /// A step starts (`cloud start-session`, `link send`, an app call), `at_ms` into the run: with `--json`, one
    /// `{"step", "at_ms"}` line on stderr (never part of the answer), so a start a caller kills mid-step left the
    /// step it stalled in as its last stderr line, never a silent wait. A runner that says nothing ignores it.
    fn step_begins(&mut self, _step: &str, _at_ms: u128) {}
    /// One app control call (`cloud.machine_stream`): its result, or the app's refusal. None: no app answered on a
    /// socket (a runner that reaches none).
    fn app(
        &mut self,
        _method: &str,
        _params: Value,
        _timeout: Duration,
    ) -> Option<Result<Value, Value>> {
        None
    }
    /// The deadline every step of this runner ends by, when it has one ([`SelfRunner::until`]): a step past it is
    /// not started, a child still running at it is killed, and a `cloud exec` gives the machine what is left of it
    /// as the remote command's own limit ([`exec`]). `None` (every runner but the carrier fault drill's): no bound
    /// beyond each step's own.
    fn until(&mut self) -> Option<Instant> {
        None
    }
    /// One wait on a chat tab's records over the machine's link stream `socket` ([`link_wait::observe`]).
    fn observe(
        &mut self,
        socket: &str,
        surface: u64,
        after: u64,
        wait: Duration,
    ) -> Result<Value, link_wait::Failure> {
        link_wait::observe(std::path::Path::new(socket), surface, after, wait)
    }
    /// `settings`, then the first prompt (its id and text), to a chat tab over the machine's link stream `socket`
    /// ([`link_wait::send`]).
    fn send_link(
        &mut self,
        socket: &str,
        surface: u64,
        settings: &[link_wait::Setting],
        prompt: Option<(&str, &str)>,
        wait: Duration,
    ) -> Result<Value, link_wait::SendFailure> {
        link_wait::send(std::path::Path::new(socket), surface, settings, prompt, wait)
    }
    /// The copy of `folder` (a `--from-folder`), estimated and decided (whole, first pass or seed)
    /// before any machine is made for it (link/sync_cli/estimate.rs): `null` when it could not be
    /// read, and the start goes on either way.
    fn estimate(&mut self, folder: &str) -> Value {
        crate::link::sync_cli::estimate::answer(std::path::Path::new(folder))
    }
}

pub(super) struct SelfRunner {
    globals: Vec<String>,
    global: GlobalArgs,
    /// The program each step runs: this binary (a test: a stand-in).
    exe: Option<std::path::PathBuf>,
    /// [`Runner::until`]: `None` for every caller but the carrier fault drill, which runs each step as before.
    until: Option<Instant>,
    /// The app's machine list just read for this start ([`app_machines`]): the answer to the start's first
    /// `cloud list-machines`, once, with no child. Every later read asks the app.
    listed: Option<Ran>,
    /// Where the connect log ended when this runner was made: its start's own dials come after
    /// ([`crate::carrier::link_split::mark`]).
    dial_mark: Option<u64>,
}

impl SelfRunner {
    pub(super) fn new(global: &GlobalArgs) -> Self {
        Self {
            globals: forwarded_globals(global),
            global: global.clone(),
            exe: None,
            until: None,
            listed: None,
            dial_mark: crate::carrier::link_split::mark(),
        }
    }

    /// The same runner, whose first `cloud list-machines` answers `listed` ([`SelfRunner::listed`]).
    pub(super) fn listed(mut self, listed: Option<Ran>) -> Self {
        self.listed = listed;
        self
    }

    /// The same runner, each of whose steps ends by `until` ([`Runner::until`]).
    pub(super) fn until(mut self, until: Instant) -> Self {
        self.until = Some(until);
        self
    }

    /// Runs `exe` instead of this binary (a test's stand-in `cmux`).
    #[cfg(all(test, target_os = "linux"))]
    pub(super) fn running(mut self, exe: std::path::PathBuf) -> Self {
        self.exe = Some(exe);
        self
    }
}

/// This binary as the runner of another command's steps (`cmux chat cd`, chat_cd.rs), reaching the same app.
pub(super) fn self_runner(global: &GlobalArgs) -> impl Runner {
    SelfRunner::new(global)
}

impl SelfRunner {
    /// This binary with `args` as one step, or the answer of a step that could not be made.
    fn step(&self, args: &[String]) -> Result<cmux_process::Command, Ran> {
        let exe = self.exe.clone().map_or_else(std::env::current_exe, Ok).map_err(|error| Ran {
            code: 127,
            stdout: String::new(),
            stderr: error.to_string(),
        })?;
        // A step reads the app's own words (vm_words.rs), whatever the command prints.
        let mut command = cmux_process::Command::new(exe);
        command.env(super::vm_words::STEP_ENV, "1").args(&self.globals).args(args);
        Ok(command)
    }
}

impl Runner for SelfRunner {
    fn link_split(&mut self, machine: &str) -> Option<crate::carrier::link_split::Split> {
        crate::carrier::link_split::since(self.dial_mark, machine)
    }

    fn wall_ms(&mut self) -> Option<u64> {
        let now = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).ok()?;
        u64::try_from(now.as_millis()).ok()
    }

    fn cmux(&mut self, args: &[String]) -> Ran {
        if self.listed.is_some() && args == list_machines().as_slice() {
            return self.listed.take().unwrap_or_default();
        }
        let mut command = match self.step(args) {
            Ok(command) => command,
            Err(ran) => return ran,
        };
        match self.until {
            None => match command.output() {
                Ok(output) => Ran {
                    code: output.status.code().unwrap_or(1),
                    stdout: String::from_utf8_lossy(&output.stdout).into_owned(),
                    stderr: String::from_utf8_lossy(&output.stderr).into_owned(),
                },
                Err(error) => Ran { code: 127, stdout: String::new(), stderr: error.to_string() },
            },
            Some(until) => internal::bounded::output_by(command, until),
        }
    }

    fn cmux_by(&mut self, args: &[String], until: Instant) -> Ran {
        match self.step(args) {
            Ok(command) => internal::bounded::output_by(
                command,
                self.until.map_or(until, |own| own.min(until)),
            ),
            Err(ran) => ran,
        }
    }

    fn cmux_by_unless(
        &mut self,
        args: &[String],
        until: Instant,
        later: &mut dyn FnMut(&mut dyn Runner) -> Option<Instant>,
    ) -> Ran {
        let command = match self.step(args) {
            Ok(command) => command,
            Err(ran) => return ran,
        };
        // Never past the runner's own deadline, however far `later` moves it.
        let own = self.until;
        let cap = move |at: Instant| own.map_or(at, |own| own.min(at));
        internal::bounded::output_by_unless(command, cap(until), &mut || later(self).map(cap))
    }

    fn say(&mut self, line: &str) {
        match self.global.output {
            OutputMode::Human => eprintln!("{line}"),
            _ => eprintln!("{}", json!({"progress": line})),
        }
    }

    fn step_begins(&mut self, step: &str, at_ms: u128) {
        if !matches!(self.global.output, OutputMode::Human) {
            eprintln!("{}", json!({"step": step, "at_ms": at_ms}));
        }
    }

    fn pause(&mut self, duration: Duration) {
        std::thread::sleep(duration);
    }

    #[cfg(unix)]
    fn wait_state(&mut self, id: &str, team: Option<&str>, max: Duration) -> Option<String> {
        super::vm_ready::state_push::wait(&self.global, id, team, max)
    }

    fn now(&mut self) -> Instant {
        Instant::now()
    }

    fn until(&mut self) -> Option<Instant> {
        self.until
    }

    fn estimate(&mut self, folder: &str) -> Value {
        let Ok(estimate) = crate::link::sync_cli::estimate::of_folder(std::path::Path::new(folder))
        else {
            return Value::Null;
        };
        // Said before the machine is asked for: a wait that follows is the machine's or the copy's,
        // never a silent one (stderr; the answer carries it too).
        match self.global.output {
            OutputMode::Human => eprintln!("{}", estimate.words()),
            _ => eprintln!("{}", json!({"estimate": estimate.json()})),
        }
        estimate.json()
    }

    fn fresh_name(&mut self) -> String {
        fresh_machine_name()
    }

    fn app(
        &mut self,
        method: &str,
        params: Value,
        timeout: Duration,
    ) -> Option<Result<Value, Value>> {
        // A runner with a deadline asks nothing past it, and its request stops there however long the app keeps
        // answering its liveness ping (`request_by`).
        if self.until.is_some_and(|until| Instant::now() >= until) {
            return Some(Err(internal::bounded::past_deadline()));
        }
        let mut stream = super::app::connect_command(&self.global).ok()?;
        super::app::request_by(&mut stream, method, params, timeout, self.until).ok()
    }
}

/// What the command answers: the result object, or an error object and its exit code.
#[derive(Debug, PartialEq)]
pub(super) enum Outcome {
    Done(Value),
    Failed { error: Value, exit: i32 },
}

fn failed(code: &str, message: impl Into<String>, details: Value, exit: i32) -> Outcome {
    Outcome::Failed {
        error: json!({"code": code, "message": message.into(), "details": details,
                      "retryable": false}),
        exit,
    }
}

/// A step's printed JSON: the whole text, or else its last line that is JSON.
pub(super) fn step_json(text: &str) -> Option<Value> {
    let text = text.trim();
    serde_json::from_str::<Value>(text).ok().or_else(|| {
        text.lines().rev().find_map(|line| serde_json::from_str::<Value>(line.trim()).ok())
    })
}

/// The app's answer to one `--json` step: its `result`, or its error object.
pub(super) fn step_result(ran: &Ran) -> Result<Value, Value> {
    let parsed = step_json;
    if ran.code == 0
        && let Some(value) = parsed(&ran.stdout)
    {
        return Ok(value.get("result").cloned().unwrap_or(value));
    }
    let error = parsed(&ran.stderr)
        .or_else(|| parsed(&ran.stdout))
        .filter(|value| value.get("code").is_some() || value.get("message").is_some())
        .unwrap_or_else(|| {
            let text = if ran.stderr.trim().is_empty() { &ran.stdout } else { &ran.stderr };
            json!({"code": "step.failed", "message": text.trim()})
        });
    Err(error)
}

/// The command that asks for this again, for a pending start or a person's answer.
pub(super) fn again_command(request: &Request, machine: &Machine) -> String {
    let mut words = vec!["cmux cloud start-chat".to_owned()];
    match machine {
        Machine::Named(name) => words.push(format!("--name {}", shell_quote(name))),
        Machine::Target(id) => words.push(format!("--target machine:{}", shell_quote(id))),
        Machine::New => {}
    }
    // A machine already made keeps the environment it has.
    if let Some(environment) =
        request.environment.as_ref().filter(|_| !matches!(machine, Machine::Target(_)))
    {
        words.push(format!("--environment {}", shell_quote(environment)));
    }
    if let Some(provider) =
        request.provider.as_ref().filter(|_| !matches!(machine, Machine::Target(_)))
    {
        words.push(format!("--provider {}", shell_quote(provider)));
    }
    // A machine already made keeps its size; a restore not yet made is asked again.
    if let Some(size) = request.size.as_ref().filter(|_| !matches!(machine, Machine::Target(_))) {
        words.push(format!("--size {size}"));
    }
    if let Some(snapshot) =
        request.snapshot.as_ref().filter(|_| !matches!(machine, Machine::Target(_)))
    {
        words.push(format!("--snapshot {}", shell_quote(snapshot)));
    }
    if let Some(team) = &request.team {
        words.push(format!("--team {}", shell_quote(team)));
    }
    if request.agent != "claude" {
        words.push(format!("--agent {}", request.agent));
    }
    if let Some(model) = &request.model {
        words.push(format!("--model {}", shell_quote(model)));
    }
    if let Some(connection) = &request.connection {
        words.push(format!("--connection {}", shell_quote(connection)));
    }
    if let Some(effort) = &request.effort {
        words.push(format!("--effort {}", shell_quote(effort)));
    }
    if let Some(mode) = &request.mode {
        words.push(format!("--mode {}", shell_quote(mode)));
    }
    if let Some(cwd) = &request.cwd {
        words.push(format!("--cwd {}", shell_quote(cwd)));
    }
    if let Some(folder) = &request.from_folder {
        words.push(format!("--from-folder {}", shell_quote(folder)));
    }
    // The prompt may be private: the command names where it goes, not what it says.
    if request.prompt.is_some() {
        words.push("--prompt TEXT".to_owned());
    }
    if request.wait {
        words.push("--wait".to_owned());
    }
    if request.no_focus {
        words.push("--no-focus".to_owned());
    }
    if let Some(chat) = &request.chat_name {
        words.push(format!("--chat-name {}", shell_quote(&chat.name)));
        if chat.force {
            words.push("--force".to_owned());
        }
    }
    words.push("--json".to_owned());
    words.join(" ")
}

/// Whether an app error is the cmux account being signed out. A harness's own sign-in (acpmux's `auth.*`
/// kinds, "Claude is not signed in here") is the machine's agent, never this account: `cmux cloud sign-in`
/// does not fix it, so it keeps its own error. Beside the codes, only the app's own refusal
/// (`CloudStrings.signInFirst`) is read from the message.
fn signed_out(error: &Value) -> bool {
    let code = at(error, "code").as_str().unwrap_or_default();
    let harness = |key: &str| at(error, key).as_str().is_some_and(|k| k.starts_with("auth."));
    if harness("errorKind")
        || harness("error_kind")
        || (code.starts_with("auth.") && code != "auth.required")
    {
        return false;
    }
    let message = at(error, "message").as_str().unwrap_or_default().to_lowercase();
    code.contains("signed_out")
        || code.contains("not_signed_in")
        || code == "auth.required"
        || message.contains("sign in to use cloud")
        || message.contains("cmux cloud sign-in")
        || message.contains("cmux login")
}

/// Where a start the app answered `pending` for is stuck, read from the app's own machine list
/// (`cloud list-machines`, `CloudHandlers+List.swift`): the listed machine's status, or its
/// create still on the way (`creating` rows: `name`, `status` `creating` or `failed`, `reason`),
/// or neither. A machine that is listed and running is waiting on its link (the machine's
/// acpmux), not on the provider.
#[derive(Debug, Default, PartialEq)]
pub(super) struct StartStage {
    pub(super) machine_id: Option<String>,
    pub(super) status: Option<String>,
    pub(super) creating: bool,
    pub(super) listed: bool,
    /// Why the create failed, as the app's `creating` row says.
    pub(super) reason: Option<String>,
    /// The machine list could not be read.
    pub(super) unread: bool,
}

impl StartStage {
    /// The machine will not come up: asking again cannot help.
    pub(super) fn is_final(&self) -> bool {
        matches!(self.status.as_deref(), Some("failed" | "destroyed" | "deleting" | "deleted"))
    }

    pub(super) fn describe(&self) -> String {
        let base = match (self.listed, self.status.as_deref()) {
            (_, Some("failed")) if self.creating => "the machine's create failed".to_owned(),
            (_, Some("failed")) => "the machine failed".to_owned(),
            (true, Some("running")) => {
                "the machine is running; waiting for the link to its agent daemon".to_owned()
            }
            (true, Some(status)) => format!("the machine is {status}"),
            (true, None) => "the machine is listed with no status".to_owned(),
            (false, _) if self.creating => "the create request is still in flight".to_owned(),
            (false, _) if self.unread => {
                "unknown (the app's machine list could not be read)".to_owned()
            }
            (false, _) => "the machine is not in the app's machine list yet".to_owned(),
        };
        match &self.reason {
            Some(reason) => format!("{base}: {reason}"),
            None => base,
        }
    }

    fn json(&self) -> Value {
        json!({"describe": self.describe(), "machine_id": self.machine_id, "status": self.status,
               "creating": self.creating, "listed": self.listed, "reason": self.reason})
    }
}

/// Reads [`StartStage`] for the machine a pending `start-session` names (by id, else by name).
pub(super) fn start_stage(runner: &mut dyn Runner, started: &Value) -> StartStage {
    let id = at(started, "machine_id").as_str().map(str::to_owned);
    let name = at(started, "machine_name").as_str().map(str::to_owned);
    let Ok(listed) = step_result(&runner.cmux(&words(&["cloud", "list-machines", "--json"])))
    else {
        return StartStage { machine_id: id, unread: true, ..StartStage::default() };
    };
    let row = at(&listed, "machines").as_array().into_iter().flatten().find(|row| {
        id.as_deref().is_some_and(|id| at(row, "machine_id").as_str() == Some(id))
            || name.as_deref().is_some_and(|name| at(row, "title").as_str() == Some(name))
    });
    if let Some(row) = row {
        return StartStage {
            machine_id: at(row, "machine_id").as_str().map(str::to_owned).or(id),
            status: at(row, "status").as_str().map(str::to_owned),
            listed: true,
            // A failed machine's own error (`list-machines`' `error`), e.g. the VM API's machine cap;
            // else a create the server still retries (`pending_error`), e.g. the provider's VM
            // start capacity, so a pending start names why instead of only waiting out its time.
            reason: at(row, "error")
                .get("message")
                .or_else(|| at(row, "pending_error").get("message"))
                .and_then(Value::as_str)
                .map(str::to_owned),
            ..StartStage::default()
        };
    }
    // A create on its way names the machine it asks for; a nameless one (the server picks the
    // name) is this start's only when it is the only create on its way.
    let creations: Vec<&Value> = at(&listed, "creating").as_array().into_iter().flatten().collect();
    let creation = creations
        .iter()
        .find(|row| name.as_deref().is_some_and(|name| at(row, "name").as_str() == Some(name)))
        .or_else(|| match creations.as_slice() {
            [only] if at(only, "name").is_null() => Some(only),
            _ => None,
        });
    StartStage {
        machine_id: id,
        status: creation.and_then(|row| at(row, "status").as_str().map(str::to_owned)),
        creating: creation.is_some(),
        reason: creation.and_then(|row| at(row, "reason").as_str().map(str::to_owned)),
        ..StartStage::default()
    }
}

/// `--timeout` as one deadline from the command's start, for a `--wait` with a prompt or a `--timeout` given (none
/// otherwise: the default bounds only a turn waited on). Every step that does I/O or pauses checks it first and gets at
/// most what is left of it; a step that answers after it is a timeout, never a success.
#[derive(Clone, Copy, Debug)]
pub(super) struct Deadline(Option<Instant>);

impl Deadline {
    pub(super) fn of(request: &Request, began: Instant) -> Self {
        if let Some(until) = request.until {
            return Self(Some(until));
        }
        let bounded = request.bounded || (request.wait && request.prompt.is_some());
        Self(bounded.then(|| began.checked_add(request.timeout).unwrap_or(began)))
    }

    /// What is left of it; `None` with no deadline.
    pub(super) fn left(self, runner: &mut dyn Runner) -> Option<Duration> {
        self.0.map(|end| end.saturating_duration_since(runner.now()))
    }

    /// Whether it bounds anything (`--wait` with a prompt, or `--timeout` given).
    pub(super) fn is_bounded(self) -> bool {
        self.0.is_some()
    }

    pub(super) fn passed(self, runner: &mut dyn Runner) -> bool {
        self.left(runner).is_some_and(|left| left.is_zero())
    }

    /// `own`, or what is left when that is less.
    pub(super) fn bound(self, runner: &mut dyn Runner, own: Duration) -> Duration {
        self.left(runner).map_or(own, |left| left.min(own))
    }
}

/// The code an upload past the deadline fails with (`upload_prompt`): the caller answers it as a start out of time.
const OUT_OF_TIME: &str = "cloud.start_pending";

/// The deadline passed before the prompt was sent: nothing more starts or is sent, and `machine` (one made so far,
/// or the chat's) is there for the same ask again. `answer` holds the chat's ids once it started.
fn out_of_time(request: &Request, machine: &Machine, answer: Value) -> Outcome {
    out_of_time_again(request, again_command(request, machine), machine, answer)
}

/// [`out_of_time`] with `again` as the command to ask again.
fn out_of_time_again(
    request: &Request,
    again: String,
    machine: &Machine,
    answer: Value,
) -> Outcome {
    let machine_id = if let Machine::Target(id) = machine { json!(id) } else { Value::Null };
    failed(
        OUT_OF_TIME,
        format!(
            "--timeout ({}s) ran out before the prompt was sent, so nothing was sent. Run it again: {again}",
            request.timeout.as_secs()
        ),
        json!({"again": again, "machine_id": machine_id, "answer": answer}),
        75,
    )
}

/// What [`steps`] got to, for the answer [`run`] gives when a step answered after the deadline.
#[derive(Debug, Default)]
struct Progress {
    /// The machine id this run made, once it has one.
    made: Option<String>,
    /// The machine the command to ask again names, once the run has one.
    machine: Option<Machine>,
    /// The chat's machine id, session and answer so far, once a chat started.
    chat: Option<(String, String, Value)>,
    /// The prompt is on its way to the machine, or there: the send ran.
    sending: bool,
    /// The name this run gave its own `cloud new-machine`, once the app took that create: a rerun names it (in
    /// `machine` too), so a create still on its way with no machine id yet is found by name, never made twice.
    created: Option<String>,
    /// That create's `creation_id`, when the app answered it pending with no machine id.
    creation: Option<String>,
    /// The command to ask again when it is not a start (`cmux chat send SESSION`'s own send, [`send_to`]).
    again: Option<String>,
    /// The newest turn before the send, once the send answered: the timeout's `cloud chat status --after`.
    baseline: Option<u64>,
}

impl Progress {
    /// [`out_of_time`], with this run's own command to ask again when it has one.
    fn out_of_time(&self, request: &Request, machine: &Machine, answer: Value) -> Outcome {
        match &self.again {
            Some(again) => out_of_time_again(request, again.clone(), machine, answer),
            None => out_of_time(request, machine, answer),
        }
    }

    /// The request to ask again: once the app took this run's create, that machine has its environment. A create
    /// with no answer keeps it: a rerun of the name then finds the create, or makes it in the environment.
    fn rerun(&self, request: &Request) -> Request {
        let environment = if self.created.is_some() { None } else { request.environment.clone() };
        let provider = if self.created.is_some() { None } else { request.provider.clone() };
        let size = if self.created.is_some() { None } else { request.size.clone() };
        let snapshot = if self.created.is_some() { None } else { request.snapshot.clone() };
        Request { environment, provider, size, snapshot, ..request.clone() }
    }

    /// The deadline passed during a step: that phase's timeout, whatever the step answered. Before the prompt may
    /// have reached the machine, `cloud.start_pending`; once it may have, `chat.wait_timeout` on the chat's session
    /// or, with no session, `cloud.start_pending` that says it may be there.
    fn late(&self, request: &Request) -> Outcome {
        let request = &self.rerun(request);
        let machine = self.machine.clone().unwrap_or_else(|| request.machine.clone());
        match (&self.chat, self.sending) {
            (Some((machine_id, session, answer)), true) => {
                wait_timeout(request, machine_id, session, self.baseline, answer.clone())
            }
            (None, true) => {
                let again = again_command(request, &machine);
                let id = if let Machine::Target(id) = &machine { id.as_str() } else { "ID" };
                failed(
                    OUT_OF_TIME,
                    format!(
                        "--timeout ({}s) ran out while the prompt was on its way, and it may have reached the \
                         machine: see its sessions with: cmux cloud exec --target machine:{id} --command \
                         '{GUEST_CMUX} acp ls', and only if it is not there run: {again}",
                        request.timeout.as_secs()
                    ),
                    json!({"again": again, "machine_id": id, "sent": "unknown"}),
                    75,
                )
            }
            (chat, false) => self.out_of_time(
                request,
                &machine,
                chat.as_ref().map_or(Value::Null, |c| c.2.clone()),
            ),
        }
    }
}

/// Runs the steps (module docs) and answers the outcome. An answer on a machine this run made itself says
/// `new_machine: true`: its own `cloud new-machine`, or a `start-session --name` of the fresh name no machine had. A
/// failure after that says it in `details` (`machine_id`, `new_machine: true`). A caller (the start matrix) may
/// delete that machine as its own; no other answer is proof of that.
///
/// A step that answered after the `--timeout` deadline ends the run as that phase's timeout ([`Progress::late`]),
/// whatever it answered: one check here, after every step, instead of one after each call.
pub(super) fn run(runner: &mut dyn Runner, request: &Request) -> Outcome {
    let began = runner.now();
    // `CMUX_CLOUD_FAULT` (start_fault.rs, unset by default): the probe's fault drill answers that class's error in
    // place of this start, so the table below is measured on it against production.
    let outcome = start_fault::take()
        .map_or_else(|| run_once(runner, request), |class| start_fault::error(class, request));
    // Every failure goes through the one recovery table (recover.rs): a new machine this run made that never came
    // up starts on a fresh one (fresh.rs), a machine still starting is started on again within the deadline, and
    // `--make-room` frees a machine at a cap. A class with no action is the person's, unchanged.
    let outcome = recover::recover(runner, request, began, outcome);
    // One trace id per start, from tap to first text (start_stages.rs `traced`).
    super::start_stages::traced(super::account_limit::explain_outcome(outcome, &request.agent))
}

/// Whether a machine step was refused because no such machine is left (an app action's `not_found` too).
fn machine_gone(error: &Value) -> bool {
    matches!(
        at(error, "code").as_str(),
        Some("cloud.machine.not_found" | "vm_not_found" | "not_found")
    )
}

fn run_once(runner: &mut dyn Runner, request: &Request) -> Outcome {
    let deadline = Deadline::of(request, runner.now());
    let mut progress = Progress::default();
    let began_wall = runner.wall_ms();
    let mut timed = Timed::new(runner);
    let mut outcome = steps(&mut timed, request, deadline, &mut progress);
    // Rollback follows a definitive refusal. Its receipt must survive a deadline crossed
    // during deletion, rather than suggesting the caller retry on a machine we just deleted.
    let rolled_back = matches!(&outcome, Outcome::Failed { error, .. }
        if error.pointer("/details/cleanup").is_some());
    if deadline.passed(&mut timed) && !rolled_back && !waited_out(&outcome) {
        outcome = progress.late(request);
        // The step the deadline passed in, by name, so a stall says where it stalled (cloud.start_pending's
        // message and `details.stopped_at`), never only that time ran out.
        if let (Some(stopped), Outcome::Failed { error, .. }) = (timed.stopped_at(), &mut outcome) {
            let step = at(&stopped, "step").as_str().unwrap_or_default().to_owned();
            let secs = at(&stopped, "running_ms").as_u64().unwrap_or_default() / 1000;
            if let Some(message) = error.get("message").and_then(Value::as_str) {
                let message = format!("{message} (stopped in `{step}`, {secs}s into it)");
                error["message"] = json!(message);
            }
            if let Some(details) = error.get_mut("details").and_then(Value::as_object_mut) {
                details.insert("stopped_at".to_owned(), stopped);
            }
        }
    }
    if let (Some(id), Outcome::Done(answer)) = (progress.made.as_deref(), &mut outcome)
        && at(answer, "machine_id").as_str() == Some(id)
    {
        answer.set("new_machine", json!(true));
    }
    // Where it ran, in `--on`'s words: `cmux chat --on cloud` lets cmux Cloud choose, and a script
    // reads the choice here rather than assuming a kind of place (chat_start.rs).
    if let Outcome::Done(answer) = &mut outcome
        && let Some(id) = at(answer, "machine_id").as_str().map(str::to_owned)
    {
        answer.set("placement", json!(format!("vm:{id}")));
    }
    // The stage trace (cmuxterm-hq#7415): each step's start and length, on a reply and on a failure alike.
    let stages = timed.stages();
    match &mut outcome {
        Outcome::Done(answer) => {
            // The named marks, as cloud-journey.ts names them (start_stages.rs); `reply` once a turn's end was read.
            // The connect, as its own dials split it: the wait for the machine's daemon is not the link's time.
            let machine = at(answer, "machine_id").as_str().map(str::to_owned);
            let link = machine.as_deref().and_then(|id| timed.link_split(id));
            let mut marks =
                super::start_stages::chat(&stages, &timed.marks, answer, link.as_ref());
            let now = timed.now();
            if answer.get("turn").is_some() || answer.get("reply").is_some() {
                marks.mark("reply", now);
            }
            // When the provider said a machine made here runs, read after the run's end (`now`), so the read is in
            // no stage: `created` alone is the machine's record, not a machine that runs.
            if request.timings
                && answer.get("new_machine") == Some(&json!(true))
                && let (Some(id), Some(began)) = (machine.as_deref(), began_wall)
                && let Some(since) = running_since_ms(&mut timed, id)
            {
                marks.set("running", super::start_stages::running_at(since, began));
            }
            if let Some(link) = link {
                answer.set("link", link.json());
            }
            answer.set("stages", marks.finish(now));
            answer.set("stages_ms", stages);
        }
        Outcome::Failed { error, .. } => {
            if let Some(details) = error.get_mut("details").and_then(Value::as_object_mut) {
                details.insert("stages_ms".to_owned(), stages);
                // A create still on its way: its id, and the name a rerun finds it by.
                if let Some(creation) = &progress.creation {
                    details.entry("creation_id").or_insert_with(|| json!(creation));
                    if let Some(name) = &progress.created {
                        details.entry("machine_name").or_insert_with(|| json!(name));
                    }
                }
                // A failure names its new machine for caller cleanup only when rollback has not deleted it.
                let deleted =
                    details.get("cleanup").and_then(|c| c.get("deleted")) == Some(&json!(true));
                // Unlike a same-name create already in flight, this run's accepted create
                // proves its provider choice. Recovery can safely pin that surviving machine.
                if progress.created.is_some() && !deleted {
                    details.insert("creation_accepted".to_owned(), json!(true));
                }
                if let Some(id) = progress.made.as_ref().filter(|_| !deleted) {
                    details.insert("machine_id".to_owned(), json!(id));
                    details.insert("new_machine".to_owned(), json!(true));
                }
            }
        }
    }
    outcome
}

/// The `stages_detail_ms` object a step's app answer carries: every clock's step, the machine's phases and the
/// total (an app that reports none, or a failed step: None).
fn app_detail(ran: &Ran) -> Option<Value> {
    if ran.code != 0 || !ran.stdout.contains("stages_detail_ms") {
        return None;
    }
    step_result(ran).ok()?.get("stages_detail_ms").filter(|value| value.is_object()).cloned()
}

/// The `stages_ms` an app step answered with (on a success or in a failure's `details`): a list of
/// `{step, ms}`, as `cloud start-session` reports the app's own steps. Anything else is no split.
fn app_stages(ran: &Ran) -> Option<Value> {
    let answer = match step_result(ran) {
        Ok(result) => result,
        Err(error) => error.get("details").cloned().unwrap_or(Value::Null),
    };
    answer.get("stages_ms").filter(|stages| stages.is_array()).cloned()
}

/// [`run`]'s steps; `progress` is what they got to. `--timeout` is one deadline from the start: the list, a new
/// machine, the start, the upload, the send and the wait each start only before it and get what is left
/// of it, never a `--timeout` of their own.
fn steps(
    runner: &mut dyn Runner,
    request: &Request,
    deadline: Deadline,
    progress: &mut Progress,
) -> Outcome {
    let began = runner.now();
    // 1. Signed in, and the machine names in use.
    let mut listed = match step_result(&runner.cmux(&words(&["cloud", "list-machines", "--json"])))
    {
        Ok(listed) => listed,
        Err(error) => return app_failure(error),
    };
    if request.configures_machine() || !matches!(request.machine, Machine::Target(_)) {
        listed = loaded_list(runner, listed, deadline);
    }
    if listed.pointer("/account/signed_in") == Some(&Value::Bool(false)) {
        return failed(
            "cloud.signed_out",
            "cmux is signed out: run `cmux login`, then this command again",
            json!({"sign_in": "cmux login"}),
            1,
        );
    }
    if let Err(outcome) = on_account(request, &listed, None) {
        return outcome;
    }
    if let Err(outcome) = on_team(request, &listed) {
        return outcome;
    }
    // The folder's copy is estimated and decided (whole, first pass or seed) before any machine
    // exists: `--environment` makes one next, and `cloud start-session` may (Leo's 2026-11-10 start
    // at ~/Projects began a 20 GB copy after a machine was already leased).
    let estimate = request.from_folder.as_deref().map(|folder| runner.estimate(folder));
    // 2. The chat's machine: one made in --environment first, else the one asked for.
    // A `--cwd` on a machine that already exists may be a repository its bootstrap is still cloning
    // (`cloud new-machine --repo`): wait for the clone rather than fail "cwd is not a directory" (clone_wait.rs).
    let existing = match &request.machine {
        Machine::Target(id) => Some(id.clone()),
        Machine::Named(name) => at(&listed, "machines")
            .as_array()
            .into_iter()
            .flatten()
            .find(|row| at(row, "title").as_str() == Some(name.as_str()))
            .and_then(|row| at(row, "machine_id").as_str().map(str::to_owned)),
        Machine::New => None,
    };
    // `--environment` always makes a new machine (in_configuration refuses an existing name first), so it has
    // no folder of an earlier bootstrap to wait for. A `--name` still being made is waited on until it is
    // listed, then checked like any machine.
    if !request.configures_machine()
        && let Some(cwd) = &request.cwd
    {
        let machine = match (existing, &request.machine) {
            (Some(id), _) => Some(id),
            (None, Machine::Named(name)) => {
                match clone_wait::created(runner, request, name, deadline, &mut listed, began) {
                    Ok(id) => id,
                    Err(outcome) => return outcome,
                }
            }
            (None, _) => None,
        };
        if let Some(machine) = machine {
            // A wait that answers past the deadline is `run`'s late answer: it names the machine waited on.
            progress.machine = Some(Machine::Target(machine.clone()));
            if let Some(outcome) =
                clone_wait::wait(runner, request, &machine, cwd, deadline, &listed, began)
            {
                return outcome;
            }
        }
    }
    let mut wanted = request.machine.clone();
    if request.configures_machine() && deadline.passed(runner) {
        return out_of_time(request, &request.machine, Value::Null);
    }
    if request.snapshot.is_some() {
        match restored(runner, request, &listed, progress) {
            Ok(id) => {
                runner.stage("created");
                wanted = Machine::Target(id);
            }
            Err(outcome) => return outcome,
        }
    } else if request.configures_machine() {
        match in_configuration(runner, request, &listed, deadline, progress) {
            Ok(id) => {
                runner.stage("created");
                progress.made = Some(id.clone());
                progress.machine = Some(Machine::Target(id.clone()));
                wanted = Machine::Target(id);
            }
            Err(outcome) => return outcome,
        }
    }
    // A name whose create is still on its way (a rerun of a pending create): `start-session --name` does not
    // see it, so it would make a second machine.
    if let (None, Machine::Named(name)) = (&request.environment, &wanted)
        && let Err(outcome) = in_flight(&listed, name)
    {
        return outcome;
    }
    // The fresh name a new machine gets (no listed machine or create has it).
    let mut fresh = None;
    let machine = match &wanted {
        Machine::New => {
            let name = match unused_name(runner, &listed) {
                Ok(name) => name,
                Err(outcome) => return outcome,
            };
            fresh = Some(name.clone());
            Machine::Named(name)
        }
        other => other.clone(),
    };
    let own = fresh::own(fresh.as_ref(), request, &machine, &listed);
    progress.machine = Some(machine.clone());
    // A turn to wait on and no time left for it: nothing starts, and a machine made so far
    // is there for the same ask again.
    if deadline.passed(runner) {
        return out_of_time(request, &machine, Value::Null);
    }

    // 3. The machine and the chat.
    let mut start = vec!["cloud".to_owned(), "start-session".to_owned()];
    match &machine {
        Machine::Named(name) => start.extend(["--name".to_owned(), name.clone()]),
        Machine::Target(id) => start.extend(["--target".to_owned(), format!("machine:{id}")]),
        // Named above.
        Machine::New => {}
    }
    start.extend(["--agent".to_owned(), request.agent.clone()]);
    if let Some(model) = &request.model {
        start.extend(["--model".to_owned(), model.clone()]);
    }
    if let Some(connection) = &request.connection {
        start.extend(["--connection".to_owned(), connection.clone()]);
    }
    if let Some(cwd) = &request.cwd {
        start.extend(["--cwd".to_owned(), cwd.clone()]);
    }
    if let Some(folder) = &request.from_folder {
        start.extend(["--from-folder".to_owned(), folder.clone()]);
    }
    if request.no_focus {
        start.push("--no-focus".to_owned());
    }
    start.push("--json".to_owned());
    // On `own`, the start is bounded and a stuck machine is given up (fresh.rs); a
    // `--from-folder` start's copy runs inside the step, so only the app's own stuck answer counts there.
    // A machine still booting at the bound (a cold create: no spare) is waited on while it boots (fresh::Boot).
    let mut boot = own
        .as_ref()
        .filter(|_| request.from_folder.is_none())
        .map(|name| fresh::Boot::new(runner, name, deadline));
    let ran = match &mut boot {
        Some(boot) => {
            let until = boot.until;
            runner.cmux_by_unless(&start, until, &mut |runner| boot.later(runner))
        }
        None => runner.cmux(&start),
    };
    if let Some(name) = &own
        && let Some(stuck) = fresh::stuck(runner, &ran, boot.as_ref(), name, deadline)
    {
        return stuck;
    }
    let started = match step_result(&ran) {
        Ok(started) => started,
        Err(error) => {
            let asked = at(&error, "message").clone();
            let error = match &fresh {
                Some(name) => unmade_fresh_retry(runner, error, name, request),
                None => error,
            };
            let no_machine = progress.made.is_none() && at(&error, "message") != &asked;
            let refused = start_refused(error, &listed, request);
            // The rewritten retry already proves no machine has this run's fresh name.
            if no_machine {
                return refused;
            }
            return fresh::release_refused(
                runner,
                fresh.as_deref(),
                progress.made.as_deref(),
                refused,
                deadline,
            );
        }
    };
    if at(&started, "pending").as_bool() == Some(true) {
        return start_pending(runner, request, &machine, &started, &listed, deadline);
    }
    let (Some(machine_id), Some(session)) =
        (at(&started, "machine_id").as_str(), at(&started, "session_id").as_str())
    else {
        return failed(
            "cloud.start_incomplete",
            "cloud start-session answered without a machine_id and session_id",
            json!({"answer": started}),
            1,
        );
    };
    if fresh.is_some() && at(&started, "machine_name").as_str() == fresh.as_deref() {
        progress.made = Some(machine_id.to_owned());
    }
    super::last_chat::remember(session, Some(machine_id));
    let mut answer = json!({
        "machine_id": machine_id,
        "machine_name": at(&started, "machine_name"),
        "target": format!("machine:{machine_id}"),
        "session_id": session,
        "workspace_id": at(&started, "workspace_id"),
        "tab_id": at(&started, "tab_id"),
        "host": at(&started, "host"),
        "agent": request.agent,
        "folder": folder_kind(request.cwd.as_deref(), request.from_folder.as_deref()),
        "follow_up": follow_ups(machine_id, session),
    });
    if let Some(cwd) = &request.cwd {
        answer.set("cwd", json!(cwd));
    }
    if let Some(model) = &request.model {
        answer.set("model", json!(model));
    }
    if let Some(effort) = &request.effort {
        answer.set("effort", json!(effort));
    }
    if let Some(mode) = &request.mode {
        answer.set("mode", json!(mode));
    }
    if let Some(estimate) = estimate {
        answer.set("estimate", estimate);
    }
    // How the machine came (a warm spare, made fresh, or one that already existed), when the start said:
    // a lane's readback proves a spare claim from it (direct.rs `spare_origin`).
    if let Some(origin) = started.get("machine_origin").filter(|v| v.is_object()) {
        answer.set("machine_origin", origin.clone());
    }
    progress.machine = Some(Machine::Target(machine_id.to_owned()));
    progress.chat = Some((machine_id.to_owned(), session.to_owned(), answer.clone()));
    // With `--account`: the machine is that account's before anything is sent to it. A refusal names
    // the account the app is on (`app_account`); start-chat deletes nothing, since it cannot prove it
    // made the machine: the caller (a Run's cleanup) deletes its own machine by its own name there.
    if let Err(outcome) = machine_on_account(runner, request, machine_id, deadline) {
        return outcome;
    }
    // The composer's effort and mode picks go on the session before anything is sent to it. A start with a prompt
    // and no `--name` sends them in the prompt's own link round trip ([`send_prompt`]); `--name` (named by the same
    // exec) or no prompt sets them here.
    let tab = internal::chat_tab(&started);
    if request.chat_name.is_some() || request.prompt.is_none() {
        match apply_settings(runner, request, machine_id, session, tab, &answer, deadline) {
            Err(outcome) => return outcome,
            Ok(applied) => {
                if let Some(route) = applied.route {
                    answer.set("settings_route", json!(route));
                }
                if let Some(name) = applied.chat_name {
                    answer.set("chat_name", json!(name));
                    progress.chat =
                        Some((machine_id.to_owned(), session.to_owned(), answer.clone()));
                }
            }
        }
    }
    // `--repo`: the clone, and the chat in it, before anything is sent (in_clone).
    let (session, tab) = match &request.repo {
        Some(repo) => match in_clone(runner, machine_id, session, repo, &mut answer, deadline) {
            Ok(moved) => {
                progress.chat = Some((machine_id.to_owned(), moved.clone(), answer.clone()));
                super::last_chat::remember(&moved, Some(machine_id));
                (moved, None)
            }
            Err(outcome) => return outcome,
        },
        None => (session.to_owned(), internal::chat_tab(&started)),
    };
    let session = session.as_str();
    // `--topic`: claimed on the machine before its first prompt goes (chat_start/topic.rs).
    super::chat_start::topic::claim(
        runner,
        request.topic.as_deref(),
        machine_id,
        session,
        &mut answer,
    );

    let Some(prompt) = request.prompt.as_deref() else {
        // No prompt: the chat is ready once start-session returned; `--wait` has no turn to wait on.
        let ready_ms = runner.now().saturating_duration_since(began).as_millis();
        answer.set("sent", json!(false));
        answer.set("ready_ms", json!(u64::try_from(ready_ms).unwrap_or(u64::MAX)));
        // The chat tab's handle on the machine's daemon, for a caller that attaches to it (the carrier fault drill).
        internal::fault_routes::keep_chat_tab(&mut answer, &started);
        // A chat with no `--cwd` (a fresh folder, or a copy of a Mac folder) runs where the machine put
        // it: one read says where, as the send's own exec does with a prompt. Before the deadline only;
        // a read that fails leaves the answer without `cwd`, never fails a chat that started.
        if request.cwd.is_none()
            && !deadline.passed(runner)
            && let Ok(listed) = exec(runner, machine_id, &format!("{GUEST_PRELUDE}{SESSION_CWD}"))
            && let Some(cwd) = session_cwd(sections(&listed).get("cwd"), session)
        {
            answer.set("cwd", json!(cwd));
        }
        return Outcome::Done(answer);
    };
    // start-session answered after the deadline: the chat is there, and nothing is sent to it.
    if deadline.passed(runner) {
        return out_of_time(request, &Machine::Target(machine_id.to_owned()), answer);
    }
    send_prompt(
        runner,
        request,
        machine_id,
        session,
        (prompt, answer, tab, false),
        deadline,
        progress,
    )
}

/// The answer for a start the app answered `pending` for: where it is stuck, and the same command again to keep
/// waiting, or a new machine when this one will not come up. A machine a cap failed names the account's machines
/// and how to make room ([`cap`]). Past the deadline the machine list is not read for the stage.
fn start_pending(
    runner: &mut dyn Runner,
    request: &Request,
    machine: &Machine,
    started: &Value,
    listed: &Value,
    deadline: Deadline,
) -> Outcome {
    let again = again_command(request, machine);
    let stage = if deadline.passed(runner) {
        StartStage {
            machine_id: at(started, "machine_id").as_str().map(str::to_owned),
            unread: true,
            reason: Some("--timeout ran out before it was read".to_owned()),
            ..StartStage::default()
        }
    } else {
        start_stage(runner, started)
    };
    let capped = stage
        .reason
        .as_deref()
        .filter(|_| stage.is_final())
        .and_then(|why| cap::cap_of("", why, None));
    if let Some(found) = capped {
        let (message, mut details) = cap::at_cap(found, listed, |id| {
            again_command(request, &Machine::Target(id.to_owned()))
        });
        if let Some(fields) = details.as_object_mut() {
            fields.insert("reason".to_owned(), json!(stage.reason));
        }
        return failed(cap::code_of(found), message, details, 1);
    }
    if stage.is_final() {
        return failed(
            "cloud.start_failed",
            format!(
                "the machine failed to start ({}); running the command again will not help. \
                 Start a new one: {}",
                stage.describe(),
                again_command(request, &Machine::New)
            ),
            json!({"stage": stage.json(), "machine_name": at(started, "machine_name"),
                   "machine_id": stage.machine_id.map_or_else(|| at(started, "machine_id").clone(), Value::String),
                   "app": at(started, "text")}),
            1,
        );
    }
    failed(
        "cloud.start_pending",
        format!(
            "the machine is still starting (stuck at: {}{}); the chat opens in its workspace when it is up. \
             Run the same command again to keep waiting: {again}",
            stage.describe(),
            request
                .from_folder
                .as_ref()
                .map_or_else(String::new, |dir| format!(", or copying {dir} to it"))
        ),
        json!({"again": again, "machine_name": at(started, "machine_name"),
               "machine_id": stage.machine_id.clone().map_or_else(|| at(started, "machine_id").clone(), Value::String),
               "stage": stage.json(), "app": at(started, "text")}),
        75,
    )
}

/// `--account`'s check of one `cloud list-machines` answer: the app is signed in to that account
/// and, with `machine`, its list shows that machine. `Err` is the refusal; a list without the
/// machine is `Ok(false)`, to read again.
fn on_account(request: &Request, listed: &Value, machine: Option<&str>) -> Result<bool, Outcome> {
    let Some(want) = request.account.as_deref() else { return Ok(true) };
    let now = cmux_cloud_api::sandbox::account_scope(listed);
    if now.as_deref() != Some(want) {
        return Err(failed(
            "cloud.account_changed",
            format!(
                "the cmux app is signed in to {}, not {want}: nothing is sent",
                now.as_deref().unwrap_or("no Cloud account")
            ),
            json!({"account": want, "app_account": now, "machine_id": machine}),
            1,
        ));
    }
    let Some(machine) = machine else { return Ok(true) };
    let rows = listed.get("machines").and_then(Value::as_array).into_iter().flatten();
    Ok(rows.into_iter().any(|row| at(row, "machine_id").as_str() == Some(machine)))
}

/// How many times [`machine_on_account`] reads the list for a machine it does not show yet.
const ACCOUNT_READS: u32 = 5;

/// With `--account`, after the start and before the send: the app is still on that account and its
/// list shows `machine_id`, so the prompt reaches only that account's machine. A list that does
/// not show it yet is read again, at most [`ACCOUNT_READS`] times, a second apart, before `deadline`.
fn machine_on_account(
    runner: &mut dyn Runner,
    request: &Request,
    machine_id: &str,
    deadline: Deadline,
) -> Result<(), Outcome> {
    if request.account.is_none() {
        return Ok(());
    }
    for read in 0..ACCOUNT_READS {
        if read > 0 {
            if deadline.passed(runner) {
                break;
            }
            runner.pause(Duration::from_secs(1));
        }
        let listed = match step_result(&runner.cmux(&words(&["cloud", "list-machines", "--json"])))
        {
            Ok(listed) => listed,
            Err(error) => return Err(app_failure(error)),
        };
        if on_account(request, &listed, Some(machine_id))? {
            return Ok(());
        }
    }
    Err(failed(
        "cloud.account_changed",
        format!("the account's machine list does not show {machine_id}: nothing is sent"),
        json!({"account": request.account, "machine_id": machine_id}),
        1,
    ))
}

/// Step 4, the prompt to `session` on `machine_id`: inside the command when it fits there, else from
/// a file on the machine; then, with `--wait`, its turn (step 5). `answer` is the answer so far. Each
/// step starts only before `deadline`, as in [`steps`].
fn send_prompt(
    runner: &mut dyn Runner,
    request: &Request,
    machine_id: &str,
    session: &str,
    (prompt, mut answer, tab, one_exec): (&str, Value, Option<u64>, bool),
    deadline: Deadline,
    progress: &mut Progress,
) -> Outcome {
    let chat = Machine::Target(machine_id.to_owned());
    // No upload and no send once the deadline has passed, whichever command came here.
    if deadline.passed(runner) {
        return progress.out_of_time(request, &chat, answer);
    }
    // `--effort` and `--mode` on a chat this run started (`one_exec` is a send to a running chat): set before the
    // prompt, never after it. A `--name` start set them already, in the exec that named it ([`steps`]).
    let settings =
        if one_exec || request.chat_name.is_some() { Vec::new() } else { link_settings(request) };
    let mut settings_set = settings.is_empty();
    // The tab a settings-only link round trip may still use: none once the link was tried with the prompt.
    let mut settings_tab = tab;
    // A chat this run started has its tab on the machine's daemon, and the app already holds the link to it: the
    // settings and the prompt go there in one round trip, with no `cloud exec` (two processes on the machine).
    // Anything the link refuses before the prompt is in goes the exec way below, its settings first.
    if let Some(tab) =
        tab.filter(|_| prompt.len() <= link_wait::PROMPT_BYTES && !prompt.trim().is_empty())
    {
        progress.sending = true;
        let mut sending = answer.clone();
        sending.set("sent", json!(true));
        progress.chat = Some((machine_id.to_owned(), session.to_owned(), sending));
        runner.stage("send");
        settings_tab = None;
        let sent = send_over_link(runner, machine_id, tab, &settings, Some(prompt), deadline);
        // The prompt frame went only once every setting was taken.
        if !settings.is_empty() && !matches!(sent, Err(link_wait::SendFailure::NotSent(_))) {
            settings_set = true;
            answer.set("settings_route", json!("link"));
        }
        match sent {
            Ok(()) => {
                runner.stage("sent");
                answer.set("sent", json!(true));
                answer.set("send_route", json!("link"));
                if !request.wait {
                    return Outcome::Done(answer);
                }
                // A chat this run just started has no turn before this one.
                return wait_turn(
                    runner,
                    request,
                    machine_id,
                    session,
                    (0, Some(tab), None),
                    answer,
                    deadline,
                );
            }
            // The link took the frame and answered nothing: one read of the chat settles it ([`link_send_landed`]).
            Err(link_wait::SendFailure::Unsure(reason)) => {
                match link_send_landed(runner, machine_id, session, &reason, &mut answer, deadline)
                {
                    Some(true) if !request.wait => return Outcome::Done(answer),
                    Some(true) => {
                        let start = (0, None, None);
                        return wait_turn(
                            runner, request, machine_id, session, start, answer, deadline,
                        );
                    }
                    Some(false) => progress.sending = false,
                    None => {
                        return failed(
                            "chat.send_failed",
                            format!("the prompt may not have reached the chat: {reason}"),
                            json!({"answer": answer}),
                            1,
                        );
                    }
                }
            }
            Err(link_wait::SendFailure::NotSent(_)) => progress.sending = false,
        }
    }
    // Settings the link did not set (no tab, a refusal) or a prompt too long for it: set before the exec send.
    if !settings_set {
        let set =
            apply_settings(runner, request, machine_id, session, settings_tab, &answer, deadline);
        match set {
            Ok(applied) => {
                if let Some(route) = applied.route {
                    answer.set("settings_route", json!(route));
                }
            }
            Err(outcome) => return outcome,
        }
        if deadline.passed(runner) {
            return progress.out_of_time(request, &chat, answer);
        }
    }
    let quoted = shell_quote(prompt);
    // With `--wait` to a chat whose turn is not pushed over the link (one this run did not start: no tab),
    // the send's own exec waits for its turn too ([`turn_wait_script`]), so a short turn costs one Cloud
    // round trip. The baseline is then `@@before`, since the wait's own `@@history` follows.
    let first_wait = request.wait && one_exec && tab.is_none();
    // The exec's whole slice runs from its first command (`$e`): the send, its `acp ls` and the
    // history read spend it first, and the wait gets only what is left. With less than a second left the exec
    // skips its wait and the later reads in [`wait_turn`] take over, so a slow send never runs the exec past the
    // Cloud's own 25 s limit (a killed exec would report a delivered prompt as a send failure).
    let budget = if first_wait {
        deadline.bound(runner, Duration::from_secs(WAIT_SLICE_SECONDS)).as_secs()
    } else {
        0
    };
    let (clock, then_wait) = if budget == 0 {
        (String::new(), String::new())
    } else {
        (
            format!("e=$(( $(date +%s) + {budget} )); "),
            format!(
                "s=$(( e - $(date +%s) )); if [ \"$x\" = 0 ] && [ \"$s\" -ge 1 ]; then {}; fi",
                sent_turn_wait_script(session)
            ),
        )
    };
    let before = if then_wait.is_empty() { "history" } else { "before" };
    // The uploaded prompt's file words, when the prompt went to a file.
    let mut uploaded = None;
    let send = if quoted.len() <= INLINE_PROMPT_BYTES {
        format!(
            "{clock}{GUEST_PRELUDE}echo @@{before}; \"$c\" acp history {sid} --json -n 1 2>&1; echo @@send; \
             printf '%s' {quoted} | \"$c\" acp send --no-wait {sid} - 2>&1; x=$?; echo \"@@exit $x\"; \
             {SESSION_CWD}{then_wait}",
            sid = shell_quote(session),
        )
    } else {
        let file = match upload_prompt(runner, machine_id, session, prompt.as_bytes(), deadline) {
            Ok(file) => file,
            Err(error) if at(&error, "code").as_str() == Some(OUT_OF_TIME) => {
                return progress.out_of_time(request, &chat, answer);
            }
            Err(error) => {
                return failed(
                    "chat.send_failed",
                    format!(
                        "the prompt did not reach the chat's machine: {}",
                        at(&error, "message").as_str().unwrap_or("cloud exec failed")
                    ),
                    json!({"answer": answer, "app": error}),
                    1,
                );
            }
        };
        // The last piece answered after the deadline: the file stays unsent (it is this run's own, mode 0600).
        if deadline.passed(runner) {
            return progress.out_of_time(request, &chat, answer);
        }
        uploaded = Some(file.clone());
        format!(
            "{clock}{GUEST_PRELUDE}{file}echo @@{before}; \"$c\" acp history {sid} --json -n 1 2>&1; \
             echo @@send; \"$c\" acp send --no-wait {sid} - < \"$f\" 2>&1; x=$?; echo \"@@exit $x\"; \
             rm -f \"$f\"; {SESSION_CWD}{then_wait}",
            sid = shell_quote(session),
        )
    };
    // From here the prompt may reach the machine, whatever the exec answers.
    progress.sending = true;
    let mut sending = answer.clone();
    sending.set("sent", json!(true));
    progress.chat = Some((machine_id.to_owned(), session.to_owned(), sending));
    runner.stage("send");
    let sent = match exec(runner, machine_id, &send) {
        Ok(stdout) => {
            runner.stage("sent");
            stdout
        }
        Err(error) => {
            // Refused before it started: the uploaded prompt does not stay on the machine. Any other
            // failure (no answer) may be a send still reading the file, so the file stays.
            if let Some(file) = uploaded.as_ref().filter(|_| refused_before_start(&error)) {
                remove_prompt_file(runner, machine_id, file, deadline);
            }
            return sent_failure(error, answer);
        }
    };
    let reported = sections(&sent);
    let baseline =
        last_turn(reported.get("before").or(reported.get("history"))).map_or(0, |turn| turn.seq);
    progress.baseline = Some(baseline);
    if reported.get("exit").map(String::as_str).map(str::trim) != Some("0") {
        let output = reported.get("send").cloned().unwrap_or_default();
        return failed(
            "chat.send_failed",
            format!("the prompt did not reach the chat: {}", output.trim()),
            json!({"answer": answer}),
            1,
        );
    }
    answer.set("sent", json!(true));
    if let Some(cwd) = session_cwd(reported.get("cwd"), session) {
        answer.set("cwd", json!(cwd));
    }
    if let Some(delivery) = reported.get("send").map(|text| text.trim()).filter(|t| !t.is_empty()) {
        answer.set("delivery", json!(delivery));
    }
    if !request.wait {
        // The newest turn before this send: `cloud chat status --after` tells this prompt's turn from an older one.
        answer.set("after", json!(baseline));
        return Outcome::Done(answer);
    }
    // The send's exec already waited ([`turn_wait_script`]): its answer is the wait's first read.
    let first = reported.contains_key("wait").then_some(reported);
    if first.is_some() {
        answer.set("wait_route", json!("send"));
    }
    wait_turn(runner, request, machine_id, session, (baseline, tab, first), answer, deadline)
}

/// `cloud chat send` / `cloud_chat_send`: the next prompt of a running chat, without waiting ([`send_to`]).
/// Answers `after`, the newest turn before this one, for [`status`] to tell this prompt's turn from an older one.
pub(super) fn send(
    runner: &mut dyn Runner,
    machine_id: &str,
    session: &str,
    prompt: &str,
) -> Outcome {
    let request = Request {
        prompt: Some(prompt.to_owned()),
        agent: String::new(),
        model: None,
        effort: None,
        mode: None,
        cwd: None,
        from_folder: None,
        environment: None,
        provider: None,
        size: None,
        snapshot: None,
        team: None,
        account: None,
        connection: None,
        machine: Machine::Target(machine_id.to_owned()),
        wait: false,
        timeout: DEFAULT_TIMEOUT,
        make_room: false,
        topic: None,
        bounded: false,
        until: None,
        allow_large: false,
        timings: false,
        no_focus: false,
        repo: None,
        chat_name: None,
    };
    send_to(runner, &request, machine_id, session)
}

/// The longest one [`status`] waits on the machine (`acp wait` inside one `cloud exec`).
pub(super) const MAX_STATUS_WAIT_SECONDS: u64 = WAIT_SLICE_SECONDS;

/// `cloud chat status|last`: the newest turn after `after` (any without it), waited on up to
/// `wait_seconds`. `state`: `starting` (none yet), `running`, `permission_waiting`, `ended` (with
/// `reply`), `failed` (with `message`).
pub(super) fn status(
    runner: &mut dyn Runner,
    machine_id: &str,
    session: &str,
    after: Option<u64>,
    wait_seconds: u64,
) -> Outcome {
    let sid = shell_quote(session);
    let wait = match wait_seconds.min(MAX_STATUS_WAIT_SECONDS) {
        0 => String::new(),
        slice => {
            format!("\"$c\" acp wait {sid} --timeout {slice} >/dev/null 2>&1; echo \"@@wait $?\"; ")
        }
    };
    let script = format!(
        "{GUEST_PRELUDE}{wait}echo @@history; \"$c\" acp history {sid} --json -n 1 2>&1; \
         echo @@last; \"$c\" acp last {sid} --json 2>&1; echo \"@@lastexit $?\""
    );
    let mut answer = json!({
        "machine_id": machine_id,
        "target": format!("machine:{machine_id}"),
        "session_id": session,
        "follow_up": follow_ups(machine_id, session),
    });
    let polled = match exec(runner, machine_id, &script) {
        Ok(stdout) => sections(&stdout),
        Err(error) => {
            let message = at(&error, "message").as_str().unwrap_or("cloud exec failed");
            return failed(
                "chat.unreachable",
                format!("the chat's machine did not answer: {message}"),
                json!({"answer": answer, "app": error}),
                1,
            );
        }
    };
    let newest = last_turn(polled.get("history"));
    if newest.is_none() && !polled.get("history").is_some_and(|text| text.contains("\"turns\"")) {
        return failed(
            "chat.lost",
            "the chat's session on the machine does not answer",
            json!({"answer": answer, "history": polled.get("history")}),
            1,
        );
    }
    let turn = newest.filter(|turn| after.is_none_or(|after| turn.seq > after));
    let waited = polled.get("wait").map(|code| code.trim().to_owned()).unwrap_or_default();
    let state = match &turn {
        Some(turn) if turn.ended && turn.failed() => "failed",
        Some(turn) if turn.ended => "ended",
        _ if waited == "2" => "permission_waiting",
        Some(_) => "running",
        None => "starting",
    };
    answer.set("state", json!(state));
    if let Some(turn) = &turn {
        answer.set("turn", turn.value.clone());
        if state == "failed" {
            answer.set("message", json!(turn_failure_message(turn)));
        }
        if turn.ended
            && polled.get("lastexit").map(|code| code.trim()) == Some("0")
            && let Some(text) = reply(polled.get("last"))
        {
            answer.set("reply", json!(text));
        }
    }
    Outcome::Done(answer)
}

/// 4. The turn after `baseline` in `session`: its end and its reply.
fn wait_turn(
    runner: &mut dyn Runner,
    request: &Request,
    machine_id: &str,
    session: &str,
    (baseline, tab, mut first): (u64, Option<u64>, Option<Sections>),
    mut answer: Value,
    deadline: Deadline,
) -> Outcome {
    // A fresh chat's turn (no turn before the send): pushed over the machine's link in one call when the app
    // can observe the chat's tab, else read through the Cloud API below.
    // `tab`: the chat tab's handle on the machine's daemon, known for a chat this run started.
    if baseline == 0
        && let Some(tab) = tab
    {
        match pushed_turn(runner, machine_id, tab, deadline, &mut answer) {
            Pushed::Ended(ended) => return resumed(ended.outcome(answer)),
            Pushed::Permission => return permission_waiting(answer),
            Pushed::Unavailable(first_output) => {
                answer.set("wait_route", json!("exec"));
                // The link read the reply's first output before it went away: the exec route's history keeps no
                // first-output time, so the records' is the only one (hq run 45241258907: two 60 s slices and a
                // closed link, then the exec wait, and the reply's first text was gone from the answer).
                if let Some(first) = first_output {
                    answer.set("turn_ms", json!({"first_output": first}));
                }
            }
            Pushed::TimedOut => {
                return wait_timeout(request, machine_id, session, Some(baseline), answer);
            }
        }
    }
    // The reads in a row the Cloud API did not answer: a read only reads, so it is asked again.
    let mut unanswered = 0;
    // Whether a read showed the sent turn (a turn after `baseline`): from then on the wait is for its end only.
    let mut seen = false;
    // The turn the wait is for comes after this one: `baseline`, then a turn that failed on capacity, whose
    // continuation the guest's acpmux runs by itself ([`capacity_wait`]).
    let mut baseline = baseline;
    loop {
        let polled = if let Some(polled) = first.take() {
            polled
        } else {
            // Each wait is bounded by exec's own limit and by what is left of `--timeout`, in whole seconds: with
            // less than one left (the steps before spent it), no wait past the deadline.
            let slice = deadline.bound(runner, Duration::from_secs(WAIT_SLICE_SECONDS)).as_secs();
            if slice == 0 {
                return wait_timeout(request, machine_id, session, Some(baseline), answer);
            }
            let poll = format!("{GUEST_PRELUDE}{}", turn_wait_script(session, slice, seen));
            match exec(runner, machine_id, &poll) {
                Ok(stdout) => sections(&stdout),
                Err(error)
                    if read_again(&error) && read_again_before(deadline, runner, unanswered) =>
                {
                    unanswered += 1;
                    answer.set("unanswered_reads", json!(unanswered));
                    let pause = deadline.bound(runner, unanswered_pause(unanswered));
                    runner.pause(pause);
                    continue;
                }
                Err(error) => return sent_failure(error, answer),
            }
        };
        unanswered = 0;
        let turn = last_turn(polled.get("history")).filter(|turn| turn.seq > baseline);
        seen |= turn.is_some();
        if let Some(turn) = turn.as_ref().filter(|turn| turn.ended) {
            answer.set("turn", turn.value.clone());
            if turn.failed() {
                // `acp last` reads the session's newest reply, not this turn's: a turn that failed
                // before it said anything (the agent's usage limit) would answer the turn before's
                // reply as its own. It answers its own error instead, as the pushed route does.
                let error = turn.value.get("error");
                let said = error.and_then(Value::as_str).or_else(|| {
                    error.and_then(|error| error.get("message")).and_then(Value::as_str)
                });
                let typed = turn.value.get("errorKind").map(|_| &turn.value).or(error);
                if let Some(wait) = capacity_wait(said.unwrap_or_default(), typed, &answer) {
                    answer.set("capacity_wait", wait);
                    (baseline, seen) = (turn.seq, false);
                    continue;
                }
                let message = turn_failure_message(turn);
                return Outcome::Failed {
                    error: json!({"code": "chat.turn_failed", "message": message,
                                  "details": answer, "retryable": false}),
                    exit: 1,
                };
            }
            let read = polled.get("lastexit").map(|code| code.trim()) == Some("0");
            let text = reply(polled.get("last")).filter(|_| read);
            let Some(text) = text else {
                return failed(
                    "chat.read_failed",
                    "the turn ended, but its reply could not be read; read it with the \
                     answer's follow_up.last",
                    json!({"answer": answer, "output": polled.get("last")}),
                    1,
                );
            };
            answer.set("reply", json!(text));
            return resumed(Outcome::Done(answer));
        }
        // `acp wait` exits 0 (ended), 2 (a permission) or 3 (its own timeout); anything else
        // (the session gone, acpmux down) with no readable turn is not work still running.
        let waited = polled.get("wait").map(|code| code.trim().to_owned()).unwrap_or_default();
        if turn.is_none()
            && !matches!(waited.as_str(), "0" | "2" | "3")
            && last_turn(polled.get("history")).is_none()
        {
            return failed(
                "chat.lost",
                format!(
                    "the chat's session on the machine does not answer (acp wait exit {waited})"
                ),
                json!({"answer": answer, "history": polled.get("history")}),
                1,
            );
        }
        if waited == "2" {
            return permission_waiting(answer);
        }
        if deadline.passed(runner) {
            return wait_timeout(request, machine_id, session, Some(baseline), answer);
        }
        // No turn after the send yet. A machine whose `acp wait --until running` blocked for it (it answered:
        // [`waited_for_start`]) is asked again at once. One whose CLI lacks it returned on `ready` before the
        // sent turn started, so the next read comes after a pause, as before.
        if turn.is_none() && !waited_for_start(&polled) {
            let pause = deadline.bound(runner, NOT_STARTED_PAUSE);
            runner.pause(pause);
        }
    }
}

/// The answer's `capacity_wait` when a failed turn's `error` is a capacity error the guest's acpmux waits out and
/// continues in the same chat (`hub/auto_resume.rs`: the prompt `<id>~resume-N`): the SR2 gateway's 503 "no
/// non-exhausted ... accounts", a 529 overloaded. acpmux's own classifier says so
/// ([`acpmux::hub::transient_cause`]), unless the error's record (`typed`) carries an `errorKind`: none is
/// capacity (a usage limit, a sign-in, a dead agent). `retry_after_s`: the wait the error names, else its record's
/// `details.retryAfterMs`. None: any other failure, which ends the wait at once.
fn capacity_wait(error: &str, typed: Option<&Value>, answer: &Value) -> Option<Value> {
    let typed_kind = typed.and_then(|typed| typed.get("errorKind")).filter(|kind| !kind.is_null());
    if typed_kind.is_some() || acpmux::hub::transient_cause(error) != Some("capacity") {
        return None;
    }
    let retry_ms = acpmux::hub::retry_after_ms(error).or_else(|| {
        typed.and_then(|typed| typed.pointer("/details/retryAfterMs")).and_then(Value::as_u64)
    });
    let failed = at(answer, "capacity_wait").get("failed_turns").and_then(Value::as_u64);
    Some(json!({
        "retry_after_s": retry_ms.map(|ms| ms.div_ceil(1000)),
        "resumed": false,
        "failed_turns": failed.unwrap_or(0) + 1,
        "error": super::wire::sanitize_remote_text(error),
    }))
}

/// A turn that ended well after a capacity wait ([`capacity_wait`]): its answer says the chat recovered by itself.
fn resumed(outcome: Outcome) -> Outcome {
    match outcome {
        Outcome::Done(mut answer) => {
            if let Some(wait) = answer.get_mut("capacity_wait").and_then(Value::as_object_mut) {
                wait.insert("resumed".into(), json!(true));
            }
            Outcome::Done(answer)
        }
        other => other,
    }
}

/// A script's `@@name` sections ([`sections`]).
type Sections = std::collections::HashMap<String, String>;

/// One wait for the turn a send started, inside one `cloud exec` (after [`GUEST_PRELUDE`]), in at most `slice`
/// seconds, then its `@@history` and `@@last`.
///
/// `acp wait` resolves at once while the session is `ready`, and a `--no-wait` send returns before its turn
/// starts (its delivery runs in the daemon's background), so a plain wait right after the send answered the turn
/// before it. Until a read showed the sent turn (`seen`), the script first blocks on `acp wait --until running`,
/// which resolves when the session's next turn is accepted, then waits for its end in what is left of `slice`.
/// That first wait's output (`@@started`: a status line when it resolved) and exit (`@@startedexit`) tell
/// [`waited_for_start`] whether the machine's CLI serves it; an older one refuses `--until running` at once and
/// the caller falls back to pausing between reads. Each `acp wait` blocks on the daemon's events, never a poll.
pub(super) fn turn_wait_script(session: &str, slice: u64, seen: bool) -> String {
    if seen {
        turn_end_script(session, &slice.to_string())
    } else {
        format!(
            "e=$(( $(date +%s) + {slice} )); {}",
            start_then_end_script(session, &slice.to_string())
        )
    }
}

/// The send's own wait ([`send_prompt`]): [`turn_wait_script`] for a turn not seen yet, ending at the send exec's
/// `$e`, set by its first command, with `$s` the seconds left of it when the wait starts (at least one).
fn sent_turn_wait_script(session: &str) -> String {
    start_then_end_script(session, "\"$s\"")
}

/// The wait for the sent turn to start in at most `first` seconds, then for its end before `$e`.
fn start_then_end_script(session: &str, first: &str) -> String {
    let sid = shell_quote(session);
    format!(
        "o=$(\"$c\" acp wait {sid} --timeout {first} --until running 2>/dev/null); \
         echo \"@@startedexit $?\"; echo @@started; printf '%s\\n' \"$o\" | head -c 512; \
         s=$(( e - $(date +%s) )); [ \"$s\" -ge 1 ] || s=1; {}",
        turn_end_script(session, "\"$s\"")
    )
}

/// The wait for the turn's end in at most `timeout` seconds, then its `@@history` and `@@last`.
fn turn_end_script(session: &str, timeout: &str) -> String {
    let sid = shell_quote(session);
    format!(
        "\"$c\" acp wait {sid} --timeout {timeout} >/dev/null 2>&1; \
         echo \"@@wait $?\"; echo @@history; \"$c\" acp history {sid} --json -n 1 2>&1; \
         echo @@last; \"$c\" acp last {sid} --json 2>&1; echo \"@@lastexit $?\""
    )
}

/// Whether the read's `acp wait --until running` ([`turn_wait_script`]) blocked until a turn was accepted or its
/// own timeout: it printed the session's status line, or exited 3 (timeout). An older CLI that refuses the state
/// exits 2 (a usage error) with nothing on stdout; a read without the step (the turn already seen) has no section.
pub(super) fn waited_for_start(polled: &Sections) -> bool {
    let printed = polled.get("started").is_some_and(|out| !out.trim().is_empty());
    printed || polled.get("startedexit").map(|code| code.trim()) == Some("3")
}

fn permission_waiting(answer: Value) -> Outcome {
    failed(
        "chat.permission_waiting",
        "the agent asks for a permission: answer it in the chat's tab in the cmux app, \
         then wait with the follow-up commands",
        json!({"answer": answer}),
        2,
    )
}

/// The longest one wait on the link takes before it is asked again.
const PUSH_SLICE: Duration = Duration::from_secs(60);

/// What the pushed wait ([`pushed_turn`]) got to.
#[derive(Debug)]
enum Pushed {
    /// The turn ended: its records, read.
    Ended(PushedTurn),
    /// The agent asks a permission.
    Permission,
    /// No app, an app without `cloud.machine_stream`, no link, or a link that could not be read: the exec route,
    /// with the prompt-to-first-output time (ms) of the records the link did read, when they had one.
    Unavailable(Option<u64>),
    /// `--timeout` passed while the turn ran.
    TimedOut,
}

/// A pushed turn's end: stop reason, last reply, and when (records' `at`, ms) its prompt went in (`prompt_at`,
/// set against the gateway call line's `at`), its first output came and it ended; [`PRE_REQUEST_MARKS`] after the prompt.
#[derive(Debug)]
struct PushedTurn {
    stop: String,
    reply: Option<String>,
    seq: u64,
    first_output_ms: Option<u64>,
    turn_ms: Option<u64>,
    prompt_at: Option<u64>,
    marks: serde_json::Map<String, Value>,
    /// A failed turn's record (`turn_error`, or a failed `turn_result`): its `msg`.
    failure: Option<Value>,
}

impl PushedTurn {
    /// The turn read from a fresh chat's records, oldest first: None until one ended.
    fn read(records: &[Value]) -> Option<Self> {
        let mut transcript = acpmux::transcript::Transcript::default();
        let (mut prompt_at, mut first_at, mut end, mut marks) =
            (None, None, None, serde_json::Map::new());
        for record in records {
            transcript.apply_event(record);
            let at = record.get("at").and_then(Value::as_u64);
            let dir = record.get("dir").and_then(Value::as_str);
            let kind = record.get("kind").and_then(Value::as_str);
            if prompt_at.is_none() && dir == Some("mux") && kind == Some("user_message") {
                prompt_at = at;
            }
            if let Some((.., name)) =
                PRE_REQUEST_MARKS.iter().find(|(d, k, _)| dir == Some(d) && kind == Some(k))
                && prompt_at.is_some()
            {
                marks.entry(*name).or_insert(json!(at));
            }
            if first_at.is_none()
                && prompt_at.is_some()
                && dir == Some("in")
                && is_agent_output(record)
            {
                first_at = at;
            }
            if let Some(failure) = link_wait::turn_ended(record) {
                end = Some((
                    record.get("seq").and_then(Value::as_u64).unwrap_or(0),
                    at,
                    failure.cloned(),
                ));
                break;
            }
        }
        let (seq, end_at, failure) = end?;
        let stop = transcript.items.iter().rev().find_map(|item| match item {
            acpmux::transcript::Item::TurnEnd { stop } => Some(stop.clone()),
            _ => None,
        });
        let reply = transcript.items.iter().rev().find_map(|item| match item {
            acpmux::transcript::Item::Assistant { text } if !text.trim().is_empty() => {
                Some(text.trim().to_owned())
            }
            _ => None,
        });
        let since = |to: Option<u64>| prompt_at.zip(to).map(|(from, to)| to.saturating_sub(from));
        let stop = if failure.is_some() {
            "failed".to_owned()
        } else {
            stop.unwrap_or_else(|| "end_turn".to_owned())
        };
        Some(Self {
            stop,
            reply,
            seq,
            first_output_ms: since(first_at),
            turn_ms: since(end_at),
            prompt_at,
            marks,
            failure,
        })
    }

    fn outcome(self, mut answer: Value) -> Outcome {
        let status =
            if FAILED_STOPS.contains(&self.stop.as_str()) { "failed" } else { "completed" };
        answer.set("turn", json!({"seq": self.seq, "status": status, "stop_reason": self.stop}));
        answer.set("wait_route", json!("link"));
        // Felt time (machine clock): prompt to first output and to the turn's end.
        let mut turn_ms = json!({"first_output": self.first_output_ms, "end": self.turn_ms, "prompt_at": self.prompt_at});
        turn_ms.as_object_mut().map(|t| t.extend(self.marks));
        answer.set("turn_ms", turn_ms);
        if let Some(text) = &self.reply {
            answer.set("reply", json!(text));
        }
        if let Some(failure) = self.failure {
            // The agent's own error, typed as acpmux types it (`errorKind`, `recovery`) when it is.
            let message = failure
                .get("error")
                .and_then(Value::as_str)
                .unwrap_or("the turn failed")
                .to_owned();
            for key in ["errorKind", "recovery", "code"] {
                if let Some(value) = failure.get(key) {
                    answer.set(key, value.clone());
                }
            }
            return Outcome::Failed {
                error: json!({"code": "chat.turn_failed", "message": message, "details": answer, "retryable": false}),
                exit: 1,
            };
        }
        if status == "failed" {
            return Outcome::Failed {
                error: json!({"code": "chat.turn_failed", "message": format!("the turn ended {}", self.stop),
                              "details": answer, "retryable": false}),
                exit: 1,
            };
        }
        if self.reply.is_none() {
            return failed(
                "chat.read_failed",
                "the turn ended, but its reply could not be read; read it with the answer's follow_up.last",
                json!({"answer": answer}),
                1,
            );
        }
        Outcome::Done(answer)
    }
}

/// What a failed turn in `acp history` says about its end: its own error (`errorText`, as
/// acpmux's `lastTurn` keeps it, or `error`: a string, or an object's `message`) and what to do
/// (`recovery`), else its status (`the turn ended failed`) and that no reason was recorded.
fn turn_failure_message(turn: &Turn) -> String {
    let said = ["errorText", "error"].into_iter().find_map(|key| {
        let error = turn.value.get(key)?;
        error
            .as_str()
            .or_else(|| error.get("message").and_then(Value::as_str))
            .map(str::trim)
            .filter(|said| !said.is_empty())
    });
    let mut message = match said {
        Some(said) => super::wire::sanitize_remote_text(said),
        None if turn.status == "cancelled" => format!("the turn ended {}", turn.status),
        None => format!("the turn ended {} and its chat recorded no reason", turn.status),
    };
    if let Some(recovery) = turn.value.get("recovery").and_then(Value::as_str).map(str::trim)
        && !recovery.is_empty()
        && !message.contains(recovery)
    {
        message.push_str(if message.ends_with(['.', '!', '?']) { " " } else { ". " });
        message.push_str(&super::wire::sanitize_remote_text(recovery));
    }
    message
}

/// Stop reasons of a turn that ended without its reply (as the history's failed statuses).
const FAILED_STOPS: &[&str] = &["cancelled", "error", "failed", "refusal"];

/// An agent's own output in an `in` record: a message chunk, a thought or a tool call (never a status the app draws).
/// A fresh chat's turn over the machine's link: the app answers the link's stream socket
/// (`cloud.machine_stream`), and [`Runner::observe`] reads the tab's records there, in slices of at most
/// [`PUSH_SLICE`] within `deadline`, each after the newest seq the one before read. A turn that failed on capacity
/// ([`capacity_wait`], set on `answer`) is not the end: the wait goes on for its continuation's.
fn pushed_turn(
    runner: &mut dyn Runner,
    machine_id: &str,
    surface: u64,
    deadline: Deadline,
    answer: &mut Value,
) -> Pushed {
    let asked =
        runner.app("cloud.machine_stream", json!({"machine": machine_id}), Duration::from_secs(10));
    let Some(socket) = asked
        .and_then(Result::ok)
        .and_then(|answer| answer.get("socket").and_then(Value::as_str).map(str::to_owned))
    else {
        return Pushed::Unavailable(None);
    };
    let mut records: Vec<Value> = Vec::new();
    let mut after = 0u64;
    loop {
        let slice = deadline.bound(runner, PUSH_SLICE);
        if slice.is_zero() {
            return Pushed::TimedOut;
        }
        let observed = match runner.observe(&socket, surface, after, slice) {
            Ok(observed) => observed,
            Err(link_wait::Failure::Timeout) if deadline.passed(runner) => return Pushed::TimedOut,
            Err(_) => return Pushed::Unavailable(first_output_ms(&records)),
        };
        if let Some(page) = observed.get("records").and_then(Value::as_array) {
            records.extend(page.iter().cloned());
        }
        after = observed.get("last_seq").and_then(Value::as_u64).unwrap_or(after);
        match observed.get("ended").and_then(Value::as_str) {
            Some("turn_end") => {
                let Some(ended) = PushedTurn::read(&records) else {
                    return Pushed::Unavailable(first_output_ms(&records));
                };
                let failure = ended.failure.as_ref();
                let said = failure.and_then(|failure| failure.get("error")).and_then(Value::as_str);
                match failure.and_then(|failure| capacity_wait(said?, Some(failure), answer)) {
                    Some(wait) => {
                        answer.set("capacity_wait", wait);
                        records.clear();
                    }
                    None => return Pushed::Ended(ended),
                }
            }
            Some("permission") => return Pushed::Permission,
            Some("closed") => return Pushed::Unavailable(first_output_ms(&records)),
            _ if deadline.passed(runner) => return Pushed::TimedOut,
            _ => {}
        }
    }
}

/// The turn outlived `--timeout`: wait on with `cloud chat status`, after `baseline` (the newest turn before the
/// send) when the send answered it.
fn wait_timeout(
    request: &Request,
    machine_id: &str,
    session: &str,
    baseline: Option<u64>,
    answer: Value,
) -> Outcome {
    let after = baseline.map(|seq| format!(" --after {seq}")).unwrap_or_default();
    failed(
        "chat.wait_timeout",
        format!(
            "the turn is still running after {}s; wait on with: cmux cloud chat status \
             --target machine:{machine_id} --session {}{after} --wait {WAIT_SLICE_SECONDS}",
            request.timeout.as_secs(),
            shell_quote(session)
        ),
        json!({"answer": answer}),
        3,
    )
}

/// `listed`, or while it says `loaded: false` for a signed-in app, the app's list read again as the
/// Cloud start core's [`list_wait`] paces it (the app's `CloudStartChat` waits the same way): its
/// `LIST_LOAD_POLL` apart, for at most `LIST_LOAD_WAIT` and what is left of `deadline`. A read that
/// fails keeps the last answer; the caller's checks then refuse on what it says.
fn loaded_list(runner: &mut dyn Runner, mut listed: Value, deadline: Deadline) -> Value {
    let began = runner.now();
    loop {
        let loaded = at(&listed, "loaded").as_bool() != Some(false);
        let signed_in = listed.pointer("/account/signed_in") != Some(&Value::Bool(false));
        let elapsed = runner.now().saturating_duration_since(began);
        match list_wait(elapsed, deadline.left(runner), loaded, signed_in) {
            ListWait::Proceed | ListWait::Unread => return listed,
            ListWait::Pause { pause_ms, read_after } => {
                runner.pause(Duration::from_millis(pause_ms));
                if !read_after {
                    continue;
                }
                let read = runner.cmux(&words(&["cloud", "list-machines", "--json"]));
                if let Ok(now) = step_result(&read) {
                    listed = now;
                }
            }
        }
    }
}

/// A create of `name` still on its way (`list-machines`' `creating` rows) answers pending, and one that failed (it
/// waits in cmux for Retry) is refused: either way nothing makes a second machine of that name.
fn in_flight(listed: &Value, name: &str) -> Result<(), Outcome> {
    let creation = at(listed, "creating")
        .as_array()
        .into_iter()
        .flatten()
        .find(|row| at(row, "name").as_str() == Some(name));
    if let Some(creation) = creation {
        let details = json!({"machine_name": name, "creation": creation,
                             "list": "cmux cloud list-machines --json"});
        if at(creation, "status").as_str() == Some("failed") {
            let reason = at(creation, "reason").as_str().unwrap_or("no reason given");
            return Err(failed(
                "cloud.start_failed",
                format!(
                    "the create of {name} failed ({reason}) and waits in cmux for Retry, so no second one \
                     was made: retry or dismiss it there, or give a new --name"
                ),
                details,
                1,
            ));
        }
        return Err(failed(
            "cloud.start_pending",
            format!(
                "a machine named {name} is still being made, so no second one was made; once \
                 `cmux cloud list-machines` lists it, run this command again"
            ),
            details,
            75,
        ));
    }
    Ok(())
}

/// `cloud new-machine` in `environment`, named `name` or a fresh name no machine or create has: the new machine's id
/// once the app has it. The name goes into `progress` before the call, and any id the app answers (a pending
/// create's included) after it: the command to ask again names that machine, never a new one. A pending create with
/// no id yet is asked again by its name, which a rerun finds among the creates on their way ([`in_flight`]).
fn new_machine(
    runner: &mut dyn Runner,
    request: &Request,
    listed: &Value,
    name: Option<&str>,
    environment: Option<&str>,
    deadline: Deadline,
    progress: &mut Progress,
) -> Result<String, Outcome> {
    let name = match name {
        Some(name) => name.to_owned(),
        None => unused_name(runner, listed)?,
    };
    let mut args = words(&["cloud", "new-machine", "--name"]);
    args.push(name.clone());
    if let Some(environment) = environment {
        args.extend(["--environment".to_owned(), environment.to_owned()]);
    }
    if let Some(provider) = &request.provider {
        args.extend(["--provider".to_owned(), provider.clone()]);
    }
    if let Some(shape) = request.size.as_deref().and_then(machine_shape) {
        args.extend(["--size".to_owned(), shape.to_owned()]);
    }
    if request.no_focus {
        args.push("--no-focus".to_owned());
    }
    args.push("--json".to_owned());
    progress.machine = Some(Machine::Named(name.clone()));
    let made =
        step_result(&runner.cmux(&args)).map_err(|error| start_refused(error, listed, request))?;
    progress.created = Some(name.clone());
    let id = at(&made, "machine_id").as_str().map(str::to_owned);
    if let Some(id) = &id {
        progress.made = Some(id.clone());
        progress.machine = Some(Machine::Target(id.clone()));
    }
    progress.creation = at(&made, "creation_id").as_str().map(str::to_owned);
    if at(&made, "pending").as_bool() != Some(true)
        && let Some(id) = id
    {
        return Ok(id);
    }
    let machine = progress.machine.clone().unwrap_or(Machine::Named(name.clone()));
    let again = again_command(&progress.rerun(request), &machine);
    let what = id.clone().unwrap_or_else(|| name.clone());
    let pending = || {
        failed(
            "cloud.start_pending",
            format!(
                "the new machine {what} is still being made; once `cmux cloud list-machines` lists it, \
                 run: {again}"
            ),
            json!({"again": again, "machine_id": id, "machine_name": name, "app": made,
                   "list": "cmux cloud list-machines --json"}),
            75,
        )
    };
    // A slow create: `--wait` with a prompt waits for it, within what is left of `--timeout`.
    let id = await_created(runner, request, listed, &made, &name, deadline, &pending)?;
    progress.made = Some(id.clone());
    progress.machine = Some(Machine::Target(id.clone()));
    Ok(id)
}

/// How long [`list_unread`] waits for the app's `cloud.machines` answer (a main-actor read of its state, no network).
// timeout: one read of the app's own state for the refusal's detail; no answer leaves the refusal as before.
const LAST_ERROR_WAIT: Duration = Duration::from_secs(5);

/// `cloud.list_unread`: the app has not loaded its Cloud machines, so nothing was made or started. A list
/// refresh that fails reaches only the app's `CloudService.lastError`, never `list-machines`' answer, so the
/// app's last Cloud error (`cloud.machines`' `last_error`, AppControl+Cloud.swift) is added to `message` and
/// `details` when it has one: why the list never loaded (cmuxterm-hq run 43553290380).
fn list_unread(runner: &mut dyn Runner, message: String, mut details: Value) -> Outcome {
    let answer = runner.app("cloud.machines", json!({}), LAST_ERROR_WAIT);
    // The relay's `unavailable` (cmux-tui-core apps/relay.rs) is an app that is not connected: closed, or a
    // locked or asleep Mac. Waiting a moment never loads its list, so the refusal says so and is not
    // retryable; a connected app still loading is (ask-259986a6c4, interim-coord's 3 NIGHTLY readbacks).
    if let Some(Err(refused)) = &answer {
        if at(refused, "code").as_str() == Some("unavailable") {
            details.set("app", Value::String("not_connected".to_owned()));
            details.set("last_error", Value::Null);
            return failed(
                "cloud.app_not_connected",
                "the cmux Mac app is not connected (it is closed, or its Mac is locked or asleep), so it \
                 cannot load its Cloud machines and nothing was made or started: open or unlock the app, then \
                 run this command again",
                details,
                75,
            );
        }
    }
    let last_error = answer
        .and_then(Result::ok)
        .and_then(|answer| at(&answer, "last_error").as_str().map(str::trim).map(str::to_owned))
        .filter(|error| !error.is_empty());
    let message = match &last_error {
        Some(error) => format!("{message}. The app's last Cloud error: {error}"),
        None => message,
    };
    details.set("last_error", last_error.map_or(Value::Null, Value::String));
    let mut outcome = failed("cloud.list_unread", message, details, 75);
    // Its message says to run it again in a moment: a connected app loading its list, so it is retryable.
    if let Outcome::Failed { error, .. } = &mut outcome {
        error["retryable"] = Value::Bool(true);
    }
    outcome
}

/// A machine name for this run: a fresh one no listed machine or create on its way has. It is never one that is:
/// a fresh name that is taken anyway, or a list the app has not loaded (`loaded: false` lists no machines, which
/// says nothing), is a typed error before any `start-session --name` (which would attach to that machine) or
/// `new-machine --name`.
fn unused_name(runner: &mut dyn Runner, listed: &Value) -> Result<String, Outcome> {
    if at(listed, "loaded").as_bool() == Some(false) {
        return Err(list_unread(
            runner,
            "the app has not loaded its Cloud machines yet, so no machine was made or started: run this \
             command again in a moment"
                .to_owned(),
            json!({"list": "cmux cloud list-machines --json"}),
        ));
    }
    let name = runner.fresh_name();
    if lists_name(listed, &name) {
        return Err(failed(
            "cloud.name_taken",
            format!(
                "the new machine's fresh name {name} is taken already, so no machine was made or started: \
                 run this command again"
            ),
            json!({"machine_name": name, "list": "cmux cloud list-machines --json"}),
            75,
        ));
    }
    Ok(name)
}

/// Whether `listed` (`cloud list-machines`) has a machine titled `name` or a create of that name on its way.
pub(super) fn lists_name(listed: &Value, name: &str) -> bool {
    let has = |key: &str, field: &str| {
        at(listed, key)
            .as_array()
            .into_iter()
            .flatten()
            .any(|row| at(row, field).as_str() == Some(name))
    };
    has("machines", "title") || has("creating", "name")
}

/// The app's refusal of the start on this run's fresh name `name`, with no machine of that name made: the app's retry
/// command (`cloud start-session --name NAME`, its `Request.command`) names a machine that does not exist and that the
/// person never asked for, so it becomes this run's own again command, which names no machine. Leo's account,
/// 2026-11-21: `cmux chat --on vm:new --harness claude --no-folder --wait` was refused before any machine (no Cloud
/// connection serves claude), and said "then run cmux vm start-session --name chat-7626761eda3c4404 --agent claude
/// again", a machine `cmux vm ls` never listed. A list that cannot be read, or that has the name, keeps the app's words.
fn unmade_fresh_retry(
    runner: &mut dyn Runner,
    mut error: Value,
    name: &str,
    request: &Request,
) -> Value {
    let Some((start, end)) =
        at(&error, "message").as_str().and_then(|text| fresh_start_command(text, name))
    else {
        return error;
    };
    let Ok(now) = step_result(&runner.cmux(&words(&["cloud", "list-machines", "--json"]))) else {
        return error;
    };
    if at(&now, "loaded").as_bool() == Some(false) || lists_name(&now, name) {
        return error;
    }
    let text = at(&error, "message").as_str().unwrap_or_default();
    let (Some(before), Some(after)) = (text.get(..start), text.get(end..)) else {
        return error;
    };
    let message = format!("{before}`{}`{after}", again_command(request, &Machine::New));
    error.set("message", json!(message));
    error
}

/// Where `message` names the start-session command on the machine `name` (`cmux cloud start-session --name NAME
/// ...`, or its `cmux vm` spelling), backticks included: the byte range, end exclusive.
fn fresh_start_command(message: &str, name: &str) -> Option<(usize, usize)> {
    ["cloud", "vm"].iter().find_map(|scope| {
        let opening = format!("`cmux {scope} start-session --name {name}");
        let start = message.find(&opening)?;
        let after = start.checked_add(opening.len())?;
        let rest = message.get(after..)?;
        if !matches!(rest.chars().next(), Some(' ' | '`')) {
            return None;
        }
        Some((start, after.checked_add(rest.find('`')?)?.checked_add(1)?))
    })
}

/// The commands that go on with this chat.
pub(super) fn follow_ups(machine: &str, session: &str) -> Value {
    let on = |verb: &str| {
        format!(
            "cmux cloud chat {verb} --target machine:{machine} --session {}",
            shell_quote(session)
        )
    };
    json!({
        "send": format!("cmux chat send {session} 'PROMPT' --wait"),
        // Another folder or a repository later, a folderless start's included (chat_cd.rs).
        "cd": format!("cmux chat cd {session} DIR|--repo OWNER/NAME"),
        "status": format!("{} --wait {WAIT_SLICE_SECONDS}", on("status")),
        "last": on("last"),
    })
}

/// `cloud exec` of `script` on the machine: its stdout, or the error.
/// Removes this run's own prompt file after a failed upload or a send refused before it started. Not with a
/// `--timeout` deadline: `cloud exec` has no bound this command can give it, so it could hold the command past
/// `--timeout`, and the file is harmless to leave (mode 0600, in `~/.cmux/prompts` on the person's own machine,
/// holding the prompt they sent there).
fn remove_prompt_file(runner: &mut dyn Runner, machine: &str, file: &str, deadline: Deadline) {
    if deadline.is_bounded() {
        return;
    }
    let _ = exec(runner, machine, &format!("{GUEST_PRELUDE}{file}rm -f \"$f\""));
}

pub(super) fn exec(runner: &mut dyn Runner, machine: &str, script: &str) -> Result<String, Value> {
    // A runner with a deadline gives the machine what is left of it as the command's own limit: the remote script
    // is killed there, whatever happens to this side's wait.
    let bounded;
    let script = match runner.until() {
        None => script,
        Some(until) => {
            let left = until.saturating_duration_since(runner.now());
            match internal::bounded::remote_script(script, left) {
                Some(wrapped) => {
                    bounded = wrapped;
                    bounded.as_str()
                }
                None => return Err(internal::bounded::past_deadline()),
            }
        }
    };
    let args = vec![
        "cloud".to_owned(),
        "exec".to_owned(),
        "--target".to_owned(),
        format!("machine:{machine}"),
        "--command".to_owned(),
        script.to_owned(),
        "--json".to_owned(),
    ];
    let result = match step_result(&runner.cmux(&args)) {
        // A paused or stopped machine is woken, never refused: `cloud exec` does not resume it (only a
        // start-session's connect does), so every read (`cloud chat status|last`), send and `chat cd` on a machine
        // AutoCloud paused while idle ended in "the machine is not running; start it first" (AutoCloud Claude
        // proof, 2026-11-25). It resumes once, as clone_wait's check does, and the command goes again; a refused
        // resume, or a second refusal, is the answer as it came.
        Err(error) if machine_not_running(&error) => {
            let resume = vec![
                "cloud".to_owned(),
                "resume-machine".to_owned(),
                "--target".to_owned(),
                format!("machine:{machine}"),
                "--json".to_owned(),
            ];
            step_result(&runner.cmux(&resume))?;
            // The resume can answer before the machine's record runs: a refusal for its state while it comes up
            // is asked again, every RESUME_PAUSE, for at most RESUME_BOUND (and never past the run's deadline).
            // A try is only made when it can end inside the bound: the pause and the last try's own time both count,
            // so the final ask never runs past RESUME_BOUND.
            let woke = runner.now();
            loop {
                let asked = runner.now();
                let ran = runner.cmux(&args);
                let took = runner.now().saturating_duration_since(asked);
                match step_result(&ran) {
                    Err(error)
                        if (machine_not_running(&error)
                            || at(&error, "code").as_str() == Some("vm_state_conflict"))
                            && runner.now().saturating_duration_since(woke)
                                + RESUME_PAUSE
                                + took
                                < RESUME_BOUND
                            && runner
                                .until()
                                .is_none_or(|until| runner.now() + RESUME_PAUSE + took < until) =>
                    {
                        runner.pause(RESUME_PAUSE);
                    }
                    other => break other?,
                }
            }
        }
        Err(error) if machine_unknown(&error) => {
            unknown_machine_again(runner, machine, &args, error)?
        }
        other => other?,
    };
    Ok(at(&result, "stdout").as_str().unwrap_or_default().to_owned())
}

/// How long a command waits for a machine it resumed to run, and the pause between its tries.
const RESUME_BOUND: Duration = Duration::from_secs(90);
const RESUME_PAUSE: Duration = Duration::from_secs(3);

/// The shell words that set `f` to the prompt file `name` on the machine (after
/// [`GUEST_PRELUDE`], which sets `HOME`): `f=...; `.
fn prompt_file(name: &str) -> String {
    let name: String = name
        .chars()
        .map(|ch| if ch.is_ascii_alphanumeric() || "-_.".contains(ch) { ch } else { '_' })
        .collect();
    format!("f=\"$HOME/.cmux/prompts/\"{}; ", shell_quote(&format!("{name}.prompt")))
}

/// A read of a running turn ([`wait_turn`]'s `cloud exec`) that nothing answered is asked again, with backoff,
/// until `--timeout`'s deadline: a read only reads (`acp wait`, `acp history`, `acp last`), and a slow Cloud API or
/// a machine whose daemon is restarting is not a lost chat (production probe 2026-11-08 19:06Z, run 42511607383:
/// "cmux Cloud didn't answer in time" on the first read, the machine `connected` and `ready`, the prompt queued).
/// A fixed count of tries made a slow-but-working machine `chat.unreachable` with most of `--timeout` left.
/// Only a wait with no deadline (none today: [`wait_turn`] runs only under `--wait` with a prompt) stops after
/// [`UNBOUNDED_READ_TRIES`], the hang breaker.
pub(super) const UNBOUNDED_READ_TRIES: u32 = 30;
/// The longest pause between two unanswered reads.
const MAX_UNANSWERED_PAUSE: Duration = Duration::from_secs(15);

/// Whether a read that went unanswered after `unanswered` unanswered reads in a row is asked again: while the
/// deadline has time left, or, with no deadline, up to [`UNBOUNDED_READ_TRIES`] (logged when it stops).
fn read_again_before(deadline: Deadline, runner: &mut dyn Runner, unanswered: u32) -> bool {
    if deadline.is_bounded() {
        return !deadline.passed(runner);
    }
    let again = unanswered + 1 < UNBOUNDED_READ_TRIES;
    if !again {
        eprintln!(
            "cmux: cloud start-chat: {UNBOUNDED_READ_TRIES} reads in a row went unanswered with no deadline; stopping"
        );
    }
    again
}

/// The pause after the `unanswered`-th unanswered read in a row (from 1): [`NOT_STARTED_PAUSE`], doubled each
/// time, at most [`MAX_UNANSWERED_PAUSE`].
pub(super) fn unanswered_pause(unanswered: u32) -> Duration {
    NOT_STARTED_PAUSE
        .saturating_mul(2u32.saturating_pow(unanswered.saturating_sub(1).min(16)))
        .min(MAX_UNANSWERED_PAUSE)
}

/// Whether a read of a running turn that failed with `error` may be asked again: only when nothing answered it
/// (the Cloud API timed out or could not be reached). Every other failure fails at once, because another read would
/// be refused the same way. The app reports each Cloud API error as `daemon_error` with the person's text
/// (`CloudStrings.apiErrorText`), so a stopped, missing or forbidden machine has no `vm_*` code to read. The match
/// is on the no-answer codes and the app's English no-answer text. In another locale the read is not asked again,
/// and the chat fails as it did before.
fn read_again(error: &Value) -> bool {
    let code = at(error, "code").as_str().unwrap_or_default().to_lowercase();
    let message = at(error, "message").as_str().unwrap_or_default().to_lowercase();
    if command_too_long(error) {
        return false;
    }
    matches!(code.as_str(), "timeout" | "timed_out" | "vm_timeout" | "unreachable")
        || UNANSWERED_TEXT.iter().any(|text| message.contains(text))
}

/// The app's text for a Cloud API call nothing answered (`CloudStrings.apiTimedOut`, `apiUnreachable`).
const UNANSWERED_TEXT: [&str; 2] = ["didn't answer in time", "couldn't reach cmux cloud"];

/// Whether a `cloud exec` was refused before its command started: the machine busy, stopped or
/// gone, the caller not allowed, or the command too long.
fn refused_before_start(error: &Value) -> bool {
    let code = at(error, "code").as_str().unwrap_or_default();
    matches!(code, "vm_busy" | "vm_not_running" | "vm_not_found" | "vm_forbidden")
        || command_too_long(error)
}

/// Whether a refused `cloud exec` was refused for its command's length (nothing of it ran).
fn command_too_long(error: &Value) -> bool {
    let code = at(error, "code").as_str().unwrap_or_default().to_lowercase();
    let message = at(error, "message").as_str().unwrap_or_default().to_lowercase();
    code.contains("too_large")
        || code.contains("too_long")
        || message.contains("too large")
        || message.contains("too long")
        || message.contains("command is over")
        || message.contains("413")
}

/// Writes `prompt` to the session's prompt file on the machine (0600, in the work user's
/// `~/.cmux/prompts`, a file of this upload's own), one `cloud exec` per piece, each piece's base64 decoded there and
/// appended. There is no limit on the prompt: a route that refuses a large piece as too long a
/// command gets small ones, as many as it takes. Answers the [`prompt_file`] words for the send.
pub(super) fn upload_prompt(
    runner: &mut dyn Runner,
    machine: &str,
    session: &str,
    prompt: &[u8],
    deadline: Deadline,
) -> Result<String, Value> {
    use base64::Engine as _;
    // A file of this upload's own: two starts can share a session id, and neither may send the other's text.
    let file = prompt_file(&format!("{session}-{}", uuid::Uuid::new_v4().simple()));
    let mut piece = PROMPT_PIECE_BYTES;
    let mut sent = 0;
    while sent < prompt.len() {
        // No piece past the deadline; the pieces so far stay in this run's own file (mode 0600), never sent.
        if deadline.passed(runner) {
            return Err(
                json!({"code": OUT_OF_TIME, "message": "--timeout ran out during the prompt's upload"}),
            );
        }
        let end = sent.saturating_add(piece).min(prompt.len());
        let chunk = prompt.get(sent..end).unwrap_or_default();
        let encoded = base64::engine::general_purpose::STANDARD.encode(chunk);
        // The first piece starts the file over: a retry of this run's upload never appends twice.
        let start = if sent == 0 { ": > \"$f\" && " } else { "" };
        let script = format!(
            "{GUEST_PRELUDE}umask 077; mkdir -p \"$HOME/.cmux/prompts\" && {file}{start}\
             printf '%s' '{encoded}' | base64 -d >> \"$f\" && echo \"@@size $(wc -c < \"$f\")\""
        );
        let stdout = match exec(runner, machine, &script) {
            Ok(stdout) => stdout,
            Err(error) if command_too_long(&error) && piece > SMALL_PROMPT_PIECE_BYTES => {
                piece = SMALL_PROMPT_PIECE_BYTES;
                continue;
            }
            Err(error) => {
                remove_prompt_file(runner, machine, &file, deadline);
                return Err(error);
            }
        };
        let size = sections(&stdout).get("size").and_then(|size| size.trim().parse::<usize>().ok());
        if size != Some(end) {
            remove_prompt_file(runner, machine, &file, deadline);
            return Err(json!({
                "code": "chat.upload_failed",
                "message": format!(
                    "the prompt file on the machine holds {} bytes after {end} were sent",
                    size.map_or_else(|| "an unknown number of".to_owned(), |size| size.to_string())
                ),
            }));
        }
        sent = end;
    }
    Ok(file)
}

/// A start the app refused: a machine cap names the account's machines and the commands that
/// make room ([`cap`]); any other refusal is [`app_failure`].
fn start_refused(error: Value, listed: &Value, request: &Request) -> Outcome {
    let code = at(&error, "code").as_str().unwrap_or_default();
    let message = at(&error, "message").as_str().unwrap_or_default();
    let resource = at(&error, "details").get("resource").and_then(Value::as_str);
    match cap::cap_of(code, message, resource) {
        Some(found) if !signed_out(&error) => cap_refusal(found, listed, request, error),
        _ => app_failure(error),
    }
}

/// `cloud.machine_cap` or `cloud.spend_cap`: the stop `found` refused, the account's machines in `listed`
/// and the commands that free one; `app` is what the app answered, its own words included.
fn cap_refusal(found: cap::Cap, listed: &Value, request: &Request, app: Value) -> Outcome {
    let (mut text, mut details) =
        cap::at_cap(found, listed, |id| again_command(request, &Machine::Target(id.to_owned())));
    let room = cap::room(found, at(&app, "details"), listed);
    if let Some(room) = &room {
        let how = if room.archive { "archives and deletes" } else { "deletes" };
        text.push_str(&format!(
            "\nMake room: `{} --make-room` {how} {} first, then starts.",
            again_command(request, &request.machine),
            room.name
        ));
    }
    if let Some(fields) = details.as_object_mut() {
        fields.insert("make_room".to_owned(), room.as_ref().map_or(Value::Null, cap::Room::json));
        fields.insert("app".to_owned(), app);
    }
    failed(cap::code_of(found), text, details, 1)
}

/// A create that failed after the app answered it pending (its row under `creating`, or the machine it became
/// under `machines`, with status `failed`): the same answer as a create refused at once. A cap reason is the cap
/// answer, on the latest list (`now`); any other is `cloud.start_failed` with the reason.
fn create_failed(request: &Request, created: &Value, row: &Value, now: &Value) -> Outcome {
    let code = at(row, "error").get("code").and_then(Value::as_str).unwrap_or_default();
    let reason = at(row, "error")
        .get("message")
        .and_then(Value::as_str)
        .or_else(|| at(row, "reason").as_str())
        .unwrap_or("no reason given");
    let resource =
        at(row, "error").get("details").and_then(|d| d.get("resource")).and_then(Value::as_str);
    let app = json!({"app": created, "creation": row});
    match cap::cap_of(code, reason, resource) {
        Some(found) => cap_refusal(found, now, request, app),
        None => failed(
            "cloud.start_failed",
            format!("the new machine's create failed: {reason}"),
            app,
            1,
        ),
    }
}

/// A failure after the chat started: the answer so far goes with it.
fn sent_failure(error: Value, answer: Value) -> Outcome {
    let message = at(&error, "message").as_str().unwrap_or("cloud exec failed");
    failed(
        "chat.unreachable",
        format!("the chat started, but its machine did not answer: {message}"),
        json!({"answer": answer, "app": error}),
        1,
    )
}

/// Prints the outcome and answers the exit code.
fn report(outcome: &Outcome, output: OutputMode) -> i32 {
    match outcome {
        Outcome::Failed { error, exit } => super::wire::print_local_error(error, output, *exit),
        Outcome::Done(answer) if output == OutputMode::Human => {
            match at(answer, "reply").as_str() {
                // Text from the machine: no terminal controls reach this terminal.
                Some(reply) => println!("{}", super::wire::sanitize_remote_text(reply)),
                None => {
                    let machine = at(answer, "machine_id").as_str().unwrap_or_default();
                    let on = match at(answer, "machine_name").as_str() {
                        Some(name) => format!("{name} (vm:{machine})"),
                        None => format!("vm:{machine}"),
                    };
                    println!(
                        "{} {} on {on}.",
                        if at(answer, "sent").as_bool() == Some(false) {
                            "Started"
                        } else {
                            "Sent to"
                        },
                        at(answer, "session_id").as_str().unwrap_or_default()
                    );
                }
            }
            eprintln!(
                "vm {}  session_id {}  tab_id {}",
                at(answer, "machine_id").as_str().unwrap_or_default(),
                at(answer, "session_id").as_str().unwrap_or_default(),
                at(answer, "tab_id").as_str().unwrap_or_default()
            );
            0
        }
        Outcome::Done(answer) => super::wire::print_local_success(answer, output),
    }
}

mod cap;
mod clone_wait;
mod create;
use create::{await_created, in_configuration, machine_shape, on_team, provider_word, restored};
pub(in crate::cli) use create::{option_id, size_word};
pub(in crate::cli) mod direct;
mod fault;
mod folder;
mod fresh;
mod globals;
pub(super) use globals::{forwarded_globals, fresh_machine_name};
mod internal;
mod link_send;
mod make_room;
use link_send::{link_send_landed, send_over_link};
use make_room::make_room;
mod no_connection;
mod recover;
use no_connection::app_failure;
mod refusal;
mod repo;
mod setting_words;
use refusal::{machine_not_running, machine_unknown, unknown_machine_again};
#[cfg(test)]
use repo::REPO_WITH_FOLDER;
use repo::{in_clone, repo_ask};
mod settings_exec;
#[cfg(test)]
use settings_exec::settings_script;
use settings_exec::{apply_settings, link_settings};
mod chat_name;
pub(super) use chat_name::ChatName;
#[cfg(test)]
use chat_name::name_tries;
use chat_name::{name_refused, name_script};
mod start_fault;
use folder::local_folder;
use internal::link_wait;
mod support;
mod timed;
use timed::Timed;
mod turn_records;
use support::{Turn, at, folder_kind, last_turn, reply, session_cwd, words};
use turn_records::{PRE_REQUEST_MARKS, first_output_ms, is_agent_output};
// `cmux chat cd` reads the same guest script sections.
pub(in crate::cli) use support::sections;

#[cfg(test)]
pub(in crate::cli) mod tests;
