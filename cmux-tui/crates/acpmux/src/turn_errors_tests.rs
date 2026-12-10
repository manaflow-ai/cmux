use super::*;

/// Claude Code's whole error on a Freestyle lane (2026-11-22).
const CLAUDE_TLS_UNVERIFIED: &str = "API Error: Unable to connect to API: SSL certificate verification failed (UNABLE_TO_VERIFY_LEAF_SIGNATURE). The certificates the server sent don't lead to a trusted authority. If the server leaves out an intermediate certificate, which browsers fetch by themselves, whoever runs it must have it send its full chain. If it is a TLS-inspecting corporate proxy or a gateway signed by a private CA, set NODE_EXTRA_CA_CERTS to that CA bundle, or add it to the system certificate store · see https://code.claude.com/docs/en/network-config";

#[test]
fn a_resume_id_in_use_is_retried_never_final() {
    for m in [
        "API Error: 409 resume id in use",
        "API Error: 409 resume id in use (model sent to the API: claude-sonnet-5-5)",
    ] {
        assert!(is_resume_id_in_use(m), "{m}");
        assert_eq!(transient_cause(m), Some("transport"), "{m}");
        assert_eq!(resume_cause(m, m), Some("transport"), "{m}");
    }
    assert!(!is_resume_id_in_use("API Error: 409 conflict"));
    assert_eq!(transient_cause("API Error: 409 conflict"), None);
}

#[test]
fn a_refused_connection_is_told_from_other_dropped_connections() {
    for m in [
        "API Error: Connection refused (ECONNREFUSED)",
        "connect ECONNREFUSED 127.0.0.1:4016",
        "connection refused: error sending request for url (https://relay.invalid/responses)",
    ] {
        assert!(is_refused_connection(m), "{m}");
        assert_eq!(resume_cause(m, m), Some("transport"), "{m}");
    }
    for m in [
        "API Error: Connection error.",
        "stream disconnected before completion",
        "read ECONNRESET",
        "API Error: 503 no non-exhausted claude accounts available",
    ] {
        assert!(!is_refused_connection(m), "{m}");
    }
}

#[test]
fn transport_errors_are_told_from_limits_and_bugs() {
    for m in [
        "stream disconnected before completion: error sending request for url (https://chatgpt.com/backend-api/codex/responses)",
        "API Error: Connection error.",
        "request to https://api.anthropic.com failed, reason: socket hang up",
        "WebSocket handshake failed: 502",
        "upstream connect error or disconnect/reset before headers",
        "read ECONNRESET",
        "API Error: Connection lost mid-response. The response above may be incomplete.",
        "API Error: 500 {\"type\":\"error\",\"error\":{\"type\":\"api_error\",\"message\":\"Internal server error\"}}",
        // Freestyle lanes, 2026-11-22: a restarted daemon's egress proxy had a new CA.
        CLAUDE_TLS_UNVERIFIED,
        "error sending request: invalid peer certificate: UnknownIssuer",
        "request to https://api.anthropic.com failed, reason: self-signed certificate in certificate chain (SELF_SIGNED_CERT_IN_CHAIN)",
    ] {
        assert!(is_transport_error(m), "{m}");
        assert_eq!(resume_cause(m, m), Some("transport"), "{m}");
    }
    for m in [
        "You've reached your usage limit for this account",
        "Selected model is at capacity. overloaded",
        "simulated internal error",
        "agent process closed",
        "Invalid API key",
    ] {
        assert!(!is_transport_error(m), "{m}");
    }
}

#[test]
fn claude_limit_texts_are_limits() {
    for m in [
        "You've hit your limit · resets 3pm (America/Los_Angeles)",
        "Claude AI usage limit reached|1760000000",
        "You have hit your usage limit for Opus.",
        "API Error: 429 rate_limit_error",
        // claude-sr2-coord-old, 2026-11-16: 207 of 400 turns failed with this one.
        "API Error: Request rejected (429) · This request would exceed your account's rate limit",
    ] {
        assert!(is_limit_error(m), "{m}");
        assert!(!is_transport_error(m), "{m}");
        assert_eq!(resume_cause(m, m), Some("rate_limit"), "{m}");
    }
    assert!(!is_limit_error("agent process closed"));
    assert!(!is_limit_error("You've hit the end of the file"));
}

#[test]
fn a_dead_agent_is_continued_unless_it_died_of_a_limit_or_sign_in() {
    let raw = "agent process closed";
    assert_eq!(resume_cause(raw, raw), Some("agent_exited"));
    assert_eq!(
        resume_cause(raw, "agent process closed (claude): Segmentation fault"),
        Some("agent_exited")
    );
    assert_eq!(
        resume_cause(raw, "agent process closed (claude): You've hit your limit"),
        Some("rate_limit")
    );
    // An expired credential is a sign-in failure too (`recovery::auth_kind`: auth.expired).
    assert_eq!(resume_cause(raw, "agent process closed (claude): credential expired"), None);
    // An unreachable provider is still retried, whatever it says of a credential.
    let dropped = "token expired? connection refused";
    assert_eq!(resume_cause(dropped, dropped), Some("transport"));
    assert_eq!(
        resume_cause("HTTP 503: credential expired", "HTTP 503: credential expired"),
        Some("capacity")
    );
    for m in ["HTTP 503: OAuth token has expired", "connection error: OAuth token has expired"] {
        assert!(resume_cause(m, m).is_some(), "{m}");
    }
    assert_eq!(
        resume_cause(raw, "agent process closed (fake): Not logged in · Please run /login"),
        None
    );
    assert_eq!(
        resume_cause("API Error: Connection error.", "API Error: Connection error."),
        Some("transport")
    );
    assert_eq!(resume_cause("simulated internal error", "simulated internal error"), None);
}

/// The gateway's and the provider's "try again in a moment" (subsession-card, 2026-10-26:
/// five helpers died on the first of these and sat failed until a person typed "continue").
const CAPACITY: &[&str] = &[
    "API Error: 503 no non-exhausted claude accounts available. This is a server-side issue, usually temporary — try again in a moment. If it persists, check your inference gateway (sr2-gateway.tail137216.ts.net:4016). (error type server_error, HTTP 503 Service Unavailable)",
    "API Error: 503 no non-exhausted claude accounts available, next account frees up in 50m (retry after 2401s). This is a server-side issue, usually temporary. Try again in a moment.",
    "API Error: 503 no non-exhausted claude accounts available, next account frees up in 7m (retry after 429s).",
    "API Error: 502 the gateway is at its call limit; retry",
    "API Error: 529 {\"type\":\"error\",\"error\":{\"type\":\"overloaded_error\",\"message\":\"Overloaded\"}}",
    "Selected model is at capacity.",
    "Selected model is at capacity. overloaded",
    "{\"type\":\"error\",\"error\":{\"type\":\"overloaded_error\",\"message\":\"Overloaded\"}}",
];

#[test]
fn an_agent_that_died_of_a_refused_request_is_not_continued() {
    let raw = "agent process closed";
    let shown = "agent process closed (fake): HTTP 403 permission denied";
    assert_eq!(resume_cause(raw, shown), None);
    let shown = "agent process closed (claude): API Error: 400 invalid_request_error";
    assert_eq!(resume_cause(raw, shown), None);
    // Its last line naming its own process id or port is still a death to continue.
    let shown = "agent process closed (claude): exited 4003";
    assert_eq!(resume_cause(raw, shown), Some("agent_exited"));
}

#[test]
fn capacity_errors_are_continued_in_place() {
    for m in CAPACITY {
        assert!(!is_limit_error(m), "{m}");
        assert!(is_capacity_error(m), "{m}");
        assert_eq!(transient_cause(m), Some("capacity"), "{m}");
        assert_eq!(resume_cause(m, m), Some("capacity"), "{m}");
    }
    // A status code is a number of its own, not digits inside another one.
    assert!(!is_capacity_error("retry after 2503s"));
    assert!(!is_limit_error("next account frees up in 4290s"));
    assert!(!is_limit_error("session 7f401ab"));
    assert!(is_limit_error("HTTP 401 Unauthorized"));
    assert!(is_limit_error("API Error: 429 Too Many Requests"));
}

/// Every harness acpmux drives says its rate limit in its own words; each one holds the chat
/// until the reset (`hub/rate_hold.rs`) instead of retrying per prompt as capacity or a
/// dropped connection would.
#[test]
fn every_harness_rate_limit_holds_the_chat() {
    for m in [
        // Claude Code.
        "API Error: Request rejected (429) · This request would exceed your account's rate limit",
        // Codex.
        "stream error: exceeded retry limit, last status: 429 Too Many Requests",
        "exceeded retry limit, last status: 429",
        // OpenCode.
        "Rate limit exceeded. Please try again later.",
        // Gemini CLI.
        "[API Error: {\"error\":{\"code\":429,\"message\":\"Resource has been exhausted (e.g. check quota).\",\"status\":\"RESOURCE_EXHAUSTED\"}}]",
        "RESOURCE_EXHAUSTED",
        // Any harness that prints the status's words alone.
        "Too Many Requests",
    ] {
        assert_eq!(resume_cause(m, m), Some("rate_limit"), "{m}");
        assert!(!is_capacity_error(m) || is_usage_limit_error(m), "{m}");
    }
}

#[test]
fn a_dropped_gateway_connection_is_continued() {
    for m in [
        "API Error: request to http://127.0.0.1:4016/v1/messages failed, reason: read ECONNRESET",
        "error sending request: connection reset by peer",
        "API Error: unexpected EOF while reading the response from the gateway",
        "stream error: unexpected end of file",
    ] {
        assert_eq!(transient_cause(m), Some("transport"), "{m}");
        assert_eq!(resume_cause(m, m), Some("transport"), "{m}");
    }
}

/// Claude Code's own words when a chat outgrew its model's window (Leo, 2026-11-03: "this
/// should not have happened. this should have just started compacting"): a 400 that is
/// still worth going on from, once the chat is compacted (`auto_resume/compact_first.rs`).
const CONTEXT: &[&str] = &[
    "API Error: 400 {\"type\":\"error\",\"error\":{\"type\":\"invalid_request_error\",\"message\":\"prompt is too long: 211234 tokens > 200000 maximum\"},\"request_id\":\"req_011CUx2\"}",
    "Prompt is too long",
    "API Error: 400 {\"type\":\"error\",\"error\":{\"type\":\"invalid_request_error\",\"message\":\"input length and `max_tokens` exceed context limit: 188000 + 32000 > 200000, decrease input length or `max_tokens` and try again\"}}",
    "{\"error\":{\"code\":\"context_length_exceeded\",\"message\":\"This model's maximum context length is 128000 tokens.\"}}",
];

#[test]
fn a_chat_that_outgrew_its_context_is_continued_after_compacting() {
    for m in CONTEXT {
        assert_eq!(resume_cause(m, m), Some("context"), "{m}");
        // A dead agent's last line says so too.
        let shown = format!("agent process closed (claude): {m}");
        assert_eq!(resume_cause("agent process closed", &shown), Some("context"), "{m}");
    }
    // Any other bad request is still refused for good.
    let other = "API Error: 400 {\"type\":\"error\",\"error\":{\"type\":\"invalid_request_error\",\"message\":\"messages.3: tool_use ids must be unique\"}}";
    assert_eq!(resume_cause(other, other), None);
    // A sign-in failure wins over the window's words.
    let signed_out = "Not logged in · Please run /login (prompt is too long)";
    assert_eq!(resume_cause(signed_out, signed_out), None);
    // Not a transient error: nothing else retries it as one.
    assert_eq!(transient_cause(CONTEXT[0]), None);
}

#[test]
fn limits_sign_in_bad_requests_and_refusals_are_never_continued() {
    for m in [
        "You've hit your limit · resets 3pm (America/Los_Angeles)",
        "API Error: 429 {\"type\":\"error\",\"error\":{\"type\":\"rate_limit_error\",\"message\":\"Rate limited\"}}",
        "You've reached your usage limit for this account",
        "API Error: 401 {\"type\":\"error\",\"error\":{\"type\":\"authentication_error\",\"message\":\"invalid x-api-key\"}}",
        "Not logged in · Please run /login",
        "Invalid API key · Fix external API key",
        "API Error: 400 {\"type\":\"error\",\"error\":{\"type\":\"invalid_request_error\",\"message\":\"messages.3: tool_use ids must be unique\"}}",
        "The user doesn't want to proceed with this tool use. The tool use was rejected.",
        "Permission denied: the person refused this command",
        "simulated internal error",
    ] {
        assert_eq!(transient_cause(m), None, "{m}");
        assert_eq!(
            resume_cause(m, m),
            if is_usage_limit_error(m) && !is_refused_request(m) {
                Some("rate_limit")
            } else {
                None
            },
            "{m}"
        );
    }
    // A limit, a sign-in failure or a refused request wins over a capacity or connection
    // word in the same text.
    for m in [
        "API Error: 429 rate_limit_error: the service is at capacity for your plan",
        "API Error: 400 invalid_request_error: unexpected EOF while parsing JSON",
        "API Error: 400 {\"type\":\"error\",\"error\":{\"type\":\"invalid_request_error\",\"message\":\"overloaded_error is not a valid tool name\"}}",
        "API Error: 403 {\"type\":\"error\",\"error\":{\"type\":\"permission_error\",\"message\":\"connection reset by policy\"}}",
        "HTTP 413 request_too_large: the gateway closed the connection (connection reset)",
        "Bad Request: stream disconnected",
        "Not logged in · Please run /login (connection error)",
    ] {
        assert!(is_refused_request(m) || is_limit_error(m) || m.contains("/login"), "{m}");
        assert_eq!(transient_cause(m), None, "{m}");
        assert_eq!(
            resume_cause(m, m),
            if is_usage_limit_error(m) && !is_refused_request(m) {
                Some("rate_limit")
            } else {
                None
            },
            "{m}"
        );
    }
    // The gateway's address is no status: port 4016 is not a 401 nor a 403.
    assert!(!is_refused_request("check your inference gateway (127.0.0.1:4016)"));
    assert!(!is_refused_request("retry after 4003s"));
}

/// The SR2 gateway's own 529s (RFD 0205 §3.3, subrouter-internal#89 and #185), as Claude Code
/// shows them: each is a capacity wait whose time is the gateway's `retry after`, so the chat
/// reads "Waiting for capacity, about 1m" and never the raw text.
#[test]
fn the_gateway_shed_and_budget_529s_wait_for_capacity_until_their_retry_after() {
    for m in [
        r#"API Error: 529 {"type":"error","error":{"type":"overloaded_error","message":"Overloaded: upstream is overloaded and background requests are shed; retry after 60s (set X-Subrouter-Priority: interactive for a chat)"}}"#,
        r#"API Error: 529 {"type":"error","error":{"type":"overloaded_error","message":"Overloaded: the pool's forecast budget for background work is spent until the people's reserve is safe; retry after 60s (set X-Subrouter-Priority: interactive for a chat)"}}"#,
    ] {
        assert_eq!(resume_cause(m, m), Some("capacity"), "{m}");
        assert_eq!(crate::hub::retry_after_ms(m), Some(60_000), "{m}");
    }
}

/// Probe cloud-chat-replies-production, 2026-11-29: the gateway refused with a 429 because its
/// whole Claude pool was spent. That is capacity (waited out and continued), not the account's
/// rate limit, so a Cloud chat's turn is continued instead of ending `chat.turn_failed`.
#[test]
fn a_pool_exhausted_429_is_capacity_not_a_rate_limit() {
    let m = "API Error: Request rejected (429) \u{b7} no non-exhausted claude accounts available";
    assert!(!is_limit_error(m), "{m}");
    assert_eq!(transient_cause(m), Some("capacity"));
    assert_eq!(resume_cause(m, m), Some("capacity"));
    let own = "API Error: Request rejected (429) \u{b7} This request would exceed your account's rate limit";
    assert_eq!(resume_cause(own, own), Some("rate_limit"));
}

#[test]
fn a_route_account_needing_reauth_is_waited_out_as_transport_not_capacity_or_sign_in() {
    // scw-1 2026-12-01: every "paused: capacity" chat was this 503 (detector `route_account_signed_out`).
    let e = "unexpected status 503 Service Unavailable: refresh selected account: token refresh previously failed (401): refresh_token_invalidated: Your session has ended. Please log in again.: reauth required; recorded at 2026-10-29T02:06:19Z, url: http://100.89.225.106:31415/v1/responses";
    assert!(is_route_account_signed_out(e));
    assert_eq!(resume_cause(e, e), Some("transport"));
    assert_eq!(transient_cause(e), Some("transport"));
    // Not a 5xx: the chat's own sign-in, which this detector leaves to `auth_kind`.
    assert!(!is_route_account_signed_out("401 Unauthorized: reauth required"));
    // A plain pool 503 is still capacity.
    let pool = "API Error: 503 no non-exhausted claude accounts available (retry after 60s)";
    assert!(!is_route_account_signed_out(pool));
    assert_eq!(resume_cause(pool, pool), Some("capacity"));
}

#[test]
fn antigravity_network_and_transient_entity_not_found_errors_are_continued() {
    let net = "There was a network issue connecting to the server, please try again.";
    assert!(is_transport_error(net));
    assert_eq!(transient_cause(net), Some("transport"));
    assert_eq!(resume_cause(net, net), Some("transport"));

    let entity_404 = "NOT_FOUND (code 404): Requested entity was not found.";
    assert!(is_transient_not_found(entity_404));
    assert!(!is_refused_request(entity_404));
    assert_eq!(transient_cause(entity_404), Some("transport"));
    assert_eq!(resume_cause(entity_404, entity_404), Some("transport"));

    // Ordinary 404s and model-not-found errors remain non-retryable refused/model errors.
    for m in [
        "HTTP 404 Not Found",
        "API Error: 404 not_found_error",
        "NOT_FOUND (code 404): model not found",
        "agent executor error: generating and executing: unknown model key MODEL_PLACEHOLDER_M532: model not found",
        "failed to construct executor: unknown model key MODEL_PLACEHOLDER_M532: model not found",
    ] {
        assert!(!is_transient_not_found(m), "{m}");
        assert_eq!(resume_cause(m, m), None, "{m}");
    }
    assert!(model_not_available(
        "agent executor error: generating and executing: unknown model key MODEL_PLACEHOLDER_M532: model not found"
    ));
    assert!(model_not_available(
        "failed to construct executor: unknown model key MODEL_PLACEHOLDER_M532: model not found"
    ));
}

/// The three failed first replies seen on moved Cloud chats, each a code of its own.
#[test]
fn failure_cause_names_the_moved_chats_first_replies() {
    use super::failure_cause;
    assert_eq!(
        failure_cause(
            "Claude is not signed in here. This Cloud machine's Claude has no model route"
        ),
        "cloud.not_signed_in"
    );
    assert_eq!(
        failure_cause("remote chain refused: the sandbox canary shows no sandbox"),
        "cloud.sandbox_refused"
    );
    assert_eq!(
        failure_cause("API Error: 400 No cmux inference gateway is online for this team"),
        "gateway.offline"
    );
    assert_eq!(failure_cause("API Error: 529 overloaded_error"), "capacity");
    assert_eq!(failure_cause("You've hit your limit · resets 3pm"), "rate_limit");
    assert_eq!(failure_cause("something else"), "unknown");
}

#[test]
fn cloud_v2_timeouts_and_outages_are_transport_errors() {
    for m in [
        "Cloud did not answer within 20 s (the chat's log). Try again.",
        "Cloud did not answer within 20 s (the chat's thread). Try again.",
        "Cloud is not available right now",
        "Cloud is not reachable at http://127.0.0.1:4791",
        "This chat's machine did not answer. Try again in a moment.",
    ] {
        assert!(is_transport_error(m), "{m}");
        assert_eq!(transient_cause(m), Some("transport"), "{m}");
        assert_eq!(resume_cause(m, m), Some("transport"), "{m}");
    }
}

/// A moved Cloud chat's first failures get the code their card reads (ask-0d22d5d8ea); a code the
/// agent gave stays.
#[test]
fn moved_chat_failures_are_typed_for_their_card() {
    let canary = "remote chain refused: the sandbox canary shows no sandbox";
    let gateway = "API Error: 400 No cmux inference gateway is online for this team";
    assert_eq!(untyped_failure_code(canary), Some("spawn.failed"));
    assert_eq!(untyped_failure_code(gateway), Some("gateway.offline"));
    assert_eq!(untyped_failure_code("inference.gateway_offline"), Some("gateway.offline"));
    assert_eq!(untyped_failure_code("API Error: 529 overloaded_error"), None);
    let mut record = serde_json::Map::new();
    record.insert("errorCode".into(), serde_json::Value::Null);
    type_failure(&mut record, gateway);
    assert_eq!(record["errorCode"], "gateway.offline");
    let mut record = serde_json::Map::new();
    record.insert("errorCode".into(), serde_json::json!("model_not_found"));
    type_failure(&mut record, gateway);
    assert_eq!(record["errorCode"], "model_not_found");
    for existing in [serde_json::json!(-32603), serde_json::json!({"serverOverloaded": {}})] {
        let mut record = serde_json::Map::new();
        record.insert("errorCode".into(), existing.clone());
        type_failure(&mut record, gateway);
        assert_eq!(record["errorCode"], existing);
    }
    let mut record = serde_json::Map::new();
    record.insert("errorCode".into(), serde_json::json!(""));
    type_failure(&mut record, gateway);
    assert_eq!(record["errorCode"], "gateway.offline");
}
