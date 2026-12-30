use super::*;

/// One run of this binary: its exit code and what it printed.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Ran {
    pub code: i32,
    pub stdout: String,
    pub stderr: String,
}

/// How the steps run: this binary in a child process, or a fake in tests.
pub trait Runner {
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
        cmux_tui_link_sync::sync_cli::estimate::answer(std::path::Path::new(folder))
    }
}

pub struct SelfRunner {
    pub(crate) globals: Vec<String>,
    pub(crate) global: GlobalArgs,
    /// The program each step runs: this binary (a test: a stand-in).
    pub(crate) exe: Option<std::path::PathBuf>,
    /// [`Runner::until`]: `None` for every caller but the carrier fault drill, which runs each step as before.
    pub(crate) until: Option<Instant>,
    /// The app's machine list just read for this start ([`app_machines`]): the answer to the start's first
    /// `cloud list-machines`, once, with no child. Every later read asks the app.
    pub(crate) listed: Option<Ran>,
}

impl SelfRunner {
    pub fn new(global: &GlobalArgs) -> Self {
        Self {
            globals: forwarded_globals(global),
            global: global.clone(),
            exe: None,
            until: None,
            listed: None,
        }
    }

    /// The same runner, whose first `cloud list-machines` answers `listed` ([`SelfRunner::listed`]).
    pub(crate) fn listed(mut self, listed: Option<Ran>) -> Self {
        self.listed = listed;
        self
    }

    /// The same runner, each of whose steps ends by `until` ([`Runner::until`]).
    pub fn until(mut self, until: Instant) -> Self {
        self.until = Some(until);
        self
    }

    /// Runs `exe` instead of this binary (a test's stand-in `cmux`).
    pub fn running(mut self, exe: std::path::PathBuf) -> Self {
        self.exe = Some(exe);
        self
    }
}

/// This binary as the runner of another command's steps (`cmux chat cd`, chat_cd.rs), reaching the same app.
pub(crate) fn self_runner(global: &GlobalArgs) -> impl Runner {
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
        command.env(crate::vm_words::STEP_ENV, "1").args(&self.globals).args(args);
        Ok(command)
    }
}

impl Runner for SelfRunner {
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
        crate::host::state_push_wait(&self.global, id, team, max)
    }

    fn now(&mut self) -> Instant {
        Instant::now()
    }

    fn until(&mut self) -> Option<Instant> {
        self.until
    }

    fn estimate(&mut self, folder: &str) -> Value {
        let Ok(estimate) =
            cmux_tui_link_sync::sync_cli::estimate::of_folder(std::path::Path::new(folder))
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
        let mut stream = crate::host::app_connect_command(&self.global).ok()?;
        crate::host::app_request_stream_by(&mut stream, method, params, timeout, self.until).ok()
    }
}

/// What the command answers: the result object, or an error object and its exit code.
#[derive(Debug, PartialEq)]
pub enum Outcome {
    Done(Value),
    Failed { error: Value, exit: i32 },
}

pub fn failed(code: &str, message: impl Into<String>, details: Value, exit: i32) -> Outcome {
    Outcome::Failed {
        error: json!({"code": code, "message": message.into(), "details": details,
                      "retryable": false}),
        exit,
    }
}

/// A step's printed JSON: the whole text, or else its last line that is JSON.
pub fn step_json(text: &str) -> Option<Value> {
    let text = text.trim();
    serde_json::from_str::<Value>(text).ok().or_else(|| {
        text.lines().rev().find_map(|line| serde_json::from_str::<Value>(line.trim()).ok())
    })
}

/// The app's answer to one `--json` step: its `result`, or its error object.
pub fn step_result(ran: &Ran) -> Result<Value, Value> {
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
pub(crate) fn again_command(request: &Request, machine: &Machine) -> String {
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
pub(crate) fn signed_out(error: &Value) -> bool {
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
pub(crate) struct StartStage {
    pub(crate) machine_id: Option<String>,
    pub(crate) status: Option<String>,
    pub(crate) creating: bool,
    pub(crate) listed: bool,
    /// Why the create failed, as the app's `creating` row says.
    pub(crate) reason: Option<String>,
    /// The machine list could not be read.
    pub(crate) unread: bool,
}

impl StartStage {
    /// The machine will not come up: asking again cannot help.
    pub(crate) fn is_final(&self) -> bool {
        matches!(self.status.as_deref(), Some("failed" | "destroyed" | "deleting" | "deleted"))
    }

    pub(crate) fn describe(&self) -> String {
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

    pub(crate) fn json(&self) -> Value {
        json!({"describe": self.describe(), "machine_id": self.machine_id, "status": self.status,
               "creating": self.creating, "listed": self.listed, "reason": self.reason})
    }
}

/// Reads [`StartStage`] for the machine a pending `start-session` names (by id, else by name).
pub(crate) fn start_stage(runner: &mut dyn Runner, started: &Value) -> StartStage {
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
pub(crate) struct Deadline(pub(crate) Option<Instant>);

impl Deadline {
    pub(crate) fn of(request: &Request, began: Instant) -> Self {
        if let Some(until) = request.until {
            return Self(Some(until));
        }
        let bounded = request.bounded || (request.wait && request.prompt.is_some());
        Self(bounded.then(|| began.checked_add(request.timeout).unwrap_or(began)))
    }

    /// What is left of it; `None` with no deadline.
    pub(crate) fn left(self, runner: &mut dyn Runner) -> Option<Duration> {
        self.0.map(|end| end.saturating_duration_since(runner.now()))
    }

    /// Whether it bounds anything (`--wait` with a prompt, or `--timeout` given).
    pub(crate) fn is_bounded(self) -> bool {
        self.0.is_some()
    }

    pub(crate) fn passed(self, runner: &mut dyn Runner) -> bool {
        self.left(runner).is_some_and(|left| left.is_zero())
    }

    /// `own`, or what is left when that is less.
    pub(crate) fn bound(self, runner: &mut dyn Runner, own: Duration) -> Duration {
        self.left(runner).map_or(own, |left| left.min(own))
    }
}

/// The code an upload past the deadline fails with (`upload_prompt`): the caller answers it as a start out of time.
pub(crate) const OUT_OF_TIME: &str = "cloud.start_pending";

/// The deadline passed before the prompt was sent: nothing more starts or is sent, and `machine` (one made so far,
/// or the chat's) is there for the same ask again. `answer` holds the chat's ids once it started.
pub(crate) fn out_of_time(request: &Request, machine: &Machine, answer: Value) -> Outcome {
    out_of_time_again(request, again_command(request, machine), machine, answer)
}

/// [`out_of_time`] with `again` as the command to ask again.
pub(crate) fn out_of_time_again(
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
pub(crate) struct Progress {
    /// The machine id this run made, once it has one.
    pub(crate) made: Option<String>,
    /// The machine the command to ask again names, once the run has one.
    pub(crate) machine: Option<Machine>,
    /// The chat's machine id, session and answer so far, once a chat started.
    pub(crate) chat: Option<(String, String, Value)>,
    /// The prompt is on its way to the machine, or there: the send ran.
    pub(crate) sending: bool,
    /// The name this run gave its own `cloud new-machine`, once the app took that create: a rerun names it (in
    /// `machine` too), so a create still on its way with no machine id yet is found by name, never made twice.
    pub(crate) created: Option<String>,
    /// That create's `creation_id`, when the app answered it pending with no machine id.
    pub(crate) creation: Option<String>,
    /// The command to ask again when it is not a start (`cmux chat send SESSION`'s own send, [`send_to`]).
    pub(crate) again: Option<String>,
    /// The newest turn before the send, once the send answered: the timeout's `cloud chat status --after`.
    pub(crate) baseline: Option<u64>,
}

impl Progress {
    /// [`out_of_time`], with this run's own command to ask again when it has one.
    pub(crate) fn out_of_time(
        &self,
        request: &Request,
        machine: &Machine,
        answer: Value,
    ) -> Outcome {
        match &self.again {
            Some(again) => out_of_time_again(request, again.clone(), machine, answer),
            None => out_of_time(request, machine, answer),
        }
    }

    /// The request to ask again: once the app took this run's create, that machine has its environment. A create
    /// with no answer keeps it: a rerun of the name then finds the create, or makes it in the environment.
    pub(crate) fn rerun(&self, request: &Request) -> Request {
        let environment = if self.created.is_some() { None } else { request.environment.clone() };
        let provider = if self.created.is_some() { None } else { request.provider.clone() };
        let size = if self.created.is_some() { None } else { request.size.clone() };
        let snapshot = if self.created.is_some() { None } else { request.snapshot.clone() };
        Request { environment, provider, size, snapshot, ..request.clone() }
    }

    /// The deadline passed during a step: that phase's timeout, whatever the step answered. Before the prompt may
    /// have reached the machine, `cloud.start_pending`; once it may have, `chat.wait_timeout` on the chat's session
    /// or, with no session, `cloud.start_pending` that says it may be there.
    pub(crate) fn late(&self, request: &Request) -> Outcome {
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
