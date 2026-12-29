//! Installs `cmux-tui` host callbacks into `cmux-tui-customize-cli` (idempotent).

use serde_json::{Value, json};

use super::command::{CommandPlan, RequestPlan, ResponseView, WireOperation};
use super::{
    Surface, app, app_commands, command, fix_command, mcp, parse_action_globals, parse_globals,
    run, scope_usage_failure, wire,
};

pub(crate) fn install() {
    cmux_tui_customize_cli::install_host(cmux_tui_customize_cli::HostHooks {
        parse_globals: |args| parse_globals(args).map_err(|(e, mode)| (e.0, mode)),
        parse_action_globals: |args| parse_action_globals(args).map_err(|(e, mode)| (e.0, mode)),
        scope_usage_failure,
        print_local_error: wire::print_local_error,
        print_local_success: wire::print_local_success,
        cli_run: run,
        connect_daemon: |global| {
            let (socket, derived) = wire::resolve_socket_with_origin(global)
                .map_err(|error| wire::resolve_failure_message(&error))?;
            cmux_tui_core::server::connect_session_socket(&socket, derived)
                .map_err(|error| wire::connect_failure(&socket, &error))
        },
        reload_app_configuration: |global| {
            let describe = |error: &Value| {
                error
                    .get("message")
                    .and_then(Value::as_str)
                    .map(str::to_string)
                    .unwrap_or_else(|| error.to_string())
            };
            let mut stream = app::connect_command(global).map_err(|error| describe(&error))?;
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
            mcp::agent_resource(global, plan).map(|_| ())
        },
        wallpaper_settings_snapshot: |global| {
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
            mcp::agent_resource(global, plan).map_err(|_| ())
        },
        wallpaper_app_debug_themes: |global| {
            let Ok(mut stream) = app::connect_command(global) else {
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
    });
}
