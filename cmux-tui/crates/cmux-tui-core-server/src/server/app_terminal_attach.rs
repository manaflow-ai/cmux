//! An app's `terminal.attach` (FEEDBACK 5: an extension reads the terminal's patches, which carry
//! the cursor). The same items a client's attach sends (a `snapshot`, then `patch` and `scroll`),
//! with no client connection: the app watches. Its attach is read-only, mints no attachment
//! lease, never sizes the terminal (`cols`/`rows` are ignored, as a read-only client's are) and
//! never counts as a view of it. Its pace is the app's (`apps/streams.rs`): while the app has no
//! room the worker waits, and the render tap keeps only the newest frame with every row it dirtied.

use std::sync::Arc;

use serde_json::{Value, json};

use super::super::{RESOURCE_WORKER_STACK_BYTES, RenderClientState, RenderService};
use super::{
    resource_stream_id, resource_terminal_surface, terminal_resource_patch,
    terminal_resource_scroll, terminal_resource_snapshot,
};
use cmux_tui_core::apps::AppStreamSink;
use cmux_tui_core::apps::routing::{answer, request};
use cmux_tui_core::resource::{ResourceError, TerminalPublicId};
use cmux_tui_core::{Actor, Mux, RenderAttachFrame, RenderAttachStream, resource_router};

const OP: &str = "terminal.attach";

fn refused(error: ResourceError) -> Value {
    answer(OP, json!({ "ok": false, "error": error })).err().unwrap_or(Value::Null)
}

fn stream_id() -> String {
    let mut bytes = [0u8; 16];
    let _ = getrandom::fill(&mut bytes);
    let hex: String = bytes.iter().map(|b| format!("{b:02x}")).collect();
    format!("stream_{hex}")
}

/// Opens the attach for `app` and starts its worker; Ok is the open's ABI body
/// `{value: {stream_id}}` (no lease: an app never drives the view).
pub(crate) fn open_app_terminal_attach(
    mux: &Arc<Mux>,
    app: &str,
    mut params: Value,
    sink: AppStreamSink,
) -> Result<Value, Value> {
    let fields = params.as_object_mut().ok_or_else(|| {
        json!({ "code": "validation.invalid", "message": "terminal.attach takes an object of fields", "retryable": false })
    })?;
    if !fields.contains_key("stream_id") {
        fields.insert("stream_id".into(), Value::String(stream_id()));
    }
    cmux_tui_core::request_origin::require_origin(OP, cmux_tui_core::request_origin::RequestOrigin::App)
        .map_err(refused)?;
    let message = request(OP, params, None)?;
    let parsed =
        resource_router::parse_resource_request_as(&message, Actor::App { id: app.to_string() })
            .map_err(refused)?;
    let stream_id = resource_stream_id(&parsed).map_err(refused)?;
    let (terminal_id, surface) =
        resource_terminal_surface(mux, &parsed.selectors).map_err(refused)?;
    let attach = surface.attach_render_stream().map_err(|error| {
        refused(ResourceError::operation_failed(OP, error.to_string(), json!({})))
    })?;
    std::thread::Builder::new()
        .name("cmux-app-terminal-attach".into())
        .stack_size(RESOURCE_WORKER_STACK_BYTES)
        .spawn(move || run(&sink, &terminal_id, attach))
        .map_err(|error| {
            refused(ResourceError::operation_failed(OP, error.to_string(), json!({})))
        })?;
    Ok(json!({ "value": { "stream_id": stream_id } }))
}

/// Sends the snapshot, then one item per frame or scroll while the app has room, until the app
/// closes the stream (the sink's signal wakes the wait) or the terminal ends (`closed`).
fn run(sink: &AppStreamSink, terminal_id: &TerminalPublicId, attach: RenderAttachStream) {
    let service = Arc::new(RenderService::new());
    if !sink.wait_for_room()
        || !sink.item(terminal_resource_snapshot(&service, terminal_id, &attach.initial))
    {
        return;
    }
    let mut state = RenderClientState::new(service, &attach.initial);
    let closed = sink.closed_signal().clone();
    attach.stream.wake_on(&closed);
    while sink.wait_for_room() {
        let item = match attach.stream.recv_until_interrupted(&closed) {
            Ok(RenderAttachFrame::Frame(frame)) => {
                terminal_resource_patch(terminal_id, &mut state, &frame)
            }
            Ok(RenderAttachFrame::ScrollChanged { offset, at_bottom }) => {
                terminal_resource_scroll(terminal_id, offset, at_bottom)
            }
            // The app closed the stream.
            Err(std::sync::mpsc::RecvTimeoutError::Timeout) => return,
            Err(std::sync::mpsc::RecvTimeoutError::Disconnected) => {
                sink.end(json!({ "reason": "closed" }));
                return;
            }
        };
        if !sink.item(item) {
            return;
        }
    }
}
