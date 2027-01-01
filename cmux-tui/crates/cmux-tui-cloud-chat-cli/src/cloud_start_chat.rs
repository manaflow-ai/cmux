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

use crate::host::{GlobalArgs, OutputMode, UsageError};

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
pub const GUEST_PRELUDE: &str = "export HOME=\"${HOME:-/home/cmux}\"; c=cmux-tui; \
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
pub const TAKES_VALUE: &[&str] = &[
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
pub enum Machine {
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
pub struct Request {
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
    /// `--provider <name>`: the infrastructure provider for a new machine.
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
pub enum Parsed {
    Help,
    Run(Box<Request>),
}

/// Cloud v1 is off: Cloud is cloud-ts (2026-12-04). `cloud start-chat` and the direct `cloud resume-machine` make and
/// wake no machine.
pub const CLOUD_V1_OFF: bool = !cfg!(test); // this crate's own tests still run the kept code

/// `Some(exit code)` when `args` is `cloud start-chat …`.
pub fn run_if_requested(args: &[String]) -> Option<i32> {
    let (mut global, command_args) = crate::host::parse_globals(args).ok()?;
    let [cloud, verb, rest @ ..] = command_args.as_slice() else { return None };
    if cloud != "cloud" || verb != "start-chat" {
        return None;
    }
    // Cloud v1 is off: Cloud is cloud-ts (2026-12-04).
    if CLOUD_V1_OFF {
        eprintln!(
            "cmux cloud start-chat is not available: start a Cloud chat from the chat composer"
        );
        return Some(1);
    }
    if let Some(code) = crate::host::fault_drill_run_if_requested(&global, rest) {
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
            print!("{}", crate::host::start_chat_usage());
            return Some(0);
        }
        Ok(Parsed::Run(request)) => *request,
        // A folder refused for what it is: its reason and what to do, not the whole help.
        Err(error) => {
            if let Some(code) = folder_refused(&error, global.output) {
                return Some(code);
            }
            return Some(crate::host::app_failure(
                "usage.invalid",
                &format!("cmux: {}\n{}", error.0, crate::host::start_chat_usage()),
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
pub fn folder_refused(error: &UsageError, output: OutputMode) -> Option<i32> {
    let reason = folder::refusal(error)?;
    Some(crate::host::app_failure(folder::REFUSED_CODE, &format!("cmux: {reason}"), output, 2))
}

/// Runs `request` with this binary's own app verbs and prints the answer: `cloud start-chat`
/// and `cmux chat --on vm:…` (chat_start.rs) are the same run.
pub(super) fn start(global: &GlobalArgs, request: &Request) -> i32 {
    // `--allow-large`: the copy of this folder sends it whole, whichever surface runs it.
    if request.allow_large
        && let Some(dir) = &request.from_folder
        && let Err(error) = cmux_tui_link_sync::sync_cli::size_cap::allow(std::path::Path::new(dir))
    {
        let message = format!("cmux: {error:#}");
        return crate::host::app_failure(folder::REFUSED_CODE, &message, global.output, 2);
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
        crate::host::start_stages_print_table(request.timings, answer);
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
        Outcome::Done(page) => crate::host::print_local_success(&page, global.output),
        Outcome::Failed { error, exit } => {
            crate::host::print_local_error(&error, global.output, exit)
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
                crate::host::sanitize_remote_text(text.trim())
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
    let mut page =
        crate::host::agents_chat_page_of_events(session, &events, after, limit, more_before);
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
pub fn send_to(
    runner: &mut dyn Runner,
    request: &Request,
    machine_id: &str,
    session: &str,
) -> Outcome {
    crate::last_chat::remember(session, Some(machine_id));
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

/// The app's `cloud list-machines` answer, or its error. A list this process read within [`LIST_REUSE`] answers
/// again (`cmux chat --on cloud` asks whether it is signed in, then for its VMs: one read).
pub fn app_machines(global: &GlobalArgs) -> Result<Value, Value> {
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
pub fn app_step(global: &GlobalArgs, args: &[String]) -> Result<Value, Value> {
    app_step_with_options(global, args, false)
}

/// Runs one app verb, optionally asking `action.run` to join an existing keyed run without
/// claiming a missing key.
pub fn app_step_with_options(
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
pub fn app_step_as_caller(global: &GlobalArgs, args: &[String]) -> Ran {
    let mut runner = SelfRunner { globals: caller_globals(global), ..SelfRunner::new(global) };
    let mut args = args.to_vec();
    args.push("--json".to_owned());
    runner.cmux(&args)
}

/// Every global a step run as the caller is given: [`forwarded_globals`], `--session`, `--machine` and the key.
pub fn caller_globals(global: &GlobalArgs) -> Vec<String> {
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
pub fn lift_output_of(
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

mod parse;
pub use parse::parse;
#[allow(unused_imports)]
pub(crate) use parse::*;

mod runner;
#[allow(unused_imports)]
pub(crate) use runner::*;
pub use runner::{Outcome, Ran, Runner, SelfRunner, failed, step_json, step_result};

mod steps;
pub use steps::run;
#[allow(unused_imports)]
pub(crate) use steps::*;

mod wait;
#[allow(unused_imports)]
pub(crate) use wait::*;
pub use wait::{MAX_STATUS_WAIT_SECONDS, send, status};

mod machine_ops;
#[allow(unused_imports)]
pub(crate) use machine_ops::*;
pub use machine_ops::{exec, report};

mod cap;
mod clone_wait;
mod create;
use create::{await_created, in_configuration, machine_shape, on_team, provider_word, restored};
pub use create::{option_id, size_word};
pub mod direct;
mod folder;
mod fresh;
mod globals;
pub use globals::{forwarded_globals, fresh_machine_name};
pub mod internal;
mod link_send;
mod wait_script;
use wait_script::{baseline_read, sent_turn_wait_script};
pub(super) use wait_script::{turn_wait_script, waited_for_start};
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
pub mod sign_in;
#[cfg(test)]
use settings_exec::settings_script;
use settings_exec::{apply_settings, link_settings};
mod chat_name;
pub(super) use chat_name::ChatName;
#[cfg(test)]
use chat_name::name_tries;
use chat_name::{name_refused, name_script};
mod start_fault;
pub use folder::local_folder;
use internal::link_wait;
mod stage_marks;
mod support;
mod timed;
use timed::Timed;
mod turn_records;
use support::{Turn, at, folder_kind, last_turn, reply, session_cwd};
use turn_records::{PRE_REQUEST_MARKS, first_output_ms, is_agent_output};
// `cmux chat cd` reads the same guest script sections.
pub(crate) use setting_words::setting_word;
pub use setting_words::shell_quote;
pub use support::{sections, words};

#[cfg(test)]
pub mod tests;
