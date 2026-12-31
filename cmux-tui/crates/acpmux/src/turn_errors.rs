//! What a failed turn's error says about its cause: the account (`is_limit_error`, solved by
//! the fallback profile, `turns.rs`), or a moment's trouble upstream, the provider's or the
//! gateway's capacity, the connection, or the agent's death (`resume_cause`, solved by an
//! automatic continuation in the same session, `auto_resume.rs`).
//!
//! A router capacity error (`is_capacity_error`) is not a single-account limit: the SR2 gateway's 503 "no
//! non-exhausted ... accounts" comes from the pool the fallback profile would move the session
//! onto, and a 529 overloaded is the provider's, whichever account asks. The session waits and
//! goes on where it is (subsession-card, 2026-10-26).

/// Whether `code` (three digits) is in `m` as a number of its own: "HTTP 503", not "2503s"
/// (the shared reading, `cmux_upstream_error::has_status`).
use cmux_upstream_error::{contains_ascii_ci, find_ascii_ci, has_5xx_status};

fn starts_with_ascii_ci(s: &str, prefix: &str) -> bool {
    s.as_bytes()
        .get(..prefix.len())
        .is_some_and(|head| head.eq_ignore_ascii_case(prefix.as_bytes()))
}

pub(crate) fn has_status(m: &str, code: &str) -> bool {
    cmux_upstream_error::has_status(m, code)
}

/// Does an agent error mean the account cannot serve, not that the prompt
/// was wrong? Sign-in failures are solved by another account; usage and rate
/// limits recover on the same account after their reset.
pub fn is_limit_error(message: &str) -> bool {
    contains_ascii_ci(message, "not logged in")
        || contains_ascii_ci(message, "/login")
        || contains_ascii_ci(message, "unauthorized")
        || contains_ascii_ci(message, "authentication")
        || contains_ascii_ci(message, "invalid api key")
        || has_status(message, "401")
        || is_usage_limit_error(message)
}

/// Fail over for a rejected sign-in, including a process that exited
/// after reporting it only on stderr. Keep gateway and usage limits local.
pub(crate) fn auth_fallback(message: &str, stderr: &str) -> bool {
    let rejected =
        |text: &str| is_limit_error(text) && !is_usage_limit_error(text) && !is_gateway_error(text);
    rejected(message) || (message.starts_with("agent process closed") && rejected(stderr))
}

/// A usage window or rate limit can recover without changing the person's sign-in.
pub(crate) fn is_usage_limit_error(message: &str) -> bool {
    // The gateway's whole pool was spent ("Request rejected (429) · no non-exhausted claude
    // accounts available"): capacity, whatever status it carries, not this account's limit.
    // Read as a rate limit, a Cloud chat's first turn ended `chat.turn_failed` instead of being
    // waited out (probe cloud-chat-replies-production, 2026-11-29 11:30Z, 12:42Z).
    if is_capacity_error(message) && contains_ascii_ci(message, "no non-exhausted") {
        return false;
    }
    // A local proxy or gateway can reject with HTTP 429 when it cannot reach its upstream
    // gateway ("Request rejected (429) · ... gateway unreachable from this machine; retrying
    // (dial tcp 127.0.0.1:4026: connect: connection refused)"). That is a transport outage,
    // never an account rate limit; reading it as `rate_limit` racks up `rate_hold` strikes
    // and parks the chat on half-hour backoffs instead of waiting out the refused connection.
    if is_refused_connection(message) || is_gateway_unreachable(message) {
        return false;
    }
    (contains_ascii_ci(message, "reached your") && contains_ascii_ci(message, "limit"))
        // Claude Code: "You've hit your limit · resets 3pm" (2026-10-20).
        || contains_ascii_ci(message, "hit your limit")
        || contains_ascii_ci(message, "hit your usage limit")
        || contains_ascii_ci(message, "usage limit reached")
        || contains_ascii_ci(message, "usage limit")
        || contains_ascii_ci(message, "rate limit")
        || contains_ascii_ci(message, "rate_limit")
        || contains_ascii_ci(message, "out of credits")
        || contains_ascii_ci(message, "insufficient credits")
        || contains_ascii_ci(message, "quota")
        || has_status(message, "429")
        // HTTP 429's own words with no code printed, and Gemini's status for it.
        || contains_ascii_ci(message, "too many requests")
        || contains_ascii_ci(message, "resource_exhausted")
        || contains_ascii_ci(message, "weekly limit")
        || contains_ascii_ci(message, "session limit")
}

/// Whether a 429 is the gateway's budget for background work, not this account's limit:
/// "Request rejected (429) · Background budget spent: the pool's forecast budget for background
/// work is used up until the people's reserve is safe (not an upstream overload); retry after
/// 300s". Seen on lane `promoted-fix-73713-remaining-move-cells` (2026-12-04): 6 parked
/// turns, each 300 s long (the harness waits the `retry after`) and 0 output tokens, while other
/// chats on the Mac were answered; its notices called it "the account's rate limit".
pub fn is_background_budget_error(message: &str) -> bool {
    message.to_lowercase().contains("background budget spent")
}

/// Does an agent error mean the provider or the gateway had no capacity for the request a
/// moment ago: HTTP 503 or 529, `overloaded_error`, the SR2 gateway's "no non-exhausted ...
/// accounts", Codex's "Selected model is at capacity"? Usage limits and sign-in failures are
/// not (`transient_cause` checks those first).
pub fn is_capacity_error(message: &str) -> bool {
    // One reading for acpmux and OptChat's Chief turn and compactor (ask-616b73f6bc).
    cmux_upstream_error::is_capacity(message)
}

/// An HTTP gateway failure is independent of account credentials.
pub(crate) fn is_gateway_error(message: &str) -> bool {
    has_5xx_status(message) || contains_ascii_ci(message, "harness_unavailable")
}

/// Does an agent error mean the connection to the model dropped, not that the prompt or the
/// account was at fault? Limit and sign-in errors are excluded from transport classification.
pub fn is_transport_error(message: &str) -> bool {
    !is_limit_error(message) && says_connection_dropped(message)
}

/// Whether an error says the provider had no capacity, a gateway failed (HTTP 502, 504) or
/// the connection dropped ([`is_capacity_error`], [`says_connection_dropped`]), whatever it
/// also says about a sign-in: such an error is never evidence of a sign-in state.
pub fn says_unreachable(message: &str) -> bool {
    is_capacity_error(message)
        || has_status(message, "502")
        || has_status(message, "504")
        || says_connection_dropped(message)
}

/// Whether an agent error's words say the connection to the model dropped, whatever else it
/// says ([`is_transport_error`] without its limit and sign-in exclusion).
pub fn says_connection_dropped(message: &str) -> bool {
    const PHRASES: &[&str] = &[
        "stream disconnected",
        "connection error",
        "connection reset",
        "connection refused",
        "connection closed",
        "connection aborted",
        "econnreset",
        "econnrefused",
        "etimedout",
        "socket hang up",
        "fetch failed",
        "network error",
        // Antigravity ACP Server (`agy_acp_server`): "There was a network issue connecting to the server, please try again."
        "network issue connecting to the server",
        "error sending request",
        "broken pipe",
        "bad gateway",
        "service unavailable",
        "gateway timeout",
        "gateway unreachable",
        "upstream connect error",
        "request timed out",
        // Cloud v2 bridge timeouts and transient outages (`cloud-ts/apps/cmux-bridge/src/bridge.ts`):
        // "Cloud did not answer within 20 s (the chat's log). Try again.",
        // "Cloud is not available right now", "Cloud is not reachable at ...",
        // "This chat's machine did not answer. Try again in a moment."
        "did not answer within",
        "cloud is not available",
        "cloud is not reachable",
        "machine did not answer",
        // Claude Code: "API Error: Connection lost mid-response." (2026-10-19, a turn cut
        // mid-stream sat idle until a person typed "continue").
        "connection lost",
        "internal server error",
        "premature close",
        "other side closed",
        // The gateway's connection ended mid-answer.
        "unexpected eof",
        "unexpected end of file",
        "early eof",
        // A TLS handshake that did not verify: on Freestyle lanes (2026-11-22) ~30 Claude
        // turns failed with "API Error: Unable to connect to API: SSL certificate verification
        // failed (UNABLE_TO_VERIFY_LEAF_SIGNATURE)" when the restarted daemon's egress proxy
        // signed with a new CA the agent did not trust yet; restarting the agent on the new
        // proxy (`end_stale_proxy_before_retry`) fixes it, so it is a transport error.
        "unable to connect to api",
        "ssl certificate verification failed",
        "unable_to_verify_leaf_signature",
        "self_signed_cert_in_chain",
        "depth_zero_self_signed_cert",
        "unable to get local issuer certificate",
        "certificate verify failed",
        "invalid peer certificate",
    ];
    is_gateway_error(message)
        || PHRASES.iter().any(|p| contains_ascii_ci(message, p))
        || (contains_ascii_ci(message, "websocket")
            && (contains_ascii_ci(message, "handshake")
                || contains_ascii_ci(message, "closed")
                || contains_ascii_ci(message, "disconnect")))
}

/// A provider denied access to the selected model.
pub(crate) fn model_not_available(message: &str) -> bool {
    ["model_not_found", "model not found"]
        .into_iter()
        .any(|phrase| contains_ascii_ci(message, phrase))
        || ["no access", "does not have access", "do not have access"].into_iter().any(|denial| {
            find_ascii_ci(message, denial)
                .and_then(|at| message.get(at.checked_add(denial.len())?..))
                .is_some_and(|tail| {
                    starts_with_ascii_ci(tail, " to model")
                        || starts_with_ascii_ci(tail, " to the model")
                })
        })
        || (contains_ascii_ci(message, "model")
            && contains_ascii_ci(message, "does not exist or you do not have access"))
}

/// Does an agent error say nobody listened where the model was: the connection was refused
/// (`ECONNREFUSED`), as when the inference gateway is down? A dropped connection
/// ([`says_connection_dropped`]) whose outage ends only when the gateway is back, so its
/// continuation waits it out like a capacity one (`hub/auto_resume.rs` `waits_it_out`) instead
/// of using up a transport error's attempts (2026-11-24: three fresh chats ended their first
/// turn on "API Error: Connection refused (ECONNREFUSED)" and sat failed).
pub fn is_refused_connection(message: &str) -> bool {
    contains_ascii_ci(message, "econnrefused") || contains_ascii_ci(message, "connection refused")
}

/// Whether an error says the inference gateway could not be reached (`gateway unreachable`),
/// e.g. a local proxy rejecting with HTTP 429 while dialing a stopped or unreachable gateway.
pub fn is_gateway_unreachable(message: &str) -> bool {
    contains_ascii_ci(message, "gateway unreachable")
}

/// Whether a `transport` error is a gateway or route outage that ends once the gateway or route
/// answers again (waited out in `auto_resume::waits_it_out` instead of burning finite retry
/// attempts).
pub(crate) fn is_transport_outage(message: &str) -> bool {
    is_refused_connection(message)
        || is_gateway_unreachable(message)
        || is_route_refused(message)
        || is_route_account_signed_out(message)
        || is_gateway_error(message)
}

/// Whether `message` is Google / Antigravity's mid-turn `NOT_FOUND (code 404): Requested
/// entity was not found.` (expired backend context cache or transient routing 404, not a
/// `model not found` error). Continuing in a fresh request recovers it, unlike ordinary 404s.
pub fn is_transient_not_found(message: &str) -> bool {
    !crate::model_catalog::is_model_error(message)
        && !contains_ascii_ci(message, "not_found_error")
        && contains_ascii_ci(message, "not_found")
        && has_status(message, "404")
        && contains_ascii_ci(message, "requested entity was not found")
}

/// Does an agent error say the request itself was refused: a bad request (HTTP 400, 413 or
/// 422, `invalid_request_error`), a refused permission (403, `permission_error`, a rejected
/// tool use) or a missing resource (404)? Sending it again fails the same way, whatever words
/// about a connection or capacity follow ("400 invalid_request_error: unexpected EOF while
/// parsing JSON").
pub fn is_refused_request(message: &str) -> bool {
    if is_transient_not_found(message) {
        return false;
    }
    ["400", "403", "404", "413", "422"].iter().any(|code| has_status(message, code))
        || contains_ascii_ci(message, "invalid_request_error")
        || contains_ascii_ci(message, "permission_error")
        || contains_ascii_ci(message, "not_found_error")
        || contains_ascii_ci(message, "request_too_large")
        || contains_ascii_ci(message, "bad request")
        || contains_ascii_ci(message, "permission denied")
        || contains_ascii_ci(message, "tool use was rejected")
}

/// Does an agent error say the chat outgrew its model's context window: Claude Code's "Prompt is
/// too long" (`400 invalid_request_error: prompt is too long: N tokens > M maximum`), "input
/// length and `max_tokens` exceed context limit", OpenAI's `context_length_exceeded` ("maximum
/// context length")? A bad request, but not one that fails the same way again once the chat is
/// compacted (Leo, 2026-11-03, on a Claude chat that sat failed on it: "this should not have
/// happened. this should have just started compacting").
pub fn is_context_overflow(message: &str) -> bool {
    contains_ascii_ci(message, "prompt is too long")
        || (contains_ascii_ci(message, "exceed context limit")
            && contains_ascii_ci(message, "input length"))
        || contains_ascii_ci(message, "context_length_exceeded")
        || contains_ascii_ci(message, "maximum context length")
        || contains_ascii_ci(message, "exceeds the context window")
}

/// Whether `message` is Claude Code's "API Error: 409 resume id in use": a subagent (or chat) was
/// resumed while another resume of the same id still ran, e.g. a background task's end waking a
/// subagent while the lead's SendMessage resumed it (2026-12-05: 7 subagents of one chat died of
/// it, some twice). The other resume ends in moments, so the same resume works then: waited out
/// like a dropped connection, never final (handbook `resume-id-in-use`).
pub fn is_resume_id_in_use(message: &str) -> bool {
    message.contains("409") && contains_ascii_ci(message, "resume id in use")
}

/// Whether `message` is the agent refusing a prompt because a turn of its own still runs: the
/// Codex app-server's "a turn is already running in this session". Codex keeps a turn open while
/// it retries "Selected model is at capacity" inside it, and a prompt sent meanwhile (an inbox
/// notice, a background task's end) is refused this way. Recorded as final, it left the chat
/// failed with nobody to wake it (2026-12-13). The running turn ends by itself, so the same
/// prompt works then: waited out like a 409 resume id in use, never final.
pub fn is_turn_already_running(message: &str) -> bool {
    contains_ascii_ci(message, "a turn is already running in this session")
}

/// Why an agent's error is worth trying again in a moment, if it is: `capacity`
/// ([`is_capacity_error`]) or `transport` ([`is_transport_error`]). A usage limit, a sign-in
/// failure (`recovery::auth_kind`: not one that says the provider was unreachable), a bad
/// request, a refused permission ([`is_refused_request`]) and anything else are not: None.
pub fn transient_cause(error: &str) -> Option<&'static str> {
    if is_route_account_signed_out(error) {
        return Some("transport");
    }
    if (is_limit_error(error) && !is_gateway_error(error))
        || crate::recovery::auth_kind(error).is_some()
        || is_refused_request(error)
    {
        return None;
    }
    if is_resume_id_in_use(error) || is_turn_already_running(error) {
        Some("transport")
    } else if is_capacity_error(error) {
        Some("capacity")
    } else if says_connection_dropped(error) || is_transient_not_found(error) {
        Some("transport")
    } else {
        None
    }
}

/// Whether `error` says the disk was full: `ENOSPC`, "No space left on device (os error 28)".
pub fn is_disk_full(error: &str) -> bool {
    contains_ascii_ci(error, "no space left on device")
        || contains_ascii_ci(error, "os error 28")
        || contains_ascii_ci(error, "enospc")
}

/// Whether `error` says only that the agent's process went away mid-request: ACP's "agent
/// process closed", or the Codex bridge's words for its app-server's exit
/// (`codex_app_server::says_server_exited`). On 2026-12-06 a stray SIGTERM ended the app-server
/// of about 200 working Codex chats on one Mac; each turn failed "codex app-server stopped: it
/// exited", which was read as no cause at all, so none was continued and each chat sat
/// disconnected until someone sent it a prompt, where any other harness's turn goes on.
pub(crate) fn says_process_closed(error: &str) -> bool {
    error.starts_with("agent process closed") || crate::codex_app_server::says_server_exited(error)
}

/// A process exit needs its stderr-enriched explanation; transport errors keep their raw cause.
pub(crate) fn continuation_error<'a>(raw: Option<&'a str>, shown: &'a str) -> &'a str {
    match raw {
        Some(raw) if !says_process_closed(raw) => raw,
        _ => shown,
    }
}

/// Why a failed turn is continued by itself, if it is: `capacity` or `transport`
/// ([`transient_cause`]), `agent_exited` (its agent process died mid-turn: "agent process
/// closed"), or `context` (the chat outgrew its model's window, [`is_context_overflow`]: it is
/// compacted first, and only where its harness can compact, `auto_resume/compact_first.rs`).
/// `raw` is the
/// agent's own error, `shown` the turn's error as recorded (with the dead process's last stderr
/// line, or the sign-in explanation). An account's usage or rate limit (HTTP 429,
/// [`is_usage_limit_error`]) is `rate_limit`: the chat holds until its reset. A sign-in failure (including an expired credential unless the
/// provider was unreachable) is never continued. Nor is a
/// refused request ([`is_refused_request`]) in either: an agent that died of one would be
/// refused the same way again.
pub fn resume_cause(raw: &str, shown: &str) -> Option<&'static str> {
    // A joined machine's route refused its credential (`route_refused`): waited out as a refused
    // connection is (`auto_resume::waits_it_out`), before the sign-in check below.
    if is_route_refused(raw) || is_route_refused(shown) {
        return Some("transport");
    }
    // The model route's own upstream account needs a fresh sign-in (`route_account_signed_out`):
    // not capacity, and not this chat's sign-in either. Waited out with capped waits until the
    // route's operator signs that account in or the route picks another.
    if is_route_account_signed_out(raw) || is_route_account_signed_out(shown) {
        return Some("transport");
    }
    if (is_limit_error(raw) && !is_usage_limit_error(raw) && !is_gateway_error(raw))
        || (is_limit_error(shown) && !is_usage_limit_error(shown) && !is_gateway_error(shown))
        || crate::recovery::auth_kind(raw).is_some()
        || crate::recovery::auth_kind(shown).is_some()
    {
        return None;
    }
    // A full disk clears by itself (a build's output reclaimed, a cache pruned): the chat waits
    // for free space, then goes on (`hub/auto_resume/disk_wait.rs`).
    if is_disk_full(raw) || is_disk_full(shown) {
        return Some("disk");
    }
    // Before the refused requests: a prompt past the window is a 400 that compacting answers.
    if is_context_overflow(raw) || is_context_overflow(shown) {
        return Some("context");
    }
    if is_refused_request(raw) || is_refused_request(shown) {
        return None;
    }
    // Limits are the account's: not sign-in failures, and not the provider's capacity. The chat
    // holds every turn until the reset, then goes on in this same conversation
    // (`hub/rate_hold.rs`); it does not switch accounts.
    if is_usage_limit_error(raw) || is_usage_limit_error(shown) {
        return Some("rate_limit");
    }
    if says_process_closed(raw) {
        return transient_cause(shown).or(Some("agent_exited"));
    }
    transient_cause(raw).or_else(|| transient_cause(shown))
}

/// Whether `message` is a model route's 5xx saying the upstream account it picked cannot sign in
/// (the detector `route_account_signed_out`): "503 Service Unavailable: refresh selected
/// account: token refresh previously failed (401): refresh_token_expired: ... reauth required".
/// Leo, 2026-11-30: "you are \"waiting for capacity\" FOR NOTHING". scw-1 2026-12-01
/// 00:05Z: all 8 chats shown "paused: capacity" were this 503, its failure recorded 2 to 6 weeks
/// earlier, and none was a model overload. Waiting does not make capacity appear here; only the
/// route's operator signing that account in (or the route skipping it) does, so the chat says so.
pub fn is_route_account_signed_out(message: &str) -> bool {
    is_gateway_error(message)
        && (contains_ascii_ci(message, "reauth required")
            || contains_ascii_ci(message, "token refresh previously failed"))
}

/// What a joined machine's turn says when the hub refused this machine's credential
/// ([`route_refused_text`]).
pub const ROUTE_REFUSED_MARK: &str = "the team's model route refused this machine's credential";

/// Whether `message` is [`route_refused_text`]'s: the detector `route_refused`. The turn is
/// continued with capped waits until the route answers (`auto_resume::waits_it_out`).
pub fn is_route_refused(message: &str) -> bool {
    message.contains(ROUTE_REFUSED_MARK)
}

/// A joined machine's refused sign-in in the route's words: the agent's own words name a
/// sign-in failure (`claude_auth::is_sign_in_failure`) the person cannot fix, and a new key
/// would not; acpmux continues the turn when the route answers again. Lane VMs
/// 2026-11-29 02:08Z: four lanes stranded `auth.signed_out` on two 401s while 25 kept working.
/// No status code in it: a 401 reads as an account's limit (`is_limit_error`).
pub fn route_refused_text() -> String {
    format!(
        "{ROUTE_REFUSED_MARK}. The machine credential was re-read on every try; acpmux \
         continues the turn when the route answers again."
    )
}

/// Why a failed turn failed, as one stable code beside `chat.turn_failed` (ask-0d22d5d8ea).
/// Leo, 2026-12-01: "thsi is the handoff state we need". A moved Cloud chat's first reply was
/// often `chat.turn_failed`, and a reader had to parse the text to learn whether the machine
/// was signed out, the sandbox refused it, or no gateway was online. Codes: `cloud.not_signed_in`, `cloud.sandbox_refused`,
/// `gateway.offline`, `route.refused`, `route.account_signed_out`, `context`, `disk`,
/// `rate_limit`, `capacity`, `transport`, `agent_exited`, `auth`, `refused_request`, else
/// `unknown`.
pub fn failure_cause(error: &str) -> &'static str {
    if is_route_refused(error) {
        return "route.refused";
    }
    if is_route_account_signed_out(error) {
        return "route.account_signed_out";
    }
    if contains_ascii_ci(error, "not signed in here") {
        return "cloud.not_signed_in";
    }
    if contains_ascii_ci(error, "sandbox canary") {
        return "cloud.sandbox_refused";
    }
    if contains_ascii_ci(error, "no cmux inference gateway") {
        return "gateway.offline";
    }
    if is_context_overflow(error) {
        return "context";
    }
    if is_disk_full(error) {
        return "disk";
    }
    if is_usage_limit_error(error) {
        return "rate_limit";
    }
    if is_capacity_error(error) {
        return "capacity";
    }
    if is_limit_error(error) || crate::recovery::auth_kind(error).is_some() {
        return "auth";
    }
    if is_refused_request(error) {
        return "refused_request";
    }
    if says_process_closed(error) {
        return "agent_exited";
    }
    if says_connection_dropped(error) || is_transient_not_found(error) {
        return "transport";
    }
    "unknown"
}

/// Whether an ACP `session/prompt` error says the live child process does not hold the
/// requested agent session (`-32002 Session not found: ...`, `-32002 no session ...`, etc.).
/// Detaching that stale child and recovering once via resume/rehydrate unblocks the chat
/// instead of letting every later prompt fail instantly against the same child.
pub fn is_missing_agent_session(error: &crate::rpc::RpcError) -> bool {
    if error.code != -32002 {
        return false;
    }
    let message = error.message.trim();
    contains_ascii_ci(message, "session not found")
        || starts_with_ascii_ci(message, "no session ")
        || contains_ascii_ci(message, "unknown session")
        || contains_ascii_ci(message, "session does not exist")
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "turn_errors_tests.rs"]
mod tests;
