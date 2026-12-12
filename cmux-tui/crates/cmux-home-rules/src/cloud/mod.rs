//! The `cloud` area's ops: the cloud link state machine, the session
//! lease's rules, the cloud proxy's reply errors and Home's cloud rules
//! (reach plan, Chiefs, archive, message requests, subscriptions) (the client's decisions;
//! URLSession and socket I/O stay in each app).

use crate::ops::Cost::{Constant, Derived};
use crate::ops::{Op, op};
use crate::ops::{OpError, parse, reply};
use serde::Deserialize;
use serde_json::{Value, json};

pub mod archive;
pub mod chiefs;
pub mod edit_echo;
pub mod gh_lease;
mod home_ops;
pub mod lease;
pub mod link;
pub mod reach;
pub mod reply;
pub mod requests;
pub mod server;
pub mod source;
pub mod subscriptions;

/// This area's op names (without the `cloud.` prefix).
pub const OPS: &[Op] = &[
    op("archive_after", Derived),
    op("archive_outcome", Derived),
    op("archive_plan", Derived),
    op("archive_sync", Derived),
    op("chiefs_created_here", Constant),
    op("chiefs_ensure", Constant),
    op("chiefs_is_open", Derived),
    op("chiefs_list", Derived),
    op("chiefs_move", Derived),
    op("chiefs_ok_value", Derived),
    op("chiefs_other_host", Constant),
    op("chiefs_placed_only", Derived),
    op("chiefs_placement", Derived),
    op("chiefs_shown", Derived),
    op("chiefs_stale_tabs", Derived),
    op("chiefs_tab", Derived),
    op("cloud_id", Constant),
    op("echo_step", Derived),
    op("gh_lease_account_changed", Constant),
    op("gh_lease_account_seq", Constant),
    op("gh_lease_backend_team", Constant),
    op("gh_lease_claims", Constant),
    op("gh_lease_expires_at", Constant),
    op("gh_lease_own_token", Constant),
    op("gh_lease_renew_wait", Constant),
    op("gh_lease_retry_delay", Constant),
    op("gh_lease_rules", Derived),
    op("gh_lease_stale_seq", Constant),
    op("gh_lease_token_fits", Constant),
    op("jwt_claims", Constant),
    op("lease_check", Constant),
    op("link_step", Derived),
    op("origin", Constant),
    op("reach_default_link_setup_file", Derived),
    op("reach_diff", Derived),
    op("reach_dns_label", Constant),
    op("reach_is_this_mac", Derived),
    op("reach_link_peers", Constant),
    op("reach_new", Constant),
    op("reach_parse_chiefs", Constant),
    op("reach_parse_hosts", Constant),
    op("reach_plan", Derived),
    op("reach_route", Derived),
    op("reply_classify", Derived),
    op("requests_listed", Derived),
    op("requests_read_step", Constant),
    op("requests_restore", Derived),
    op("requests_take", Derived),
    op("server_rules", Constant),
    op("source_answer", Constant),
    op("source_derived_keys", Constant),
    op("source_for_account", Constant),
    op("source_hydrate", Derived),
    op("source_inbox_merge", Derived),
    op("source_inbox_page", Derived),
    op("source_internal_id", Constant),
    op("source_masked", Constant),
    op("source_message_request", Derived),
    op("source_releases_key", Constant),
    op("source_revision", Constant),
    op("subs_editable", Constant),
    op("subs_failed", Derived),
    op("subs_replied", Derived),
    op("subs_subscribe", Derived),
];

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct UrlRequest {
    url: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct StackUserRequest {
    stack_user_id: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ClassifyRequest {
    error: reply::ReplyError,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ForAccountRequest {
    event: source::EventAccount,
    #[serde(default)]
    cloud_id: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ValueRequest {
    #[serde(default)]
    value: Option<Value>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct TextRequest {
    text: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ReleaseRequest {
    op: String,
    #[serde(default)]
    rejection: Option<reply::Rejection>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct KeysRequest {
    key: String,
    #[serde(default)]
    participants: usize,
    #[serde(default)]
    invites: usize,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct MaskRequest {
    contact: source::Contact,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct RowRequest {
    request: Value,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct AnswerRequest {
    answer: String,
}

/// Runs `cloud.NAME`.
pub fn call(name: &str, request: &Value) -> Result<Value, OpError> {
    match name {
        "origin" => {
            let req: UrlRequest = parse(request)?;
            Ok(json!({ "origin": lease::origin(&req.url) }))
        }
        "cloud_id" => {
            let req: StackUserRequest = parse(request)?;
            Ok(json!({ "cloudId": lease::cloud_id(&req.stack_user_id) }))
        }
        name if crate::ops::has(gh_lease::OPS, name) => gh_lease::call(name, request),
        "jwt_claims" => reply(&lease::jwt_claims(&parse(request)?)),
        "lease_check" => reply(&lease::check(&parse(request)?)),
        "link_step" => {
            let req: link::StepRequest = parse(request)?;
            let (state, effects) = link::step(req.state, req.event);
            reply(&link::StepReply { state, effects })
        }
        "reply_classify" => {
            let req: ClassifyRequest = parse(request)?;
            reply(&reply::classify(&req.error))
        }
        "source_for_account" => {
            let req: ForAccountRequest = parse(request)?;
            Ok(json!({ "keep": source::is_for_account(&req.event, req.cloud_id.as_deref()) }))
        }
        "source_revision" => {
            let req: ValueRequest = parse(request)?;
            Ok(json!({ "revision": source::revision(req.value.as_ref()) }))
        }
        "source_inbox_page" => reply(&source::inbox_page(parse(request)?)),
        "source_inbox_merge" => reply(&source::inbox_merge(parse(request)?)),
        "source_hydrate" => reply(&source::hydrate(parse(request)?)),
        "source_releases_key" => {
            let req: ReleaseRequest = parse(request)?;
            Ok(json!({ "release": source::releases_key(&req.op, req.rejection.as_ref()) }))
        }
        "source_derived_keys" => {
            let req: KeysRequest = parse(request)?;
            reply(&source::derived_keys(&req.key, req.participants, req.invites))
        }
        "source_masked" => {
            let req: MaskRequest = parse(request)?;
            Ok(json!({ "masked": source::masked(&req.contact) }))
        }
        "source_internal_id" => {
            let req: TextRequest = parse(request)?;
            Ok(json!({ "internal": source::is_home_internal_id(&req.text) }))
        }
        "source_message_request" => {
            let req: RowRequest = parse(request)?;
            Ok(json!({ "request": source::message_request(&req.request) }))
        }
        "source_answer" => {
            let req: AnswerRequest = parse(request)?;
            source::answer_op(&req.answer)
                .ok_or_else(|| OpError::Invalid(format!("unknown answer {}", req.answer)))
        }
        _ => home_ops::call(name, request).unwrap_or(Err(OpError::Unknown)),
    }
}
