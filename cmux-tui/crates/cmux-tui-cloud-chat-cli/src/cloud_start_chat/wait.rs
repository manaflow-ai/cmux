use super::*;

/// `cloud chat send` / `cloud_chat_send`: the next prompt of a running chat, without waiting ([`send_to`]).
/// Answers `after`, the newest turn before this one, for [`status`] to tell this prompt's turn from an older one.
pub fn send(runner: &mut dyn Runner, machine_id: &str, session: &str, prompt: &str) -> Outcome {
    let request = Request {
        prompt: Some(prompt.to_owned()),
        agent: String::new(),
        model: None,
        effort: None,
        mode: None,
        cwd: None,
        from_folder: None,
        environment: None,
        provider: None,
        size: None,
        snapshot: None,
        team: None,
        account: None,
        connection: None,
        machine: Machine::Target(machine_id.to_owned()),
        wait: false,
        timeout: DEFAULT_TIMEOUT,
        make_room: false,
        topic: None,
        bounded: false,
        until: None,
        allow_large: false,
        timings: false,
        no_focus: false,
        repo: None,
        chat_name: None,
    };
    send_to(runner, &request, machine_id, session)
}

/// The longest one [`status`] waits on the machine (`acp wait` inside one `cloud exec`).
pub const MAX_STATUS_WAIT_SECONDS: u64 = WAIT_SLICE_SECONDS;

/// `cloud chat status|last`: the newest turn after `after` (any without it), waited on up to
/// `wait_seconds`. `state`: `starting` (none yet), `running`, `permission_waiting`, `ended` (with
/// `reply`), `failed` (with `message`).
pub fn status(
    runner: &mut dyn Runner,
    machine_id: &str,
    session: &str,
    after: Option<u64>,
    wait_seconds: u64,
) -> Outcome {
    let sid = shell_quote(session);
    let wait = match wait_seconds.min(MAX_STATUS_WAIT_SECONDS) {
        0 => String::new(),
        slice => {
            format!("\"$c\" acp wait {sid} --timeout {slice} >/dev/null 2>&1; echo \"@@wait $?\"; ")
        }
    };
    let script = format!(
        "{GUEST_PRELUDE}{wait}echo @@history; \"$c\" acp history {sid} --json -n 1 2>&1; \
         echo @@last; \"$c\" acp last {sid} --json 2>&1; echo \"@@lastexit $?\""
    );
    let mut answer = json!({
        "machine_id": machine_id,
        "target": format!("machine:{machine_id}"),
        "session_id": session,
        "follow_up": follow_ups(machine_id, session),
    });
    let polled = match exec(runner, machine_id, &script) {
        Ok(stdout) => sections(&stdout),
        Err(error) => {
            let message = at(&error, "message").as_str().unwrap_or("cloud exec failed");
            return failed(
                "chat.unreachable",
                format!("the chat's machine did not answer: {message}"),
                json!({"answer": answer, "app": error}),
                1,
            );
        }
    };
    let newest = last_turn(polled.get("history"));
    if newest.is_none() && !polled.get("history").is_some_and(|text| text.contains("\"turns\"")) {
        return failed(
            "chat.lost",
            "the chat's session on the machine does not answer",
            json!({"answer": answer, "history": polled.get("history")}),
            1,
        );
    }
    let turn = newest.filter(|turn| after.is_none_or(|after| turn.seq > after));
    let waited = polled.get("wait").map(|code| code.trim().to_owned()).unwrap_or_default();
    let state = match &turn {
        Some(turn) if turn.ended && turn.failed() => "failed",
        Some(turn) if turn.ended => "ended",
        _ if waited == "2" => "permission_waiting",
        Some(_) => "running",
        None => "starting",
    };
    answer.set("state", json!(state));
    if let Some(turn) = &turn {
        answer.set("turn", turn.value.clone());
        if state == "failed" {
            answer.set("message", json!(turn_failure_message(turn)));
        }
        if turn.ended
            && polled.get("lastexit").map(|code| code.trim()) == Some("0")
            && let Some(text) = reply(polled.get("last"))
        {
            answer.set("reply", json!(text));
        }
    }
    Outcome::Done(answer)
}

/// 4. The turn after `baseline` in `session`: its end and its reply.
pub(super) fn wait_turn(
    runner: &mut dyn Runner,
    request: &Request,
    machine_id: &str,
    session: &str,
    (baseline, tab, mut first): (u64, Option<u64>, Option<Sections>),
    mut answer: Value,
    deadline: Deadline,
) -> Outcome {
    // A fresh chat's turn (no turn before the send): pushed over the machine's link in one call when the app
    // can observe the chat's tab, else read through the Cloud API below.
    // `tab`: the chat tab's handle on the machine's daemon, known for a chat this run started.
    if baseline == 0
        && let Some(tab) = tab
    {
        match pushed_turn(runner, machine_id, tab, deadline, &mut answer) {
            Pushed::Ended(ended) => return resumed(ended.outcome(answer)),
            Pushed::Permission => return permission_waiting(answer),
            Pushed::Unavailable(first_output) => {
                answer.set("wait_route", json!("exec"));
                // The link read the reply's first output before it went away: the exec route's history keeps no
                // first-output time, so the records' is the only one (hq run 45241258907: two 60 s slices and a
                // closed link, then the exec wait, and the reply's first text was gone from the answer).
                if let Some(first) = first_output {
                    answer.set("turn_ms", json!({"first_output": first}));
                }
            }
            Pushed::TimedOut => {
                return wait_timeout(request, machine_id, session, Some(baseline), answer);
            }
        }
    }
    // The reads in a row the Cloud API did not answer: a read only reads, so it is asked again.
    let mut unanswered = 0;
    // Whether a read showed the sent turn (a turn after `baseline`): from then on the wait is for its end only.
    let mut seen = false;
    // The turn the wait is for comes after this one: `baseline`, then a turn that failed on capacity, whose
    // continuation the guest's acpmux runs by itself ([`capacity_wait`]).
    let mut baseline = baseline;
    loop {
        let polled = if let Some(polled) = first.take() {
            polled
        } else {
            // Each wait is bounded by exec's own limit and by what is left of `--timeout`, in whole seconds: with
            // less than one left (the steps before spent it), no wait past the deadline.
            let slice = deadline.bound(runner, Duration::from_secs(WAIT_SLICE_SECONDS)).as_secs();
            if slice == 0 {
                return wait_timeout(request, machine_id, session, Some(baseline), answer);
            }
            let poll =
                format!("{GUEST_PRELUDE}{}", turn_wait_script(session, slice, seen, baseline));
            match exec(runner, machine_id, &poll) {
                Ok(stdout) => sections(&stdout),
                Err(error)
                    if read_again(&error) && read_again_before(deadline, runner, unanswered) =>
                {
                    unanswered += 1;
                    answer.set("unanswered_reads", json!(unanswered));
                    let pause = deadline.bound(runner, unanswered_pause(unanswered));
                    runner.pause(pause);
                    continue;
                }
                Err(error) => return sent_failure(error, answer),
            }
        };
        unanswered = 0;
        let turn = last_turn(polled.get("history")).filter(|turn| turn.seq > baseline);
        seen |= turn.is_some();
        if let Some(turn) = turn.as_ref().filter(|turn| turn.ended) {
            answer.set("turn", turn.value.clone());
            if turn.failed() {
                // `acp last` reads the session's newest reply, not this turn's: a turn that failed
                // before it said anything (the agent's usage limit) would answer the turn before's
                // reply as its own. It answers its own error instead, as the pushed route does.
                let error = turn.value.get("error");
                let said = error.and_then(Value::as_str).or_else(|| {
                    error.and_then(|error| error.get("message")).and_then(Value::as_str)
                });
                let typed = turn.value.get("errorKind").map(|_| &turn.value).or(error);
                if let Some(wait) = capacity_wait(said.unwrap_or_default(), typed, &answer) {
                    answer.set("capacity_wait", wait);
                    (baseline, seen) = (turn.seq, false);
                    continue;
                }
                let message = turn_failure_message(turn);
                return Outcome::Failed {
                    error: json!({"code": "chat.turn_failed", "message": message,
                                  "details": answer, "retryable": false}),
                    exit: 1,
                };
            }
            let read = polled.get("lastexit").map(|code| code.trim()) == Some("0");
            let text = reply(polled.get("last")).filter(|_| read);
            let Some(text) = text else {
                return failed(
                    "chat.read_failed",
                    "the turn ended, but its reply could not be read; read it with the \
                     answer's follow_up.last",
                    json!({"answer": answer, "output": polled.get("last")}),
                    1,
                );
            };
            answer.set("reply", json!(text));
            return resumed(Outcome::Done(answer));
        }
        // `acp wait` exits 0 (ended), 2 (a permission) or 3 (its own timeout); anything else
        // (the session gone, acpmux down) with no readable turn is not work still running.
        let waited = polled.get("wait").map(|code| code.trim().to_owned()).unwrap_or_default();
        if turn.is_none()
            && !matches!(waited.as_str(), "0" | "2" | "3")
            && last_turn(polled.get("history")).is_none()
        {
            return failed(
                "chat.lost",
                format!(
                    "the chat's session on the machine does not answer (acp wait exit {waited})"
                ),
                json!({"answer": answer, "history": polled.get("history")}),
                1,
            );
        }
        if waited == "2" {
            return permission_waiting(answer);
        }
        if deadline.passed(runner) {
            return wait_timeout(request, machine_id, session, Some(baseline), answer);
        }
        // No turn after the send yet. A machine whose `acp wait --until running` blocked for it (it answered:
        // [`waited_for_start`]) is asked again at once. One whose CLI lacks it returned on `ready` before the
        // sent turn started, so the next read comes after a pause, as before.
        if turn.is_none() && !waited_for_start(&polled) {
            let pause = deadline.bound(runner, NOT_STARTED_PAUSE);
            runner.pause(pause);
        }
    }
}

/// The answer's `capacity_wait` when a failed turn's `error` is a capacity error the guest's acpmux waits out and
/// continues in the same chat (`hub/auto_resume.rs`: the prompt `<id>~resume-N`): the upstream gateway's 503 "no
/// non-exhausted ... accounts", a 529 overloaded. acpmux's own classifier says so
/// ([`acpmux::hub::transient_cause`]), unless the error's record (`typed`) carries an `errorKind`: none is
/// capacity (a usage limit, a sign-in, a dead agent). `retry_after_s`: the wait the error names, else its record's
/// `details.retryAfterMs`. None: any other failure, which ends the wait at once.
pub(super) fn capacity_wait(error: &str, typed: Option<&Value>, answer: &Value) -> Option<Value> {
    let typed_kind = typed.and_then(|typed| typed.get("errorKind")).filter(|kind| !kind.is_null());
    if typed_kind.is_some() || crate::host::acpmux_transient_cause(error) != Some("capacity") {
        return None;
    }
    let retry_ms = crate::host::acpmux_retry_after_ms(error).or_else(|| {
        typed.and_then(|typed| typed.pointer("/details/retryAfterMs")).and_then(Value::as_u64)
    });
    let failed = at(answer, "capacity_wait").get("failed_turns").and_then(Value::as_u64);
    Some(json!({
        "retry_after_s": retry_ms.map(|ms| ms.div_ceil(1000)),
        "resumed": false,
        "failed_turns": failed.unwrap_or(0) + 1,
        "error": crate::host::sanitize_remote_text(error),
    }))
}

/// A turn that ended well after a capacity wait ([`capacity_wait`]): its answer says the chat recovered by itself.
pub(super) fn resumed(outcome: Outcome) -> Outcome {
    match outcome {
        Outcome::Done(mut answer) => {
            if let Some(wait) = answer.get_mut("capacity_wait").and_then(Value::as_object_mut) {
                wait.insert("resumed".into(), json!(true));
            }
            Outcome::Done(answer)
        }
        other => other,
    }
}

/// A script's `@@name` sections ([`sections`]).
pub(super) type Sections = std::collections::HashMap<String, String>;

pub(super) fn permission_waiting(answer: Value) -> Outcome {
    failed(
        "chat.permission_waiting",
        "the agent asks for a permission: answer it in the chat's tab in the cmux app, \
         then wait with the follow-up commands",
        json!({"answer": answer}),
        2,
    )
}

/// The longest one wait on the link takes before it is asked again.
pub(super) const PUSH_SLICE: Duration = Duration::from_secs(60);

/// What the pushed wait ([`pushed_turn`]) got to.
#[derive(Debug)]
pub(super) enum Pushed {
    /// The turn ended: its records, read.
    Ended(PushedTurn),
    /// The agent asks a permission.
    Permission,
    /// No app, an app without `cloud.machine_stream`, no link, or a link that could not be read: the exec route,
    /// with the prompt-to-first-output time (ms) of the records the link did read, when they had one.
    Unavailable(Option<u64>),
    /// `--timeout` passed while the turn ran.
    TimedOut,
}

/// A pushed turn's end: stop reason, last reply, and when (records' `at`, ms) its prompt went in (`prompt_at`,
/// set against the gateway call line's `at`), its first output came and it ended; [`PRE_REQUEST_MARKS`] after the prompt.
#[derive(Debug)]
pub(super) struct PushedTurn {
    stop: String,
    reply: Option<String>,
    seq: u64,
    first_output_ms: Option<u64>,
    turn_ms: Option<u64>,
    prompt_at: Option<u64>,
    marks: serde_json::Map<String, Value>,
    /// A failed turn's record (`turn_error`, or a failed `turn_result`): its `msg`.
    failure: Option<Value>,
}

impl PushedTurn {
    /// The turn read from a fresh chat's records, oldest first: None until one ended.
    fn read(records: &[Value]) -> Option<Self> {
        let (mut prompt_at, mut first_at, mut end, mut marks) =
            (None, None, None, serde_json::Map::new());
        let mut applied_end = 0usize;
        for (idx, record) in records.iter().enumerate() {
            applied_end = idx + 1;
            let at = record.get("at").and_then(Value::as_u64);
            let dir = record.get("dir").and_then(Value::as_str);
            let kind = record.get("kind").and_then(Value::as_str);
            if prompt_at.is_none() && dir == Some("mux") && kind == Some("user_message") {
                prompt_at = at;
            }
            if let Some((.., name)) =
                PRE_REQUEST_MARKS.iter().find(|(d, k, _)| dir == Some(d) && kind == Some(k))
                && prompt_at.is_some()
            {
                marks.entry(*name).or_insert(json!(at));
            }
            if first_at.is_none()
                && prompt_at.is_some()
                && dir == Some("in")
                && is_agent_output(record)
            {
                first_at = at;
            }
            if let Some(failure) = link_wait::turn_ended(record) {
                end = Some((
                    record.get("seq").and_then(Value::as_u64).unwrap_or(0),
                    at,
                    failure.cloned(),
                ));
                break;
            }
        }
        let (seq, end_at, failure) = end?;
        let (stop, reply) = crate::host::acpmux_transcript_stop_and_reply(
            records.get(..applied_end).unwrap_or(records),
        );
        let since = |to: Option<u64>| prompt_at.zip(to).map(|(from, to)| to.saturating_sub(from));
        let stop = if failure.is_some() {
            "failed".to_owned()
        } else {
            stop.unwrap_or_else(|| "end_turn".to_owned())
        };
        Some(Self {
            stop,
            reply,
            seq,
            first_output_ms: since(first_at),
            turn_ms: since(end_at),
            prompt_at,
            marks,
            failure,
        })
    }

    fn outcome(self, mut answer: Value) -> Outcome {
        let status =
            if FAILED_STOPS.contains(&self.stop.as_str()) { "failed" } else { "completed" };
        answer.set("turn", json!({"seq": self.seq, "status": status, "stop_reason": self.stop}));
        answer.set("wait_route", json!("link"));
        // Felt time (machine clock): prompt to first output and to the turn's end.
        let mut turn_ms = json!({"first_output": self.first_output_ms, "end": self.turn_ms, "prompt_at": self.prompt_at});
        if let Some(t) = turn_ms.as_object_mut() {
            t.extend(self.marks);
        }
        answer.set("turn_ms", turn_ms);
        if let Some(text) = &self.reply {
            answer.set("reply", json!(text));
        }
        if let Some(failure) = self.failure {
            // The agent's own error, typed as acpmux types it (`errorKind`, `recovery`) when it is.
            let message = failure
                .get("error")
                .and_then(Value::as_str)
                .unwrap_or("the turn failed")
                .to_owned();
            for key in ["errorKind", "recovery", "code"] {
                if let Some(value) = failure.get(key) {
                    answer.set(key, value.clone());
                }
            }
            return Outcome::Failed {
                error: json!({"code": "chat.turn_failed", "message": message, "details": answer, "retryable": false}),
                exit: 1,
            };
        }
        if status == "failed" {
            return Outcome::Failed {
                error: json!({"code": "chat.turn_failed", "message": format!("the turn ended {}", self.stop),
                              "details": answer, "retryable": false}),
                exit: 1,
            };
        }
        if self.reply.is_none() {
            return failed(
                "chat.read_failed",
                "the turn ended, but its reply could not be read; read it with the answer's follow_up.last",
                json!({"answer": answer}),
                1,
            );
        }
        Outcome::Done(answer)
    }
}

/// What a failed turn in `acp history` says about its end: its own error (`errorText`, as
/// acpmux's `lastTurn` keeps it, or `error`: a string, or an object's `message`) and what to do
/// (`recovery`), else its status (`the turn ended failed`) and that no reason was recorded.
pub(super) fn turn_failure_message(turn: &Turn) -> String {
    let said = ["errorText", "error"].into_iter().find_map(|key| {
        let error = turn.value.get(key)?;
        error
            .as_str()
            .or_else(|| error.get("message").and_then(Value::as_str))
            .map(str::trim)
            .filter(|said| !said.is_empty())
    });
    let mut message = match said {
        Some(said) => crate::host::sanitize_remote_text(said),
        None if turn.status == "cancelled" => format!("the turn ended {}", turn.status),
        None => format!("the turn ended {} and its chat recorded no reason", turn.status),
    };
    if let Some(recovery) = turn.value.get("recovery").and_then(Value::as_str).map(str::trim)
        && !recovery.is_empty()
        && !message.contains(recovery)
    {
        message.push_str(if message.ends_with(['.', '!', '?']) { " " } else { ". " });
        message.push_str(&crate::host::sanitize_remote_text(recovery));
    }
    direct::with_login_hint(message)
}

/// Stop reasons of a turn that ended without its reply (as the history's failed statuses).
pub(super) const FAILED_STOPS: &[&str] = &["cancelled", "error", "failed", "refusal"];

/// An agent's own output in an `in` record: a message chunk, a thought or a tool call (never a status the app draws).
/// A fresh chat's turn over the machine's link: the app answers the link's stream socket
/// (`cloud.machine_stream`), and [`Runner::observe`] reads the tab's records there, in slices of at most
/// [`PUSH_SLICE`] within `deadline`, each after the newest seq the one before read. A turn that failed on capacity
/// ([`capacity_wait`], set on `answer`) is not the end: the wait goes on for its continuation's.
pub(super) fn pushed_turn(
    runner: &mut dyn Runner,
    machine_id: &str,
    surface: u64,
    deadline: Deadline,
    answer: &mut Value,
) -> Pushed {
    let asked =
        runner.app("cloud.machine_stream", json!({"machine": machine_id}), Duration::from_secs(10));
    let Some(socket) = asked
        .and_then(Result::ok)
        .and_then(|answer| answer.get("socket").and_then(Value::as_str).map(str::to_owned))
    else {
        return Pushed::Unavailable(None);
    };
    let mut records: Vec<Value> = Vec::new();
    let mut after = 0u64;
    loop {
        let slice = deadline.bound(runner, PUSH_SLICE);
        if slice.is_zero() {
            return Pushed::TimedOut;
        }
        let observed = match runner.observe(&socket, surface, after, slice) {
            Ok(observed) => observed,
            Err(link_wait::Failure::Timeout) if deadline.passed(runner) => return Pushed::TimedOut,
            Err(_) => return Pushed::Unavailable(first_output_ms(&records)),
        };
        if let Some(page) = observed.get("records").and_then(Value::as_array) {
            records.extend(page.iter().cloned());
        }
        after = observed.get("last_seq").and_then(Value::as_u64).unwrap_or(after);
        match observed.get("ended").and_then(Value::as_str) {
            Some("turn_end") => {
                let Some(ended) = PushedTurn::read(&records) else {
                    return Pushed::Unavailable(first_output_ms(&records));
                };
                let failure = ended.failure.as_ref();
                let said = failure.and_then(|failure| failure.get("error")).and_then(Value::as_str);
                match failure.and_then(|failure| capacity_wait(said?, Some(failure), answer)) {
                    Some(wait) => {
                        answer.set("capacity_wait", wait);
                        records.clear();
                    }
                    None => return Pushed::Ended(ended),
                }
            }
            Some("permission") => return Pushed::Permission,
            Some("closed") => return Pushed::Unavailable(first_output_ms(&records)),
            _ if deadline.passed(runner) => return Pushed::TimedOut,
            _ => {}
        }
    }
}

/// The turn outlived `--timeout`: wait on with `cloud chat status`, after `baseline`.
pub(super) fn wait_timeout(
    request: &Request,
    machine_id: &str,
    session: &str,
    baseline: Option<u64>,
    answer: Value,
) -> Outcome {
    let after = baseline.map(|seq| format!(" --after {seq}")).unwrap_or_default();
    failed(
        "chat.wait_timeout",
        format!(
            "the turn is still running after {}s of --timeout (machine start counts); wait on with: cmux cloud chat status \
             --target machine:{machine_id} --session {}{after} --wait {WAIT_SLICE_SECONDS}",
            request.timeout.as_secs(),
            shell_quote(session)
        ),
        json!({"answer": answer}),
        3,
    )
}
