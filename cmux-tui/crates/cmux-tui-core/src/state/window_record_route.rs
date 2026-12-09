//! `window_record.list|put|delete` on the resource API: the reads and
//! writes of window records (`window_records.rs`, `window_record_patch.rs`).

use std::sync::Arc;

use serde_json::Value;

use crate::Mux;
use crate::resource::{ResourceError, ResourceOperation as Op};
use crate::resource_router::{ParsedResourceRequest, expected_revision, operation_name};
use crate::state::router::{ensure_session, mutation, read, state_error, state_result, string};
use crate::state::window_records::WindowRecordChange;
use crate::state::{window_record_parts as parts, window_record_store};

/// `window-record-patch-v1`: `window_record.put {patch}` and
/// `window_record.list {part}`. A window record's lists are parts, written
/// and read one entry at a time.
pub const WINDOW_RECORD_PATCH_CAPABILITY: &str = "window-record-patch-v1";
/// `window-record-patch-v2`: a patch and a page read also take the parts a
/// whole record never carries (`window_record_parts::PAGED_PARTS`), the
/// pane last focused in each workspace and the machine of each workspace
/// that is not on this Mac. With them the app keeps a window's lists in its
/// record alone and writes its saved windows without them.
pub const WINDOW_RECORD_PAGED_PARTS_CAPABILITY: &str = "window-record-patch-v2";

pub(super) fn dispatch(
    mux: &Arc<Mux>,
    request: &ParsedResourceRequest,
) -> Result<Value, ResourceError> {
    let operation = request.envelope.operation;
    let fields = &request.fields;
    ensure_session(mux, &request.selectors)?;
    let install_id = string(fields, "install_id").unwrap_or_default();
    let window_id = string(fields, "window_id").unwrap_or_default();
    match (operation, fields.get("patch")) {
        // With `part`: one page of that list of one record.
        (Op::WindowRecordList, _) => {
            let Some(part) = string(fields, "part") else {
                return read(mux, window_record_store::record_snapshots).map(Value::Array);
            };
            let after = string(fields, "after");
            let limit = fields
                .get("limit")
                .and_then(Value::as_u64)
                .and_then(|limit| usize::try_from(limit).ok())
                .unwrap_or(parts::MAX_PAGE_ENTRIES);
            read(mux, |connection| {
                let Some(stored) =
                    window_record_store::record(connection, &install_id, &window_id)?
                else {
                    return Ok(Value::Array(Vec::new()));
                };
                let mut snapshot = stored.snapshot;
                // A stored record that is not an object (a damaged row) has
                // no lists: its page is empty, as a list it never had is.
                let page = parts::record_page(
                    connection,
                    &install_id,
                    &window_id,
                    snapshot.get("record").unwrap_or(&Value::Null),
                    &part,
                    after.as_deref(),
                    limit,
                )?;
                window_record_store::set_field(&mut snapshot, "record", page)?;
                Ok(Value::Array(vec![snapshot]))
            })
        }
        (Op::WindowRecordPut, Some(patch)) => {
            if fields.get("record").is_some() {
                return Err(ResourceError::validation_invalid(
                    None,
                    "a put takes record or patch, not both",
                ));
            }
            let commit = mux
                .state_window_record_patch(
                    &mutation(request)?,
                    &operation_name(operation),
                    &install_id,
                    &window_id,
                    expected_revision(fields)?,
                    patch,
                )
                .map_err(state_error)?;
            state_result(mux, commit)
        }
        _ => {
            let change = if operation == Op::WindowRecordPut {
                WindowRecordChange::Put {
                    record: fields.get("record").cloned().unwrap_or_default(),
                }
            } else {
                WindowRecordChange::Delete
            };
            let commit = mux
                .state_window_record(
                    &mutation(request)?,
                    &operation_name(operation),
                    &install_id,
                    &window_id,
                    expected_revision(fields)?,
                    change,
                )
                .map_err(state_error)?;
            state_result(mux, commit)
        }
    }
}
