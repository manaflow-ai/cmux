use super::*;

/// No prompt: start-session alone, with or without --wait (there is no turn to wait on). No new-machine
/// first, no exec: the answer is the chat's ids, how long it took to be ready, and how to send
/// the first message.
#[test]
pub(super) fn without_a_prompt_it_starts_the_chat_and_sends_nothing() {
    for wait in [false, true] {
        let mut fake = Fake::new(vec![
            signed_in(),
            started(),
            exec_out(
                "@@cwd\n{\"sessions\":[{\"sessionId\":\"sess-1\",\"cwd\":\"/home/cmux/chats/peer-7\"}]}\n",
            ),
        ]);
        let mut words = vec![];
        if wait {
            words.push("--wait");
        }
        let Outcome::Done(answer) = run(&mut fake, &request(&words)) else {
            panic!("{:?}", fake.ran)
        };
        assert_eq!(
            fake.ran[..2],
            [
                strings(&["cloud", "list-machines", "--json"]),
                strings(&[
                    "cloud",
                    "start-session",
                    "--name",
                    "chat-fresh",
                    "--agent",
                    "claude",
                    "--json"
                ]),
            ]
        );
        // A folderless start with no prompt still says where the chat runs (review #39939 F1): one read
        // of the machine's sessions, after the chat is ready, so `ready_ms` does not count it.
        assert_eq!(fake.ran.len(), 3, "{:?}", fake.ran);
        assert!(
            fake.ran[2][5].contains("acp ls --live --machine local --json --fields sessionId,cwd")
        );
        assert!(!fake.ran[2][5].contains("acp send"), "nothing is sent: {}", fake.ran[2][5]);
        assert_eq!(answer["cwd"], "/home/cmux/chats/peer-7");
        assert_eq!(answer["folder"], "fresh");
        for (key, value) in [
            ("machine_id", "vm-1"),
            ("machine_name", "chat-fresh"),
            ("target", "machine:vm-1"),
            ("session_id", "sess-1"),
            ("workspace_id", "ws_1"),
            ("tab_id", "tab-1"),
            ("agent", "claude"),
        ] {
            assert_eq!(answer[key], value, "{key}");
        }
        assert_eq!(answer["sent"], false);
        // Two steps of the fake's five seconds each, from the command's start.
        assert_eq!(answer["ready_ms"], 10_000);
        assert!(answer.get("reply").is_none());
        // The first message, by the chat's session (#37477's `cmux chat send`).
        assert_eq!(answer["follow_up"]["send"], json!("cmux chat send sess-1 'PROMPT' --wait"));
    }
}

/// With `--environment` the chat's machine is made first, in that environment (`cloud new-machine --name
/// --environment`, a fresh name without `--name`), and the chat starts on it with `start-session --target`.
#[test]
pub(super) fn an_environment_makes_the_chats_machine_in_it_first() {
    let new_machine = |extra: &[&str]| {
        let mut words = strings(&["cloud", "new-machine"]);
        words.extend(strings(extra));
        words.push("--json".to_owned());
        words
    };
    let on_vm_1 = strings(&[
        "cloud",
        "start-session",
        "--target",
        "machine:vm-1",
        "--agent",
        "claude",
        "--json",
    ]);
    // No --wait: new-machine, then start-session on it, then the send.
    let mut fake = Fake::new(vec![
        signed_in(),
        made(),
        started(),
        exec_out("@@history\n{\"turns\":[]}\n@@send\nd\n@@exit 0\n"),
    ]);
    let asked = request(&["--prompt", "x", "--environment", "python-dev"]);
    let Outcome::Done(answer) = run(&mut fake, &asked) else { panic!("{:?}", fake.ran) };
    assert_eq!(answer["machine_id"], "vm-1");
    assert_eq!(fake.ran[1], new_machine(&["--name", "chat-fresh", "--environment", "python-dev"]));
    assert_eq!(fake.ran[2], on_vm_1);
    assert_eq!(fake.ran.len(), 4);
    // No prompt: new-machine and start-session, then the read of where the chat runs.
    let mut fake = Fake::new(vec![signed_in(), made(), started(), exec_out("@@cwd\n[]\n")]);
    let Outcome::Done(answer) = run(&mut fake, &request(&["--environment", "env_1", "--wait"]))
    else {
        panic!("{:?}", fake.ran)
    };
    assert_eq!(answer["sent"], false);
    assert_eq!(fake.ran[1], new_machine(&["--name", "chat-fresh", "--environment", "env_1"]));
    assert_eq!(fake.ran[2], on_vm_1);
    assert_eq!(fake.ran.len(), 4);
    assert!(answer.get("cwd").is_none(), "an unread folder is left out: {answer}");
    // --wait with a prompt: the chat on the machine made in the environment, its turn waited on, and no
    // second machine.
    let mut fake = Fake::new(vec![
        signed_in(),
        made(),
        started(),
        exec_out("@@history\n{\"turns\":[]}\n@@send\nd\n@@exit 0\n"),
        exec_out(
            "@@wait 0\n@@history\n{\"turns\":[{\"seq\":1,\"status\":\"completed\",\"endedAt\":9}]}\n\
             @@last\n{\"replies\":[\"4\"]}\n@@lastexit 0\n",
        ),
    ]);
    let asked = request(&["--prompt", "x", "--environment", "env_1", "--wait"]);
    let Outcome::Done(answer) = run(&mut fake, &asked) else { panic!("{:?}", fake.ran) };
    assert_eq!(answer["reply"], "4");
    assert_eq!(fake.ran[1], new_machine(&["--name", "chat-fresh", "--environment", "env_1"]));
    assert_eq!(fake.ran[2], on_vm_1);
    assert_eq!(fake.ran.iter().filter(|step| step[1] == "new-machine").count(), 1);
    assert_eq!(fake.ran.len(), 5);
    // --name of no machine yet: that name, in the environment.
    let mut fake = Fake::new(vec![signed_in(), made(), started(), exec_out("@@cwd\n[]\n")]);
    let asked = request(&["--name", "py-1", "--environment", "env_1"]);
    let Outcome::Done(_) = run(&mut fake, &asked) else { panic!("{:?}", fake.ran) };
    assert_eq!(fake.ran[1], new_machine(&["--name", "py-1", "--environment", "env_1"]));
}

#[test]
pub(super) fn an_environment_for_a_machine_that_exists_or_is_still_being_made_says_so() {
    // `dev` exists already: its environment is set, so nothing runs.
    let mut fake = Fake::new(vec![signed_in()]);
    let asked = request(&["--name", "dev", "--environment", "env_1", "--prompt", "x"]);
    let Outcome::Failed { error, exit } = run(&mut fake, &asked) else { panic!() };
    assert_eq!((error["code"].as_str(), exit), (Some("usage.invalid"), 2));
    assert_eq!(fake.ran.len(), 1);
    // The app's create answered pending: no second machine, and how to go on.
    let mut fake = Fake::new(vec![
        signed_in(),
        ok(json!({"pending": true, "name": "chat-9", "status": "creating"})),
    ]);
    let Outcome::Failed { error, exit } = run(&mut fake, &request(&["--environment", "env_1"]))
    else {
        panic!()
    };
    assert_eq!((error["code"].as_str(), exit), (Some("cloud.start_pending"), 75));
    assert_eq!(fake.ran.len(), 2);
    // The app refused the environment (an unknown name): its refusal is the answer.
    let refused = Ran {
        code: 1,
        stderr: json!({"code": "invalid_params", "message": "No Cloud environment is named nope."})
            .to_string(),
        ..Ran::default()
    };
    let mut fake = Fake::new(vec![signed_in(), refused]);
    let Outcome::Failed { error, .. } = run(&mut fake, &request(&["--environment", "nope"])) else {
        panic!()
    };
    assert!(error["message"].as_str().unwrap().contains("nope"));
    assert_eq!(fake.ran.len(), 2);
}

/// Enough answers of `listed` for every read of [`loaded_list`]'s wait (a step takes 5 s in [`Fake`]).
pub(super) fn unloaded_lists(listed: Value) -> Vec<Ran> {
    (0..LIST_LOAD_WAIT.as_secs()).map(|_| ok(listed.clone())).collect()
}

/// Whether every step the run took was a read of the machine list: nothing was started or made.
pub(super) fn only_lists(fake: &Fake) -> bool {
    fake.ran.iter().all(|step| step.get(1).map(String::as_str) == Some("list-machines"))
}

/// An app just launched answers its machine list `loaded: false` until its first read lands (the
/// production chat probe on 2026-11-14 got `cloud.list_unread` right after sign-in). start-chat reads it
/// again, [`LIST_LOAD_POLL`] apart, and starts once it is loaded; a list still unread after
/// [`LIST_LOAD_WAIT`] (or `--timeout`) is `cloud.list_unread` with nothing started; a signed-out list is
/// not waited for.
#[test]
pub(super) fn a_machine_list_the_app_loads_late_is_waited_for_within_its_bound() {
    let unloaded = json!({"account": {"signed_in": true}, "loaded": false, "machines": []});
    let mut fake = Fake::new(vec![
        ok(unloaded.clone()),
        ok(unloaded.clone()),
        signed_in(),
        started(),
        exec_out("@@cwd\n"),
    ]);
    let outcome = run(&mut fake, &request(&[]));
    assert!(matches!(outcome, Outcome::Done(_)), "{outcome:?}: {:?}", fake.ran);
    let verbs: Vec<&str> = fake.ran.iter().map(|step| step[1].as_str()).collect();
    assert_eq!(verbs[..4], ["list-machines", "list-machines", "list-machines", "start-session"]);
    assert_eq!(fake.paused, LIST_LOAD_POLL * 2);

    // Never loaded: refused once the wait is over. It ends within the first read, the wait, and one
    // read started just before the wait ran out (5 s each in `Fake`).
    let mut fake = Fake::new(unloaded_lists(unloaded.clone()));
    let began = fake.clock;
    let Outcome::Failed { error, exit } = run(&mut fake, &request(&[])) else {
        panic!("{:?}", fake.ran)
    };
    assert_eq!((error["code"].as_str(), exit), (Some("cloud.list_unread"), 75));
    assert!(only_lists(&fake), "{:?}", fake.ran);
    assert!(fake.ran.len() > 2, "read again: {:?}", fake.ran);
    assert!(
        fake.clock - began <= LIST_LOAD_WAIT + Duration::from_secs(10),
        "{:?}",
        fake.clock - began
    );

    // `--timeout` shorter than the wait bounds it.
    let mut fake = Fake::new(unloaded_lists(unloaded));
    let began = fake.clock;
    let asked = request(&["--prompt", "x", "--wait", "--timeout", "12"]);
    let Outcome::Failed { .. } = run(&mut fake, &asked) else { panic!("{:?}", fake.ran) };
    assert!(only_lists(&fake), "{:?}", fake.ran);
    assert!(fake.clock - began <= Duration::from_secs(12 + 5), "{:?}", fake.clock - began);

    // Signed out: no wait, the sign-in refusal at once.
    let mut fake = Fake::new(vec![ok(json!({"account": {"signed_in": false}, "loaded": false}))]);
    let Outcome::Failed { error, .. } = run(&mut fake, &request(&[])) else { panic!() };
    assert_eq!(error["code"], "cloud.signed_out");
    assert_eq!(fake.ran.len(), 1);
}

/// `--environment` with `--name` makes a machine of that name only when the app's list says none exists
/// and none is on its way: a list the app has not loaded yet says nothing, and a create of that name still
/// in flight (a first run that answered pending, or another start) is joined as pending or refused, never
/// made a second time.
#[test]
pub(super) fn an_environment_never_makes_a_second_machine_of_its_name() {
    let asked = request(&["--name", "py-1", "--environment", "env_1", "--prompt", "x"]);
    // The list is still not loaded past its wait: no create.
    let mut fake = Fake::new(unloaded_lists(
        json!({"account": {"signed_in": true}, "loaded": false, "machines": [], "creating": []}),
    ));
    let Outcome::Failed { error, exit } = run(&mut fake, &asked) else { panic!("{:?}", fake.ran) };
    assert_eq!((error["code"].as_str(), exit), (Some("cloud.list_unread"), 75));
    assert_eq!(error["details"]["machine_name"], "py-1");
    assert!(only_lists(&fake), "no new-machine on a list that says nothing: {:?}", fake.ran);
    // A create of that name is on its way: pending, and no second create.
    let mut fake = Fake::new(vec![ok(json!({"account": {"signed_in": true}, "loaded": true,
        "machines": [{"title": "dev"}], "creating": [{"name": "py-1", "status": "creating"}]}))]);
    let Outcome::Failed { error, exit } = run(&mut fake, &asked) else { panic!("{:?}", fake.ran) };
    assert_eq!((error["code"].as_str(), exit), (Some("cloud.start_pending"), 75));
    assert!(error["message"].as_str().unwrap().contains("py-1"));
    assert_eq!(fake.ran.len(), 1);
    // Its create failed and waits in cmux for Retry: refused, not made again beside it.
    let mut fake =
        Fake::new(vec![ok(json!({"account": {"signed_in": true}, "loaded": true, "machines": [],
        "creating": [{"name": "py-1", "status": "failed", "reason": "quota"}]}))]);
    let Outcome::Failed { error, exit } = run(&mut fake, &asked) else { panic!("{:?}", fake.ran) };
    assert_eq!((error["code"].as_str(), exit), (Some("cloud.start_failed"), 1));
    assert!(error["message"].as_str().unwrap().contains("quota"));
    assert_eq!(fake.ran.len(), 1);
    // Another name's create on its way, on a loaded list: this one is made.
    let mut fake = Fake::new(vec![
        ok(json!({"account": {"signed_in": true}, "loaded": true, "machines": [],
            "creating": [{"name": "other", "status": "creating"}]})),
        made(),
        started(),
        exec_out("@@history\n{\"turns\":[]}\n@@send\nd\n@@exit 0\n"),
    ]);
    let Outcome::Done(_) = run(&mut fake, &asked) else { panic!("{:?}", fake.ran) };
    assert_eq!(&fake.ran[1][..2], &strings(&["cloud", "new-machine"]));
}

#[test]
pub(super) fn a_signed_out_app_says_how_to_sign_in() {
    let mut fake = Fake::new(vec![ok(json!({"account": {"signed_in": false}, "machines": []}))]);
    let Outcome::Failed { error, exit } = run(&mut fake, &request(&["--prompt", "x"])) else {
        panic!()
    };
    assert_eq!((error["code"].as_str(), exit), (Some("cloud.signed_out"), 1));
    assert!(error["message"].as_str().unwrap().contains("cmux login"));
}

#[test]
pub(super) fn a_pending_machine_names_the_command_that_waits_on() {
    let mut fake = Fake::new(vec![
        signed_in(),
        ok(json!({"pending": true, "machine_name": "chat-fresh", "text": "still starting"})),
        ok(
            json!({"machines": [{"title": "chat-fresh", "machine_id": "vm-9", "status": "provisioning"}]}),
        ),
    ]);
    // A name no machine has: `start-session --name` makes it. `--timeout 20` leaves no time for the recovery
    // table's rerun (recover.rs), so the pending answer itself is what comes back.
    let asked = request(&["--prompt", "x", "--name", "chat-fresh", "--wait", "--timeout", "20"]);
    let Outcome::Failed { error, exit } = run(&mut fake, &asked) else { panic!() };
    assert_eq!((error["code"].as_str(), exit), (Some("cloud.start_pending"), 75));
    assert_eq!(
        error["details"]["again"],
        "cmux cloud start-chat --name chat-fresh --prompt TEXT --wait --json"
    );
    assert_eq!(error["details"]["machine_id"], "vm-9");
    assert_eq!(error["details"]["stage"]["status"], "provisioning");
    assert!(error["message"].as_str().unwrap().contains("stuck at: the machine is provisioning"));
    assert_eq!(fake.ran.last().unwrap(), &strings(&["cloud", "list-machines", "--json"]));
}

#[test]
pub(super) fn a_pending_start_on_a_running_machine_names_the_link_wait() {
    let mut fake = Fake::new(vec![
        signed_in(),
        ok(json!({"pending": true, "machine_id": "vm-9", "text": "still starting"})),
        ok(
            json!({"machines": [{"title": "chat-fresh", "machine_id": "vm-9", "status": "running"}]}),
        ),
    ]);
    let Outcome::Failed { error, exit } =
        run(&mut fake, &request(&["--prompt", "x", "--target", "machine:vm-9"]))
    else {
        panic!()
    };
    assert_eq!(exit, 75);
    assert!(
        error["message"].as_str().unwrap().contains("waiting for the link to its agent daemon")
    );
}

#[test]
pub(super) fn a_pending_start_on_a_machine_not_listed_yet_says_so() {
    let mut fake = Fake::new(vec![
        signed_in(),
        ok(json!({"pending": true, "machine_name": "chat-fresh", "text": "still starting"})),
        ok(
            json!({"machines": [], "creating": [{"creation_id": "c-1", "name": "chat-fresh", "status": "creating"}]}),
        ),
    ]);
    let Outcome::Failed { error, .. } = run(&mut fake, &request(&["--prompt", "x"])) else {
        panic!()
    };
    assert!(error["message"].as_str().unwrap().contains("the create request is still in flight"));
    assert_eq!(error["details"]["stage"]["listed"], false);
}

#[test]
pub(super) fn a_pending_start_whose_machine_failed_is_final() {
    let mut fake = Fake::new(vec![
        signed_in(),
        ok(json!({"pending": true, "machine_name": "chat-fresh", "text": "still starting"})),
        ok(
            json!({"machines": [], "creating": [{"creation_id": "c-1", "name": "chat-fresh", "status": "failed",
                                                "reason": "snapshot capture is still being confirmed"}]}),
        ),
    ]);
    let Outcome::Failed { error, exit } = run(&mut fake, &request(&["--prompt", "x"])) else {
        panic!()
    };
    assert_eq!((error["code"].as_str(), exit), (Some("cloud.start_failed"), 1));
    assert!(
        error["message"].as_str().unwrap().contains("snapshot capture is still being confirmed")
    );
}

#[test]
pub(super) fn a_pending_start_whose_list_fails_still_answers_pending() {
    let mut fake = Fake::new(vec![
        signed_in(),
        ok(json!({"pending": true, "machine_name": "chat-fresh", "text": "still starting"})),
        Ran {
            code: 1,
            stderr: "{\"code\":\"app.down\",\"message\":\"no app\"}".into(),
            ..Ran::default()
        },
    ]);
    let Outcome::Failed { error, exit } = run(&mut fake, &request(&["--prompt", "x"])) else {
        panic!()
    };
    assert_eq!(exit, 75);
    assert!(error["message"].as_str().unwrap().contains("machine list could not be read"));
}

#[test]
pub(super) fn a_pending_start_whose_listed_machine_failed_is_final() {
    let mut fake = Fake::new(vec![
        signed_in(),
        ok(json!({"pending": true, "machine_id": "vm-9", "text": "still starting"})),
        ok(
            json!({"machines": [{"title": "chat-fresh", "machine_id": "vm-9", "status": "failed"}]}),
        ),
    ]);
    let Outcome::Failed { error, exit } = run(&mut fake, &request(&["--prompt", "x"])) else {
        panic!()
    };
    assert_eq!((error["code"].as_str(), exit), (Some("cloud.start_failed"), 1));
    assert_eq!(error["details"]["machine_id"], "vm-9");
}

#[test]
pub(super) fn a_permission_question_and_a_timeout_say_what_to_do() {
    let sent = || exec_out("@@history\n{\"turns\":[]}\n@@send\nd\n@@exit 0\n");
    let running = "@@history\n{\"turns\":[{\"seq\":2,\"status\":\"running\"}]}\n@@last\n{}\n";
    let mut fake =
        Fake::new(vec![signed_in(), started(), sent(), exec_out(&format!("@@wait 2\n{running}"))]);
    let Outcome::Failed { error, exit } = run(&mut fake, &request(&["--prompt", "x", "--wait"]))
    else {
        panic!()
    };
    assert_eq!((error["code"].as_str(), exit), (Some("chat.permission_waiting"), 2));
    assert_eq!(error["details"]["answer"]["session_id"], "sess-1");

    // A --timeout that runs out while the turn runs: 15 s of the 20 list, start the chat and send, so the wait
    // has the 5 s left.
    let mut answers = vec![signed_in(), started(), sent()];
    answers.extend((0..3).map(|_| exec_out(&format!("@@wait 3\n{running}"))));
    let mut fake = Fake::new(answers);
    let asked = request(&["--prompt", "x", "--wait", "--timeout", "20"]);
    let Outcome::Failed { error, exit } = run(&mut fake, &asked) else { panic!() };
    assert_eq!((error["code"].as_str(), exit), (Some("chat.wait_timeout"), 3));
    assert!(
        error["message"].as_str().unwrap().contains(
            "cmux cloud chat status --target machine:vm-1 --session sess-1 --after 0 --wait 20"
        ),
        "{error}"
    );
}

#[test]
pub(super) fn a_send_the_machine_refused_keeps_the_chat_ids() {
    let mut fake = Fake::new(vec![
        signed_in(),
        started(),
        exec_out("@@history\n\n@@send\nno such session\n@@exit 1\n"),
    ]);
    let Outcome::Failed { error, .. } = run(&mut fake, &request(&["--prompt", "x"])) else {
        panic!()
    };
    assert_eq!(error["code"], "chat.send_failed");
    assert_eq!(error["details"]["answer"]["machine_id"], "vm-1");
}

#[test]
pub(super) fn shell_quote_leaves_plain_words_and_quotes_the_rest() {
    assert_eq!(shell_quote("sess-1"), "sess-1");
    assert_eq!(shell_quote("a b"), "'a b'");
    assert_eq!(shell_quote(""), "''");
    assert_eq!(shell_quote("$(x)"), "'$(x)'");
}

/// A turn read through exec that failed before it said anything (the agent's usage limit) answers
/// its own error, never the turn before's reply that `acp last` still prints (Leo's Cloud chat
/// walkthrough, 2026-11-11: `chat send` answered "the turn ended failed" with reply "PONG-2350").
#[test]
pub(super) fn a_failed_turn_read_through_exec_answers_its_error_not_the_last_reply() {
    let mut fake = Fake::new(vec![
        signed_in(),
        started(),
        exec_out("@@history\n{\"turns\":[]}\n@@send\nd\n@@exit 0\n"),
        exec_out(
            "@@wait 0\n@@history\n{\"turns\":[{\"seq\":3,\"status\":\"failed\",\"endedAt\":9,\
             \"error\":\"You've hit your weekly limit\"}]}\n\
             @@last\n{\"sessionId\":\"sess-1\",\"replies\":[\"PONG-2350\"]}\n@@lastexit 0\n",
        ),
    ]);
    let Outcome::Failed { error, exit } = run(&mut fake, &request(&["--prompt", "x", "--wait"]))
    else {
        panic!("{:?}", fake.ran)
    };
    assert_eq!(exit, 1);
    assert_eq!(error["code"], "chat.turn_failed");
    // The turn's own error, explained (account_limit.rs, cmux#55066), never the turn before's reply.
    let message = error["message"].as_str().unwrap();
    assert!(message.contains("weekly usage limit"), "{message}");
    assert!(!message.contains("PONG-2350"), "{message}");
    assert_eq!(error["details"]["turn"]["status"], "failed");
    assert!(error["details"].get("reply").is_none(), "{error}");
}

#[test]
pub(super) fn a_reply_that_cannot_be_read_is_an_error_not_an_empty_reply() {
    let mut fake = Fake::new(vec![
        signed_in(),
        started(),
        exec_out("@@history\n{\"turns\":[]}\n@@send\nd\n@@exit 0\n"),
        exec_out(
            "@@wait 0\n@@history\n{\"turns\":[{\"seq\":3,\"endedAt\":9}]}\n\
             @@last\nno such session\n@@lastexit 1\n",
        ),
    ]);
    let Outcome::Failed { error, .. } = run(&mut fake, &request(&["--prompt", "x", "--wait"]))
    else {
        panic!()
    };
    assert_eq!(error["code"], "chat.read_failed");
}

/// A turn that failed has no reply to read: the answer is `chat.turn_failed` with the turn's own
/// reason, not `chat.read_failed`.
#[test]
pub(super) fn a_failed_turn_without_a_reply_is_a_turn_failure_with_its_reason() {
    let mut fake = Fake::new(vec![
        signed_in(),
        started(),
        exec_out("@@history\n{\"turns\":[]}\n@@send\nd\n@@exit 0\n"),
        exec_out(
            "@@wait 0\n@@history\n{\"turns\":[{\"seq\":3,\"endedAt\":9,\"status\":\"failed\",\
             \"error\":\"model provider refused the request\"}]}\n\
             @@last\nno reply\n@@lastexit 1\n",
        ),
    ]);
    let Outcome::Failed { error, exit } = run(&mut fake, &request(&["--prompt", "x", "--wait"]))
    else {
        panic!("{:?}", fake.ran)
    };
    assert_eq!(exit, 1);
    assert_eq!(error["code"], "chat.turn_failed", "{error}");
    assert_eq!(error["message"], "model provider refused the request");
    assert!(error["details"].get("reply").is_none(), "{error}");
}

/// cmux#55066: a Claude chat whose account used up its weekly limit answered only Claude's own
/// "You've hit your weekly limit · resets Nov 27, 7am (UTC)". The answer says which agent's
/// account, when it resets and the two ways on, and keeps the agent's words as `agent_error`.
#[test]
pub(super) fn a_turn_failed_on_a_used_up_usage_limit_says_what_happened_and_the_way_on() {
    let said = "You've hit your weekly limit · resets Nov 27, 7am (UTC)";
    let mut fake = Fake::new(vec![
        signed_in(),
        started(),
        exec_out("@@history\n{\"turns\":[]}\n@@send\nd\n@@exit 0\n"),
        exec_out(&format!(
            "@@wait 0\n@@history\n{{\"turns\":[{{\"seq\":3,\"endedAt\":9,\"status\":\"failed\",\
             \"error\":\"{said}\"}}]}}\n@@last\nno reply\n@@lastexit 1\n"
        )),
    ]);
    let Outcome::Failed { error, exit } = run(&mut fake, &request(&["--prompt", "x", "--wait"]))
    else {
        panic!("{:?}", fake.ran)
    };
    assert_eq!(exit, 1);
    assert_eq!(error["code"], "chat.turn_failed", "{error}");
    let message = error["message"].as_str().unwrap();
    assert!(
        message.starts_with(
            "Claude's account hit its weekly usage limit; it resets Nov 27, 7am (UTC). Sending \
             again fails the same way until it resets."
        ),
        "{message}"
    );
    assert!(message.contains("ask Codex instead (--agent codex)"), "{message}");
    assert!(message.contains("`cmux harness login claude`"), "{message}");
    let details = &error["details"];
    assert_eq!(details["errorKind"], "usage.limit", "{error}");
    assert_eq!(details["agent_error"], said);
    assert_eq!(details["resets"], "Nov 27, 7am (UTC)");
    assert_eq!(details["limitWindow"], "weekly");
    assert_eq!(details["switch_agent"], "codex");
    assert_eq!(details["sign_in"], "cmux harness login claude");
}

/// The same on the pushed route, for Codex's own words and a disabled account: Codex suggests
/// Claude, and a turned-off account names no reset.
#[test]
pub(super) fn a_pushed_turn_failed_on_an_account_limit_says_what_happened_and_the_way_on() {
    for (said, kind, starts) in [
        (
            "You've hit your usage limit. Upgrade to Pro, visit https://chatgpt.com/codex/settings/usage \
             to purchase more credits or try again at 6:43 PM.",
            "usage.limit",
            "Codex's account hit its usage limit; it resets 6:43 PM.",
        ),
        (
            "API Error: 400 This organization has been disabled.",
            "account.disabled",
            "Codex's account was turned off by its provider",
        ),
        // A rate limit is not the account's allowance: its words pass through as they were.
        ("You've hit your rate limit, slow down.", "", "You've hit your rate limit, slow down."),
        ("You've hit your daily rate limit.", "", "You've hit your daily rate limit."),
    ] {
        let mut fake = Fake::new(vec![
            signed_in(),
            started_with_surface(),
            exec_out("@@history\n{\"turns\":[]}\n@@send\ndelivery-1\n@@exit 0\n"),
        ]);
        fake.stream = Some(Ok(json!({"socket": "/tmp/link.sock"})));
        fake.pushes.push_back(Ok(json!({"records": [
            {"seq": 1, "at": 1_000, "dir": "mux", "kind": "user_message", "msg": {"text": "x"}},
            {"seq": 2, "at": 1_500, "dir": "mux", "kind": "turn_error", "msg": {"error": said}},
            {"seq": 3, "at": 1_600, "dir": "mux", "kind": "turn_end", "msg": {"stopReason": "error"}},
        ], "last_seq": 3, "ended": "turn_end"})));
        let Outcome::Failed { error, .. } =
            run(&mut fake, &request(&["--agent", "codex", "--prompt", "x", "--wait"]))
        else {
            panic!("{:?}", fake.ran)
        };
        assert_eq!(error["code"], "chat.turn_failed", "{error}");
        let message = error["message"].as_str().unwrap();
        if kind.is_empty() {
            assert!(!message.contains("account hit"), "{message}");
            assert!(!message.contains("--agent claude"), "{message}");
            assert!(error["details"].get("errorKind").is_none(), "{error}");
            continue;
        }
        assert!(message.starts_with(starts), "{message}");
        assert!(message.contains("ask Claude instead (--agent claude)"), "{message}");
        assert_eq!(error["details"]["errorKind"], kind, "{error}");
        assert_eq!(error["details"]["agent_error"], said);
    }
}

/// The pushed route: a turn that ends `cancelled` with no reply is `chat.turn_failed`, too.
#[test]
pub(super) fn a_pushed_turn_that_ends_cancelled_without_a_reply_is_a_turn_failure() {
    let mut fake = Fake::new(vec![
        signed_in(),
        started_with_surface(),
        exec_out("@@history\n{\"turns\":[]}\n@@send\ndelivery-1\n@@exit 0\n"),
    ]);
    fake.stream = Some(Ok(json!({"socket": "/tmp/link.sock"})));
    fake.pushes.push_back(Ok(json!({"records": [
        {"seq": 1, "at": 1_000, "dir": "mux", "kind": "user_message", "msg": {"text": "x"}},
        {"seq": 2, "at": 1_500, "dir": "mux", "kind": "turn_end", "msg": {"stopReason": "cancelled"}},
    ], "last_seq": 2, "ended": "turn_end"})));
    let Outcome::Failed { error, exit } = run(&mut fake, &request(&["--prompt", "x", "--wait"]))
    else {
        panic!("{:?}", fake.ran)
    };
    assert_eq!(exit, 1);
    assert_eq!(error["code"], "chat.turn_failed", "{error}");
    assert_eq!(error["message"], "the turn ended cancelled");
}

/// The upstream gateway's capacity error (production probe cloud-chat-replies-production, 2026-11-25 19:40Z), which
/// the guest's acpmux waits out and continues in the same chat (`hub/auto_resume.rs`).
pub(super) const CAPACITY: &str = "API Error: 503 no non-exhausted claude accounts available; next account frees up in \
                        18m (retry after 1055s)";

pub(super) fn capacity_failed_history(seq: u64) -> String {
    format!(
        "@@wait 0\n@@history\n{{\"turns\":[{{\"seq\":{seq},\"endedAt\":9,\"status\":\"failed\",\
         \"error\":\"{CAPACITY}\"}}]}}\n@@last\nno reply\n@@lastexit 1\n"
    )
}

/// Leo: "Fix the cause". A turn that failed on capacity is not the chat's end: the wait goes on for the
/// continuation acpmux runs by itself, its reply is the answer, and the answer says a capacity wait happened.
#[test]
pub(super) fn a_capacity_failure_waits_for_the_resumed_turn() {
    let mut fake = Fake::new(vec![
        signed_in(),
        started(),
        exec_out("@@history\n{\"turns\":[]}\n@@send\nd\n@@exit 0\n"),
        exec_out(&capacity_failed_history(3)),
        exec_out(
            "@@startedexit 0\n@@started\nrunning\n@@wait 0\n@@history\n{\"turns\":[{\"seq\":4,\
             \"status\":\"completed\",\"endedAt\":19}]}\n\
             @@last\n{\"sessionId\":\"sess-1\",\"replies\":[\"4\"]}\n@@lastexit 0\n",
        ),
    ]);
    let Outcome::Done(answer) = run(&mut fake, &request(&["--prompt", "x", "--wait"])) else {
        panic!("{:?}", fake.ran)
    };
    assert_eq!(answer["reply"], "4");
    assert_eq!(answer["turn"]["seq"], 4);
    assert_eq!(answer["capacity_wait"]["retry_after_s"], 1055, "{answer}");
    assert_eq!(answer["capacity_wait"]["resumed"], true);
    assert_eq!(answer["capacity_wait"]["failed_turns"], 1);
    // The read after the failure waits for the continuation to start, not for the failed turn's end.
    assert!(fake.ran[4][5].contains("--until running"), "{:?}", fake.ran[4]);
}

/// A capacity wait no continuation ended before `--timeout`: the retryable wait_timeout, with the wait recorded.
#[test]
pub(super) fn a_capacity_failure_with_no_resume_before_the_deadline_is_a_wait_timeout() {
    let still = "@@startedexit 3\n@@started\n\n@@wait 3\n@@history\n{\"turns\":[{\"seq\":3,\"endedAt\":9,\
                 \"status\":\"failed\",\"error\":\"x\"}]}\n@@last\nno reply\n@@lastexit 1\n";
    let mut answers = vec![
        signed_in(),
        started(),
        exec_out("@@history\n{\"turns\":[]}\n@@send\nd\n@@exit 0\n"),
        exec_out(&capacity_failed_history(3)),
    ];
    answers.extend((0..20).map(|_| exec_out(still)));
    let mut fake = Fake::new(answers);
    let asked = request(&["--prompt", "x", "--wait", "--timeout", "30"]);
    let Outcome::Failed { error, exit } = run(&mut fake, &asked) else { panic!("{:?}", fake.ran) };
    assert_eq!(exit, 3);
    assert_eq!(error["code"], "chat.wait_timeout", "{error}");
    let wait = &error["details"]["answer"]["capacity_wait"];
    assert_eq!(wait["retry_after_s"], 1055, "{error}");
    assert_eq!(wait["resumed"], false);
    assert!(error["message"].as_str().unwrap().contains("--after 3"), "{error}");
}

/// A failure that is not capacity (a refused request, a typed `errorKind`) still ends the wait at once.
#[test]
pub(super) fn a_non_capacity_failure_is_failed_at_once() {
    let mut fake = Fake::new(vec![
        signed_in(),
        started(),
        exec_out("@@history\n{\"turns\":[]}\n@@send\nd\n@@exit 0\n"),
        exec_out(
            "@@wait 0\n@@history\n{\"turns\":[{\"seq\":3,\"endedAt\":9,\"status\":\"failed\",\
             \"error\":\"API Error: 400 invalid_request_error\"}]}\n@@last\nno reply\n@@lastexit 1\n",
        ),
    ]);
    let Outcome::Failed { error, .. } = run(&mut fake, &request(&["--prompt", "x", "--wait"]))
    else {
        panic!("{:?}", fake.ran)
    };
    assert_eq!(error["code"], "chat.turn_failed", "{error}");
    assert!(error["details"].get("capacity_wait").is_none(), "{error}");
    assert_eq!(fake.ran.len(), 4);
}

pub(super) fn pushed_capacity_failure(fake: &mut Fake) {
    fake.stream = Some(Ok(json!({"socket": "/tmp/link.sock"})));
    fake.pushes.push_back(Ok(json!({"records": [
        {"seq": 1, "at": 1_000, "dir": "mux", "kind": "user_message", "msg": {"text": "x"}},
        {"seq": 2, "at": 1_500, "dir": "mux", "kind": "turn_error", "msg": {"error": CAPACITY}},
        {"seq": 3, "at": 1_600, "dir": "mux", "kind": "turn_end", "msg": {"stopReason": "error"}},
    ], "last_seq": 3, "ended": "turn_end"})));
}

/// The link route: the capacity failure's continuation (`<id>~resume-1`) ends well, and its reply is the answer.
#[test]
pub(super) fn a_pushed_capacity_failure_waits_for_the_resumed_turn() {
    let mut fake = Fake::new(vec![
        signed_in(),
        started_with_surface(),
        exec_out("@@history\n{\"turns\":[]}\n@@send\ndelivery-1\n@@exit 0\n"),
    ]);
    pushed_capacity_failure(&mut fake);
    fake.pushes.push_back(Ok(json!({"records": [
        {"seq": 4, "at": 2_000, "dir": "mux", "kind": "auto_resume_scheduled", "msg": {"reason": "capacity"}},
    ], "last_seq": 4})));
    fake.pushes.push_back(Ok(json!({"records": [
        {"seq": 5, "at": 9_000, "dir": "mux", "kind": "user_message", "msg": {"text": "continue"}},
        {"seq": 6, "at": 9_500, "dir": "in", "kind": "notification", "msg": {"method": "session/update",
            "params": {"sessionId": "s", "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "4"}}}}},
        {"seq": 7, "at": 9_600, "dir": "mux", "kind": "turn_end", "msg": {"stopReason": "end_turn"}},
    ], "last_seq": 7, "ended": "turn_end"})));
    let Outcome::Done(answer) = run(&mut fake, &request(&["--prompt", "x", "--wait"])) else {
        panic!("{:?}", fake.ran)
    };
    assert_eq!(answer["reply"], "4", "{answer}");
    assert_eq!(answer["turn"]["seq"], 7);
    assert_eq!(answer["capacity_wait"]["retry_after_s"], 1055, "{answer}");
    assert_eq!(answer["capacity_wait"]["resumed"], true);
}

/// The link route: no continuation before `--timeout` is the retryable wait_timeout, the capacity wait recorded.
#[test]
pub(super) fn a_pushed_capacity_failure_with_no_resume_is_a_wait_timeout() {
    let mut fake = Fake::new(vec![
        signed_in(),
        started_with_surface(),
        exec_out("@@history\n{\"turns\":[]}\n@@send\ndelivery-1\n@@exit 0\n"),
    ]);
    pushed_capacity_failure(&mut fake);
    for _ in 0..200 {
        fake.pushes.push_back(Ok(json!({"records": [], "last_seq": 3})));
    }
    let asked = request(&["--prompt", "x", "--wait", "--timeout", "30"]);
    let Outcome::Failed { error, exit } = run(&mut fake, &asked) else { panic!("{:?}", fake.ran) };
    assert_eq!(exit, 3);
    assert_eq!(error["code"], "chat.wait_timeout", "{error}");
    let wait = &error["details"]["answer"]["capacity_wait"];
    assert_eq!(wait["retry_after_s"], 1055, "{error}");
    assert_eq!(wait["resumed"], false);
}

/// The link route: a failure acpmux typed (`errorKind`) is not capacity, whatever its words: failed at once.
#[test]
pub(super) fn a_pushed_typed_failure_is_failed_at_once() {
    let mut fake = Fake::new(vec![
        signed_in(),
        started_with_surface(),
        exec_out("@@history\n{\"turns\":[]}\n@@send\ndelivery-1\n@@exit 0\n"),
    ]);
    fake.stream = Some(Ok(json!({"socket": "/tmp/link.sock"})));
    fake.pushes.push_back(Ok(json!({"records": [
        {"seq": 1, "at": 1_000, "dir": "mux", "kind": "user_message", "msg": {"text": "x"}},
        {"seq": 2, "at": 1_500, "dir": "mux", "kind": "turn_error",
         "msg": {"error": "HTTP 503: agent process closed", "errorKind": "agent.exited"}},
    ], "last_seq": 2, "ended": "turn_end"})));
    let Outcome::Failed { error, .. } = run(&mut fake, &request(&["--prompt", "x", "--wait"]))
    else {
        panic!("{:?}", fake.ran)
    };
    assert_eq!(error["code"], "chat.turn_failed", "{error}");
    assert!(error["details"].get("capacity_wait").is_none(), "{error}");
    assert_eq!(fake.pushes.len(), 0);
}

#[test]
pub(super) fn each_wait_is_bounded_by_the_time_left() {
    let running = "@@wait 3\n@@history\n{\"turns\":[{\"seq\":2,\"status\":\"running\"}]}\n";
    let mut fake = Fake::new(vec![
        signed_in(),
        started(),
        exec_out("@@history\n{\"turns\":[]}\n@@send\nd\n@@exit 0\n"),
        exec_out(running),
        exec_out(running),
    ]);
    // The list, the start and the send take 15 s of the 22, counted from the command's start.
    let asked =
        request(&["--prompt", "x", "--target", "machine:vm-1", "--wait", "--timeout", "22"]);
    let Outcome::Failed { error, .. } = run(&mut fake, &asked) else { panic!() };
    assert_eq!(error["code"], "chat.wait_timeout");
    assert!(fake.ran[3][5].contains("acp wait sess-1 --timeout 7 "), "{:?}", fake.ran[3]);
    assert!(fake.ran[4][5].contains("acp wait sess-1 --timeout 2 "), "{:?}", fake.ran[4]);
    assert_eq!(fake.ran.len(), 5);
}

#[test]
pub(super) fn output_flags_are_lifted_but_a_flag_value_stays() {
    let mut output = OutputMode::Human;
    let words = lift_output(&strings(&["--prompt", "--json", "--wait", "--json"]), &mut output);
    assert_eq!(words, strings(&["--prompt", "--json", "--wait"]));
    assert_eq!(output, OutputMode::Json);
    assert_eq!(request(&["--prompt", "--json", "--wait"]).prompt.as_deref(), Some("--json"));
}

#[test]
pub(super) fn a_session_that_stops_answering_fails_at_once() {
    let mut fake = Fake::new(vec![
        signed_in(),
        started(),
        exec_out("@@history\n{\"turns\":[]}\n@@send\nd\n@@exit 0\n"),
        exec_out("@@wait 4\n@@history\nno such session\n@@last\n\n@@lastexit 1\n"),
    ]);
    let Outcome::Failed { error, .. } = run(&mut fake, &request(&["--prompt", "x", "--wait"]))
    else {
        panic!()
    };
    assert_eq!(error["code"], "chat.lost");
    assert_eq!(fake.ran.len(), 4);
}

/// A `cloud exec` the Cloud API did not answer in time, as the app reports it (production probe 2026-11-08 19:06Z).
pub(super) fn unanswered() -> Ran {
    Ran {
        code: 1,
        stdout: String::new(),
        stderr: json!({"code": "daemon_error", "data": {"action": "cloudExec"},
                       "message": "exec on Cloud machine: cmux Cloud didn't answer in time. Try again; if it \
                                   keeps happening, run `cmux cloud diagnostics`."})
        .to_string(),
    }
}

pub(super) const SENT: &str =
    "@@history\n{\"turns\":[]}\n@@send\nqueued for delivery d-1\n@@exit 0\n";
pub(super) const REPLIED: &str = "@@wait 0\n@@history\n{\"turns\":[{\"seq\":3,\"status\":\"completed\",\"endedAt\":9}]}\n\
                       @@last\n{\"sessionId\":\"sess-1\",\"replies\":[\"4\"]}\n@@lastexit 0\n";

/// `cloud chat status` on a failed turn answers why (the turn's own error and recovery), not only `state: failed`.
#[test]
pub(super) fn status_of_a_failed_turn_says_why() {
    let failed = "@@wait 0\n@@history\n{\"turns\":[{\"seq\":3,\"status\":\"failed\",\"endedAt\":9,\
                  \"errorText\":\"Not logged in\",\"recovery\":\"start a new machine\"}]}\n\
                  @@last\n{\"sessionId\":\"sess-1\",\"replies\":[]}\n@@lastexit 0\n";
    let mut fake = Fake::new(vec![exec_out(failed)]);
    let Outcome::Done(answer) = status(&mut fake, "vm-1", "sess-1", None, 0) else {
        panic!("{:?}", fake.ran)
    };
    assert_eq!(answer["state"], "failed");
    assert_eq!(answer["message"], "Not logged in. start a new machine");
    let mut fake = Fake::new(vec![exec_out(REPLIED)]);
    let Outcome::Done(answer) = status(&mut fake, "vm-1", "sess-1", None, 0) else {
        panic!("{:?}", fake.ran)
    };
    assert!(answer.get("message").is_none(), "{answer}");
}

/// A read of the running turn only reads, so one the Cloud API did not answer is asked again, and the reply that
/// comes is the answer; the answer counts the reads that went unanswered.
#[test]
pub(super) fn an_unanswered_read_of_the_turn_is_asked_again() {
    let mut fake =
        Fake::new(vec![signed_in(), started(), exec_out(SENT), unanswered(), exec_out(REPLIED)]);
    let Outcome::Done(answer) = run(&mut fake, &request(&["--prompt", "x", "--wait"])) else {
        panic!("{:?}", fake.ran)
    };
    assert_eq!(answer["reply"], "4");
    assert_eq!(answer["unanswered_reads"], 1);
    assert_eq!(fake.ran.len(), 5, "{:?}", fake.ran);
    // The read asked again is the same read, and the prompt was sent once.
    assert_eq!(fake.ran[3], fake.ran[4]);
    assert_eq!(
        fake.ran.iter().filter(|ran| ran.get(5).is_some_and(|s| s.contains("acp send"))).count(),
        1
    );
    assert_eq!(fake.paused, NOT_STARTED_PAUSE);
}

/// Unanswered reads are asked again, with backoff, until `--timeout` runs out: only then is the chat
/// `chat.unreachable` (a fixed three tries failed a slow-but-working machine with most of the deadline left).
#[test]
pub(super) fn unanswered_reads_are_asked_again_until_the_deadline() {
    let running = "@@wait 3\n@@history\n{\"turns\":[{\"seq\":3,\"status\":\"running\"}]}\n";
    let mut answers = vec![signed_in(), started(), exec_out(SENT), unanswered(), exec_out(running)];
    answers.extend((0..40).map(|_| unanswered()));
    let mut fake = Fake::new(answers);
    let began = fake.clock;
    let Outcome::Failed { error, exit } =
        run(&mut fake, &request(&["--prompt", "x", "--wait", "--timeout", "120"]))
    else {
        panic!("{:?}", fake.ran)
    };
    // The deadline's own answer: the read that found it passed (`chat.unreachable`) or the wait that had none of it
    // left (`chat.wait_timeout`), whichever came first.
    let code = error["code"].as_str();
    assert!(matches!(code, Some("chat.unreachable" | "chat.wait_timeout")), "{error}");
    assert!(exit == 1 || exit == 3, "{exit}");
    assert_eq!(error["details"]["answer"]["session_id"], "sess-1");
    // Far more than three reads, and the failure comes only once the deadline has passed.
    assert!(fake.ran.len() > 5 + 3, "{:?}", fake.ran);
    assert!(
        fake.clock.duration_since(began) >= Duration::from_secs(120),
        "{:?}",
        fake.clock.duration_since(began)
    );
}

/// The machine's daemon comes back 30 s into the wait (a receiver or acpmux that starts late): every read until then
/// goes unanswered, and the reply is still read back inside `--timeout`.
#[test]
pub(super) fn a_machine_that_answers_after_30_s_of_unanswered_reads_gets_its_reply_read() {
    let mut answers = vec![signed_in(), started(), exec_out(SENT)];
    // Each fake step takes 5 s; with the pauses between them, these reads span over 30 s.
    answers.extend((0..5).map(|_| unanswered()));
    answers.push(exec_out(REPLIED));
    let mut fake = Fake::new(answers);
    let Outcome::Done(answer) =
        run(&mut fake, &request(&["--prompt", "x", "--wait", "--timeout", "120"]))
    else {
        panic!("{:?}", fake.ran)
    };
    assert_eq!(answer["reply"], "4");
    assert_eq!(answer["unanswered_reads"], 5);
    let unanswered_span = Duration::from_secs(5 * 5) + fake.paused;
    assert!(unanswered_span >= Duration::from_secs(30), "{unanswered_span:?}");
}

/// The pauses between unanswered reads grow from 2 s and stop growing at 15 s.
#[test]
pub(super) fn unanswered_pauses_back_off_to_a_cap() {
    let pauses: Vec<u64> = (1..=6).map(|n| unanswered_pause(n).as_secs()).collect();
    assert_eq!(pauses, [2, 4, 8, 15, 15, 15]);
}

/// A read refused because the machine is gone or is not the caller's, or for its length, fails at once: another
/// read would be refused the same way. The app reports these as `daemon_error` with the server's text, so both
/// envelopes are refused without a second read. (A stopped or paused machine is resumed instead: see
/// `a_read_or_send_on_a_paused_machine_resumes_it`.)
#[test]
pub(super) fn a_read_refused_for_the_machine_fails_at_once() {
    let app = |message: &str| {
        json!({"code": "daemon_error", "data": {"action": "cloudExec"},
               "message": format!("exec on Cloud machine: {message}")})
    };
    let refusals = [
        json!({"code": "vm_not_found", "message": "no"}),
        json!({"code": "vm_forbidden", "message": "no"}),
        json!({"code": "vm_command_too_large", "message": "no"}),
        app("No Cloud machine vm_1 on this account. (trace t-2)"),
        app("You can't use this machine. (trace t-3)"),
        app("The command is too long (413). (trace t-4)"),
    ];
    for refusal in refusals {
        let code = refusal.to_string();
        let refused = Ran { code: 1, stdout: String::new(), stderr: refusal.to_string() };
        let mut fake = Fake::new(vec![signed_in(), started(), exec_out(SENT), refused]);
        let Outcome::Failed { error, .. } = run(&mut fake, &request(&["--prompt", "x", "--wait"]))
        else {
            panic!("{code}: {:?}", fake.ran)
        };
        assert_eq!(error["code"], "chat.unreachable", "{code}");
        assert_eq!(fake.ran.len(), 4, "{code}: {:?}", fake.ran);
    }
}

/// AutoCloud pauses an idle machine; a read (`cloud chat status|last`) or a send on it resumes it once and goes
/// again, never answering "the machine is not running; start it first" (AutoCloud Claude proof, 2026-11-25:
/// proof-1's machine refused its status read). A refusal right after the resume is the machine coming up and is
/// asked again; every refusal shape (the Cloud API's codes, the app's text) resumes.
#[test]
pub(super) fn a_read_or_send_on_a_paused_machine_resumes_it() {
    let resume = ["cloud", "resume-machine", "--target", "machine:vm-1", "--json"]
        .map(str::to_owned)
        .to_vec();
    let app = |message: &str| {
        json!({"code": "daemon_error", "data": {"action": "cloudExec"},
               "message": format!("exec on Cloud machine: {message}")})
    };
    let refusals = [
        json!({"code": "vm_not_running", "message": "the machine is not running; start it first"}),
        json!({"code": "cloud.machine.paused", "message": "the machine is paused; start it first"}),
        app("This machine is stopped. Start it, then try again. (trace t-1)"),
    ];
    for refusal in &refusals {
        let refused = || Ran { code: 1, stdout: String::new(), stderr: refusal.to_string() };
        let coming_up = Ran {
            code: 1,
            stdout: String::new(),
            stderr: json!({"code": "vm_state_conflict", "message": "starting"}).to_string(),
        };
        let mut fake = Fake::new(vec![refused(), ok(json!({})), coming_up, exec_out(REPLIED)]);
        let Outcome::Done(answer) = status(&mut fake, "vm-1", "sess-1", None, 0) else {
            panic!("{refusal}: {:?}", fake.ran)
        };
        assert_eq!(answer["state"], "ended", "{refusal}");
        assert_eq!(answer["reply"], "4", "{refusal}");
        assert_eq!(fake.ran[1], resume, "{refusal}: {:?}", fake.ran);
        assert_eq!(fake.ran.iter().filter(|args| **args == resume).count(), 1, "{refusal}");
        assert_eq!(fake.ran.len(), 4, "{refusal}: {:?}", fake.ran);
    }
    // A refused resume is the answer, and nothing is sent again.
    let mut fake = Fake::new(vec![
        Ran { code: 1, stdout: String::new(), stderr: refusals[0].to_string() },
        Ran {
            code: 1,
            stdout: String::new(),
            stderr: json!({"code": "cloud.quota", "message": "over quota"}).to_string(),
        },
    ]);
    let Outcome::Failed { error, .. } = status(&mut fake, "vm-1", "sess-1", None, 0) else {
        panic!("{:?}", fake.ran)
    };
    assert_eq!(error["details"]["app"]["code"], "cloud.quota", "{error}");
    assert_eq!(fake.ran.len(), 2, "{:?}", fake.ran);
}

/// A machine that never comes up after its resume stops being asked within the bound, with the refusal as its answer.
#[test]
pub(super) fn a_resumed_machine_that_never_runs_is_given_up_within_the_bound() {
    let not_running = || Ran {
        code: 1,
        stdout: String::new(),
        stderr: json!({"code": "vm_not_running", "message": "the machine is not running"})
            .to_string(),
    };
    let mut answers = vec![not_running(), ok(json!({}))];
    answers.extend((0..100).map(|_| not_running()));
    let mut fake = Fake::new(answers);
    let began = fake.clock;
    let Outcome::Failed { error, .. } = status(&mut fake, "vm-1", "sess-1", None, 0) else {
        panic!("{:?}", fake.ran)
    };
    assert_eq!(error["code"], "chat.unreachable", "{error}");
    assert!(fake.ran.len() < 100, "{}", fake.ran.len());
    assert!(
        fake.clock.duration_since(began) <= RESUME_BOUND + Duration::from_secs(10),
        "{:?}",
        fake.clock.duration_since(began)
    );
}

/// An unanswered read with no time left is not read again: past `--timeout` the answer is the wait's timeout.
#[test]
pub(super) fn an_unanswered_read_past_the_deadline_fails() {
    let mut fake = Fake::new(vec![signed_in(), started(), exec_out(SENT), unanswered()]);
    // The read takes the rest of the 60 s.
    fake.slow.push((3, Duration::from_secs(60)));
    let asked = request(&["--prompt", "x", "--wait", "--timeout", "60"]);
    let Outcome::Failed { error, .. } = run(&mut fake, &asked) else { panic!("{:?}", fake.ran) };
    // Past the deadline it is the wait's timeout, as any step that answers after it.
    assert_eq!(error["code"], "chat.wait_timeout", "{error}");
    assert_eq!(fake.ran.len(), 4, "{:?}", fake.ran);
}

/// A machine here: `cloud exec` runs its script with bash in a home of its own, whose
/// `~/.cmux/bin/cmux-tui` keeps what `acp send` reads; every other step answers from a queue.
/// `command_cap` refuses a longer command as the cmux API does (nothing of it runs).
pub(super) struct Guest {
    pub(super) home: tempfile::TempDir,
    pub(super) command_cap: Option<usize>,
    pub(super) answers: VecDeque<Ran>,
    pub(super) execs: Vec<String>,
}

impl Guest {
    pub(super) fn new(command_cap: Option<usize>) -> Self {
        let home = tempfile::tempdir().unwrap();
        let bin = home.path().join(".cmux/bin");
        std::fs::create_dir_all(&bin).unwrap();
        let tool = bin.join("cmux-tui");
        std::fs::write(
            &tool,
            "#!/bin/bash\n\
             case \"$2\" in\n\
             history) echo '{\"turns\":[]}' ;;\n\
             send) cat > \"$HOME/received\"; echo delivery-1 ;;\n\
             *) exit 9 ;;\n\
             esac\n",
        )
        .unwrap();
        use std::os::unix::fs::PermissionsExt as _;
        std::fs::set_permissions(&tool, std::fs::Permissions::from_mode(0o755)).unwrap();
        Self { home, command_cap, answers: vec![signed_in(), started()].into(), execs: Vec::new() }
    }

    pub(super) fn received(&self) -> Option<Vec<u8>> {
        std::fs::read(self.home.path().join("received")).ok()
    }

    pub(super) fn prompts_left(&self) -> usize {
        std::fs::read_dir(self.home.path().join(".cmux/prompts")).map_or(0, |dir| dir.count())
    }
}

impl Runner for Guest {
    fn cmux(&mut self, args: &[String]) -> Ran {
        if args.get(1).map(String::as_str) != Some("exec") {
            return self.answers.pop_front().expect("an answer for every step");
        }
        let script = args.get(5).cloned().unwrap_or_default();
        self.execs.push(script.clone());
        if self.command_cap.is_some_and(|cap| script.len() > cap) {
            return Ran {
                code: 1,
                stdout: String::new(),
                stderr: json!({"code": "vm_command_too_large",
                               "message": "the command is over 65536 bytes"})
                .to_string(),
            };
        }
        // The script from a file, as no single argument here may be that long.
        let file = self.home.path().join("script.sh");
        std::fs::write(&file, &script).unwrap();
        let out = std::process::Command::new("bash")
            .arg(&file)
            .env("HOME", self.home.path())
            .stdin(std::process::Stdio::null())
            .output()
            .unwrap();
        exec_out(&String::from_utf8_lossy(&out.stdout))
    }
    fn pause(&mut self, _duration: Duration) {}
    fn now(&mut self) -> Instant {
        Instant::now()
    }
    fn fresh_name(&mut self) -> String {
        "chat-fresh".into()
    }
}

/// A prompt of several MiB, every byte value a prompt can hold (multi-byte text, quotes, `$`,
/// newlines), not a repeat a piece boundary could hide in.
pub(super) fn big_prompt(bytes: usize) -> String {
    let words = ["naïve ", "'quoted' ", "$HOME ", "`tick` ", "日本語 ", "\\back ", "line\n", "🙂 "];
    let mut text = String::with_capacity(bytes + 16);
    let mut n: u64 = 7;
    while text.len() < bytes {
        n = n.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
        text.push_str(words[(n >> 61) as usize]);
        text.push_str(&(n % 100_000).to_string());
    }
    text
}
