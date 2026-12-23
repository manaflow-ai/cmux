//! `closed.list|lookup|reopen|delete` on the resource API: Recently Closed
//! (`closed_history.rs`, `closed_history_query.rs`, `closed_history_delete.rs`).

use std::sync::Arc;

use serde_json::Value;

use crate::Mux;
use crate::resource::{ResourceError, ResourceOperation as Op};
use crate::resource_router::{ParsedResourceRequest, expected_revision};
use crate::state::closed_history::ReopenRequest;
use crate::state::closed_history_delete::DeleteRequest;
use crate::state::closed_history_query;
use crate::state::router::{
    ensure_session, index, mutation, read, state_error, state_result, string,
};

pub(super) fn dispatch(
    mux: &Arc<Mux>,
    request: &ParsedResourceRequest,
) -> Result<Value, ResourceError> {
    let fields = &request.fields;
    ensure_session(mux, &request.selectors)?;
    match request.envelope.operation {
        Op::ClosedList => {
            let window = string(fields, "window");
            let limit = index(fields, "limit").unwrap_or(closed_history_query::DEFAULT_LIST_LIMIT);
            read(mux, |connection| {
                closed_history_query::closed_items_in(connection, window.as_deref(), limit)
            })
            .map(Value::Array)
        }
        Op::ClosedLookup => {
            let tabs = fields.get("tabs").and_then(Value::as_array).into_iter().flatten();
            let tabs = tabs.filter_map(Value::as_str).collect::<Vec<_>>();
            read(mux, |connection| closed_history_query::tab_statuses(connection, &tabs))
                .map(Value::Array)
        }
        Op::ClosedReopen => {
            let reopen = ReopenRequest {
                closed: string(fields, "closed"),
                window: string(fields, "window"),
                members: fields.get("members").and_then(Value::as_array).map(|members| {
                    members
                        .iter()
                        .filter_map(|member| member.as_u64().and_then(|m| usize::try_from(m).ok()))
                        .collect()
                }),
                tab: string(fields, "tab"),
                workspace: string(fields, "workspace"),
                fallback_pane: string(fields, "fallback_pane"),
            };
            let commit = mux
                .state_reopen_closed(&mutation(request)?, expected_revision(fields)?, &reopen)
                .map_err(state_error)?;
            state_result(mux, commit)
        }
        // `closed.delete`: the router sends no other operation here.
        _ => {
            let delete = DeleteRequest::from_fields(fields)?;
            let commit = mux
                .state_delete_closed(&mutation(request)?, expected_revision(fields)?, &delete)
                .map_err(state_error)?;
            state_result(mux, commit)
        }
    }
}
