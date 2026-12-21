//! The one line the CLI prints for a reply whose plain print says too little or nothing: a share's
//! link, a created machine, a helper list with no helper added.

use serde_json::Value;

use super::super::GlobalArgs;

/// The human line of `method`'s reply `value`, sent with `params`; none for a reply printed as is.
pub(super) fn line(
    method: &str,
    params: &Value,
    value: &Value,
    global: &GlobalArgs,
) -> Option<String> {
    super::super::share_cli::human_line(params, value)
        .or_else(|| super::super::vm::created_line(params, value, global))
        .or_else(|| super::helper::human_line(method, value))
}
