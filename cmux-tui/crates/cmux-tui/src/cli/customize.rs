//! Thin re-export shim and host callback bridge for `cmux_tui_customize_cli`.

use serde_json::{Value, json};

#[cfg(test)]
pub(super) use cmux_tui_customize_cli::customize::parse;
pub(super) use cmux_tui_customize_cli::customize::{app_web_abi, now_ms, pr};

use super::command::{CommandPlan, RequestPlan, ResponseView, WireOperation};
use super::{
    GlobalArgs, OutputMode, Surface, app, app_commands, command, ext, fix_command, mcp,
    parse_action_globals, parse_globals, run, scope_usage_failure, wire,
};

fn to_ext_output(mode: OutputMode) -> cmux_tui_customize_cli::OutputMode {
    match mode {
        OutputMode::Human => cmux_tui_customize_cli::OutputMode::Human,
        OutputMode::Json => cmux_tui_customize_cli::OutputMode::Json,
        OutputMode::JsonLines => cmux_tui_customize_cli::OutputMode::JsonLines,
        OutputMode::Quiet => cmux_tui_customize_cli::OutputMode::Quiet,
    }
}

fn from_ext_output(mode: cmux_tui_customize_cli::OutputMode) -> OutputMode {
    match mode {
        cmux_tui_customize_cli::OutputMode::Human => OutputMode::Human,
        cmux_tui_customize_cli::OutputMode::Json => OutputMode::Json,
        cmux_tui_customize_cli::OutputMode::JsonLines => OutputMode::JsonLines,
        cmux_tui_customize_cli::OutputMode::Quiet => OutputMode::Quiet,
    }
}

pub(super) fn to_ext_global(global: &GlobalArgs) -> cmux_tui_customize_cli::GlobalArgs {
    cmux_tui_customize_cli::GlobalArgs {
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

fn from_ext_global(global: &cmux_tui_customize_cli::GlobalArgs) -> GlobalArgs {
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

/// Installs `cmux-tui` host callbacks into `cmux-tui-customize-cli` (idempotent).
pub(super) fn install_hooks() {
    cmux_tui_customize_cli::install_host(cmux_tui_customize_cli::HostHooks {
        parse_globals: |args| {
            parse_globals(args)
                .map(|(g, words)| (to_ext_global(&g), words))
                .map_err(|(e, mode)| (e.0, to_ext_output(mode)))
        },
        parse_action_globals: |args| {
            parse_action_globals(args)
                .map(|(g, words)| (to_ext_global(&g), words))
                .map_err(|(e, mode)| (e.0, to_ext_output(mode)))
        },
        scope_usage_failure: |output, scope, what, usage| {
            scope_usage_failure(from_ext_output(output), scope, what, usage)
        },
        print_local_error: |error, output, exit_code| {
            wire::print_local_error(error, from_ext_output(output), exit_code)
        },
        print_local_success: |value, output| {
            wire::print_local_success(value, from_ext_output(output))
        },
        cli_run: run,
        connect_daemon: |global| {
            let local = from_ext_global(global);
            let (socket, derived) = wire::resolve_socket_with_origin(&local)
                .map_err(|error| wire::resolve_failure_message(&error))?;
            cmux_tui_core::server::connect_session_socket(&socket, derived)
                .map_err(|error| wire::connect_failure(&socket, &error))
        },
        reload_app_configuration: |global| {
            let local = from_ext_global(global);
            let describe = |error: &Value| {
                error
                    .get("message")
                    .and_then(Value::as_str)
                    .map(str::to_string)
                    .unwrap_or_else(|| error.to_string())
            };
            let mut stream = app::connect_command(&local).map_err(|error| describe(&error))?;
            let mut params = Value::Object(app::action_run_params(
                "reloadConfiguration",
                app::ActionName::Any,
                app::action_origin(),
            ));
            app::insert_run_key(&mut params, None)?;
            match app::request_with_retry(
                &mut stream,
                "action.run",
                &params,
                std::time::Duration::from_secs(10),
            )? {
                Ok(_) => Ok(()),
                Err(error) => Err(describe(&error)),
            }
        },
        restart_routed_daemon: fix_command::restart_routed_daemon,
        wait_for_shutdown_signal: crate::wait_for_shutdown_signal,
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
        containing_app_bundle: crate::app_identity::containing_app_bundle,
        short_form_word: app_commands::short_form_word,
        wallpaper_settings_edit: |global, edits, revision| {
            let local = from_ext_global(global);
            let failure = |message: String| json!({ "code": "internal", "message": message });
            let words = ["settings".to_string(), "edit".to_string(), edits.to_string()];
            let mut plan = match command::parse(&words, Surface::CmuxTui) {
                Ok(CommandPlan::Protocol(plan)) => *plan,
                Ok(_) => return Err(failure("settings edit is not a request".into())),
                Err(error) => return Err(json!({ "code": "usage.invalid", "message": error.0 })),
            };
            if let Some(params) = plan.params.as_object_mut() {
                params.insert("if_revision".into(), Value::String(revision.to_string()));
            }
            plan.idempotency_key =
                Some(wire::random_idempotency_key().map_err(|error| failure(error.0))?);
            mcp::agent_resource(&local, plan).map(|_| ())
        },
        wallpaper_settings_snapshot: |global| {
            let local = from_ext_global(global);
            let plan = RequestPlan {
                operation: WireOperation::Typed(
                    cmux_tui_core::resource::ResourceOperation::SettingsSnapshot,
                ),
                params: json!({ "machine": "current", "session": "current" }),
                idempotency_key: None,
                stream: false,
                resolve: Vec::new(),
                view: ResponseView::Full,
                filter: Default::default(),
            };
            mcp::agent_resource(&local, plan).map_err(|_| ())
        },
        wallpaper_app_debug_themes: |global| {
            let local = from_ext_global(global);
            let Ok(mut stream) = app::connect_command(&local) else {
                return None;
            };
            let reply = app::request(
                &mut stream,
                "debug.themes",
                json!({}),
                std::time::Duration::from_secs(2),
            );
            Some(match reply {
                Ok(Ok(report)) => report,
                _ => Value::Null,
            })
        },
        ext_remix_fetch: ext::remix::fetch,
        ext_source_fetch_origin: ext::source::fetch_origin,
    });
}

pub(super) fn run_if_requested(args: &[String]) -> Option<i32> {
    install_hooks();
    cmux_tui_customize_cli::customize::run_if_requested(args)
}

pub(super) fn run_json(
    global: &GlobalArgs,
    words: &[String],
    origin: &str,
) -> Result<Value, Value> {
    install_hooks();
    cmux_tui_customize_cli::customize::run_json(&to_ext_global(global), words, origin)
}
