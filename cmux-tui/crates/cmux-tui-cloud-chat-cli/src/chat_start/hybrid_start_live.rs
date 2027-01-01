use super::*;

pub(super) enum Msg {
    Event(Event),
    Machine(Result<String, String>),
}

pub(super) struct Live {
    pub(super) global: GlobalArgs,
    pub(super) session: String,
    pub(super) target: String,
    pub(super) machine: Option<String>,
    pub(super) began: Instant,
    pub(super) deadline: Instant,
    /// The app's acpmux, where the chat runs and its tags live.
    pub(super) socket: Option<PathBuf>,
    pub(super) send: mpsc::Sender<Msg>,
    pub(super) events: mpsc::Receiver<Msg>,
    /// The turn watcher and the machine's start: this driver owns them, and they end with its
    /// process (the drive's own deadline bounds it).
    pub(super) threads: Vec<std::thread::JoinHandle<()>>,
    /// The machine's start is under way: no answer from it yet.
    pub(super) pending: bool,
    /// [`TURN_END_FLAG`]: no tool watch and no stage tags.
    pub(super) turn_end: bool,
}

pub(super) fn reason_of(error: &Value) -> String {
    error.get("message").and_then(Value::as_str).map_or_else(|| error.to_string(), str::to_owned)
}

/// The machine for `target`: a new one through `vm new --wait`'s own create and wait, or an
/// existing one resumed (when it is not running) and waited on the same way.
pub(super) fn ready_machine(runner: &mut dyn Runner, target: &str) -> Result<String, Value> {
    let ready = if target == "new" {
        let tail = ["--wait".to_owned()];
        let request = vm_ready::parse(&tail, vm_ready::fresh_vm_name)
            .unwrap_or_else(|| Err("no wait".to_owned()))
            .map_err(|error| json!({"message": error}))?;
        vm_ready::new_and_wait(runner, &request)?
    } else {
        let listed = step_result(&runner.cmux(&words(&["cloud", "list-machines", "--json"])))?;
        let running = listed.get("machines").and_then(Value::as_array).is_some_and(|rows| {
            rows.iter().any(|row| {
                row.get("machine_id").and_then(Value::as_str) == Some(target)
                    && row.get("status").and_then(Value::as_str) == Some("running")
            })
        });
        if !running {
            let target = format!("machine:{target}");
            step_result(&runner.cmux(&words(&[
                "cloud",
                "resume-machine",
                "--target",
                &target,
                "--json",
            ])))?;
        }
        let started = runner.now();
        vm_ready::wait_until_ready(
            runner,
            vm_ready::Ready {
                id: Some(target.to_owned()),
                name: target,
                configured: false,
                started,
                timeout: vm_ready::DEFAULT_TIMEOUT,
                created: &Value::Null,
                replaces: None,
            },
        )?
    };
    ready
        .get("machine_id")
        .and_then(Value::as_str)
        .map(str::to_owned)
        .ok_or_else(|| json!({"message": "the machine's answer names no machine_id"}))
}

pub(super) fn words(list: &[&str]) -> Vec<String> {
    list.iter().map(|word| (*word).to_owned()).collect()
}

/// The turn watcher: `TurnEnded` when the chat's turn ends, `TurnStarted` when the next one
/// starts, `Stop` when the chat closes or cannot be read; each one acpmux wait.
pub(super) fn watch_turns(session: String, socket: Option<PathBuf>, send: mpsc::Sender<Msg>) {
    let mut until = ["ready", "closed"];
    loop {
        let answer = match crate::host::agents_chat_acp_wait_until(
            &session,
            &until,
            TURN_SLICE,
            socket.as_deref(),
        ) {
            Ok(answer) => answer,
            Err(_) => {
                let _ = send.send(Msg::Event(Event::Stop));
                return;
            }
        };
        if answer.get("timedOut").and_then(Value::as_bool) == Some(true) {
            continue;
        }
        let row = answer
            .pointer("/resolved/0")
            .or_else(|| answer.pointer("/sessions/0"))
            .unwrap_or(&Value::Null);
        let closed = row.get("missing") == Some(&Value::Bool(true))
            || matches!(
                row.get("status").and_then(Value::as_str),
                Some("closed" | "disconnected" | "failed")
            );
        let event = match until[0] {
            _ if closed => Event::Stop,
            "ready" => Event::TurnEnded,
            _ => Event::TurnStarted,
        };
        let stop = event == Event::Stop;
        if send.send(Msg::Event(event)).is_err() || stop {
            return;
        }
        until[0] = if until[0] == "ready" { "running" } else { "ready" };
    }
}

/// The tool event a `session/update` is, with `open` the tool calls still running: a new
/// `tool_call` starts one, a `tool_call_update` that is `completed` or `failed` ends it. A call
/// seen twice, or an end of one never seen, is no event.
pub(super) fn tool_event(
    update: &Value,
    open: &mut std::collections::BTreeSet<String>,
) -> Option<Event> {
    let update = update.get("update").unwrap_or(update);
    let id = update.get("toolCallId").and_then(Value::as_str)?;
    let status = update.get("status").and_then(Value::as_str);
    let ended = matches!(status, Some("completed" | "failed"));
    match update.get("sessionUpdate").and_then(Value::as_str)? {
        "tool_call" if ended => None,
        "tool_call" => open.insert(id.to_owned()).then_some(Event::ToolStarted),
        "tool_call_update" if ended => open.remove(id).then_some(Event::ToolEnded),
        _ => None,
    }
}

/// Feeds the chat's tool calls to the driver until its deadline, so a long turn can move at a tool
/// boundary. A failed follow feeds none: the move waits for the turn's end, as before.
pub(super) fn watch_tools(
    session: String,
    socket: Option<PathBuf>,
    send: mpsc::Sender<Msg>,
    until: Instant,
) {
    let mut open = std::collections::BTreeSet::new();
    let followed = crate::host::agents_chat_acp_follow_updates(
        &session,
        socket.as_deref(),
        until,
        &mut |update| {
            tool_event(update, &mut open).is_none_or(|event| send.send(Msg::Event(event)).is_ok())
        },
    );
    if let Err(error) = followed {
        println!("{}", json!({"log": format!("no tool events: {error}")}));
    }
}

impl Live {
    pub(super) fn new(global: &GlobalArgs, session: &str, target: &str, turn_end: bool) -> Self {
        let (send, events) = mpsc::channel();
        let began = Instant::now();
        let socket = crate::host::agents_chat_app_acpmux(global);
        let watcher = send.clone();
        let watched = session.to_owned();
        let (tools, tooled, tool_socket) = (send.clone(), session.to_owned(), socket.clone());
        let deadline = began + DRIVE_DEADLINE;
        let turn_socket = socket.clone();
        let spawned = std::thread::Builder::new()
            .name("hybrid-start-turns".into())
            .spawn(move || watch_turns(watched, turn_socket, watcher));
        let mut threads = match spawned {
            Ok(thread) => vec![thread],
            // No turn events: the chat is taken as closed, so nothing moves it.
            Err(_) => {
                let _ = send.send(Msg::Event(Event::Stop));
                Vec::new()
            }
        };
        // A turn-end drive feeds no tool events, so the chat moves only between turns.
        if !turn_end {
            let followed = std::thread::Builder::new()
                .name("hybrid-start-tools".into())
                .spawn(move || watch_tools(tooled, tool_socket, tools, deadline));
            threads.extend(followed.ok());
        }
        Self {
            global: global.clone(),
            session: session.to_owned(),
            target: target.to_owned(),
            machine: (target != "new").then(|| target.to_owned()),
            began,
            deadline,
            socket,
            send,
            events,
            threads,
            pending: false,
            turn_end,
        }
    }
}

/// The chat's tags for `cloud` on `machine` (module docs): the machine only once it is known.
pub(super) fn boot_tags(cloud: Cloud, machine: Option<&str>) -> Value {
    let mut tags = json!({hybrid_tools::STAGE_TAG: hybrid_tools::stage_tag(cloud)});
    if let Some(machine) = machine.filter(|machine| !machine.is_empty())
        && let Some(obj) = tags.as_object_mut()
    {
        obj.insert(hybrid_tools::MACHINE_TAG.into(), json!(machine));
    }
    tags
}

/// The stage tag the drive leaves behind: its last stage, or `none` when the chat stays here
/// (stopped before the machine was ready, or the drive ran out), so no tool call waits on it.
pub(super) fn end_stage(state: &State) -> Cloud {
    match state.cloud {
        Cloud::Live | Cloud::Failed => state.cloud,
        _ => Cloud::None,
    }
}

impl Live {
    /// Sets the chat's stage tags (module docs); they live until the drive could still run.
    /// A turn-end drive sets none: its tool calls run here, where the chat's files are.
    pub(super) fn tag(&self, cloud: Cloud) {
        if self.turn_end {
            return;
        }
        let left = (self.deadline + MACHINE_GRACE).saturating_duration_since(Instant::now());
        let tags = boot_tags(cloud, self.machine.as_deref());
        let set = crate::host::agents_chat_acp_set_tags(
            &self.session,
            &tags,
            left.as_secs().max(1),
            self.socket.as_deref(),
        );
        if let Err(error) = set {
            println!("{}", json!({"log": format!("no stage tag: {error}")}));
        }
    }
}

impl Drive for Live {
    fn now_ms(&mut self) -> u64 {
        u64::try_from(self.began.elapsed().as_millis()).unwrap_or(u64::MAX)
    }

    fn create_machine(&mut self) {
        let (global, target, send) = (self.global.clone(), self.target.clone(), self.send.clone());
        let failed = send.clone();
        let spawned =
            std::thread::Builder::new().name("hybrid-start-machine".into()).spawn(move || {
                let mut runner = cloud_start_chat::SelfRunner::new(&global);
                let made = ready_machine(&mut runner, &target).map_err(|error| reason_of(&error));
                let _ = send.send(Msg::Machine(made));
            });
        match spawned {
            Ok(thread) => {
                self.threads.push(thread);
                self.pending = true;
            }
            Err(error) => {
                let _ = failed.send(Msg::Machine(Err(format!("the machine start: {error}"))));
            }
        }
    }

    fn next(&mut self) -> Option<Event> {
        let now = Instant::now();
        let message = match self.deadline.checked_duration_since(now) {
            Some(left) => self.events.recv_timeout(left).ok()?,
            // Past the deadline only a machine on its way is waited on, so the one that comes is
            // paused, never left awake with no chat on it.
            None if self.pending => {
                let end = self.deadline + MACHINE_GRACE;
                loop {
                    let left = end.checked_duration_since(Instant::now())?;
                    match self.events.recv_timeout(left).ok()? {
                        Msg::Event(_) => {}
                        machine => break machine,
                    }
                }
            }
            None => return None,
        };
        match message {
            Msg::Event(event) => Some(event),
            Msg::Machine(Ok(id)) => {
                (self.machine, self.pending) = (Some(id), false);
                Some(Event::MachineReady)
            }
            Msg::Machine(Err(reason)) => {
                self.pending = false;
                Some(Event::MachineFailed { reason })
            }
        }
    }

    fn move_chat(&mut self) -> Result<(), (String, bool)> {
        let Some(machine) = self.machine.clone() else {
            return Err(("no machine".to_owned(), false));
        };
        move_once(&self.global, &self.session, &machine)
    }

    /// No Auto store yet for a hybrid start: the store's planned move (`/v1/auto-sessions`,
    /// cmux#52931) is not wired, so every start takes the transfer, as before.
    fn auto_store(&mut self) -> AutoStore {
        AutoStore::default()
    }

    /// Never asked while [`Live::auto_store`] is absent; were it, `auto.off` sends the chat
    /// back to the transfer.
    fn ask_holder_move(&mut self) -> Event {
        Event::HolderRefused { code: Refusal::Off }
    }

    fn pause_machine(&mut self) {
        let Some(machine) = self.machine.clone() else { return };
        // Live sync with a paused machine would only redial it: it stops first.
        #[cfg(unix)]
        if let Err(error) = crate::host::link_live_stop_chat(&self.session) {
            eprintln!("cmux chat start: stopping live sync of {}: {error:#}", self.session);
        }
        let mut runner = cloud_start_chat::SelfRunner::new(&self.global);
        let paused = step_result(&runner.cmux(&pause_words(&machine)));
        println!("{}", json!({"paused": machine, "ok": paused.is_ok()}));
    }

    fn show(&mut self, cloud: Cloud, reason: Option<&str>) {
        let show = hybrid_show::show_line(
            cloud,
            &self.session,
            reason,
            self.machine.as_deref(),
            unix_ms(),
        )
        .to_string();
        // The log first, then the signal: a watcher woken by the rename reads this Show.
        println!("{show}");
        let _ = std::io::Write::flush(&mut std::io::stdout());
        if let Err(error) = signal_show(&self.session, &show) {
            println!("{}", json!({"log": format!("no show signal: {error}")}));
        }
        self.tag(cloud);
    }

    fn log(&mut self, line: &str) {
        println!("{line}");
    }
}
