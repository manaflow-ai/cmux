//! Error replies to raw protocol requests (moved out of server.rs, behavior
//! unchanged).

use crate::panic_free::JsonFields;
use serde_json::Value;

use super::{MessageWriter, Response, ResponseErrorDelivery};

/// Answers a request line that did not decode into a command. The reply
/// echoes the line's `id` whenever the line is a JSON object that carries
/// one: replies can arrive out of order, so a client matches each reply to
/// its request by id, and an id-less error would reach the wrong request.
pub(super) fn send_bad_request(
    writer: &MessageWriter,
    message: &str,
    error: &serde_json::Error,
) -> bool {
    send_request_error(writer, undecodable_request_id(message), &format!("bad request: {error}"))
}

/// The `id` member of a request line that failed to decode, if the line is a
/// JSON object.
fn undecodable_request_id(message: &str) -> Option<Value> {
    match serde_json::from_str::<Value>(message) {
        Ok(Value::Object(mut object)) => object.remove("id"),
        _ => None,
    }
}

pub(super) fn send_request_error(writer: &MessageWriter, id: Option<Value>, error: &str) -> bool {
    send_request_error_with_delivery(writer, id, error, None)
}

pub(super) fn send_request_error_with_delivery(
    writer: &MessageWriter,
    id: Option<Value>,
    error: &str,
    error_delivery: Option<ResponseErrorDelivery>,
) -> bool {
    send_response(
        writer,
        Response {
            id,
            ok: false,
            data: None,
            error: Some(error.to_string()),
            error_code: None,
            error_delivery,
        },
    )
}

pub(super) fn send_response(writer: &MessageWriter, response: Response) -> bool {
    crate::diagnostics::request_log::reply_follows(response.ok, response.error_code.as_deref());
    writer.send_control(&response.into_value()).is_ok()
}

/// Sends `response` with the stable `reason` of a conversation reject next to
/// its `error_code` (home.md section 2), the `retryable` flag of a cloud
/// conversation error (home-cloud-proxy.md section 6), and the
/// `error_details` of a refusal that has them, when there are some.
pub(super) fn send_response_with_details(
    writer: &MessageWriter,
    response: Response,
    reason: Option<String>,
    retryable: Option<bool>,
    details: Option<Value>,
) -> bool {
    crate::diagnostics::request_log::reply_follows(response.ok, response.error_code.as_deref());
    let mut value = response.into_value();
    if let Some(reason) = reason {
        value.insert("reason", Value::String(reason));
    }
    if let Some(retryable) = retryable {
        value.insert("retryable", Value::Bool(retryable));
    }
    if let Some(details) = details {
        value.insert("error_details", details);
    }
    writer.send_control(&value).is_ok()
}

/// [`send_response_with_details`] of a successful `list-workspaces` reply whose tree is its
/// build's shared text: the same bytes (tree_reply_text.rs).
pub(super) fn send_tree_reply(
    writer: &MessageWriter,
    response: Response,
    tree: &super::tree_reply_text::TreeReply,
) -> bool {
    crate::diagnostics::request_log::reply_follows(response.ok, response.error_code.as_deref());
    writer.send_tree_reply(tree, response.id.as_ref()).is_ok()
}

/// The stable `error_code` of a rejected command, when its error has one.
pub(super) fn response_error_code(error: &anyhow::Error) -> Option<String> {
    error
        .downcast_ref::<crate::LayoutUndoError>()
        .map(|error| error.code().to_string())
        .or_else(|| {
            error.downcast_ref::<super::LayoutRatioError>().map(|error| error.code().to_string())
        })
        .or_else(|| {
            error
                .downcast_ref::<crate::mux::DividerVisibilityError>()
                .map(|error| error.code().to_string())
        })
        .or_else(|| {
            error.downcast_ref::<super::ViewportWidthError>().map(|error| error.code().to_string())
        })
        .or_else(|| {
            error
                .downcast_ref::<crate::mux::LayoutSizesError>()
                .map(|error| error.code().to_string())
        })
        .or_else(|| {
            error
                .downcast_ref::<crate::ColumnDockError>()
                .and_then(|error| error.code().map(str::to_string))
        })
        .or_else(|| permanent_column_code(error))
        .or_else(|| resource_refusal_code(error, crate::mux::PINNED_COLUMN_CODE))
        .or_else(|| agent_chat_column_code(error))
        .or_else(|| super::rows::error_code(error))
        .or_else(|| super::floating_panes::error_code(error))
        .or_else(|| super::column_move::error_code(error))
        .or_else(|| super::bookmarks::error_code(error))
        .or_else(|| crate::mux::creating_input::error_code(error))
        .or_else(|| super::browser_profiles::error_code(error))
        .or_else(|| crate::mux::feed_local::feed_error_code(error))
        .or_else(|| super::clipboard_read::error_code(error))
        .or_else(|| super::chief_inspect::error_code(error))
        .or_else(|| super::icon_assets::error_code(error))
        .or_else(|| super::conversations::error_code(error))
        .or_else(|| super::cloud_conversations::error_code(error))
        .or_else(|| super::new_screen::error_code(error))
        .or_else(|| super::stop_if_idle::error_code(error))
        .or_else(|| crate::state::home_error_code(error))
        .or_else(|| crate::mux::workspace_not_empty_code(error))
        .or_else(|| crate::state::frontend_browser_keys::error_code(error))
        .or_else(|| super::renderer_grant::error_code(error))
        .or_else(|| super::browser_host_command::error_code(error))
        .or_else(|| super::remote_host_command::error_code(error))
        .or_else(|| super::computer_use_command::error_code(error))
        .or_else(|| super::tab_restart::error_code(error))
        .or_else(|| super::conversation_tabs_wire::error_code(error))
        .or_else(|| origin_forbidden_code(error))
        .or_else(|| surface_not_found_code(error))
}

/// `error_code` of a command that named a surface this daemon does not have:
/// no runtime and no tab. It is definite: asking again gets the same answer,
/// so a terminal view stops re-attaching and says its terminal was closed.
pub(super) const SURFACE_NOT_FOUND_CODE: &str = "surface.not_found";

/// A command named a surface with no runtime and no tab (it was closed, or
/// this daemon never had it). The text is the one the untyped refusal had.
#[derive(Debug)]
pub(super) struct SurfaceNotFound(pub(super) crate::SurfaceId);

impl std::fmt::Display for SurfaceNotFound {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "unknown surface {}", self.0)
    }
}

impl std::error::Error for SurfaceNotFound {}

/// The refusal of a command whose surface `id` has no live runtime. Typed
/// ([`SURFACE_NOT_FOUND_CODE`]) only when no tab holds the surface either. A
/// tab that is still placed (its shell ended, it is parked, or its start
/// took longer than the wake wait) can run again, so its refusal keeps no
/// code and a client keeps retrying as before.
pub(super) fn unknown_surface(id: crate::SurfaceId, placed: bool) -> anyhow::Error {
    if placed {
        anyhow::anyhow!("unknown surface {id}")
    } else {
        anyhow::Error::new(SurfaceNotFound(id))
    }
}

fn surface_not_found_code(error: &anyhow::Error) -> Option<String> {
    error.downcast_ref::<SurfaceNotFound>().map(|_| SURFACE_NOT_FOUND_CODE.to_string())
}

/// `permanent-dock-v1`: a close, move or undo the permanent-column guard
/// refused (an `operation.failed` whose reason code names it).
/// Read from the whole chain: a resource commit may carry the refusal as a
/// cause under its own context ("close pane 3").
fn permanent_column_code(error: &anyhow::Error) -> Option<String> {
    resource_refusal_code(error, crate::mux::PERMANENT_COLUMN_CODE)
}

/// A split or edge drop the agent chat dock guard refused.
fn agent_chat_column_code(error: &anyhow::Error) -> Option<String> {
    resource_refusal_code(error, crate::mux::AGENT_CHAT_COLUMN_CODE)
}

fn resource_refusal_code(error: &anyhow::Error, code: &str) -> Option<String> {
    let refused = error.chain().any(|cause| {
        cause
            .downcast_ref::<crate::resource::ResourceError>()
            .is_some_and(|refusal| refusal.details.field("extra").field("reason_code") == code)
            || cause.to_string().starts_with(code)
    });
    refused.then(|| code.to_string())
}

fn origin_forbidden_code(error: &anyhow::Error) -> Option<String> {
    let forbidden = error.chain().any(|cause| {
        cause
            .downcast_ref::<crate::resource::ResourceError>()
            .is_some_and(|refusal| refusal.code == crate::request_origin::ORIGIN_FORBIDDEN)
    });
    forbidden.then(|| crate::request_origin::ORIGIN_FORBIDDEN.to_string())
}
