//! The app's refusal of a step before the chat existed, as this command answers it: signed out, no Cloud connection
//! serving the harness (`cloud.no_connection`, with its sign-in path), or the app's own code and words.

use cmux_json::JsonSet as _;
use serde_json::{Value, json};

use super::{Outcome, at, failed, signed_out};

/// A failure of a step before the chat existed.
pub(super) fn app_failure(error: Value) -> Outcome {
    let message = at(&error, "message").as_str().unwrap_or("the cmux app refused").to_owned();
    if signed_out(&error) {
        return failed(
            "cloud.signed_out",
            format!("{message} (run `cmux login`, then this command again)"),
            json!({"sign_in": "cmux login", "app": error}),
            1,
        );
    }
    // No Cloud connection serves the harness: a stable code, the harness named, why, and the command that opens
    // the connect-a-login setup (Leo, 2026-11-29: "a clear error and a sign-in path, not a 1 s silent failure").
    if let Some(found) = (at(&error, "code").as_str() == Some("unavailable"))
        .then(|| cmux_cloud_start_core::recover::no_connection(&message))
        .flatten()
    {
        let gateway = found
            .gateway_code
            .as_ref()
            .map(|code| json!({"team": found.gateway_team, "code": code}));
        return failed(
            cmux_cloud_start_core::recover::NO_CONNECTION_CODE,
            found.message(),
            json!({"harness": found.harness, "agent": found.agent, "connect": found.connect_command(),
                   "connect_url": found.connect_url, "gateway": gateway, "local_login": found.local_login,
                   "retry": found.again, "app": error}),
            1,
        );
    }
    // An agent chat's start asks nobody (`cloud.agentsStartWithoutAsking`, on by default), so a
    // refusal here is the app's own; when the person turned asking back on, the app's refusal (Not
    // now, or no answer) already names the command to run again.
    // A refusal that names when it passes (`agent.limit_reached`'s `until_at`, cmux-cloud-start-core
    // `agent_check`) says it at the top of `details`, beside its code, so a caller reads no words.
    let mut details = json!({"app": error});
    if let Some(until) = error.pointer("/data/until_at").filter(|until| until.is_string()) {
        details.set("until_at", until.clone());
    }
    let code = at(&error, "code").as_str().unwrap_or("cloud.start_failed").to_owned();
    failed(&code, message, details, 1)
}
