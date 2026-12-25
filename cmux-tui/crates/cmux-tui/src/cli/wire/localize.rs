//! The human words for an operation error the daemon answered: terminal input, a browser the app
//! draws, and the local server's lifecycle.

use serde_json::Value;

use super::super::command::{RequestPlan, WireOperation};

pub(super) fn localize_operation_error(plan: &RequestPlan, error: &mut Value) {
    localize_operation_error_with_catalog(plan, error, crate::localization::catalog());
}

pub(super) fn localize_operation_error_with_catalog(
    plan: &RequestPlan,
    error: &mut Value,
    catalog: &crate::localization::Catalog,
) {
    if matches!(
        &plan.operation,
        WireOperation::Typed(
            cmux_tui_core::resource::ResourceOperation::TerminalInputWrite
                | cmux_tui_core::resource::ResourceOperation::TerminalInputKeys
                | cmux_tui_core::resource::ResourceOperation::TerminalInputMouse
                | cmux_tui_core::resource::ResourceOperation::TerminalInputFocus
        )
    ) && error["code"] == "operation.failed"
    {
        let message = match error["details"]["reason"].as_str() {
            Some("terminal_input_too_large") => Some(catalog.terminal_input.too_large),
            Some("terminal_input_unavailable") => Some(catalog.terminal_input.unavailable),
            Some("terminal_input_confirmation_unsupported") => {
                Some(catalog.terminal_input.confirmation_unsupported)
            }
            Some("terminal_input_delivery_failed") => Some(catalog.terminal_input.delivery_failed),
            _ => None,
        };
        if let Some(message) = message {
            error["message"] = Value::String(message.into());
        }
    }

    // A browser the cmux app draws, with no app method for the verb (or no
    // app owning the session): name the tab verbs that work.
    let extra = &error["details"]["extra"];
    if error["code"] == "operation.failed" && extra["code"] == "browser_rendered_by_app" {
        let tab = extra["tab_id"].as_str().unwrap_or("tab_…").to_owned();
        error["message"] = Value::String(catalog.browser.rendered_by_app.replace("{tab}", &tab));
    }

    let is_lifecycle_operation = matches!(
        &plan.operation,
        WireOperation::Typed(
            cmux_tui_core::resource::ResourceOperation::SessionShutdown
                | cmux_tui_core::resource::ResourceOperation::SessionReloadConfig
        )
    );
    if is_lifecycle_operation && error["code"] == "operation.failed" {
        let message = match error["details"]["reason"].as_str() {
            Some("lifecycle_not_ready") => Some(catalog.local_server.starting),
            Some("owner_stopped") => Some(catalog.local_server.reload_owner_stopped),
            _ => None,
        };
        if let Some(message) = message {
            error["message"] = Value::String(message.to_string());
        }
    }
}
