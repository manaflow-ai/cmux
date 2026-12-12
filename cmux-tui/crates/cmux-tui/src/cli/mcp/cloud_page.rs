//! The page `workspace_list` answers for one Cloud machine (moved out of `mcp.rs`).

use serde_json::{Map, Value};

use super::v2_tools;

/// The page `workspace_list {machine, offset, limit}` answers.
pub(super) fn cloud_page(arguments: &Map<String, Value>) -> Result<v2_tools::Page, Value> {
    let count = |name: &str, maximum: usize| match arguments.get(name) {
        None => Ok(None),
        Some(value) => value
            .as_u64()
            .and_then(|value| usize::try_from(value).ok())
            .filter(|value| *value <= maximum)
            .map(Some)
            .ok_or_else(|| {
                v2_tools::invalid(format!("{name} must be an integer from 0 to {maximum}"))
            }),
    };
    if let Some(value) = arguments.get("pinned")
        && !value.is_boolean()
    {
        return Err(v2_tools::invalid("pinned must be a boolean"));
    }
    if let Some(name) =
        arguments.keys().find(|name| !matches!(name.as_str(), "offset" | "limit" | "pinned"))
    {
        return Err(v2_tools::invalid(format!(
            "workspace_list with a Cloud machine has no argument {name:?}"
        )));
    }
    Ok(v2_tools::Page {
        offset: count("offset", usize::MAX)?.unwrap_or(0),
        limit: count("limit", v2_tools::MAX_PAGE)?.unwrap_or(v2_tools::DEFAULT_PAGE).max(1),
    })
}
