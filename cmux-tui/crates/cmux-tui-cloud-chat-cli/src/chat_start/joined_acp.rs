use super::*;

/// The start's receipt once the machine answered: the session runs there. Read every `poll`
/// until `deadline`.
pub(crate) fn wait_started<C>(
    enqueued: &Value,
    deadline: Instant,
    limit: Duration,
    poll: Duration,
    call: &mut C,
) -> Result<Value, Value>
where
    C: FnMut(&[&str], Option<&str>) -> Result<Value, Value>,
{
    let Some(id) = enqueued.get_str("messageId").map(str::to_owned) else {
        return Err(error("acpmux.invalid_response", "acpmux's start answered no receipt", false));
    };
    let mut receipt = enqueued.clone();
    loop {
        match settled(&receipt) {
            Settled::Started => return Ok(receipt),
            Settled::Refused(why) => {
                return Err(error(
                    "chat_target.refused",
                    &format!("the machine refused the chat ({why})"),
                    false,
                ));
            }
            Settled::Pending => {
                let left = deadline.saturating_duration_since(Instant::now());
                if left.is_zero() {
                    return Err(not_taken(limit, Some(&id)));
                }
                std::thread::sleep(poll.min(left));
            }
        }
        receipt = call(&["session", "receipt", &id, "--json"], None)
            .map_err(|e| late(e, || not_taken(limit, Some(&id))))?;
    }
}

/// `error`, or `instead` when it is a call that ran out of time.
pub(crate) fn late(error: Value, instead: impl FnOnce() -> Value) -> Value {
    if error.get_str("code") == Some("acpmux.timeout") { instead() } else { error }
}

/// The machine did not take the chat by the deadline (it may still: `id` is its receipt).
pub(crate) fn not_taken(limit: Duration, id: Option<&str>) -> Value {
    let receipt = id
        .map(|id| format!("; `cmux acp session receipt {id}` says when it does"))
        .unwrap_or_default();
    error(
        "chat_target.unavailable",
        &format!("the machine has not taken the chat after {}s{receipt}", limit.as_secs()),
        true,
    )
}

/// `what` (a prompt to `target`) was not confirmed within `limit`. It may have been delivered,
/// so it is not retryable: a retry would send it twice (#38355 review).
pub(crate) fn unconfirmed(what: &str, target: &str, prompt_id: &str, limit: Duration) -> Value {
    let next = format!(
        "do not send it again: `cmux acp last {target}` shows whether it arrived, `cmux acp send --status` lists its delivery"
    );
    let mut failure = error(
        "acpmux.timeout",
        &format!(
            "{what} was not confirmed within {}s and may still arrive; {next}",
            limit.as_secs()
        ),
        false,
    );
    if let Some(map) = failure.as_object_mut() {
        map.insert(
            "details".to_owned(),
            json!({"session_id": target, "prompt_id": prompt_id, "next": next}),
        );
    }
    failure
}

/// A prompt id for one send (`acpmux send --prompt-id`): acpmux and the hub deliver an id once,
/// so a send acpmux tries again is never a second prompt.
pub(crate) fn prompt_id() -> String {
    format!("cmux-chat-{}", uuid::Uuid::new_v4().simple())
}

/// `acp send TARGET -`'s words, the prompt on stdin, through the hub when only the hub reaches
/// it. `--no-wait`: acpmux answers once the prompt is queued, with its delivery receipt, never
/// after the turn (a peer link's `--wait` waits for the agent's whole turn, and an agent's
/// `--wait` asks a question the hub's send refuses). `--no-steer`: it queues behind a running
/// turn, as a person's send does.
pub fn send_words(target: &str, prompt_id: &str) -> Vec<String> {
    ["send", target, "-", "--no-wait", "--no-steer", "--prompt-id", prompt_id, "--json"]
        .map(str::to_owned)
        .to_vec()
}

/// `acp send TARGET -` with the prompt ([`send_words`]); the answer is acpmux's delivery
/// receipt, not the reply.
pub fn send(target: &str, prompt: &str) -> Result<Value, Value> {
    let id = prompt_id();
    let words = send_words(target, &id);
    let words: Vec<&str> = words.iter().map(String::as_str).collect();
    acp_json(&words, Some(prompt), START_DEADLINE).map_err(|e| {
        late(e, || unconfirmed(&format!("the prompt to {target}"), target, &id, START_DEADLINE))
    })
}

/// Prints `error` and gives the exit code.
pub fn fail(global: &GlobalArgs, error: Value) -> i32 {
    crate::host::print_local_error(&error, global.output, 1)
}

/// `cmux acp WORDS` (this binary's acpmux) for at most `limit`: its stdout's last JSON line, or
/// the failure.
pub fn acp_json(words: &[&str], stdin: Option<&str>, limit: Duration) -> Result<Value, Value> {
    let exe = std::env::current_exe()
        .map_err(|e| error("acpmux.unreachable", &format!("cannot find cmux: {e}"), true))?;
    let mut command = Command::new(exe);
    command.arg0("cmux");
    run_acp(acp_command(command, words, None), words, stdin, limit)
}

/// `command` (this binary, in production) as `… acp WORDS`, with no cmux credential in its
/// environment: an acpmux daemon `cmux acp` auto-starts, and the harnesses it runs, would keep
/// them for their lifetime ([`crate::host::CREDENTIAL_ENV`], the list every `cmux` child
/// is started without).
///
/// `socket` is the acpmux it reaches: a chat verb passes the app's own (`chat::app_acpmux`), as
/// `chat new` reaches it. Without it, `cmux acp` derives a home from `$HOME`; under a HOME that is
/// not the app's (a CI step's, a copy of the app's) that is another acpmux, which `session place`
/// then starts and fails to (`Permission denied`), and the chat the app shows is never moved.
pub fn acp_command(
    mut command: Command,
    words: &[&str],
    socket: Option<&std::path::Path>,
) -> Command {
    command.arg("acp").args(words);
    if let Some(socket) = socket {
        command.env("ACPMUX_SOCKET", socket);
    }
    for name in crate::host::CREDENTIAL_ENV {
        command.env_remove(name);
    }
    command
}

/// Runs `command` (`cmux acp WORDS`), with `stdin` on its stdin, for at most `limit`: its
/// stdout's JSON answer, or the failure. A child still running at `limit` is ended with its
/// process group (dropping its `Child` sends SIGTERM, then SIGKILL) and the answer is
/// `acpmux.timeout`.
pub fn run_acp(
    mut command: Command,
    words: &[&str],
    stdin: Option<&str>,
    limit: Duration,
) -> Result<Value, Value> {
    // Its own process group: at the limit the group is ended, with anything it started that
    // still holds its pipes.
    command
        .process_group(0)
        .stdin(if stdin.is_some() { Stdio::piped() } else { Stdio::null() })
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());
    let mut child = command
        .spawn()
        .map_err(|e| error("acpmux.unreachable", &format!("cannot run cmux acp: {e}"), true))?;
    let stdin_pipe = child.stdin.take();
    // The prompt is written and both pipes are read on threads this scope owns, so the wait is
    // the only thing bounded: a child that never reads its stdin cannot hold a prompt larger
    // than a pipe (about 64 KiB) past the limit (#38355 review), and a full pipe never stalls
    // the child. At the limit the child's whole group is ended (it leads one), its pipes close
    // and the writer and the readers end with it.
    let finished = std::thread::scope(|scope| {
        let writer = stdin.zip(stdin_pipe).map(|(text, mut pipe)| {
            scope.spawn(move || {
                // Its end closes when the thread does: the child reads to the end of the prompt.
                let _ = pipe.write_all(text.as_bytes());
            })
        });
        let read = |pipe: Option<Box<dyn std::io::Read + Send>>| {
            scope.spawn(move || {
                let mut bytes = Vec::new();
                if let Some(mut pipe) = pipe {
                    let _ = std::io::Read::read_to_end(&mut pipe, &mut bytes);
                }
                bytes
            })
        };
        let stdout = read(child.stdout.take().map(|pipe| Box::new(pipe) as _));
        let stderr = read(child.stderr.take().map(|pipe| Box::new(pipe) as _));
        let status = child.wait_timeout(limit);
        if !matches!(status, Ok(Some(_))) {
            drop(child);
        }
        if let Some(writer) = writer {
            let _ = writer.join();
        }
        (status, stdout.join().unwrap_or_default(), stderr.join().unwrap_or_default())
    });
    let (out_bytes, err_bytes) = match finished {
        (Ok(Some(status)), out, err) if status.success() => (out, Ok(err)),
        (Ok(Some(_)), out, err) => (out, Err(err)),
        (Ok(None), _, _) => {
            return Err(error(
                "acpmux.timeout",
                &format!(
                    "cmux acp {} did not answer within {}s; `cmux acp host ls` shows whether acpmux and the hub answer",
                    words.join(" "),
                    limit.as_secs()
                ),
                true,
            ));
        }
        (Err(e), _, _) => {
            return Err(error(
                "acpmux.unreachable",
                &format!("cmux acp did not finish: {e}"),
                true,
            ));
        }
    };
    let stdout = String::from_utf8_lossy(&out_bytes);
    // A whole pretty-printed answer, else its last line: an exit 2 or 3 (`acp wait`) still
    // prints the whole answer.
    let parsed = serde_json::from_str::<Value>(stdout.trim()).ok().or_else(|| {
        stdout.lines().rev().find_map(|line| serde_json::from_str::<Value>(line.trim()).ok())
    });
    if let Err(err_bytes) = err_bytes {
        let stderr = String::from_utf8_lossy(&err_bytes).trim().to_owned();
        // acpmux prints a failed request's error as JSON on stderr: a refusal it says may be
        // asked again (`auto.unreachable`, `auto.signed_out`) stays one here. Pass 5 of the
        // chat-move readback (run 46331554035) read `retryable: false` around an inner `true`.
        let retryable = [stderr.as_str(), stdout.trim()]
            .into_iter()
            .filter_map(|text| serde_json::from_str::<Value>(text).ok())
            .any(|answer| said_retryable(&answer));
        let message = if stderr.is_empty() { stdout.trim().to_owned() } else { stderr };
        let mut failure =
            error("acpmux.failed", &format!("cmux acp {}: {message}", words.join(" ")), retryable);
        if let (Some(map), Some(parsed)) = (failure.as_object_mut(), parsed) {
            map.insert("details".to_owned(), json!({"answer": parsed}));
        }
        return Err(failure);
    }
    parsed.ok_or_else(|| {
        error(
            "acpmux.invalid_response",
            &format!("cmux acp {} printed no JSON", words.join(" ")),
            false,
        )
    })
}

/// Whether acpmux's error answer says the same request may succeed later: `error.retryable`,
/// or `error.data.retryable` (the request's own refusal data).
pub(crate) fn said_retryable(answer: &Value) -> bool {
    let error = answer.get("error").unwrap_or(answer);
    error.get("retryable") == Some(&Value::Bool(true))
        || error.pointer("/data/retryable") == Some(&Value::Bool(true))
}

pub(crate) fn error(code: &str, message: &str, retryable: bool) -> Value {
    json!({"code": code, "message": message, "details": {}, "retryable": retryable})
}

/// A refusal whose message and `details.next` say what to run next.
pub(crate) fn refusal(code: &str, message: String, next: &str, mut details: Value) -> Value {
    if let Some(map) = details.as_object_mut() {
        map.insert("next".to_owned(), json!(next));
    }
    json!({"code": code, "message": format!("{message}; {next}"), "details": details,
           "retryable": false})
}
