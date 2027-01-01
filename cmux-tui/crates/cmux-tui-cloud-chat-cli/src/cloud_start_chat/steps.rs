use super::*;

/// Runs the steps (module docs) and answers the outcome. An answer on a machine this run made itself says
/// `new_machine: true`: its own `cloud new-machine`, or a `start-session --name` of the fresh name no machine had. A
/// failure after that says it in `details` (`machine_id`, `new_machine: true`). A caller (the start matrix) may
/// delete that machine as its own; no other answer is proof of that.
///
/// A step that answered after the `--timeout` deadline ends the run as that phase's timeout ([`Progress::late`]),
/// whatever it answered: one check here, after every step, instead of one after each call.
pub fn run(runner: &mut dyn Runner, request: &Request) -> Outcome {
    let began = runner.now();
    // `CMUX_CLOUD_FAULT` (start_fault.rs, unset by default): the probe's fault drill answers that class's error in
    // place of this start, so the table below is measured on it against production.
    let outcome = start_fault::take()
        .map_or_else(|| run_once(runner, request), |class| start_fault::error(class, request));
    // Every failure goes through the one recovery table (recover.rs): a new machine this run made that never came
    // up starts on a fresh one (fresh.rs), a machine still starting is started on again within the deadline, and
    // `--make-room` frees a machine at a cap. A class with no action is the person's, unchanged.
    let outcome = recover::recover(runner, request, began, outcome);
    // One trace id per start, from tap to first text (start_stages.rs `traced`).
    crate::host::start_stages_traced(crate::host::account_limit_explain_outcome(
        outcome,
        &request.agent,
    ))
}

/// Whether a machine step was refused because no such machine is left (an app action's `not_found` too).
pub(super) fn machine_gone(error: &Value) -> bool {
    matches!(
        at(error, "code").as_str(),
        Some("cloud.machine.not_found" | "vm_not_found" | "not_found")
    )
}

pub(super) fn run_once(runner: &mut dyn Runner, request: &Request) -> Outcome {
    let deadline = Deadline::of(request, runner.now());
    let (mut progress, began) = (Progress::default(), stage_marks::Began::now());
    let mut timed = Timed::new(runner);
    let mut outcome = steps(&mut timed, request, deadline, &mut progress);
    // Rollback follows a definitive refusal. Its receipt must survive a deadline crossed
    // during deletion, rather than suggesting the caller retry on a machine we just deleted.
    let rolled_back = matches!(&outcome, Outcome::Failed { error, .. }
        if error.pointer("/details/cleanup").is_some());
    if deadline.passed(&mut timed) && !rolled_back && !waited_out(&outcome) {
        outcome = progress.late(request);
        // The step the deadline passed in, by name, so a stall says where it stalled (cloud.start_pending's
        // message and `details.stopped_at`), never only that time ran out.
        if let (Some(stopped), Outcome::Failed { error, .. }) = (timed.stopped_at(), &mut outcome) {
            let step = at(&stopped, "step").as_str().unwrap_or_default().to_owned();
            let secs = at(&stopped, "running_ms").as_u64().unwrap_or_default() / 1000;
            if let Some(message) = error.get("message").and_then(Value::as_str) {
                let message = format!("{message} (stopped in `{step}`, {secs}s into it)");
                error["message"] = json!(message);
            }
            if let Some(details) = error.get_mut("details").and_then(Value::as_object_mut) {
                details.insert("stopped_at".to_owned(), stopped);
            }
        }
    }
    if let (Some(id), Outcome::Done(answer)) = (progress.made.as_deref(), &mut outcome)
        && at(answer, "machine_id").as_str() == Some(id)
    {
        answer.set("new_machine", json!(true));
    }
    // Where it ran, in `--on`'s words: `cmux chat --on cloud` lets cmux Cloud choose, and a script
    // reads the choice here rather than assuming a kind of place (chat_start.rs).
    if let Outcome::Done(answer) = &mut outcome
        && let Some(id) = at(answer, "machine_id").as_str().map(str::to_owned)
    {
        answer.set("placement", json!(format!("vm:{id}")));
    }
    // The stage trace (cmuxterm-hq#7415): each step's start and length, on a reply and on a failure alike.
    let stages = timed.stages();
    match &mut outcome {
        Outcome::Done(answer) => stage_marks::finish(&mut timed, request, answer, stages, &began),
        Outcome::Failed { error, .. } => {
            if let Some(details) = error.get_mut("details").and_then(Value::as_object_mut) {
                details.insert("stages_ms".to_owned(), stages);
                // A create still on its way: its id, and the name a rerun finds it by.
                if let Some(creation) = &progress.creation {
                    details.entry("creation_id").or_insert_with(|| json!(creation));
                    if let Some(name) = &progress.created {
                        details.entry("machine_name").or_insert_with(|| json!(name));
                    }
                }
                // A failure names its new machine for caller cleanup only when rollback has not deleted it.
                let deleted =
                    details.get("cleanup").and_then(|c| c.get("deleted")) == Some(&json!(true));
                // Unlike a same-name create already in flight, this run's accepted create
                // proves its provider choice. Recovery can safely pin that surviving machine.
                if progress.created.is_some() && !deleted {
                    details.insert("creation_accepted".to_owned(), json!(true));
                }
                if let Some(id) = progress.made.as_ref().filter(|_| !deleted) {
                    details.insert("machine_id".to_owned(), json!(id));
                    details.insert("new_machine".to_owned(), json!(true));
                }
            }
        }
    }
    outcome
}

/// The `stages_detail_ms` object a step's app answer carries: every clock's step, the machine's phases and the
/// total (an app that reports none, or a failed step: None).
pub(super) fn app_detail(ran: &Ran) -> Option<Value> {
    if ran.code != 0 || !ran.stdout.contains("stages_detail_ms") {
        return None;
    }
    step_result(ran).ok()?.get("stages_detail_ms").filter(|value| value.is_object()).cloned()
}

/// The `stages_ms` an app step answered with (on a success or in a failure's `details`): a list of
/// `{step, ms}`, as `cloud start-session` reports the app's own steps. Anything else is no split.
pub(super) fn app_stages(ran: &Ran) -> Option<Value> {
    let answer = match step_result(ran) {
        Ok(result) => result,
        Err(error) => error.get("details").cloned().unwrap_or(Value::Null),
    };
    answer.get("stages_ms").filter(|stages| stages.is_array()).cloned()
}

/// [`run`]'s steps; `progress` is what they got to. `--timeout` is one deadline from the start: the list, a new
/// machine, the start, the upload, the send and the wait each start only before it and get what is left
/// of it, never a `--timeout` of their own.
pub(super) fn steps(
    runner: &mut dyn Runner,
    request: &Request,
    deadline: Deadline,
    progress: &mut Progress,
) -> Outcome {
    let began = runner.now();
    // 1. Signed in, and the machine names in use.
    let mut listed = match step_result(&runner.cmux(&words(&["cloud", "list-machines", "--json"])))
    {
        Ok(listed) => listed,
        Err(error) => return app_failure(error),
    };
    if request.configures_machine() || !matches!(request.machine, Machine::Target(_)) {
        listed = loaded_list(runner, listed, deadline);
    }
    if listed.pointer("/account/signed_in") == Some(&Value::Bool(false)) {
        return failed(
            "cloud.signed_out",
            "cmux is signed out: run `cmux login`, then this command again",
            json!({"sign_in": "cmux login"}),
            1,
        );
    }
    if let Err(outcome) = on_account(request, &listed, None) {
        return outcome;
    }
    if let Err(outcome) = on_team(request, &listed) {
        return outcome;
    }
    // The folder's copy is estimated and decided (whole, first pass or seed) before any machine
    // exists: `--environment` makes one next, and `cloud start-session` may (Leo's 2026-11-10 start
    // at ~/Projects began a 20 GB copy after a machine was already leased).
    let estimate = request.from_folder.as_deref().map(|folder| runner.estimate(folder));
    // 2. The chat's machine: one made in --environment first, else the one asked for.
    // A `--cwd` on a machine that already exists may be a repository its bootstrap is still cloning
    // (`cloud new-machine --repo`): wait for the clone rather than fail "cwd is not a directory" (clone_wait.rs).
    let existing = match &request.machine {
        Machine::Target(id) => Some(id.clone()),
        Machine::Named(name) => at(&listed, "machines")
            .as_array()
            .into_iter()
            .flatten()
            .find(|row| at(row, "title").as_str() == Some(name.as_str()))
            .and_then(|row| at(row, "machine_id").as_str().map(str::to_owned)),
        Machine::New => None,
    };
    // `--environment` always makes a new machine (in_configuration refuses an existing name first), so it has
    // no folder of an earlier bootstrap to wait for. A `--name` still being made is waited on until it is
    // listed, then checked like any machine.
    if !request.configures_machine()
        && let Some(cwd) = &request.cwd
    {
        let machine = match (existing, &request.machine) {
            (Some(id), _) => Some(id),
            (None, Machine::Named(name)) => {
                match clone_wait::created(runner, request, name, deadline, &mut listed, began) {
                    Ok(id) => id,
                    Err(outcome) => return outcome,
                }
            }
            (None, _) => None,
        };
        if let Some(machine) = machine {
            // A wait that answers past the deadline is `run`'s late answer: it names the machine waited on.
            progress.machine = Some(Machine::Target(machine.clone()));
            if let Some(outcome) =
                clone_wait::wait(runner, request, &machine, cwd, deadline, &listed, began)
            {
                return outcome;
            }
        }
    }
    let mut wanted = request.machine.clone();
    if request.configures_machine() && deadline.passed(runner) {
        return out_of_time(request, &request.machine, Value::Null);
    }
    if request.snapshot.is_some() {
        match restored(runner, request, &listed, progress) {
            Ok(id) => {
                runner.stage("created");
                wanted = Machine::Target(id);
            }
            Err(outcome) => return outcome,
        }
    } else if request.configures_machine() {
        match in_configuration(runner, request, &listed, deadline, progress) {
            Ok(id) => {
                runner.stage("created");
                progress.made = Some(id.clone());
                progress.machine = Some(Machine::Target(id.clone()));
                wanted = Machine::Target(id);
            }
            Err(outcome) => return outcome,
        }
    }
    // A name whose create is still on its way (a rerun of a pending create): `start-session --name` does not
    // see it, so it would make a second machine.
    if let (None, Machine::Named(name)) = (&request.environment, &wanted)
        && let Err(outcome) = in_flight(&listed, name)
    {
        return outcome;
    }
    // The fresh name a new machine gets (no listed machine or create has it).
    let mut fresh = None;
    let machine = match &wanted {
        Machine::New => {
            let name = match unused_name(runner, &listed) {
                Ok(name) => name,
                Err(outcome) => return outcome,
            };
            fresh = Some(name.clone());
            Machine::Named(name)
        }
        other => other.clone(),
    };
    let own = fresh::own(fresh.as_ref(), request, &machine, &listed);
    progress.machine = Some(machine.clone());
    // A turn to wait on and no time left for it: nothing starts, and a machine made so far
    // is there for the same ask again.
    if deadline.passed(runner) {
        return out_of_time(request, &machine, Value::Null);
    }

    // 3. The machine and the chat.
    let mut start = vec!["cloud".to_owned(), "start-session".to_owned()];
    match &machine {
        Machine::Named(name) => start.extend(["--name".to_owned(), name.clone()]),
        Machine::Target(id) => start.extend(["--target".to_owned(), format!("machine:{id}")]),
        // Named above.
        Machine::New => {}
    }
    start.extend(["--agent".to_owned(), request.agent.clone()]);
    if let Some(model) = &request.model {
        start.extend(["--model".to_owned(), model.clone()]);
    }
    if let Some(connection) = &request.connection {
        start.extend(["--connection".to_owned(), connection.clone()]);
    }
    if let Some(cwd) = &request.cwd {
        start.extend(["--cwd".to_owned(), cwd.clone()]);
    }
    if let Some(folder) = &request.from_folder {
        start.extend(["--from-folder".to_owned(), folder.clone()]);
    }
    if request.no_focus {
        start.push("--no-focus".to_owned());
    }
    start.push("--json".to_owned());
    // On `own`, the start is bounded and a stuck machine is given up (fresh.rs); a
    // `--from-folder` start's copy runs inside the step, so only the app's own stuck answer counts there.
    // A machine still booting at the bound (a cold create: no spare) is waited on while it boots (fresh::Boot).
    let mut boot = own
        .as_ref()
        .filter(|_| request.from_folder.is_none())
        .map(|name| fresh::Boot::new(runner, name, deadline));
    let ran = match &mut boot {
        Some(boot) => {
            let until = boot.until;
            runner.cmux_by_unless(&start, until, &mut |runner| boot.later(runner))
        }
        None => runner.cmux(&start),
    };
    if let Some(name) = &own
        && let Some(stuck) = fresh::stuck(runner, &ran, boot.as_ref(), name, deadline)
    {
        return stuck;
    }
    let started = match step_result(&ran) {
        Ok(started) => started,
        Err(error) => {
            let asked = at(&error, "message").clone();
            let error = match &fresh {
                Some(name) => unmade_fresh_retry(runner, error, name, request),
                None => error,
            };
            let no_machine = progress.made.is_none() && at(&error, "message") != &asked;
            let refused = start_refused(error, &listed, request);
            // The rewritten retry already proves no machine has this run's fresh name.
            if no_machine {
                return refused;
            }
            return fresh::release_refused(
                runner,
                fresh.as_deref(),
                progress.made.as_deref(),
                refused,
                deadline,
            );
        }
    };
    if at(&started, "pending").as_bool() == Some(true) {
        return start_pending(runner, request, &machine, &started, &listed, deadline);
    }
    let (Some(machine_id), Some(session)) =
        (at(&started, "machine_id").as_str(), at(&started, "session_id").as_str())
    else {
        return failed(
            "cloud.start_incomplete",
            "cloud start-session answered without a machine_id and session_id",
            json!({"answer": started}),
            1,
        );
    };
    if fresh.is_some() && at(&started, "machine_name").as_str() == fresh.as_deref() {
        progress.made = Some(machine_id.to_owned());
    }
    crate::last_chat::remember(session, Some(machine_id));
    let mut answer = json!({
        "machine_id": machine_id,
        "machine_name": at(&started, "machine_name"),
        "target": format!("machine:{machine_id}"),
        "session_id": session,
        "workspace_id": at(&started, "workspace_id"),
        "tab_id": at(&started, "tab_id"),
        "host": at(&started, "host"),
        "agent": request.agent,
        "folder": folder_kind(request.cwd.as_deref(), request.from_folder.as_deref()),
        "follow_up": follow_ups(machine_id, session),
    });
    if let Some(cwd) = &request.cwd {
        answer.set("cwd", json!(cwd));
    }
    if let Some(model) = &request.model {
        answer.set("model", json!(model));
    }
    if let Some(effort) = &request.effort {
        answer.set("effort", json!(effort));
    }
    if let Some(mode) = &request.mode {
        answer.set("mode", json!(mode));
    }
    if let Some(estimate) = estimate {
        answer.set("estimate", estimate);
    }
    // How the machine came (a warm spare, made fresh, or one that already existed), when the start said:
    // a lane's readback proves a spare claim from it (direct.rs `spare_origin`).
    if let Some(origin) = started.get("machine_origin").filter(|v| v.is_object()) {
        answer.set("machine_origin", origin.clone());
    }
    progress.machine = Some(Machine::Target(machine_id.to_owned()));
    progress.chat = Some((machine_id.to_owned(), session.to_owned(), answer.clone()));
    // With `--account`: the machine is that account's before anything is sent to it. A refusal names
    // the account the app is on (`app_account`); start-chat deletes nothing, since it cannot prove it
    // made the machine: the caller (a Run's cleanup) deletes its own machine by its own name there.
    if let Err(outcome) = machine_on_account(runner, request, machine_id, deadline) {
        return outcome;
    }
    // The composer's effort and mode picks go on the session before anything is sent to it. A start with a prompt
    // and no `--name` sends them in the prompt's own link round trip ([`send_prompt`]); `--name` (named by the same
    // exec) or no prompt sets them here.
    let tab = internal::chat_tab(&started);
    if request.chat_name.is_some() || request.prompt.is_none() {
        match apply_settings(runner, request, machine_id, session, tab, &answer, deadline) {
            Err(outcome) => return outcome,
            Ok(applied) => {
                if let Some(route) = applied.route {
                    answer.set("settings_route", json!(route));
                }
                if let Some(name) = applied.chat_name {
                    answer.set("chat_name", json!(name));
                    progress.chat =
                        Some((machine_id.to_owned(), session.to_owned(), answer.clone()));
                }
            }
        }
    }
    // `--repo`: the clone, and the chat in it, before anything is sent (in_clone).
    let (session, tab) = match &request.repo {
        Some(repo) => match in_clone(runner, machine_id, session, repo, &mut answer, deadline) {
            Ok(moved) => {
                progress.chat = Some((machine_id.to_owned(), moved.clone(), answer.clone()));
                crate::last_chat::remember(&moved, Some(machine_id));
                (moved, None)
            }
            Err(outcome) => return outcome,
        },
        None => (session.to_owned(), internal::chat_tab(&started)),
    };
    let session = session.as_str();
    // `--topic`: claimed on the machine before its first prompt goes (chat_start/topic.rs).
    crate::chat_start::topic::claim(
        runner,
        request.topic.as_deref(),
        machine_id,
        session,
        &mut answer,
    );

    let Some(prompt) = request.prompt.as_deref() else {
        // No prompt: the chat is ready once start-session returned; `--wait` has no turn to wait on.
        let ready_ms = runner.now().saturating_duration_since(began).as_millis();
        answer.set("sent", json!(false));
        answer.set("ready_ms", json!(u64::try_from(ready_ms).unwrap_or(u64::MAX)));
        // The chat tab's handle on the machine's daemon, for a caller that attaches to it (the carrier fault drill).
        internal::keep_chat_tab(&mut answer, &started);
        // A chat with no `--cwd` (a fresh folder, or a copy of a Mac folder) runs where the machine put
        // it: one read says where, as the send's own exec does with a prompt. Before the deadline only;
        // a read that fails leaves the answer without `cwd`, never fails a chat that started.
        if request.cwd.is_none()
            && !deadline.passed(runner)
            && let Ok(listed) = exec(runner, machine_id, &format!("{GUEST_PRELUDE}{SESSION_CWD}"))
            && let Some(cwd) = session_cwd(sections(&listed).get("cwd"), session)
        {
            answer.set("cwd", json!(cwd));
        }
        return Outcome::Done(answer);
    };
    // start-session answered after the deadline: the chat is there, and nothing is sent to it.
    if deadline.passed(runner) {
        return out_of_time(request, &Machine::Target(machine_id.to_owned()), answer);
    }
    send_prompt(
        runner,
        request,
        machine_id,
        session,
        (prompt, answer, tab, false),
        deadline,
        progress,
    )
}

/// The answer for a start the app answered `pending` for: where it is stuck, and the same command again to keep
/// waiting, or a new machine when this one will not come up. A machine a cap failed names the account's machines
/// and how to make room ([`cap`]). Past the deadline the machine list is not read for the stage.
pub(super) fn start_pending(
    runner: &mut dyn Runner,
    request: &Request,
    machine: &Machine,
    started: &Value,
    listed: &Value,
    deadline: Deadline,
) -> Outcome {
    let again = again_command(request, machine);
    let stage = if deadline.passed(runner) {
        StartStage {
            machine_id: at(started, "machine_id").as_str().map(str::to_owned),
            unread: true,
            reason: Some("--timeout ran out before it was read".to_owned()),
            ..StartStage::default()
        }
    } else {
        start_stage(runner, started)
    };
    let capped = stage
        .reason
        .as_deref()
        .filter(|_| stage.is_final())
        .and_then(|why| cap::cap_of("", why, None));
    if let Some(found) = capped {
        let (message, mut details) = cap::at_cap(found, listed, |id| {
            again_command(request, &Machine::Target(id.to_owned()))
        });
        if let Some(fields) = details.as_object_mut() {
            fields.insert("reason".to_owned(), json!(stage.reason));
        }
        return failed(cap::code_of(found), message, details, 1);
    }
    if stage.is_final() {
        return failed(
            "cloud.start_failed",
            format!(
                "the machine failed to start ({}); running the command again will not help. \
                 Start a new one: {}",
                stage.describe(),
                again_command(request, &Machine::New)
            ),
            json!({"stage": stage.json(), "machine_name": at(started, "machine_name"),
                   "machine_id": stage.machine_id.map_or_else(|| at(started, "machine_id").clone(), Value::String),
                   "app": at(started, "text")}),
            1,
        );
    }
    failed(
        "cloud.start_pending",
        format!(
            "the machine is still starting (stuck at: {}{}); the chat opens in its workspace when it is up. \
             Run the same command again to keep waiting: {again}",
            stage.describe(),
            request
                .from_folder
                .as_ref()
                .map_or_else(String::new, |dir| format!(", or copying {dir} to it"))
        ),
        json!({"again": again, "machine_name": at(started, "machine_name"),
               "machine_id": stage.machine_id.clone().map_or_else(|| at(started, "machine_id").clone(), Value::String),
               "stage": stage.json(), "app": at(started, "text")}),
        75,
    )
}

/// `--account`'s check of one `cloud list-machines` answer: the app is signed in to that account
/// and, with `machine`, its list shows that machine. `Err` is the refusal; a list without the
/// machine is `Ok(false)`, to read again.
pub(super) fn on_account(
    request: &Request,
    listed: &Value,
    machine: Option<&str>,
) -> Result<bool, Outcome> {
    let Some(want) = request.account.as_deref() else { return Ok(true) };
    let now = cmux_cloud_api::sandbox::account_scope(listed);
    if now.as_deref() != Some(want) {
        return Err(failed(
            "cloud.account_changed",
            format!(
                "the cmux app is signed in to {}, not {want}: nothing is sent",
                now.as_deref().unwrap_or("no Cloud account")
            ),
            json!({"account": want, "app_account": now, "machine_id": machine}),
            1,
        ));
    }
    let Some(machine) = machine else { return Ok(true) };
    let rows = listed.get("machines").and_then(Value::as_array).into_iter().flatten();
    Ok(rows.into_iter().any(|row| at(row, "machine_id").as_str() == Some(machine)))
}

/// How many times [`machine_on_account`] reads the list for a machine it does not show yet.
pub(super) const ACCOUNT_READS: u32 = 5;

/// With `--account`, after the start and before the send: the app is still on that account and its
/// list shows `machine_id`, so the prompt reaches only that account's machine. A list that does
/// not show it yet is read again, at most [`ACCOUNT_READS`] times, a second apart, before `deadline`.
pub(super) fn machine_on_account(
    runner: &mut dyn Runner,
    request: &Request,
    machine_id: &str,
    deadline: Deadline,
) -> Result<(), Outcome> {
    if request.account.is_none() {
        return Ok(());
    }
    for read in 0..ACCOUNT_READS {
        if read > 0 {
            if deadline.passed(runner) {
                break;
            }
            runner.pause(Duration::from_secs(1));
        }
        let listed = match step_result(&runner.cmux(&words(&["cloud", "list-machines", "--json"])))
        {
            Ok(listed) => listed,
            Err(error) => return Err(app_failure(error)),
        };
        if on_account(request, &listed, Some(machine_id))? {
            return Ok(());
        }
    }
    Err(failed(
        "cloud.account_changed",
        format!("the account's machine list does not show {machine_id}: nothing is sent"),
        json!({"account": request.account, "machine_id": machine_id}),
        1,
    ))
}

/// Step 4, the prompt to `session` on `machine_id`: inside the command when it fits there, else from
/// a file on the machine; then, with `--wait`, its turn (step 5). `answer` is the answer so far. Each
/// step starts only before `deadline`, as in [`steps`].
pub(super) fn send_prompt(
    runner: &mut dyn Runner,
    request: &Request,
    machine_id: &str,
    session: &str,
    (prompt, mut answer, tab, one_exec): (&str, Value, Option<u64>, bool),
    deadline: Deadline,
    progress: &mut Progress,
) -> Outcome {
    let chat = Machine::Target(machine_id.to_owned());
    // No upload and no send once the deadline has passed, whichever command came here.
    if deadline.passed(runner) {
        return progress.out_of_time(request, &chat, answer);
    }
    // `--effort` and `--mode` on a chat this run started (`one_exec` is a send to a running chat): set before the
    // prompt, never after it. A `--name` start set them already, in the exec that named it ([`steps`]).
    let settings =
        if one_exec || request.chat_name.is_some() { Vec::new() } else { link_settings(request) };
    let mut settings_set = settings.is_empty();
    // The tab a settings-only link round trip may still use: none once the link was tried with the prompt.
    let mut settings_tab = tab;
    // A chat this run started has its tab on the machine's daemon, and the app already holds the link to it: the
    // settings and the prompt go there in one round trip, with no `cloud exec` (two processes on the machine).
    // Anything the link refuses before the prompt is in goes the exec way below, its settings first.
    if let Some(tab) =
        tab.filter(|_| prompt.len() <= link_wait::PROMPT_BYTES && !prompt.trim().is_empty())
    {
        progress.sending = true;
        let mut sending = answer.clone();
        sending.set("sent", json!(true));
        progress.chat = Some((machine_id.to_owned(), session.to_owned(), sending));
        runner.stage("send");
        settings_tab = None;
        let sent = send_over_link(runner, machine_id, tab, &settings, Some(prompt), deadline);
        // The prompt frame went only once every setting was taken.
        if !settings.is_empty() && !matches!(sent, Err(link_wait::SendFailure::NotSent(_))) {
            settings_set = true;
            answer.set("settings_route", json!("link"));
        }
        match sent {
            Ok(()) => {
                runner.stage("sent");
                answer.set("sent", json!(true));
                answer.set("send_route", json!("link"));
                if !request.wait {
                    return Outcome::Done(answer);
                }
                // A chat this run just started has no turn before this one.
                return wait_turn(
                    runner,
                    request,
                    machine_id,
                    session,
                    (0, Some(tab), None),
                    answer,
                    deadline,
                );
            }
            // The link took the frame and answered nothing: one read of the chat settles it ([`link_send_landed`]).
            Err(link_wait::SendFailure::Unsure(reason)) => {
                match link_send_landed(runner, machine_id, session, &reason, &mut answer, deadline)
                {
                    Some(true) if !request.wait => return Outcome::Done(answer),
                    Some(true) => {
                        let start = (0, None, None);
                        return wait_turn(
                            runner, request, machine_id, session, start, answer, deadline,
                        );
                    }
                    Some(false) => progress.sending = false,
                    None => {
                        return failed(
                            "chat.send_failed",
                            format!("the prompt may not have reached the chat: {reason}"),
                            json!({"answer": answer}),
                            1,
                        );
                    }
                }
            }
            // Why the link did not take it, in the answer (cmux#73990: every Cloud start's link send was refused and
            // nothing said why; the exec route then cost 2-12 s more).
            Err(link_wait::SendFailure::NotSent(reason)) => {
                answer.set("link_unsent", json!(crate::host::sanitize_remote_text(&reason)));
                progress.sending = false;
            }
        }
    }
    // Settings the link did not set (no tab, a refusal) or a prompt too long for it: set before the exec send.
    if !settings_set {
        let set =
            apply_settings(runner, request, machine_id, session, settings_tab, &answer, deadline);
        match set {
            Ok(applied) => {
                if let Some(route) = applied.route {
                    answer.set("settings_route", json!(route));
                }
            }
            Err(outcome) => return outcome,
        }
        if deadline.passed(runner) {
            return progress.out_of_time(request, &chat, answer);
        }
    }
    let quoted = shell_quote(prompt);
    // With `--wait` to a chat whose turn is not pushed over the link (one this run did not start: no tab),
    // the send's own exec waits for its turn too ([`turn_wait_script`]), so a short turn costs one Cloud
    // round trip. The baseline is then `@@before`, since the wait's own `@@history` follows.
    let first_wait = request.wait && one_exec && tab.is_none();
    // The exec's whole slice runs from its first command (`$e`): the send, its `acp ls` and the
    // history read spend it first, and the wait gets only what is left. With less than a second left the exec
    // skips its wait and the later reads in [`wait_turn`] take over, so a slow send never runs the exec past the
    // Cloud's own 25 s limit (a killed exec would report a delivered prompt as a send failure).
    let budget = if first_wait {
        deadline.bound(runner, Duration::from_secs(WAIT_SLICE_SECONDS)).as_secs()
    } else {
        0
    };
    let (clock, then_wait) = if budget == 0 {
        (String::new(), String::new())
    } else {
        (
            format!("e=$(( $(date +%s) + {budget} )); "),
            format!(
                "s=$(( e - $(date +%s) )); if [ \"$x\" = 0 ] && [ \"$s\" -ge 1 ]; then {}; fi",
                sent_turn_wait_script(session)
            ),
        )
    };
    let before = if then_wait.is_empty() { "history" } else { "before" };
    let baseline_read = baseline_read(one_exec, before, session);
    // The uploaded prompt's file, when the prompt went to a file.
    let mut uploaded = None;
    let send = if quoted.len() <= INLINE_PROMPT_BYTES {
        format!(
            "{clock}{GUEST_PRELUDE}{baseline_read}echo @@send; \
             printf '%s' {quoted} | \"$c\" acp send --no-wait {sid} - 2>&1; x=$?; echo \"@@exit $x\"; \
             {SESSION_CWD}{then_wait}",
            sid = shell_quote(session),
        )
    } else {
        let file = match upload_prompt(runner, machine_id, session, prompt.as_bytes(), deadline) {
            Ok(file) => file,
            Err(error) if at(&error, "code").as_str() == Some(OUT_OF_TIME) => {
                return progress.out_of_time(request, &chat, answer);
            }
            Err(error) => {
                return failed(
                    "chat.send_failed",
                    format!(
                        "the prompt did not reach the chat's machine: {}",
                        at(&error, "message").as_str().unwrap_or("cloud exec failed")
                    ),
                    json!({"answer": answer, "app": error}),
                    1,
                );
            }
        };
        // The last piece answered after the deadline: the file stays unsent (it is this run's own, mode 0600).
        if deadline.passed(runner) {
            return progress.out_of_time(request, &chat, answer);
        }
        uploaded = Some(file.clone());
        format!(
            "{clock}{GUEST_PRELUDE}{file}{baseline_read}\
             echo @@send; \"$c\" acp send --no-wait {sid} - < \"$f\" 2>&1; x=$?; echo \"@@exit $x\"; \
             rm -f \"$f\"; {SESSION_CWD}{then_wait}",
            sid = shell_quote(session),
        )
    };
    // From here the prompt may reach the machine, whatever the exec answers.
    progress.sending = true;
    let mut sending = answer.clone();
    sending.set("sent", json!(true));
    progress.chat = Some((machine_id.to_owned(), session.to_owned(), sending));
    runner.stage("send");
    let sent = match exec(runner, machine_id, &send) {
        Ok(stdout) => {
            runner.stage("sent");
            stdout
        }
        Err(error) => {
            // Refused before it started: the uploaded prompt does not stay on the machine. Any other
            // failure (no answer) may be a send still reading the file, so the file stays.
            if let Some(file) = uploaded.as_ref().filter(|_| refused_before_start(&error)) {
                remove_prompt_file(runner, machine_id, file, deadline);
            }
            return sent_failure(error, answer);
        }
    };
    let reported = sections(&sent);
    let baseline =
        last_turn(reported.get("before").or(reported.get("history"))).map_or(0, |turn| turn.seq);
    progress.baseline = Some(baseline);
    if reported.get("exit").map(String::as_str).map(str::trim) != Some("0") {
        let output = reported.get("send").cloned().unwrap_or_default();
        return failed(
            "chat.send_failed",
            format!("the prompt did not reach the chat: {}", output.trim()),
            json!({"answer": answer}),
            1,
        );
    }
    answer.set("sent", json!(true));
    if let Some(cwd) = session_cwd(reported.get("cwd"), session) {
        answer.set("cwd", json!(cwd));
    }
    if let Some(delivery) = reported.get("send").map(|text| text.trim()).filter(|t| !t.is_empty()) {
        answer.set("delivery", json!(delivery));
    }
    if !request.wait {
        // The newest turn before this send: `cloud chat status --after` tells this prompt's turn from an older one.
        answer.set("after", json!(baseline));
        return Outcome::Done(answer);
    }
    // The send's exec already waited ([`turn_wait_script`]): its answer is the wait's first read.
    let first = reported.contains_key("wait").then_some(reported);
    if first.is_some() {
        answer.set("wait_route", json!("send"));
    }
    wait_turn(runner, request, machine_id, session, (baseline, tab, first), answer, deadline)
}
