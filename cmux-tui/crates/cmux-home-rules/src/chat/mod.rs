//! The `chat` area: the rules a conversation's view runs on both phones and the Mac, with no I/O.
//!
//! - [`thought`]: a Chief thought's headline, what its running indicator narrates
//!   (CmuxHomeCore `String+ThoughtHeadline`).
//! - [`responders`]: which Chiefs answer a message under the owner's `settings.wake_policy`
//!   (CmuxHomeCore `ChiefReplyPolicy.responders`).
//!
//! The phones reach these through cmux-mobile-ffi `home_json`, the Mac through `cmux_home_call`; both
//! end in [`crate::ops::call`]. schemas/home-chat/fixtures.json is the cases both sides replay.

pub mod responders;
pub mod thought;

use crate::ops::{self, OpError};
use serde::Deserialize;
use serde_json::{Value, json};

/// This area's op names (without the `chat.` prefix).
pub const OPS: &[&str] = &["thoughtHeadline", "chiefResponders"];

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct ThoughtRequest {
    text: String,
}

/// Runs the `chat` op `name`.
pub fn call(name: &str, request: &Value) -> Result<Value, OpError> {
    match name {
        "thoughtHeadline" => {
            let request: ThoughtRequest = ops::parse(request)?;
            Ok(json!({ "headline": thought::headline(&request.text) }))
        }
        "chiefResponders" => {
            let request: responders::Request = ops::parse(request)?;
            Ok(json!({ "responders": responders::responders(&request) }))
        }
        _ => Err(OpError::Unknown),
    }
}
