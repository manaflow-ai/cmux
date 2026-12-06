//! Part of `Hub`; see `hub/mod.rs`. A turn whose model request failed and
//! that its harness tries again: Claude Code's `system/api_retry` lines
//! (`attempt` of `max_retries`, `error`, `error_status`, `retry_delay_ms`),
//! and Codex's stream errors with `willRetry` (`stream.rs`). Clients drew the
//! turn as "Thinking" for every retry (Leo, 2026-11-03, on "Thinking 7m 49s"
//! from a chat whose model gateway was down: "i feel like this mac session
//! just keeps "thinking""). Each retry logs `turn_retrying` {turnId, attempt,
//! maxRetries?, error?, errorStatus?, retryDelayMs?, source}, so a client can
//! say the model cannot be reached instead. The model's next sign logs
//! `turn_heard` (`silent_turn.rs`), which ends it; a retry that runs out ends
//! the turn failed, as before.
//!
//! A retry of a request the model API refused for its sign-in (Claude's 401,
//! `authentication_failed`) does not wait that long. Claude Code retries it on
//! its whole backoff, about 160 s over 10 retries, and only then fails the turn
//! with the 401 the person needs to see (cloud-chaos staging run 42292894478:
//! seven retries, then the relay gave up, and no sign-in error ever showed).
//! Its first retry lets an OAuth refresh or a token that is a moment late
//! (cmux#28111) go through. At the second, acpmux ends the turn as the stalled
//! end does (`stalled_turn.rs`): the agent gets the cancel, the turn ends
//! failed with the 401 (`sign_in_refused_error`), and `finish_turn` gives it
//! the sign-in's kind and recovery text (`claude_auth.rs`, `recovery.rs`).
//!
//! A Claude chat whose model route never answers gets the same early end. Claude Code retries a
//! request that got no answer up to 14 times, about 290 s of backoff, and the chat sat silent
//! for 300 s before it said anything (Cloud start runs 46185996168 and 46208856682, the second
//! with its gateway reported online and 13 retries of `"error": "unknown"`; Leo: "WE CANNOT
//! Afford to be unreliable when starting work"). When the agent's model has not said a
//! word since it started and Claude retries a request for the
//! [`ROUTE_UNANSWERED_END_ATTEMPT`]th time (about 8 s of its backoff after five tries, so four
//! retries still ride out a transient blip), acpmux ends the turn failed with
//! "The model route isn't answering" and the route it tried (`route_unanswered_error`): the
//! base URL host it was launched with, or the host Claude's error named. A busy provider (429,
//! 529) or a refused sign-in is not a dead route and keeps its own handling.
//!
//! A refused sign-in's early end is not on a joined machine's route (the team's model plane through the hub,
//! `joined_model_plane.rs`): there the agent holds no sign-in of its own, only the machine
//! credential's placeholder the egress proxy fills, re-read on every request. A 401 there is the
//! route's (a credential read that failed for a moment, the hub's own check), and Claude Code's
//! whole backoff runs: each retry goes out with the credential read again. A turn that still
//! fails is the route's refusal (`turn_errors::route_refused_text`, kind `route.refused`), which
//! auto-resume waits out and continues (the `route_refused` detector), never `auth.signed_out`
//! (lane VMs 2026-11-29 02:08Z: four lanes stranded on two 401s while 25 kept working).
//! A route there that does not answer at all (no status, a timeout, a 5xx) still gets the
//! route-unanswered end: its retries carry no fresh credential that could make it answer.
//!
//! A Claude request the model refuses as busy (429 rate limit, 529 overloaded) gets an early end
//! too. Claude Code retries it up to 14 times, each wait about a minute when the route names a
//! long `retry-after` (the SR2 gateway's "no non-exhausted claude accounts available; next account
//! frees up in 24m"), so the chat read "Waiting for capacity" for about 15 minutes and only then
//! showed why; auto-resume then started the same 15 minutes again, and a chief looked hung
//! forever (2026-12-01: every Claude account of the pool spent, chats silent for hours). At the
//! [`MODEL_BUSY_END_ATTEMPT`]th retry acpmux ends the turn failed with what refused it
//! (`model_busy_error`), so the chat says the model is rate limited or overloaded, and the
//! turn's continuation waits for the reset (`rate_hold.rs`) or for capacity (`auto_resume.rs`)
//! with its own notice and countdown, instead of Claude's silent backoff.

use super::*;
use cmux_json::JsonSet as _;

/// The fields of Claude Code's raw `system/api_retry` line a client shows.
pub(super) fn claude_retry(line: &Value) -> Value {
    let mut out = serde_json::Map::new();
    out.insert("source".into(), json!("claude"));
    if let Some(n) =
        line.get("attempt").or_else(|| line.get("retryAttempt")).and_then(Value::as_u64)
    {
        out.insert("attempt".into(), json!(n));
    }
    if let Some(n) =
        line.get("max_retries").or_else(|| line.get("maxRetries")).and_then(Value::as_u64)
    {
        out.insert("maxRetries".into(), json!(n));
    }
    if let Some(n) =
        line.get("retry_delay_ms").or_else(|| line.get("retryInMs")).and_then(Value::as_u64)
    {
        out.insert("retryDelayMs".into(), json!(n));
    }
    if let Some(n) = line.get("error_status").and_then(Value::as_u64) {
        out.insert("errorStatus".into(), json!(n));
    }
    if let Some(e) =
        line.get("error").and_then(Value::as_str).filter(|e| !e.is_empty() && *e != "unknown")
    {
        out.insert("error".into(), json!(e));
    }
    add_outage(&mut out, &super::outage::strings_of(line));
    Value::Object(out)
}

/// What the retry's words say is wrong (`outage.rs`): `cause` and, when named, `host`.
fn add_outage(out: &mut serde_json::Map<String, Value>, text: &str) {
    if let Some(o) = super::outage::classify(text) {
        out.insert("cause".into(), json!(o.cause));
        if let Some(host) = o.host {
            out.insert("host".into(), json!(host));
        }
    }
}

/// The fields of a Codex stream error that will be retried: its message
/// ("Reconnecting... 2/5"), whose trailing count is the attempt, and the HTTP
/// status its `codexErrorInfo` names.
pub(super) fn codex_retry(err: &Value) -> Value {
    let mut out = serde_json::Map::new();
    out.insert("source".into(), json!("codex"));
    let message = err.get("message").and_then(Value::as_str).unwrap_or("");
    if let Some((attempt, max)) = attempt_of(message) {
        out.insert("attempt".into(), json!(attempt));
        out.insert("maxRetries".into(), json!(max));
    } else if let Some(n) = message
        .strip_prefix("Reconnecting")
        .and_then(|rest| rest.split_whitespace().last())
        .and_then(|n| n.parse::<u64>().ok())
    {
        // Older Codex counts with no bound: "Reconnecting... 1".
        out.insert("attempt".into(), json!(n));
    }
    if let Some(status) = http_status(err.get("codexErrorInfo").unwrap_or(&Value::Null)) {
        out.insert("errorStatus".into(), json!(status));
    }
    let detail = err
        .get("additionalDetails")
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty())
        .or_else(|| Some(message).filter(|m| !m.is_empty() && !m.starts_with("Reconnecting")));
    if let Some(d) = detail {
        out.insert("error".into(), json!(d));
    } else if err.pointer("/codexErrorInfo/serverOverloaded").is_some() {
        out.insert("error".into(), json!("Selected model is at capacity"));
    }
    add_outage(&mut out, &super::outage::strings_of(err));
    Value::Object(out)
}

/// The last `N/M` in `text` ("Reconnecting... 2/5"), with `0 < N <= M`.
fn attempt_of(text: &str) -> Option<(u64, u64)> {
    text.split(|c: char| c.is_whitespace() || c == '(' || c == ')' || c == '…').rev().find_map(
        |word| {
            let (a, b) = word.trim_end_matches(['.', ',', ';', ':']).split_once('/')?;
            let (a, b) = (a.parse::<u64>().ok()?, b.parse::<u64>().ok()?);
            (a > 0 && a <= b).then_some((a, b))
        },
    )
}

/// An HTTP status anywhere in Codex's `codexErrorInfo` (`{"responseStreamDisconnected":
/// {"httpStatusCode": 502}}`).
fn http_status(info: &Value) -> Option<u64> {
    match info {
        Value::Object(map) => map
            .iter()
            .find_map(|(k, v)| if k == "httpStatusCode" { v.as_u64() } else { http_status(v) }),
        _ => None,
    }
}

/// How long a model the harness cannot reach retries before the chat says so (`showAfterMs` on
/// `turn_retrying`): the shared connection bound (schemas/notice-timing `connectionQuietMs`), so a
/// retry that goes through within a few seconds draws nothing at all (Leo, 2026-11-26, flagged the
/// line "Can't reach ... · retrying (1 of 14) · retrying now · 502 ser..." as very bad).
pub(super) const UNAVAILABLE_QUIET_MS: u64 = 10_000;

/// What the chat's live line says of a retry (`line` on `turn_retrying`): `busy`, a rate limit or a
/// full model (429, 529, "overloaded"), which is a wait and says so at once; `unavailable`, every
/// other failure, which says "Model API unavailable, retrying…" once it has lasted
/// [`UNAVAILABLE_QUIET_MS`]. A failure of the connection itself (`cause`, `outage.rs`) is never busy.
/// Rust decides; the webview only words it (`conversation/thinkingModel.ts`).
pub(super) fn retry_line(retry: &Value) -> &'static str {
    if retry.get("cause").is_some() {
        return "unavailable";
    }
    let words = retry["error"].as_str().unwrap_or("").replace(['_', '-'], " ").to_lowercase();
    let busy = matches!(retry["errorStatus"].as_u64(), Some(429 | 529))
        || ["rate limit", "ratelimit", "overloaded", "too many requests", "capacity"]
            .iter()
            .any(|w| words.contains(w));
    if busy { "busy" } else { "unavailable" }
}

/// The retry at which a model request refused for its sign-in ends the turn (module docs).
const SIGN_IN_REFUSED_END_ATTEMPT: u64 = 2;

/// Whether `retry` ([`claude_retry`]'s fields) is Claude Code retrying a request the model API
/// refused for its sign-in: a 401, or Claude's `authentication_failed`.
fn sign_in_refused(retry: &Value) -> bool {
    retry["source"] == "claude"
        && (retry["errorStatus"] == 401 || retry["error"] == "authentication_failed")
}

/// The retry at which a Claude request to a model route that never answered ends the turn
/// (module docs): Claude Code's backoff before it is about 0.5 + 1 + 2 + 4 s, so four retries
/// ride out a transient blip and the person hears in seconds, not 300.
const ROUTE_UNANSWERED_END_ATTEMPT: u64 = 5;

/// Whether `retry` ([`claude_retry`]'s fields) is Claude Code retrying a request its route did not
/// answer: no status, a timeout or a server-side failure. A busy provider (429, 529) answered,
/// and a refused sign-in ([`sign_in_refused`]) has its own end.
fn route_unanswered(retry: &Value) -> bool {
    retry["source"] == "claude"
        && !sign_in_refused(retry)
        && match retry["errorStatus"].as_u64() {
            None => true,
            Some(status) => status == 408 || (status >= 500 && status != 529),
        }
}

/// The retry at which a Claude request the model refuses as busy ends the turn (module docs):
/// two of Claude Code's waits ride out a moment's rate limit; the third retry is a limit that
/// lasts, and the person hears it then instead of after all 14.
const MODEL_BUSY_END_ATTEMPT: u64 = 3;

/// Whether `retry` ([`claude_retry`]'s fields) is Claude Code retrying a request the model API
/// answered as busy: a rate limit or a full model ([`retry_line`]'s `busy`), never a connection
/// that failed or a refused sign-in.
fn model_busy(retry: &Value) -> bool {
    retry["source"] == "claude" && !sign_in_refused(retry) && retry_line(retry) == "busy"
}

/// The route `session`'s agent sends its model requests to, by host only (never a key or a path):
/// the host Claude's error named, else the `ANTHROPIC_BASE_URL` it was launched with (its env, or
/// the team plane's `--settings`, `claude_cloud_auth::apply_team`), else the team plane or the
/// model API by name.
fn route_of(session: &Session, retry: &Value) -> String {
    if let Some(host) = retry["host"].as_str().filter(|h| !h.is_empty()) {
        return host.to_owned();
    }
    let env = session.launch_env.lock().unwrap_or_else(|e| e.into_inner()).clone();
    if let Some(host) =
        env.as_ref().and_then(|env| env.get("ANTHROPIC_BASE_URL")).and_then(|u| url_host(u))
    {
        return host;
    }
    let argv = session.read_meta(|m| m.spawn_argv.clone()).unwrap_or_default();
    if let Some(host) = settings_base_url(&argv).and_then(|u| url_host(&u)) {
        return host;
    }
    if env.is_some_and(|env| env.contains_key(crate::claude_cloud_auth::TEAM_MARKER)) {
        "the team's model gateway".to_owned()
    } else {
        "the model API".to_owned()
    }
}

/// The `env.ANTHROPIC_BASE_URL` of the last inline `--settings` JSON in `argv`.
fn settings_base_url(argv: &[String]) -> Option<String> {
    argv.windows(2).rev().find_map(|pair| {
        let [flag, value] = pair else { return None };
        let json = value.trim_start();
        if flag != "--settings" || !json.starts_with('{') {
            return None;
        }
        let settings: Value = serde_json::from_str(json).ok()?;
        settings
            .pointer("/env/ANTHROPIC_BASE_URL")
            .and_then(Value::as_str)
            .filter(|u| !u.is_empty())
            .map(str::to_owned)
    })
}

/// The host (and port) of `url`, without its scheme, sign-in, path or query.
fn url_host(url: &str) -> Option<String> {
    let rest = url.split_once("://").map_or(url, |(_, rest)| rest);
    let authority = rest.split(['/', '?', '#']).next()?;
    let host = authority.rsplit_once('@').map_or(authority, |(_, host)| host);
    (!host.is_empty()).then(|| host.to_owned())
}

impl Hub {
    /// Claude Code retries a model request the API refused for its sign-in (module docs): at the
    /// [`SIGN_IN_REFUSED_END_ATTEMPT`]th retry, `session`'s turn ends failed with that refusal.
    pub(super) fn end_sign_in_refused(&self, session: &Arc<Session>, retry: &Value) {
        let attempt = retry["attempt"].as_u64().unwrap_or(0);
        if !sign_in_refused(retry) || attempt < SIGN_IN_REFUSED_END_ATTEMPT {
            return;
        }
        // The route's refusal, not the person's: the agent's retries run (module docs).
        if crate::claude_auth::joined_route(&session.id) {
            tracing::warn!(session = %session.id, attempt, "route_refused: the hub refused this machine's credential; the agent retries with it read again");
            return;
        }
        let answer = json!({"stopReason": "cancelled", "_meta": {"acpmux": {"signInRefused": {
            "attempt": attempt, "errorStatus": retry.get("errorStatus"), "error": retry.get("error")}}}});
        self.force_retry_end(session, answer, "the model API refused the agent's sign-in");
    }

    /// Claude Code retries a model request of an agent whose model never answered (module docs):
    /// at the [`ROUTE_UNANSWERED_END_ATTEMPT`]th retry, `session`'s turn ends failed, naming the
    /// route that did not answer.
    pub(super) fn end_route_unanswered(&self, session: &Arc<Session>, retry: &Value) {
        let attempt = retry["attempt"].as_u64().unwrap_or(0);
        if !route_unanswered(retry) || attempt < ROUTE_UNANSWERED_END_ATTEMPT {
            return;
        }
        // Only an agent whose model has said nothing yet: one that answered before rides out a
        // later outage on its own retries, as it did. An agent adopted across a daemon restart
        // counts as one that answered: the new daemon's counters start at 0 while its turn's
        // retries are the restart's gap (a lane VM, 2026-11-29: 11 turns ended this way 1-7 s
        // after the two restarts whose stop took 92 s, none after any other).
        if session.last_model_at.load(Ordering::SeqCst) != 0
            || session.floor.adopted_host.load(Ordering::SeqCst)
            || session.heard.load(Ordering::SeqCst) != session.prompt_heard.load(Ordering::SeqCst)
        {
            return;
        }
        let route = route_of(session, retry);
        let answer = json!({"stopReason": "cancelled", "_meta": {"acpmux": {"routeUnanswered": {
            "attempt": attempt, "maxRetries": retry.get("maxRetries"),
            "errorStatus": retry.get("errorStatus"), "error": retry.get("error"),
            "cause": retry.get("cause"), "route": route}}}});
        self.force_retry_end(session, answer, "the agent's model route isn't answering");
    }

    /// Claude Code retries a model request the model API refused as busy (module docs): at the
    /// [`MODEL_BUSY_END_ATTEMPT`]th retry, `session`'s turn ends failed with that refusal.
    pub(super) fn end_model_busy(&self, session: &Arc<Session>, retry: &Value) {
        let attempt = retry["attempt"].as_u64().unwrap_or(0);
        if !model_busy(retry) || attempt < MODEL_BUSY_END_ATTEMPT {
            return;
        }
        let answer = json!({"stopReason": "cancelled", "_meta": {"acpmux": {"modelBusy": {
            "attempt": attempt, "maxRetries": retry.get("maxRetries"),
            "errorStatus": retry.get("errorStatus"), "error": retry.get("error")}}}});
        self.force_retry_end(session, answer, "the model API keeps refusing the request as busy");
    }

    /// Ends `session`'s running turn with `answer` as the stalled end does (module docs), once
    /// per turn: the agent gets the cancel, then the turn ends with that forced answer.
    fn force_retry_end(&self, session: &Arc<Session>, answer: Value, why: &'static str) {
        // Read first, after the tap counted this retry's line (`heard_now`) and before the turn
        // and its marker: a new agent for the turn (a failover keeps its id), or the model
        // answering, at any point after it moves it, and the end is not carried out
        // (`stalled_gen`, as the stalled end).
        let generation = session.stalled_gen.load(Ordering::SeqCst);
        let Some(turn) = session.turn() else { return };
        // A turn a Stop ends needs no end of its own.
        if super::cancel::is_stopping(session, &turn.turn_id) {
            return;
        }
        // Once per turn: its later retries schedule no second cancel and no second end.
        {
            let mut scheduled =
                session.sign_in_refused_turn.lock().unwrap_or_else(|e| e.into_inner());
            if scheduled.as_deref() == Some(turn.turn_id.as_str()) {
                return;
            }
            *scheduled = Some(turn.turn_id.clone());
        }
        tracing::warn!(session = %session.id, turn = %turn.turn_id, why, "ending the turn instead of waiting out the agent's retries");
        let session = session.clone();
        let turn_id = turn.turn_id;
        // Off the tap, as the stalled end: the agent of this very turn gets the cancel (bounded),
        // then the turn ends whether it answered or not.
        tokio::spawn(async move {
            let ours = |s: &Session| {
                s.stalled_gen.load(Ordering::SeqCst) == generation
                    && s.turn().is_some_and(|t| t.turn_id == turn_id)
            };
            let _ = tokio::time::timeout(super::stalled_turn::CANCEL_SEND, async {
                let child = session.child.lock().await.clone();
                if ours(&session)
                    && let (Some(child), Some(sid)) =
                        (child, session.read_meta(|m| m.agent_session_id.clone()))
                {
                    let _ = child.notify(method::SESSION_CANCEL, json!({"sessionId": sid})).await;
                }
            })
            .await;
            if ours(&session) {
                session.steer_end.send_replace(Some((turn_id, answer)));
                return;
            }
            // Not carried out (a failover keeps the turn's id): the turn's next agent gets its own
            // end, should its retries call for one too.
            let mut scheduled =
                session.sign_in_refused_turn.lock().unwrap_or_else(|e| e.into_inner());
            if scheduled.as_deref() == Some(turn_id.as_str()) {
                *scheduled = None;
            }
        });
    }

    /// The error a turn ended for a refused sign-in fails with (`finish_turn`), from its forced
    /// answer: Claude's own 401 words, which `claude_auth` explains and `recovery` types.
    pub(super) fn sign_in_refused_error(answer: &Value) -> Option<RpcError> {
        let refused = answer.pointer("/_meta/acpmux/signInRefused")?;
        let attempt = refused["attempt"].as_u64().unwrap_or(0);
        let status = refused["errorStatus"].as_u64().unwrap_or(401);
        let text = format!(
            "Failed to authenticate. API Error: {status} authentication_error (the model API \
             refused the agent's sign-in {attempt} times; acpmux ended the turn instead of waiting \
             out the agent's retries)"
        );
        Some(
            RpcError::new(-32000, text)
                .with_data(json!({"detail": "sign_in_refused", "attempt": attempt})),
        )
    }

    /// The error a turn ended for an unanswering model route fails with (`finish_turn`), from its
    /// forced answer: the named reason and the route. Its words say no connection phrase
    /// (`turn_errors::transient_cause`), so the daemon does not resend it into the same silence;
    /// the person's Retry does.
    pub(super) fn route_unanswered_error(answer: &Value) -> Option<RpcError> {
        let ended = answer.pointer("/_meta/acpmux/routeUnanswered")?;
        let attempt = ended["attempt"].as_u64().unwrap_or(0);
        let route = ended["route"].as_str().unwrap_or("the model API");
        let why = match ended["cause"].as_str() {
            Some("dns") => "its host does not resolve; ",
            Some("refused") => "its host turns the agent away; ",
            Some("timeout") => "its requests time out; ",
            Some("unreachable") => "its host cannot be reached; ",
            _ => "",
        };
        let text = format!(
            "The model route isn't answering ({route}): {why}the agent tried {attempt} times and \
             its model has not answered since the chat started, so acpmux ended the turn instead \
             of waiting out the agent's retries. Retry when the route is back."
        );
        let mut data = json!({"detail": "route_unanswered", "attempt": attempt, "route": route});
        for key in ["errorStatus", "error", "cause"] {
            if let Some(v) = ended.get(key).filter(|v| !v.is_null()) {
                data.set(key, v.clone());
            }
        }
        Some(RpcError::new(-32000, text).with_data(data))
    }

    /// The error a turn ended for a busy model fails with (`finish_turn`), from its forced answer.
    /// A 429 says "rate limit" and its status, so the continuation holds until the reset
    /// (`turn_errors::is_usage_limit_error`, `rate_hold.rs`); a 529 says "overloaded", a capacity
    /// wait (`turn_errors::is_capacity_error`). Either way the chat goes on by itself.
    pub(super) fn model_busy_error(answer: &Value) -> Option<RpcError> {
        let busy = answer.pointer("/_meta/acpmux/modelBusy")?;
        let attempt = busy["attempt"].as_u64().unwrap_or(0);
        let status = busy["errorStatus"].as_u64();
        let overloaded = status == Some(529)
            || busy["error"].as_str().is_some_and(|e| e.to_lowercase().contains("overload"));
        let text = if overloaded {
            format!(
                "API Error: {} overloaded: the model is overloaded and refused the request {attempt} \
                 times, so acpmux ended the turn instead of waiting out Claude Code's retries. The \
                 chat continues by itself when the model has capacity again.",
                status.unwrap_or(529)
            )
        } else {
            format!(
                "API Error: {} rate limit: the model's route refused the request {attempt} times \
                 (its usage limit is used up, or every account behind it is), so acpmux ended the \
                 turn instead of waiting out Claude Code's retries. The chat continues by itself \
                 when the limit resets.",
                status.unwrap_or(429)
            )
        };
        let mut data = json!({"detail": "model_busy", "attempt": attempt});
        for key in ["errorStatus", "error", "maxRetries"] {
            if let Some(v) = busy.get(key).filter(|v| !v.is_null()) {
                data.set(key, v.clone());
            }
        }
        Some(RpcError::new(-32000, text).with_data(data))
    }

    /// `session`'s harness retries its turn's model request (module docs): logs `turn_retrying`
    /// and marks the turn silent, so its model's next sign logs `turn_heard`.
    pub(super) fn turn_retrying(&self, session: &Session, mut retry: Value) {
        // Counted on a traced prompt's first_token span (`send_trace.rs`), turn or not.
        crate::send_trace::retried(&session.id, &retry);
        let Some(turn) = session.turn() else { return };
        // Held while it logs, as `watch_silent_turn` does, so a sign the tap counts meanwhile
        // finds the retry to end.
        let mut silent = session.silent_turn.lock().unwrap_or_else(|e| e.into_inner());
        retry.set("turnId", json!(turn.turn_id));
        // The deadline of the next try, for the chat's live countdown (`outage.rs`).
        if let Some(at) = super::outage::retry_at(
            crate::store::now_ms(),
            retry.get("retryDelayMs").and_then(Value::as_u64),
        ) {
            retry.set("retryAt", json!(at));
        }
        // What the live line says and when (`retry_line`): one calm line, never per-retry words.
        let line = retry_line(&retry);
        retry.set("line", json!(line));
        retry.set("showAfterMs", json!(if line == "busy" { 0 } else { UNAVAILABLE_QUIET_MS }));
        // A retry the model API answered (a status: 429 capacity, 529 overloaded, a 5xx) is the
        // agent at work waiting out a refusal, not a model gone quiet: the stalled count
        // (`stalled_turn.rs`) starts again, and the turn is not due before the next try.
        // cherry-chi-1, 2026-11-30/12-01: 30-55 turns an hour ended "no sign of work for 14m"
        // seconds after Claude logged its 429 retries; each sat `stranded: error` until
        // `acpmux retry`. A retry with no status (a route that never answered) moves nothing:
        // `end_route_unanswered` bounds that one.
        let answered = retry.get("errorStatus").and_then(Value::as_u64).is_some();
        let delay_ms = retry.get("retryDelayMs").and_then(Value::as_u64).unwrap_or(0);
        self.append(session, "mux", "turn_retrying", retry);
        *silent = Some(turn.turn_id);
        drop(silent);
        if answered {
            // Alive and on its model request (`stalled_turn.rs` `harness_beat`): the count starts
            // again, and the turn waits on an open request, not a harness that never began.
            self.harness_beat(session);
            let next_try = self.clock_now().saturating_add(delay_ms.saturating_mul(1_000_000));
            session.stalled_recheck.fetch_max(next_try, Ordering::Relaxed);
            self.idle_wake.notify_one();
        }
    }
}

/// Whether `message`, a turn's failure of `session_id`, is a joined machine's route refusing its
/// credential: a sign-in failure in the agent's words from an agent whose only sign-in is the
/// machine credential's placeholder (`claude_auth::joined_route`), and not an outage.
pub(super) fn route_refusal(session_id: &str, message: &str) -> bool {
    crate::claude_auth::joined_route(session_id)
        && crate::claude_auth::is_sign_in_failure(message)
        && !crate::turn_errors::says_unreachable(message)
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "turn_retry_tests.rs"]
mod tests;
