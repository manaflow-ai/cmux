//! Thin re-export shim and host callback bridge for `cmux_tui_cloud_chat_cli`.

use std::path::PathBuf;
use std::time::{Duration, Instant};

use serde_json::{Value, json};

use super::{
    GlobalArgs, OutputMode, UsageError, account_limit, agents, app, app_action_help, auth_token,
    chat_start, cloud_client_session, cloud_journey, cloud_machines, command, machine_join, mcp,
    parse_globals, start_stages, vm, vm_ready, vm_short, wire,
};
use crate::block_on::BlockOnErased as _;

pub(super) mod fault;

pub(super) mod internal {
    pub(crate) use cmux_tui_cloud_chat_cli::cloud_start_chat::internal::{
        bounded, chat_tab, link_wait,
    };

    pub(crate) mod fault_routes;
}

pub(super) mod direct {
    use super::{GlobalArgs, install_hooks, to_ext_global};

    pub(in crate::cli) fn run_if_requested(args: &[String]) -> Option<i32> {
        install_hooks();
        cmux_tui_cloud_chat_cli::cloud_start_chat::direct::run_if_requested(args)
    }

    #[allow(unused_imports)]
    pub(super) use cmux_tui_cloud_chat_cli::cloud_start_chat::direct::{
        DirectCreateParams, spare_origin,
    };

    #[allow(dead_code)]
    pub(super) fn _keep_global(_: &GlobalArgs) {
        let _ = to_ext_global;
    }
}

#[cfg(test)]
pub(super) use cmux_tui_cloud_chat_cli::cloud_start_chat::GUEST_PRELUDE;
pub(super) use cmux_tui_cloud_chat_cli::cloud_start_chat::{
    MAX_STATUS_WAIT_SECONDS, Machine, Outcome, Parsed, Ran, Request, Runner, TAKES_VALUE, exec,
    failed, fresh_machine_name, run, send, send_to, shell_quote, status, step_json, step_result,
    words,
};

pub(super) fn lift_output_of(
    rest: &[String],
    output: &mut OutputMode,
    takes_value: &[&str],
) -> Vec<String> {
    let mut ext = to_ext_output(*output);
    let lifted =
        cmux_tui_cloud_chat_cli::cloud_start_chat::lift_output_of(rest, &mut ext, takes_value);
    *output = from_ext_output(ext);
    lifted
}

pub(super) fn parse(
    words: &[String],
    read_stdin: impl FnOnce() -> Result<String, String>,
) -> Result<Parsed, UsageError> {
    cmux_tui_cloud_chat_cli::cloud_start_chat::parse(words, read_stdin).map_err(|e| UsageError(e.0))
}

pub(super) fn to_ext_output(mode: OutputMode) -> cmux_tui_cloud_chat_cli::OutputMode {
    match mode {
        OutputMode::Human => cmux_tui_cloud_chat_cli::OutputMode::Human,
        OutputMode::Json => cmux_tui_cloud_chat_cli::OutputMode::Json,
        OutputMode::JsonLines => cmux_tui_cloud_chat_cli::OutputMode::JsonLines,
        OutputMode::Quiet => cmux_tui_cloud_chat_cli::OutputMode::Quiet,
    }
}

pub(super) fn from_ext_output(mode: cmux_tui_cloud_chat_cli::OutputMode) -> OutputMode {
    match mode {
        cmux_tui_cloud_chat_cli::OutputMode::Human => OutputMode::Human,
        cmux_tui_cloud_chat_cli::OutputMode::Json => OutputMode::Json,
        cmux_tui_cloud_chat_cli::OutputMode::JsonLines => OutputMode::JsonLines,
        cmux_tui_cloud_chat_cli::OutputMode::Quiet => OutputMode::Quiet,
    }
}

pub(super) fn to_ext_global(global: &GlobalArgs) -> cmux_tui_cloud_chat_cli::GlobalArgs {
    cmux_tui_cloud_chat_cli::GlobalArgs {
        socket: global.socket.clone(),
        session: global.session.clone(),
        machine: global.machine.clone(),
        app_socket: global.app_socket.clone(),
        paired_daemon_socket: global.paired_daemon_socket.clone(),
        idempotency_key: global.idempotency_key.clone(),
        all_sessions: global.all_sessions,
        output: to_ext_output(global.output),
    }
}

pub(super) fn from_ext_global(global: &cmux_tui_cloud_chat_cli::GlobalArgs) -> GlobalArgs {
    GlobalArgs {
        socket: global.socket.clone(),
        session: global.session.clone(),
        machine: global.machine.clone(),
        app_socket: global.app_socket.clone(),
        paired_daemon_socket: global.paired_daemon_socket.clone(),
        idempotency_key: global.idempotency_key.clone(),
        all_sessions: global.all_sessions,
        output: from_ext_output(global.output),
    }
}

fn from_ext_turn_outcome(outcome: &cmux_tui_cloud_chat_cli::TurnOutcome) -> agents::turn::Outcome {
    match outcome {
        cmux_tui_cloud_chat_cli::TurnOutcome::Done(v) => agents::turn::Outcome::Done(v.clone()),
        cmux_tui_cloud_chat_cli::TurnOutcome::Failed { error, exit } => {
            agents::turn::Outcome::Failed { error: error.clone(), exit: *exit }
        }
    }
}

/// Installs `cmux-tui` host callbacks into `cmux-tui-cloud-chat-cli` (idempotent).
pub(super) fn install_hooks() {
    cmux_tui_cloud_chat_cli::install_host(cmux_tui_cloud_chat_cli::HostHooks {
        start_chat_usage: super::cloud_help::START_CHAT_USAGE,
        parse_globals: |args| {
            parse_globals(args).map(|(g, words)| (to_ext_global(&g), words)).map_err(|(e, mode)| {
                (cmux_tui_cloud_chat_cli::UsageError(e.0), to_ext_output(mode))
            })
        },
        print_local_error: |error, output, exit_code| {
            wire::print_local_error(error, from_ext_output(output), exit_code)
        },
        print_local_success: |value, output| {
            wire::print_local_success(value, from_ext_output(output))
        },
        sanitize_remote_text: wire::sanitize_remote_text,
        sanitize_remote_cell: wire::sanitize_remote_cell,
        app_failure: |code, message, output, exit_code| {
            app::failure(code, message, from_ext_output(output), exit_code)
        },
        app_socket_path: |global| app::socket_path(&from_ext_global(global)),
        app_caller_absolute: app::caller_absolute,
        app_request: |global, method, params, timeout, deadline| {
            let local = from_ext_global(global);
            let mut stream = app::connect_command(&local)?;
            app::request_by(&mut stream, method, params, timeout, deadline)
                .map_err(|e| json!({ "code": "app.unreachable", "message": e, "retryable": true }))
        },
        app_connect_ok: |global| app::connect_command(&from_ext_global(global)).is_ok(),
        app_action_help_append: app_action_help::append,
        wire_resolve_socket_with_origin: |global| {
            wire::resolve_socket_with_origin(&from_ext_global(global))
                .map_err(|e| wire::resolve_failure_message(&e))
        },
        wire_resolve_socket_with_env: |global, _env| {
            wire::resolve_socket_with_origin(&from_ext_global(global))
                .map_err(|e| wire::resolve_failure_message(&e))
        },
        default_socket_path: |session| cmux_tui_core::server::try_default_socket_path(session).ok(),
        restore_default_termination_signals: || {
            #[cfg(unix)]
            {
                crate::restore_default_termination_signals()
            }
            #[cfg(not(unix))]
            {
                Ok(())
            }
        },
        reap_own_children: || {
            let _ = crate::carrier::tunnel::reap_own_children();
        },
        fault_drill_run_if_requested: |global, rest| {
            fault::run_if_requested(&from_ext_global(global), rest)
        },
        state_push_wait: |global, id, team, max| {
            #[cfg(unix)]
            {
                vm_ready::state_push::wait(&from_ext_global(global), id, team, max)
            }
            #[cfg(not(unix))]
            {
                let _ = (global, id, team, max);
                None
            }
        },
        start_stages_print_table: start_stages::print_table,
        start_stages_traced: start_stages::traced,
        start_stages_claim_to_bound: start_stages::claim_to_bound,
        start_stages_chat: |trace, taken, answer, link_joined_ms| {
            let mut local_marks = start_stages::Marks::new(taken.began());
            for (k, v) in taken.at_map() {
                if let Some(ms) = v.as_u64() {
                    local_marks.set(k, Duration::from_millis(ms));
                }
            }
            let split = link_joined_ms.map(|ms| crate::carrier::link_split::Split {
                attempts: 1,
                machine_wait_ms: 0,
                joined_ms: Some(ms),
                link_ms: ms,
            });
            let updated = start_stages::chat(trace, &local_marks, answer, split.as_ref());
            let mut out = cmux_tui_cloud_chat_cli::StartMarks::new(taken.began());
            for (name, _) in start_stages::MARKS {
                if let Some(ms) = updated.get(name) {
                    out.set(name, Duration::from_millis(ms));
                }
            }
            out
        },
        link_split_mark: crate::carrier::link_split::mark,
        link_split_since: |mark, id| {
            crate::carrier::link_split::since(mark, id).map(|s| (s.joined_ms, s.json()))
        },
        account_limit_explain: account_limit::explain,
        account_limit_explain_outcome: account_limit::explain_outcome,
        acpmux_validate_session_name: acpmux::session_name::validate,
        acpmux_valid_role: acpmux::mesh::valid_role,
        acpmux_transient_cause: acpmux::hub::transient_cause,
        acpmux_retry_after_ms: acpmux::hub::retry_after_ms,
        acpmux_transcript_stop_and_reply: |records| {
            let mut transcript = acpmux::transcript::Transcript::default();
            for record in records {
                transcript.apply_event(record);
            }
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
            (stop, reply)
        },
        acpmux_auto_cloud_on: acpmux::placement::auto_cloud_on,
        auto_place_route: |global, start| {
            let local = from_ext_global(global);
            chat_start::auto_place_route_hook(&local, start)
        },
        auto_place_agent_vm_for_cloud: chat_start::auto_place_agent_vm_for_cloud_hook,
        agents_run_if_requested: agents::run_if_requested,
        agents_chat_page_of_events: agents::chat::page_of_events,
        agents_chat_peers: |global| agents::chat::chat_peers(&from_ext_global(global)),
        agents_chat_parse_read: |words| match agents::chat::parse(words) {
            Ok(agents::chat::ChatCommand::Read { target, after, limit }) => {
                Ok(Some(cmux_tui_cloud_chat_cli::ChatReadCommand { target, after, limit }))
            }
            Ok(_) => Ok(None),
            Err(e) => Err(cmux_tui_cloud_chat_cli::UsageError(e.0)),
        },
        agents_chat_control_checked_attachments: |paths| {
            agents::chat_control::checked_attachments(paths).map_err(|f| f.error)
        },
        agents_chat_control_parse_new: |words| {
            agents::chat_control::parse_new(words)
                .map(drop)
                .map_err(|e| cmux_tui_cloud_chat_cli::UsageError(e.0))
        },
        agents_turn_run: |global, begin, timeout| {
            let local = from_ext_global(global);
            let local_begin = match begin {
                cmux_tui_cloud_chat_cli::TurnBegin::New(w) => agents::turn::Begin::New(w.clone()),
                cmux_tui_cloud_chat_cli::TurnBegin::Send { session, text } => {
                    agents::turn::Begin::Send { session: session.clone(), text: text.clone() }
                }
                cmux_tui_cloud_chat_cli::TurnBegin::Wait { session } => {
                    agents::turn::Begin::Wait { session: session.clone() }
                }
            };
            let code = agents::turn::run(&local, &local_begin, timeout);
            cmux_tui_cloud_chat_cli::TurnOutcome::Failed { error: Value::Null, exit: code }
        },
        agents_turn_report: |outcome, output| {
            if let cmux_tui_cloud_chat_cli::TurnOutcome::Failed { error: Value::Null, exit } =
                outcome
            {
                return *exit;
            }
            agents::turn::report(&from_ext_turn_outcome(outcome), from_ext_output(output))
        },
        mcp_agent_app: |global, method, params, timeout| {
            mcp::agent_app(&from_ext_global(global), method, params, timeout, None)
        },
        hybrid_read_plan_answer: || {
            let token = auth_token::app_token_in(None).ok()?;
            let platform = super::Platform::new(
                token.api_origin,
                token.token.to_string(),
                Duration::from_secs(10),
            )
            .ok()?
            .with_team(Some(token.team));
            platform.post("/v1/read", json!({"op": "cloud.plan.get", "params": {}})).ok()
        },
        auth_token_request: auth_token::request,
        auth_token_line: auth_token::token_line,
        machine_join_device_credential: machine_join::device_credential,
        joined_machine_rows: super::joined_machine_rows,
        joined_machine_credential: super::joined_machine_credential,
        link_live_stop_chat: |chat| crate::link::live_stop_chat(chat).map_err(|e| e.to_string()),
        feature_hybrid_attach_enabled: |env| {
            crate::feature_flags::hybrid_attach_enabled(env, &crate::feature_flags::disables)
        },
        feature_hybrid_chat_start_flag: |env| {
            crate::feature_flags::hybrid_chat_start_flag(
                env,
                &crate::feature_flags::disables,
                &cmux_tui_core::user_settings::auto_cloud,
            )
        },
        cloud_journey_launch_credential_program: cloud_journey::launch_credential_program_in,
        cloud_journey_start_size_from_env: cloud_journey::start_size_from_env,
        cloud_machines_unread_why: cloud_machines::unread_why,
        cloud_machines_app_found: cloud_machines::app_found,
        cloud_client_session_exec: |runtime, client, session, command, timeout_ms| {
            runtime
                .block_on_erased(cloud_client_session::exec(client, session, command, timeout_ms))
                .map(|a| cmux_tui_cloud_chat_cli::ExecAnswer {
                    exit_code: i64::from(a.exit_code),
                    stdout: a.stdout,
                    stderr: a.stderr,
                })
        },
        cloud_client_session_exec_route: |runtime,
                                          client,
                                          scope,
                                          credential,
                                          machine,
                                          command,
                                          timeout_ms| {
            runtime
                .block_on_erased(cloud_client_session::exec_route(
                    client, scope, credential, machine, command, timeout_ms,
                ))
                .map(|a| cmux_tui_cloud_chat_cli::ExecAnswer {
                    exit_code: i64::from(a.exit_code),
                    stdout: a.stdout,
                    stderr: a.stderr,
                })
                .map_err(String::from)
        },
        command_resolve_alias: command::resolve_alias,
        vm_machine_verbs_contains: |verb| vm::MACHINE_VERBS.contains(&verb),
        vm_runs_cloud_verb: vm::vm_runs_cloud_verb,
        vm_app_present: |has_app, has_sock, connect, found| {
            vm::app_present(has_app, has_sock, connect, found)
        },
        vm_split_raw: |args| {
            vm::split_raw(args)
                .map(|(g, scope, raw)| (to_ext_global(&g), scope == vm::Scope::Vm, raw.to_vec()))
        },
        vm_without_json: |words| vm::without_json(&words),
        vm_has_own_credential: |env| vm::has_own_credential(env),
        vm_pin_cleanup: |global| {
            let mut local = from_ext_global(global);
            let res = vm_short::pin_cleanup(&mut local);
            *global = to_ext_global(&local);
            res
        },
        vm_api_call: |args| {
            let runtime =
                vm::client_runtime().map_err(|e| format!("cannot start the VM client: {e}"))?;
            let env = |name: &str| std::env::var(name).ok();
            let (mut stdout, mut stderr) = (Vec::new(), Vec::new());
            let words = std::iter::once("cmux vm".to_owned()).chain(args.iter().cloned());
            let code = runtime.block_on_erased(cmux_vm::run(
                words,
                &env,
                &mut cmux_vm::StdinPrompt,
                &mut stdout,
                &mut stderr,
            ));
            Ok(Ran {
                code,
                stdout: String::from_utf8_lossy(&stdout).into_owned(),
                stderr: String::from_utf8_lossy(&stderr).into_owned(),
            })
        },
        #[cfg(unix)]
        app_connect_command: |global| app::connect_command(&from_ext_global(global)),
        #[cfg(unix)]
        app_connect_path: app::connect,
        #[cfg(unix)]
        app_request_stream_by: |stream, method, params, timeout, deadline| {
            app::request_by(stream, method, params, timeout, deadline)
        },
        agents_chat_app_acpmux: |global| agents::chat::app_acpmux(&from_ext_global(global)),
        agents_chat_last_started: || {
            agents::chat::last_started()
                .map(|s| cmux_tui_cloud_chat_cli::host::StartedChat { id: s.id })
        },
        agents_chat_acp_harnesses: agents::chat::acp::harnesses,
        agents_chat_acp_wait_until: agents::chat::acp::wait_until,
        agents_chat_acp_follow_updates: |session, socket, until, on_update| {
            agents::chat::acp::follow_updates(session, socket, until, on_update)
        },
        agents_chat_acp_set_tags: agents::chat::acp::set_tags,
        vm_api_not_found_exit: cmux_vm::exit::NOT_FOUND,
    });
}

pub(super) struct SelfRunner(cmux_tui_cloud_chat_cli::cloud_start_chat::SelfRunner);

impl SelfRunner {
    pub(super) fn new(global: &GlobalArgs) -> Self {
        install_hooks();
        Self(cmux_tui_cloud_chat_cli::cloud_start_chat::SelfRunner::new(&to_ext_global(global)))
    }

    #[allow(dead_code)]
    pub(super) fn running(self, exe: PathBuf) -> Self {
        Self(self.0.running(exe))
    }

    #[allow(dead_code)]
    pub(super) fn until(self, deadline: Instant) -> Self {
        Self(self.0.until(deadline))
    }
}

impl Runner for SelfRunner {
    fn cmux(&mut self, args: &[String]) -> Ran {
        self.0.cmux(args)
    }
    fn pause(&mut self, duration: Duration) {
        self.0.pause(duration);
    }
    fn now(&mut self) -> Instant {
        self.0.now()
    }
    fn wait_state(&mut self, id: &str, team: Option<&str>, max: Duration) -> Option<String> {
        self.0.wait_state(id, team, max)
    }
    fn fresh_name(&mut self) -> String {
        self.0.fresh_name()
    }
    fn cmux_by(&mut self, args: &[String], until: Instant) -> Ran {
        self.0.cmux_by(args, until)
    }
    fn cmux_by_unless(
        &mut self,
        args: &[String],
        until: Instant,
        later: &mut dyn FnMut(&mut dyn Runner) -> Option<Instant>,
    ) -> Ran {
        self.0.cmux_by_unless(args, until, later)
    }
    fn say(&mut self, line: &str) {
        self.0.say(line);
    }
    fn stage(&mut self, name: &str) {
        self.0.stage(name);
    }
    fn step_begins(&mut self, step: &str, at_ms: u128) {
        self.0.step_begins(step, at_ms);
    }
    fn app(
        &mut self,
        method: &str,
        params: Value,
        timeout: Duration,
    ) -> Option<Result<Value, Value>> {
        self.0.app(method, params, timeout)
    }
    fn until(&mut self) -> Option<Instant> {
        Runner::until(&mut self.0)
    }
    fn observe(
        &mut self,
        socket: &str,
        surface: u64,
        after: u64,
        wait: Duration,
    ) -> Result<Value, internal::link_wait::Failure> {
        self.0.observe(socket, surface, after, wait)
    }
    fn send_link(
        &mut self,
        socket: &str,
        surface: u64,
        settings: &[internal::link_wait::Setting],
        prompt: Option<(&str, &str)>,
        wait: Duration,
    ) -> Result<Value, internal::link_wait::SendFailure> {
        self.0.send_link(socket, surface, settings, prompt, wait)
    }
    fn estimate(&mut self, folder: &str) -> Value {
        self.0.estimate(folder)
    }
}

pub(super) fn self_runner(global: &GlobalArgs) -> SelfRunner {
    SelfRunner::new(global)
}

pub(super) fn run_if_requested(args: &[String]) -> Option<i32> {
    install_hooks();
    cmux_tui_cloud_chat_cli::cloud_start_chat::run_if_requested(args)
}

pub(super) fn app_machines(global: &GlobalArgs) -> Result<Value, Value> {
    install_hooks();
    cmux_tui_cloud_chat_cli::cloud_start_chat::app_machines(&to_ext_global(global))
}

pub(super) fn app_step(global: &GlobalArgs, args: &[String]) -> Result<Value, Value> {
    install_hooks();
    cmux_tui_cloud_chat_cli::cloud_start_chat::app_step(&to_ext_global(global), args)
}

pub(super) fn app_step_as_caller(global: &GlobalArgs, args: &[String]) -> Ran {
    install_hooks();
    cmux_tui_cloud_chat_cli::cloud_start_chat::app_step_as_caller(&to_ext_global(global), args)
}

pub(super) fn app_step_with_options(
    global: &GlobalArgs,
    args: &[String],
    join_only: bool,
) -> Result<Value, Value> {
    install_hooks();
    cmux_tui_cloud_chat_cli::cloud_start_chat::app_step_with_options(
        &to_ext_global(global),
        args,
        join_only,
    )
}

pub(super) fn forwarded_globals(global: &GlobalArgs) -> Vec<String> {
    install_hooks();
    cmux_tui_cloud_chat_cli::cloud_start_chat::forwarded_globals(&to_ext_global(global))
}

#[cfg(test)]
pub(super) fn caller_globals(global: &GlobalArgs) -> Vec<String> {
    install_hooks();
    cmux_tui_cloud_chat_cli::cloud_start_chat::caller_globals(&to_ext_global(global))
}

pub(super) fn report(outcome: &Outcome, output: OutputMode) -> i32 {
    install_hooks();
    cmux_tui_cloud_chat_cli::cloud_start_chat::report(outcome, to_ext_output(output))
}

pub(super) fn folder_refused(error: &UsageError, output: OutputMode) -> Option<i32> {
    install_hooks();
    cmux_tui_cloud_chat_cli::cloud_start_chat::folder_refused(
        &cmux_tui_cloud_chat_cli::UsageError(error.0.clone()),
        to_ext_output(output),
    )
}
