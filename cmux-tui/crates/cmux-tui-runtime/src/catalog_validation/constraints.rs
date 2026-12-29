use super::mouse::{validate_browser_mouse, validate_terminal_mouse};
use super::{invalid_value, operation_name, parse_name_update_fields, validation_error};
use crate::resource::{ResourceError, ResourceOperation};
use serde_json::{Map, Value, json};

pub fn validate_param_alternatives(
    operation: &str,
    descriptor: &Map<String, Value>,
    input: &Map<String, Value>,
) -> Result<(), ResourceError> {
    let Some(alternatives) = descriptor.get("one_of").and_then(Value::as_array) else {
        return Ok(());
    };
    let matches = alternatives
        .iter()
        .filter(|alternative| {
            alternative["required"].as_array().is_none_or(|required| {
                required.iter().filter_map(Value::as_str).all(|name| input.contains_key(name))
            }) && alternative["forbidden"].as_array().is_none_or(|forbidden| {
                forbidden.iter().filter_map(Value::as_str).all(|name| !input.contains_key(name))
            })
        })
        .count();
    if matches == 1 {
        Ok(())
    } else {
        Err(validation_error(
            "request must match exactly one parameter alternative",
            json!({"operation":operation}),
        ))
    }
}

pub fn validate_operation_constraints(
    operation: ResourceOperation,
    fields: &Map<String, Value>,
    supplied: &Map<String, Value>,
) -> Result<(), ResourceError> {
    if matches!(operation, ResourceOperation::TabRename | ResourceOperation::WorkspaceRename) {
        parse_name_update_fields(fields)?;
    }
    if operation == ResourceOperation::WorkspaceCreate
        && fields.get("initial_content").and_then(Value::as_str) == Some("empty")
        && let Some(field) = ["cwd", "argv", "shell"].into_iter().find(|f| fields.contains_key(*f))
    {
        return Err(invalid_value(
            &format!("workspace.create.{field}"),
            "an empty workspace has no terminal to launch",
        ));
    }
    if matches!(
        operation,
        ResourceOperation::WorkspaceCreate
            | ResourceOperation::PaneSplit
            | ResourceOperation::PaneCreate
            | ResourceOperation::ScreenCreate
            | ResourceOperation::TabCreateTerminal
    ) && fields.contains_key("argv")
        && fields.contains_key("shell")
    {
        return Err(invalid_value(
            &format!("{}.shell", operation_name(operation)),
            "argv and shell are exclusive",
        ));
    }
    if matches!(
        operation,
        ResourceOperation::PaneRun
            | ResourceOperation::PaneSplit
            | ResourceOperation::WorkspaceRun
            | ResourceOperation::WorkspaceCreate
            | ResourceOperation::PaneCreate
            | ResourceOperation::ScreenCreate
            | ResourceOperation::TabCreateTerminal
    ) && let Some(argv) = fields.get("argv").and_then(Value::as_array)
        && argv.first().and_then(Value::as_str).is_none_or(str::is_empty)
    {
        return Err(invalid_value(
            &format!("{}.argv[0]", operation_name(operation)),
            "argv[0] must be non-empty",
        ));
    }
    if matches!(
        operation,
        ResourceOperation::BrowserAttach
            | ResourceOperation::TabCreateBrowser
            | ResourceOperation::PaneCreate
            | ResourceOperation::PaneRun
            | ResourceOperation::PaneSplit
            | ResourceOperation::TabCreateTerminal
            | ResourceOperation::TerminalAttach
            | ResourceOperation::WorkspaceRun
    ) {
        let first = if matches!(
            operation,
            ResourceOperation::BrowserAttach | ResourceOperation::TabCreateBrowser
        ) {
            "width_px"
        } else {
            "cols"
        };
        let second = if first == "width_px" { "height_px" } else { "rows" };
        if fields.contains_key(first) != fields.contains_key(second) {
            return Err(validation_error(
                "paired size parameters must be sent together",
                json!({"operation":operation_name(operation),"parameters":[first,second]}),
            ));
        }
    }
    match operation {
        ResourceOperation::ClientMetadataUpdate => {
            require_any(supplied, operation, &["name", "kind", "capabilities"])?;
        }
        ResourceOperation::SessionTerminalDefaultsUpdate => {
            require_any(
                supplied,
                operation,
                &[
                    "foreground",
                    "background",
                    "cursor",
                    "selection_background",
                    "selection_foreground",
                    "palette",
                    "cursor_style",
                    "cursor_blink",
                    "complete",
                ],
            )?;
        }
        ResourceOperation::SessionJournalSubscribe
            if supplied.contains_key("cursor") && supplied.contains_key("start") =>
        {
            return Err(validation_error(
                "journal cursor and start are mutually exclusive",
                json!({"operation":operation_name(operation),"parameters":["cursor","start"]}),
            ));
        }
        ResourceOperation::PaneSplitRatioSet | ResourceOperation::PaneSplit => {
            if let Some(ratio) = fields.get("ratio").and_then(Value::as_f64)
                && !(0.0 < ratio && ratio < 1.0)
            {
                return Err(invalid_value(
                    &format!("{}.ratio", operation_name(operation)),
                    "ratio must be greater than zero and less than one",
                ));
            }
        }
        ResourceOperation::BrowserInputMouse => validate_browser_mouse(fields)?,
        ResourceOperation::TerminalInputMouse => validate_terminal_mouse(fields)?,
        _ => {}
    }
    Ok(())
}

pub fn require_any(
    fields: &Map<String, Value>,
    operation: ResourceOperation,
    names: &[&str],
) -> Result<(), ResourceError> {
    if names.iter().any(|name| fields.contains_key(*name)) {
        Ok(())
    } else {
        Err(validation_error(
            "at least one update parameter is required",
            json!({"operation":operation_name(operation),"parameters":names}),
        ))
    }
}
