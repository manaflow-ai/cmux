use super::*;

/// `listed`, or while it says `loaded: false` for a signed-in app, the app's list read again as the
/// Cloud start core's [`list_wait`] paces it (the app's `CloudStartChat` waits the same way): its
/// `LIST_LOAD_POLL` apart, for at most `LIST_LOAD_WAIT` and what is left of `deadline`. A read that
/// fails keeps the last answer; the caller's checks then refuse on what it says.
pub(crate) fn loaded_list(runner: &mut dyn Runner, mut listed: Value, deadline: Deadline) -> Value {
    let began = runner.now();
    loop {
        let loaded = at(&listed, "loaded").as_bool() != Some(false);
        let signed_in = listed.pointer("/account/signed_in") != Some(&Value::Bool(false));
        let elapsed = runner.now().saturating_duration_since(began);
        match list_wait(elapsed, deadline.left(runner), loaded, signed_in) {
            ListWait::Proceed | ListWait::Unread => return listed,
            ListWait::Pause { pause_ms, read_after } => {
                runner.pause(Duration::from_millis(pause_ms));
                if !read_after {
                    continue;
                }
                let read = runner.cmux(&words(&["cloud", "list-machines", "--json"]));
                if let Ok(now) = step_result(&read) {
                    listed = now;
                }
            }
        }
    }
}

/// A create of `name` still on its way (`list-machines`' `creating` rows) answers pending, and one that failed (it
/// waits in cmux for Retry) is refused: either way nothing makes a second machine of that name.
pub(crate) fn in_flight(listed: &Value, name: &str) -> Result<(), Outcome> {
    let creation = at(listed, "creating")
        .as_array()
        .into_iter()
        .flatten()
        .find(|row| at(row, "name").as_str() == Some(name));
    if let Some(creation) = creation {
        let details = json!({"machine_name": name, "creation": creation,
                             "list": "cmux cloud list-machines --json"});
        if at(creation, "status").as_str() == Some("failed") {
            let reason = at(creation, "reason").as_str().unwrap_or("no reason given");
            return Err(failed(
                "cloud.start_failed",
                format!(
                    "the create of {name} failed ({reason}) and waits in cmux for Retry, so no second one \
                     was made: retry or dismiss it there, or give a new --name"
                ),
                details,
                1,
            ));
        }
        return Err(failed(
            "cloud.start_pending",
            format!(
                "a machine named {name} is still being made, so no second one was made; once \
                 `cmux cloud list-machines` lists it, run this command again"
            ),
            details,
            75,
        ));
    }
    Ok(())
}

/// `cloud new-machine` in `environment`, named `name` or a fresh name no machine or create has: the new machine's id
/// once the app has it. The name goes into `progress` before the call, and any id the app answers (a pending
/// create's included) after it: the command to ask again names that machine, never a new one. A pending create with
/// no id yet is asked again by its name, which a rerun finds among the creates on their way ([`in_flight`]).
pub(crate) fn new_machine(
    runner: &mut dyn Runner,
    request: &Request,
    listed: &Value,
    name: Option<&str>,
    environment: Option<&str>,
    deadline: Deadline,
    progress: &mut Progress,
) -> Result<String, Outcome> {
    let name = match name {
        Some(name) => name.to_owned(),
        None => unused_name(runner, listed)?,
    };
    let mut args = words(&["cloud", "new-machine", "--name"]);
    args.push(name.clone());
    if let Some(environment) = environment {
        args.extend(["--environment".to_owned(), environment.to_owned()]);
    }
    if let Some(provider) = &request.provider {
        args.extend(["--provider".to_owned(), provider.clone()]);
    }
    if let Some(shape) = request.size.as_deref().and_then(machine_shape) {
        args.extend(["--size".to_owned(), shape.to_owned()]);
    }
    if request.no_focus {
        args.push("--no-focus".to_owned());
    }
    args.push("--json".to_owned());
    progress.machine = Some(Machine::Named(name.clone()));
    let made =
        step_result(&runner.cmux(&args)).map_err(|error| start_refused(error, listed, request))?;
    progress.created = Some(name.clone());
    let id = at(&made, "machine_id").as_str().map(str::to_owned);
    if let Some(id) = &id {
        progress.made = Some(id.clone());
        progress.machine = Some(Machine::Target(id.clone()));
    }
    progress.creation = at(&made, "creation_id").as_str().map(str::to_owned);
    if at(&made, "pending").as_bool() != Some(true)
        && let Some(id) = id
    {
        return Ok(id);
    }
    let machine = progress.machine.clone().unwrap_or(Machine::Named(name.clone()));
    let again = again_command(&progress.rerun(request), &machine);
    let what = id.clone().unwrap_or_else(|| name.clone());
    let pending = || {
        failed(
            "cloud.start_pending",
            format!(
                "the new machine {what} is still being made; once `cmux cloud list-machines` lists it, \
                 run: {again}"
            ),
            json!({"again": again, "machine_id": id, "machine_name": name, "app": made,
                   "list": "cmux cloud list-machines --json"}),
            75,
        )
    };
    // A slow create: `--wait` with a prompt waits for it, within what is left of `--timeout`.
    let id = await_created(runner, request, listed, &made, &name, deadline, &pending)?;
    progress.made = Some(id.clone());
    progress.machine = Some(Machine::Target(id.clone()));
    Ok(id)
}

/// How long [`list_unread`] waits for the app's `cloud.machines` answer (a main-actor read of its state, no network).
// timeout: one read of the app's own state for the refusal's detail; no answer leaves the refusal as before.
pub(crate) const LAST_ERROR_WAIT: Duration = Duration::from_secs(5);

/// `cloud.list_unread`: the app has not loaded its Cloud machines, so nothing was made or started. A list
/// refresh that fails reaches only the app's `CloudService.lastError`, never `list-machines`' answer, so the
/// app's last Cloud error (`cloud.machines`' `last_error`, AppControl+Cloud.swift) is added to `message` and
/// `details` when it has one: why the list never loaded (cmuxterm-hq run 43553290380).
pub(crate) fn list_unread(runner: &mut dyn Runner, message: String, mut details: Value) -> Outcome {
    let answer = runner.app("cloud.machines", json!({}), LAST_ERROR_WAIT);
    // The relay's `unavailable` (cmux-tui-core apps/relay.rs) is an app that is not connected: closed, or a
    // locked or asleep Mac. Waiting a moment never loads its list, so the refusal says so and is not
    // retryable; a connected app still loading is (ask-259986a6c4, interim-coord's 3 NIGHTLY readbacks).
    if let Some(Err(refused)) = &answer
        && at(refused, "code").as_str() == Some("unavailable")
    {
        details.set("app", Value::String("not_connected".to_owned()));
        details.set("last_error", Value::Null);
        return failed(
            "cloud.app_not_connected",
            "the cmux Mac app is not connected (it is closed, or its Mac is locked or asleep), so it \
                 cannot load its Cloud machines and nothing was made or started: open or unlock the app, then \
                 run this command again",
            details,
            75,
        );
    }
    let last_error = answer
        .and_then(Result::ok)
        .and_then(|answer| at(&answer, "last_error").as_str().map(str::trim).map(str::to_owned))
        .filter(|error| !error.is_empty());
    let message = match &last_error {
        Some(error) => format!("{message}. The app's last Cloud error: {error}"),
        None => message,
    };
    details.set("last_error", last_error.map_or(Value::Null, Value::String));
    let mut outcome = failed("cloud.list_unread", message, details, 75);
    // Its message says to run it again in a moment: a connected app loading its list, so it is retryable.
    if let Outcome::Failed { error, .. } = &mut outcome {
        error["retryable"] = Value::Bool(true);
    }
    outcome
}

/// A machine name for this run: a fresh one no listed machine or create on its way has. It is never one that is:
/// a fresh name that is taken anyway, or a list the app has not loaded (`loaded: false` lists no machines, which
/// says nothing), is a typed error before any `start-session --name` (which would attach to that machine) or
/// `new-machine --name`.
pub(crate) fn unused_name(runner: &mut dyn Runner, listed: &Value) -> Result<String, Outcome> {
    if at(listed, "loaded").as_bool() == Some(false) {
        return Err(list_unread(
            runner,
            "the app has not loaded its Cloud machines yet, so no machine was made or started: run this \
             command again in a moment"
                .to_owned(),
            json!({"list": "cmux cloud list-machines --json"}),
        ));
    }
    let name = runner.fresh_name();
    if lists_name(listed, &name) {
        return Err(failed(
            "cloud.name_taken",
            format!(
                "the new machine's fresh name {name} is taken already, so no machine was made or started: \
                 run this command again"
            ),
            json!({"machine_name": name, "list": "cmux cloud list-machines --json"}),
            75,
        ));
    }
    Ok(name)
}

/// Whether `listed` (`cloud list-machines`) has a machine titled `name` or a create of that name on its way.
pub(crate) fn lists_name(listed: &Value, name: &str) -> bool {
    let has = |key: &str, field: &str| {
        at(listed, key)
            .as_array()
            .into_iter()
            .flatten()
            .any(|row| at(row, field).as_str() == Some(name))
    };
    has("machines", "title") || has("creating", "name")
}

/// The app's refusal of the start on this run's fresh name `name`, with no machine of that name made: the app's retry
/// command (`cloud start-session --name NAME`, its `Request.command`) names a machine that does not exist and that the
/// person never asked for, so it becomes this run's own again command, which names no machine. Leo's account,
/// 2026-11-21: `cmux chat --on vm:new --harness claude --no-folder --wait` was refused before any machine (no Cloud
/// connection serves claude), and said "then run cmux vm start-session --name chat-7626761eda3c4404 --agent claude
/// again", a machine `cmux vm ls` never listed. A list that cannot be read, or that has the name, keeps the app's words.
pub(crate) fn unmade_fresh_retry(
    runner: &mut dyn Runner,
    mut error: Value,
    name: &str,
    request: &Request,
) -> Value {
    let Some((start, end)) =
        at(&error, "message").as_str().and_then(|text| fresh_start_command(text, name))
    else {
        return error;
    };
    let Ok(now) = step_result(&runner.cmux(&words(&["cloud", "list-machines", "--json"]))) else {
        return error;
    };
    if at(&now, "loaded").as_bool() == Some(false) || lists_name(&now, name) {
        return error;
    }
    let text = at(&error, "message").as_str().unwrap_or_default();
    let (Some(before), Some(after)) = (text.get(..start), text.get(end..)) else {
        return error;
    };
    let message = format!("{before}`{}`{after}", again_command(request, &Machine::New));
    error.set("message", json!(message));
    error
}

/// Where `message` names the start-session command on the machine `name` (`cmux cloud start-session --name NAME
/// ...`, or its `cmux vm` spelling), backticks included: the byte range, end exclusive.
pub(crate) fn fresh_start_command(message: &str, name: &str) -> Option<(usize, usize)> {
    ["cloud", "vm"].iter().find_map(|scope| {
        let opening = format!("`cmux {scope} start-session --name {name}");
        let start = message.find(&opening)?;
        let after = start.checked_add(opening.len())?;
        let rest = message.get(after..)?;
        if !matches!(rest.chars().next(), Some(' ' | '`')) {
            return None;
        }
        Some((start, after.checked_add(rest.find('`')?)?.checked_add(1)?))
    })
}

/// The commands that go on with this chat.
pub(crate) fn follow_ups(machine: &str, session: &str) -> Value {
    let on = |verb: &str| {
        format!(
            "cmux cloud chat {verb} --target machine:{machine} --session {}",
            shell_quote(session)
        )
    };
    json!({
        "send": format!("cmux chat send {session} 'PROMPT' --wait"),
        // Another folder or a repository later, a folderless start's included (chat_cd.rs).
        "cd": format!("cmux chat cd {session} DIR|--repo OWNER/NAME"),
        "status": format!("{} --wait {WAIT_SLICE_SECONDS}", on("status")),
        "last": on("last"),
    })
}

/// `cloud exec` of `script` on the machine: its stdout, or the error.
/// Removes this run's own prompt file after a failed upload or a send refused before it started. Not with a
/// `--timeout` deadline: `cloud exec` has no bound this command can give it, so it could hold the command past
/// `--timeout`, and the file is harmless to leave (mode 0600, in `~/.cmux/prompts` on the person's own machine,
/// holding the prompt they sent there).
pub(crate) fn remove_prompt_file(
    runner: &mut dyn Runner,
    machine: &str,
    file: &str,
    deadline: Deadline,
) {
    if deadline.is_bounded() {
        return;
    }
    let _ = exec(runner, machine, &format!("{GUEST_PRELUDE}{file}rm -f \"$f\""));
}

pub fn exec(runner: &mut dyn Runner, machine: &str, script: &str) -> Result<String, Value> {
    // A runner with a deadline gives the machine what is left of it as the command's own limit: the remote script
    // is killed there, whatever happens to this side's wait.
    let bounded;
    let script = match runner.until() {
        None => script,
        Some(until) => {
            let left = until.saturating_duration_since(runner.now());
            match internal::bounded::remote_script(script, left) {
                Some(wrapped) => {
                    bounded = wrapped;
                    bounded.as_str()
                }
                None => return Err(internal::bounded::past_deadline()),
            }
        }
    };
    let args = vec![
        "cloud".to_owned(),
        "exec".to_owned(),
        "--target".to_owned(),
        format!("machine:{machine}"),
        "--command".to_owned(),
        script.to_owned(),
        "--json".to_owned(),
    ];
    let result = match step_result(&runner.cmux(&args)) {
        // A paused or stopped machine is woken, never refused: `cloud exec` does not resume it (only a
        // start-session's connect does), so every read (`cloud chat status|last`), send and `chat cd` on a machine
        // AutoCloud paused while idle ended in "the machine is not running; start it first" (AutoCloud Claude
        // proof, 2026-11-25). It resumes once, as clone_wait's check does, and the command goes again; a refused
        // resume, or a second refusal, is the answer as it came.
        Err(error) if machine_not_running(&error) => {
            let resume = vec![
                "cloud".to_owned(),
                "resume-machine".to_owned(),
                "--target".to_owned(),
                format!("machine:{machine}"),
                "--json".to_owned(),
            ];
            step_result(&runner.cmux(&resume))?;
            // The resume can answer before the machine's record runs: a refusal for its state while it comes up
            // is asked again, every RESUME_PAUSE, for at most RESUME_BOUND (and never past the run's deadline).
            // A try is only made when it can end inside the bound: the pause and the last try's own time both count,
            // so the final ask never runs past RESUME_BOUND.
            let woke = runner.now();
            loop {
                let asked = runner.now();
                let ran = runner.cmux(&args);
                let took = runner.now().saturating_duration_since(asked);
                match step_result(&ran) {
                    Err(error)
                        if (machine_not_running(&error)
                            || at(&error, "code").as_str() == Some("vm_state_conflict"))
                            && runner.now().saturating_duration_since(woke)
                                + RESUME_PAUSE
                                + took
                                < RESUME_BOUND
                            && runner
                                .until()
                                .is_none_or(|until| runner.now() + RESUME_PAUSE + took < until) =>
                    {
                        runner.pause(RESUME_PAUSE);
                    }
                    other => break other?,
                }
            }
        }
        Err(error) if machine_unknown(&error) => {
            unknown_machine_again(runner, machine, &args, error)?
        }
        other => other?,
    };
    Ok(at(&result, "stdout").as_str().unwrap_or_default().to_owned())
}

/// How long a command waits for a machine it resumed to run, and the pause between its tries.
pub(crate) const RESUME_BOUND: Duration = Duration::from_secs(90);
pub(crate) const RESUME_PAUSE: Duration = Duration::from_secs(3);

/// The shell words that set `f` to the prompt file `name` on the machine (after
/// [`GUEST_PRELUDE`], which sets `HOME`): `f=...; `.
pub(crate) fn prompt_file(name: &str) -> String {
    let name: String = name
        .chars()
        .map(|ch| if ch.is_ascii_alphanumeric() || "-_.".contains(ch) { ch } else { '_' })
        .collect();
    format!("f=\"$HOME/.cmux/prompts/\"{}; ", shell_quote(&format!("{name}.prompt")))
}

/// A read of a running turn ([`wait_turn`]'s `cloud exec`) that nothing answered is asked again, with backoff,
/// until `--timeout`'s deadline: a read only reads (`acp wait`, `acp history`, `acp last`), and a slow Cloud API or
/// a machine whose daemon is restarting is not a lost chat (production probe 2026-11-08 19:06Z, run 42511607383:
/// "cmux Cloud didn't answer in time" on the first read, the machine `connected` and `ready`, the prompt queued).
/// A fixed count of tries made a slow-but-working machine `chat.unreachable` with most of `--timeout` left.
/// Only a wait with no deadline (none today: [`wait_turn`] runs only under `--wait` with a prompt) stops after
/// [`UNBOUNDED_READ_TRIES`], the hang breaker.
pub(crate) const UNBOUNDED_READ_TRIES: u32 = 30;
/// The longest pause between two unanswered reads.
pub(crate) const MAX_UNANSWERED_PAUSE: Duration = Duration::from_secs(15);

/// Whether a read that went unanswered after `unanswered` unanswered reads in a row is asked again: while the
/// deadline has time left, or, with no deadline, up to [`UNBOUNDED_READ_TRIES`] (logged when it stops).
pub(crate) fn read_again_before(
    deadline: Deadline,
    runner: &mut dyn Runner,
    unanswered: u32,
) -> bool {
    if deadline.is_bounded() {
        return !deadline.passed(runner);
    }
    let again = unanswered + 1 < UNBOUNDED_READ_TRIES;
    if !again {
        eprintln!(
            "cmux: cloud start-chat: {UNBOUNDED_READ_TRIES} reads in a row went unanswered with no deadline; stopping"
        );
    }
    again
}

/// The pause after the `unanswered`-th unanswered read in a row (from 1): [`NOT_STARTED_PAUSE`], doubled each
/// time, at most [`MAX_UNANSWERED_PAUSE`].
pub(crate) fn unanswered_pause(unanswered: u32) -> Duration {
    NOT_STARTED_PAUSE
        .saturating_mul(2u32.saturating_pow(unanswered.saturating_sub(1).min(16)))
        .min(MAX_UNANSWERED_PAUSE)
}

/// Whether a read of a running turn that failed with `error` may be asked again: only when nothing answered it
/// (the Cloud API timed out or could not be reached). Every other failure fails at once, because another read would
/// be refused the same way. The app reports each Cloud API error as `daemon_error` with the person's text
/// (`CloudStrings.apiErrorText`), so a stopped, missing or forbidden machine has no `vm_*` code to read. The match
/// is on the no-answer codes and the app's English no-answer text. In another locale the read is not asked again,
/// and the chat fails as it did before.
pub(crate) fn read_again(error: &Value) -> bool {
    let code = at(error, "code").as_str().unwrap_or_default().to_lowercase();
    let message = at(error, "message").as_str().unwrap_or_default().to_lowercase();
    if command_too_long(error) {
        return false;
    }
    matches!(code.as_str(), "timeout" | "timed_out" | "vm_timeout" | "unreachable")
        || UNANSWERED_TEXT.iter().any(|text| message.contains(text))
}

/// The app's text for a Cloud API call nothing answered (`CloudStrings.apiTimedOut`, `apiUnreachable`).
pub(crate) const UNANSWERED_TEXT: [&str; 2] =
    ["didn't answer in time", "couldn't reach cmux cloud"];

/// Whether a `cloud exec` was refused before its command started: the machine busy, stopped or
/// gone, the caller not allowed, or the command too long.
pub(crate) fn refused_before_start(error: &Value) -> bool {
    let code = at(error, "code").as_str().unwrap_or_default();
    matches!(code, "vm_busy" | "vm_not_running" | "vm_not_found" | "vm_forbidden")
        || command_too_long(error)
}

/// Whether a refused `cloud exec` was refused for its command's length (nothing of it ran).
pub(crate) fn command_too_long(error: &Value) -> bool {
    let code = at(error, "code").as_str().unwrap_or_default().to_lowercase();
    let message = at(error, "message").as_str().unwrap_or_default().to_lowercase();
    code.contains("too_large")
        || code.contains("too_long")
        || message.contains("too large")
        || message.contains("too long")
        || message.contains("command is over")
        || message.contains("413")
}

/// Writes `prompt` to the session's prompt file on the machine (0600, in the work user's
/// `~/.cmux/prompts`, a file of this upload's own), one `cloud exec` per piece, each piece's base64 decoded there and
/// appended. There is no limit on the prompt: a route that refuses a large piece as too long a
/// command gets small ones, as many as it takes. Answers the [`prompt_file`] words for the send.
pub(crate) fn upload_prompt(
    runner: &mut dyn Runner,
    machine: &str,
    session: &str,
    prompt: &[u8],
    deadline: Deadline,
) -> Result<String, Value> {
    use base64::Engine as _;
    // A file of this upload's own: two starts can share a session id, and neither may send the other's text.
    let file = prompt_file(&format!("{session}-{}", uuid::Uuid::new_v4().simple()));
    let mut piece = PROMPT_PIECE_BYTES;
    let mut sent = 0;
    while sent < prompt.len() {
        // No piece past the deadline; the pieces so far stay in this run's own file (mode 0600), never sent.
        if deadline.passed(runner) {
            return Err(
                json!({"code": OUT_OF_TIME, "message": "--timeout ran out during the prompt's upload"}),
            );
        }
        let end = sent.saturating_add(piece).min(prompt.len());
        let chunk = prompt.get(sent..end).unwrap_or_default();
        let encoded = base64::engine::general_purpose::STANDARD.encode(chunk);
        // The first piece starts the file over: a retry of this run's upload never appends twice.
        let start = if sent == 0 { ": > \"$f\" && " } else { "" };
        let script = format!(
            "{GUEST_PRELUDE}umask 077; mkdir -p \"$HOME/.cmux/prompts\" && {file}{start}\
             printf '%s' '{encoded}' | base64 -d >> \"$f\" && echo \"@@size $(wc -c < \"$f\")\""
        );
        let stdout = match exec(runner, machine, &script) {
            Ok(stdout) => stdout,
            Err(error) if command_too_long(&error) && piece > SMALL_PROMPT_PIECE_BYTES => {
                piece = SMALL_PROMPT_PIECE_BYTES;
                continue;
            }
            Err(error) => {
                remove_prompt_file(runner, machine, &file, deadline);
                return Err(error);
            }
        };
        let size = sections(&stdout).get("size").and_then(|size| size.trim().parse::<usize>().ok());
        if size != Some(end) {
            remove_prompt_file(runner, machine, &file, deadline);
            return Err(json!({
                "code": "chat.upload_failed",
                "message": format!(
                    "the prompt file on the machine holds {} bytes after {end} were sent",
                    size.map_or_else(|| "an unknown number of".to_owned(), |size| size.to_string())
                ),
            }));
        }
        sent = end;
    }
    Ok(file)
}

/// A start the app refused: a machine cap names the account's machines and the commands that
/// make room ([`cap`]); any other refusal is [`app_failure`].
pub(crate) fn start_refused(error: Value, listed: &Value, request: &Request) -> Outcome {
    let code = at(&error, "code").as_str().unwrap_or_default();
    let message = at(&error, "message").as_str().unwrap_or_default();
    let resource = at(&error, "details").get("resource").and_then(Value::as_str);
    match cap::cap_of(code, message, resource) {
        Some(found) if !signed_out(&error) => cap_refusal(found, listed, request, error),
        _ => app_failure(error),
    }
}

/// `cloud.machine_cap` or `cloud.spend_cap`: the stop `found` refused, the account's machines in `listed`
/// and the commands that free one; `app` is what the app answered, its own words included.
pub(super) fn cap_refusal(
    found: cap::Cap,
    listed: &Value,
    request: &Request,
    app: Value,
) -> Outcome {
    let (mut text, mut details) =
        cap::at_cap(found, listed, |id| again_command(request, &Machine::Target(id.to_owned())));
    let room = cap::room(found, at(&app, "details"), listed);
    if let Some(room) = &room {
        let how = if room.archive { "archives and deletes" } else { "deletes" };
        text.push_str(&format!(
            "\nMake room: `{} --make-room` {how} {} first, then starts.",
            again_command(request, &request.machine),
            room.name
        ));
    }
    if let Some(fields) = details.as_object_mut() {
        fields.insert("make_room".to_owned(), room.as_ref().map_or(Value::Null, cap::Room::json));
        fields.insert("app".to_owned(), app);
    }
    failed(cap::code_of(found), text, details, 1)
}

/// A create that failed after the app answered it pending (its row under `creating`, or the machine it became
/// under `machines`, with status `failed`): the same answer as a create refused at once. A cap reason is the cap
/// answer, on the latest list (`now`); any other is `cloud.start_failed` with the reason.
pub(crate) fn create_failed(
    request: &Request,
    created: &Value,
    row: &Value,
    now: &Value,
) -> Outcome {
    let code = at(row, "error").get("code").and_then(Value::as_str).unwrap_or_default();
    let reason = at(row, "error")
        .get("message")
        .and_then(Value::as_str)
        .or_else(|| at(row, "reason").as_str())
        .unwrap_or("no reason given");
    let resource =
        at(row, "error").get("details").and_then(|d| d.get("resource")).and_then(Value::as_str);
    let app = json!({"app": created, "creation": row});
    match cap::cap_of(code, reason, resource) {
        Some(found) => cap_refusal(found, now, request, app),
        None => failed(
            "cloud.start_failed",
            format!("the new machine's create failed: {reason}"),
            app,
            1,
        ),
    }
}

/// A failure after the chat started: the answer so far goes with it.
pub(crate) fn sent_failure(error: Value, answer: Value) -> Outcome {
    let message = at(&error, "message").as_str().unwrap_or("cloud exec failed");
    failed(
        "chat.unreachable",
        format!("the chat started, but its machine did not answer: {message}"),
        json!({"answer": answer, "app": error}),
        1,
    )
}

/// Prints the outcome and answers the exit code.
pub fn report(outcome: &Outcome, output: OutputMode) -> i32 {
    match outcome {
        Outcome::Failed { error, exit } => crate::host::print_local_error(error, output, *exit),
        Outcome::Done(answer) if output == OutputMode::Human => {
            match at(answer, "reply").as_str() {
                // Text from the machine: no terminal controls reach this terminal.
                Some(reply) => println!("{}", crate::host::sanitize_remote_text(reply)),
                None => {
                    let machine = at(answer, "machine_id").as_str().unwrap_or_default();
                    let on = match at(answer, "machine_name").as_str() {
                        Some(name) => format!("{name} (vm:{machine})"),
                        None => format!("vm:{machine}"),
                    };
                    println!(
                        "{} {} on {on}.",
                        if at(answer, "sent").as_bool() == Some(false) {
                            "Started"
                        } else {
                            "Sent to"
                        },
                        at(answer, "session_id").as_str().unwrap_or_default()
                    );
                }
            }
            eprintln!(
                "vm {}  session_id {}  tab_id {}",
                at(answer, "machine_id").as_str().unwrap_or_default(),
                at(answer, "session_id").as_str().unwrap_or_default(),
                at(answer, "tab_id").as_str().unwrap_or_default()
            );
            0
        }
        Outcome::Done(answer) => crate::host::print_local_success(answer, output),
    }
}
