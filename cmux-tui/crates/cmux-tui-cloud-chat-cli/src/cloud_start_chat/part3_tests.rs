use super::part2_tests::*;
use super::*;

#[test]
pub(super) fn a_prompt_of_several_mib_reaches_the_chat_whole() {
    let prompt = big_prompt(5 * 1024 * 1024);
    let mut machine = Guest::new(None);
    let asked = request(&["--prompt", prompt.as_str(), "--name", "dev"]);
    let Outcome::Done(answer) = run(&mut machine, &asked) else { panic!("not sent") };
    assert_eq!(answer["sent"], true);
    assert_eq!(answer["delivery"], "delivery-1");
    assert_eq!(machine.received().as_deref(), Some(prompt.as_bytes()), "the prompt, byte for byte");
    // Large pieces, then the send; no command held the whole prompt.
    let pieces = prompt.len().div_ceil(PROMPT_PIECE_BYTES);
    assert_eq!(machine.execs.len(), pieces + 1);
    assert!(machine.execs.iter().all(|script| script.len() < 600 * 1024));
    assert_eq!(machine.prompts_left(), 0, "the prompt file is removed after the send");
}

#[test]
pub(super) fn a_route_that_takes_64_kib_commands_gets_small_pieces_and_the_whole_prompt() {
    let prompt = big_prompt(3 * 1024 * 1024 + 17);
    let mut machine = Guest::new(Some(64 * 1024));
    let asked = request(&["--prompt", prompt.as_str(), "--name", "dev"]);
    let Outcome::Done(answer) = run(&mut machine, &asked) else { panic!("not sent") };
    assert_eq!(answer["sent"], true);
    assert_eq!(machine.received().as_deref(), Some(prompt.as_bytes()));
    // One refused large piece (nothing of it ran), then small ones.
    let refused = machine.execs.iter().filter(|script| script.len() > 64 * 1024).count();
    assert_eq!(refused, 1);
    assert_eq!(machine.execs.len(), 1 + prompt.len().div_ceil(SMALL_PROMPT_PIECE_BYTES) + 1);
    assert_eq!(machine.prompts_left(), 0);
}

#[test]
pub(super) fn a_short_prompt_still_goes_inside_the_send() {
    let mut machine = Guest::new(Some(64 * 1024));
    let asked = request(&["--prompt", "What is 2+2? It's $5 `now`", "--name", "dev"]);
    let Outcome::Done(_) = run(&mut machine, &asked) else { panic!("not sent") };
    assert_eq!(machine.execs.len(), 1);
    assert_eq!(machine.received().as_deref(), Some(&b"What is 2+2? It's $5 `now`"[..]));
}

#[test]
pub(super) fn a_prompt_the_machine_did_not_take_whole_fails_with_the_chat_ids() {
    let mut fake = Fake::new(vec![
        signed_in(),
        started(),
        // The first piece landed short.
        exec_out("@@size 12\n"),
        // The cleanup.
        exec_out(""),
    ]);
    let prompt = "x".repeat(200 * 1024);
    let Outcome::Failed { error, exit } =
        run(&mut fake, &request(&["--prompt", prompt.as_str(), "--name", "dev"]))
    else {
        panic!()
    };
    assert_eq!(exit, 1);
    assert_eq!(error["code"], "chat.send_failed");
    assert_eq!(error["details"]["answer"]["session_id"], "sess-1");
    assert!(fake.ran[3][5].contains("rm -f \"$f\""));
}

#[test]
pub(super) fn a_send_refused_after_the_upload_removes_the_prompt_file() {
    let prompt = "x".repeat(200 * 1024);
    let mut fake = Fake::new(vec![
        signed_in(),
        started(),
        exec_out(&format!("@@size {}\n", prompt.len())),
        // The send: refused before it started.
        Ran {
            code: 1,
            stdout: String::new(),
            stderr: json!({"code": "vm_busy", "message": "retry shortly"}).to_string(),
        },
        // The cleanup.
        exec_out(""),
    ]);
    let Outcome::Failed { error, .. } =
        run(&mut fake, &request(&["--prompt", prompt.as_str(), "--name", "dev"]))
    else {
        panic!()
    };
    assert_eq!(error["code"], "chat.unreachable");
    assert_eq!(fake.ran.len(), 5);
    let upload = &fake.ran[2][5];
    let cleanup = &fake.ran[4][5];
    assert!(cleanup.ends_with("rm -f \"$f\""));
    // The same file the upload wrote.
    let file = |script: &str| {
        script.split("f=").nth(1).and_then(|s| s.split(';').next()).map(str::to_owned)
    };
    assert_eq!(file(cleanup), file(upload));
}

#[test]
pub(super) fn a_send_with_no_answer_keeps_the_prompt_file_for_a_send_still_reading_it() {
    let prompt = "x".repeat(200 * 1024);
    let mut fake = Fake::new(vec![
        signed_in(),
        started(),
        exec_out(&format!("@@size {}\n", prompt.len())),
        Ran {
            code: 1,
            stdout: String::new(),
            stderr: json!({"code": "vm_unavailable", "message": "the machine did not answer"})
                .to_string(),
        },
    ]);
    let Outcome::Failed { error, .. } =
        run(&mut fake, &request(&["--prompt", prompt.as_str(), "--name", "dev"]))
    else {
        panic!()
    };
    assert_eq!(error["code"], "chat.unreachable");
    assert_eq!(fake.ran.len(), 4, "no cleanup exec");
}

/// `cloud new-machine`'s answer for a create slower than the app's own answer window.
pub(super) fn creating() -> Ran {
    ok(json!({"pending": true, "status": "creating", "creation_id": "c-1"}))
}

/// `cloud list-machines` while create `c-1` is still on its way.
pub(super) fn still_creating(status: &str) -> Ran {
    ok(json!({"account": {"signed_in": true}, "machines": [{"machine_id": "vm-0", "title": "dev"}],
              "creating": [{"creation_id": "c-1", "name": null, "status": status, "reason": "no capacity"}]}))
}

/// `--wait` covers a slow create in `--environment`: it reads the app's list until the create's machine is there,
/// then starts the chat on it.
#[test]
pub(super) fn wait_covers_a_create_slower_than_the_apps_answer() {
    let asked = request(&["--prompt", "x", "--environment", "env_1", "--wait"]);
    let sent = || exec_out("@@history\n{\"turns\":[]}\n@@send\nd\n@@exit 0\n");
    let ended = || {
        exec_out(
            "@@wait 0\n@@history\n{\"turns\":[{\"seq\":1,\"status\":\"completed\",\"endedAt\":9}]}\n\
             @@last\n{\"replies\":[\"4\"]}\n@@lastexit 0\n",
        )
    };
    let up = || {
        ok(json!({"account": {"signed_in": true}, "creating": [],
                  "machines": [{"machine_id": "vm-0", "title": "dev"}, {"machine_id": "vm-1", "title": "chat-1"}]}))
    };
    let listed = || {
        ok(
            json!({"account": {"signed_in": true}, "machines": [{"machine_id": "vm-0", "title": "dev"}]}),
        )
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
    let mut fake = Fake::new(vec![
        listed(),
        creating(),
        still_creating("creating"),
        up(),
        started(),
        sent(),
        ended(),
    ]);
    let Outcome::Done(answer) = run(&mut fake, &asked) else { panic!("{:?}", fake.ran) };
    assert_eq!(answer["reply"], "4");
    assert_eq!(answer["new_machine"], true);
    assert_eq!(fake.ran[4], on_vm_1);

    // A list between the create row and its machine (neither listed) is read past, not the answer.
    let gap = ok(json!({"account": {"signed_in": true}, "creating": [],
                        "machines": [{"machine_id": "vm-0", "title": "dev"}]}));
    let mut fake = Fake::new(vec![listed(), creating(), gap, up(), started(), sent(), ended()]);
    let Outcome::Done(answer) = run(&mut fake, &asked) else { panic!("{:?}", fake.ran) };
    assert_eq!(answer["reply"], "4");
    assert_eq!(fake.ran[4], on_vm_1);

    // A create that fails says why and sends nothing.
    let mut fake = Fake::new(vec![signed_in(), creating(), still_creating("failed")]);
    let Outcome::Failed { error, exit } = run(&mut fake, &asked) else { panic!() };
    assert_eq!((error["code"].as_str(), exit), (Some("cloud.start_failed"), 1));
    assert!(error["message"].as_str().unwrap().contains("no capacity"), "{error}");
    assert_eq!(fake.ran.len(), 3);
}

/// `--timeout` is one deadline from the command's start: the machine's create, the start, the send and the wait
/// each get what is left of it, never a new `--timeout` of their own (the review of #37159).
#[test]
pub(super) fn every_step_fits_in_one_timeout_from_the_start() {
    let sent = || exec_out("@@history\n{\"turns\":[]}\n@@send\nd\n@@exit 0\n");
    let running = "@@wait 3\n@@history\n{\"turns\":[{\"seq\":1,\"status\":\"running\"}]}\n";

    // --environment: 5 s list and 30 s create of a 45 s budget leave 10 s: the chat starts (by 40 s) and the
    // prompt is sent (by 45 s), and its wait has nothing left: no wait past the deadline.
    let mut fake = Fake::new(vec![signed_in(), made(), started(), sent()]);
    fake.costs.push(("new-machine", Duration::from_secs(30)));
    let asked = request(&["--prompt", "x", "--environment", "env_1", "--wait", "--timeout", "45"]);
    let Outcome::Failed { error, exit } = run(&mut fake, &asked) else { panic!("{:?}", fake.ran) };
    assert_eq!((error["code"].as_str(), exit), (Some("chat.wait_timeout"), 3));
    assert_eq!(fake.ran.len(), 4, "{:?}", fake.ran);

    // --environment with 80 s: the start and the send end at 45 s, and the turn's wait ends at 80 s from the
    // start, its last wait the 5 s left.
    let mut answers = vec![signed_in(), made(), started(), sent()];
    answers.extend((0..8).map(|_| exec_out(running)));
    let mut fake = Fake::new(answers);
    fake.costs.push(("new-machine", Duration::from_secs(30)));
    let asked = request(&["--prompt", "x", "--environment", "env_1", "--wait", "--timeout", "80"]);
    let Outcome::Failed { error, exit } = run(&mut fake, &asked) else { panic!("{:?}", fake.ran) };
    assert_eq!((error["code"].as_str(), exit), (Some("chat.wait_timeout"), 3));
    assert_eq!(fake.ran[2][1], "start-session", "{:?}", fake.ran);
    assert!(fake.ran[4][5].contains("acp wait sess-1 --timeout 20 "), "{:?}", fake.ran[4]);
    assert!(fake.ran[10][5].contains("acp wait sess-1 --timeout 5 "), "{:?}", fake.ran[10]);
    assert_eq!(fake.ran.len(), 11);

    // --environment whose create took the whole 40 s: nothing is started; the machine is there for the same
    // ask again.
    let mut fake = Fake::new(vec![signed_in(), made()]);
    fake.costs.push(("new-machine", Duration::from_secs(40)));
    let asked = request(&["--prompt", "x", "--environment", "env_1", "--wait", "--timeout", "40"]);
    let Outcome::Failed { error, exit } = run(&mut fake, &asked) else { panic!("{:?}", fake.ran) };
    assert_eq!((error["code"].as_str(), exit), (Some("cloud.start_pending"), 75));
    assert!(
        error["details"]["again"].as_str().unwrap().contains("--target machine:vm-1"),
        "{error}"
    );
    assert_eq!(fake.ran.len(), 2);

    // No environment: a machine `start-session --name` makes in 30 s of the 40 leaves the wait what is left.
    let mut fake = Fake::new(vec![signed_in(), started(), sent()]);
    fake.costs.push(("start-session", Duration::from_secs(30)));
    let asked = request(&["--prompt", "x", "--name", "py-new", "--wait", "--timeout", "40"]);
    let Outcome::Failed { error, exit } = run(&mut fake, &asked) else { panic!("{:?}", fake.ran) };
    assert_eq!((error["code"].as_str(), exit), (Some("chat.wait_timeout"), 3));
    assert_eq!(fake.ran.len(), 3, "{:?}", fake.ran);
}

/// The wait on a machine the command makes itself (no environment, no --target: `start-session --name` of a fresh
/// name) also gets only what is left of the deadline after the start and the send.
#[test]
pub(super) fn each_wait_on_a_new_machine_is_bounded_by_the_time_left() {
    let running = "@@wait 3\n@@history\n{\"turns\":[{\"seq\":2,\"status\":\"running\"}]}\n";
    let mut fake = Fake::new(vec![
        signed_in(),
        started(),
        exec_out("@@history\n{\"turns\":[]}\n@@send\nd\n@@exit 0\n"),
        exec_out(running),
        exec_out(running),
    ]);
    // The list, the start and the send take 15 s of the 22.
    let asked = request(&["--prompt", "x", "--wait", "--timeout", "22"]);
    let Outcome::Failed { error, .. } = run(&mut fake, &asked) else { panic!("{:?}", fake.ran) };
    assert_eq!(error["code"], "chat.wait_timeout");
    assert_eq!(fake.ran[1][..4], strings(&["cloud", "start-session", "--name", "chat-fresh"]));
    assert!(fake.ran[3][5].contains("acp wait sess-1 --timeout 7 "), "{:?}", fake.ran[3]);
    assert!(fake.ran[4][5].contains("acp wait sess-1 --timeout 2 "), "{:?}", fake.ran[4]);
    assert_eq!(fake.ran.len(), 5);
}

/// A step that answers after the deadline is that phase's timeout whatever it answered, an error included (the
/// third re-review of #37159): `cloud.start_pending` (75) before the prompt may have reached the machine,
/// `chat.wait_timeout` (3) once it was sent.
#[test]
pub(super) fn a_late_answer_of_any_step_is_its_phases_timeout() {
    let secs = Duration::from_secs;
    let refused = |code: &str| Ran {
        code: 1,
        stderr: json!({"code": code, "message": "the step failed late"}).to_string(),
        ..Ran::default()
    };
    let sent = || exec_out("@@history\n{\"turns\":[]}\n@@send\nd\n@@exit 0\n");
    let asked = |words: &[&str]| {
        let mut all = vec!["--prompt", "x", "--wait"];
        all.extend_from_slice(words);
        request(&all)
    };
    // (case, request, answers, the slow step's index and cost, code, exit, steps run)
    type Case<'a> = (&'a str, Request, Vec<Ran>, (usize, u64), &'a str, i32, usize);
    let big = "a".repeat(400 * 1024);
    let cases: Vec<Case<'_>> = vec![
        (
            "start-session errs late",
            asked(&["--target", "machine:vm-1", "--timeout", "30"]),
            vec![signed_in(), refused("app.failed")],
            (1, 30),
            "cloud.start_pending",
            75,
            2,
        ),
        (
            "--environment's new-machine errs late",
            asked(&["--environment", "env_1", "--timeout", "30"]),
            vec![signed_in(), refused("app.failed")],
            (1, 30),
            "cloud.start_pending",
            75,
            2,
        ),
        (
            "the pending start's stage list answers late",
            asked(&["--target", "machine:vm-1", "--timeout", "30"]),
            vec![
                signed_in(),
                ok(json!({"pending": true, "machine_id": "vm-1", "machine_name": "dev"})),
                ok(
                    json!({"machines": [{"machine_id": "vm-1", "title": "dev", "status": "failed"}]}),
                ),
            ],
            (2, 30),
            "cloud.start_pending",
            75,
            3,
        ),
        (
            "the send's exec errs late",
            asked(&["--target", "machine:vm-1", "--timeout", "30"]),
            vec![signed_in(), started(), refused("app.timeout")],
            (2, 30),
            "chat.wait_timeout",
            3,
            3,
        ),
        (
            "the turn's wait answers it ended, late",
            asked(&["--target", "machine:vm-1", "--timeout", "30"]),
            vec![
                signed_in(),
                started(),
                sent(),
                exec_out(
                    "@@wait 0\n@@history\n{\"turns\":[{\"seq\":1,\"endedAt\":9}]}\n@@last\n\"4\"\n@@lastexit 0\n",
                ),
            ],
            (3, 30),
            "chat.wait_timeout",
            3,
            4,
        ),
    ];
    for (case, asked, answers, (index, cost), code, exit, steps) in cases {
        let mut fake = Fake::new(answers);
        fake.slow.push((index, secs(cost)));
        let Outcome::Failed { error, exit: got } = run(&mut fake, &asked) else {
            panic!("{case}: {:?}", fake.ran)
        };
        assert_eq!((error["code"].as_str(), got), (Some(code), exit), "{case}: {error}");
        assert_eq!(fake.ran.len(), steps, "{case}: {:?}", fake.ran);
    }

    // The upload's first piece errs late: no send, and no cleanup past the deadline (the run's own 0600 file
    // stays; see a_cleanup_never_holds_the_command_past_its_deadline).
    let mut fake = Fake::new(vec![signed_in(), started(), refused("app.failed")]);
    fake.slow.push((2, secs(30)));
    let asked =
        request(&["--prompt", &big, "--target", "machine:vm-1", "--wait", "--timeout", "30"]);
    let Outcome::Failed { error, exit } = run(&mut fake, &asked) else { panic!("{:?}", fake.ran) };
    assert_eq!((error["code"].as_str(), exit), (Some("cloud.start_pending"), 75), "{error}");
    assert_eq!(fake.ran.len(), 3, "{:?}", fake.ran);
}

/// A machine id the steps learn goes into the command to ask again, late or not, so asking again never makes a
/// second machine: a new-machine that answered pending with its id (the fourth review of #37159).
#[test]
pub(super) fn a_pending_new_machine_with_an_id_is_asked_again_by_that_id() {
    let secs = Duration::from_secs;
    let pending = || ok(json!({"pending": true, "machine_id": "vm-7", "status": "creating"}));
    let cases: [(&str, &[&str], u64); 2] = [
        (
            "--environment's create, late",
            &["--environment", "env_1", "--wait", "--timeout", "30"],
            30,
        ),
        ("--environment's create, in time, no --wait", &["--environment", "env_1"], 5),
    ];
    for (case, words, cost) in cases {
        let mut all = vec!["--prompt", "x"];
        all.extend_from_slice(words);
        let mut fake = Fake::new(vec![signed_in(), pending()]);
        fake.slow.push((1, secs(cost)));
        let Outcome::Failed { error, exit } = run(&mut fake, &request(&all)) else {
            panic!("{case}: {:?}", fake.ran)
        };
        assert_eq!(
            (error["code"].as_str(), exit),
            (Some("cloud.start_pending"), 75),
            "{case}: {error}"
        );
        let again = error["details"]["again"].as_str().unwrap_or_default();
        assert!(again.contains("--target machine:vm-7"), "{case}: {error}");
        assert!(
            !again.contains("--environment"),
            "{case}: the machine has its environment: {again}"
        );
        assert_eq!(error["details"]["machine_id"], "vm-7", "{case}: {error}");
        assert_eq!(fake.ran.len(), 2, "{case}: {:?}", fake.ran);
    }
}

/// A create the app answers pending with no machine id yet (only its `creation_id`) is asked again by the name the
/// run gave it, and asking again while it is still on its way (`list-machines` lists it as `creating`) never makes a
/// second machine: the fifth review of #37159.
#[test]
pub(super) fn a_pending_create_with_no_id_is_asked_again_by_its_name_and_never_made_twice() {
    let secs = Duration::from_secs;
    let pending = || ok(json!({"pending": true, "status": "creating", "creation_id": "c-1"}));
    let cases: [(&str, &[&str], u64); 3] = [
        (
            "--environment's create, late",
            &["--environment", "env_1", "--wait", "--timeout", "30"],
            30,
        ),
        ("--environment's create, in time, no --wait", &["--environment", "env_1"], 5),
        (
            "--environment's create, waited on until --timeout",
            &["--environment", "env_1", "--wait", "--timeout", "14"],
            5,
        ),
    ];
    for (case, words, cost) in cases {
        let mut all = vec!["--prompt", "x"];
        all.extend_from_slice(words);
        let mut fake = Fake::new(vec![signed_in(), pending(), still_creating("creating")]);
        fake.slow.push((1, secs(cost)));
        let Outcome::Failed { error, exit } = run(&mut fake, &request(&all)) else {
            panic!("{case}: {:?}", fake.ran)
        };
        assert_eq!(
            (error["code"].as_str(), exit),
            (Some("cloud.start_pending"), 75),
            "{case}: {error}"
        );
        let steps: Vec<&str> = fake.ran.iter().map(|words| words[1].as_str()).collect();
        assert_eq!(
            steps.iter().filter(|step| **step == "new-machine").count(),
            1,
            "{case}: {steps:?}"
        );
        assert!(
            steps.iter().all(|step| ["list-machines", "new-machine"].contains(step)),
            "{case}: nothing started or sent: {steps:?}"
        );
        let create = &fake.ran[1];
        let at = create
            .iter()
            .position(|w| w == "--name")
            .unwrap_or_else(|| panic!("{case}: {create:?}"));
        assert_eq!(create[at + 1], "chat-fresh", "{case}: the run names its own create");
        let again = error["details"]["again"].as_str().unwrap_or_default();
        assert!(again.contains("--name chat-fresh"), "{case}: {error}");
        assert!(
            !again.contains("--environment"),
            "{case}: the create has its environment: {again}"
        );
        assert_eq!(error["details"]["creation_id"], "c-1", "{case}: {error}");

        // Asked again while the create is still on its way, or after it failed: no second machine.
        // `--timeout 9` leaves the one read (5 s) no time for the recovery table's rerun (recover.rs): the answer to that
        // one ask is what is checked here.
        let mut rerun: Vec<&str> =
            again.split_whitespace().skip(3).filter(|word| *word != "--json").collect();
        rerun.extend(["--timeout", "9"]);
        for (status, code, exit) in
            [("creating", "cloud.start_pending", 75), ("failed", "cloud.start_failed", 1)]
        {
            let listed = ok(json!({"account": {"signed_in": true}, "loaded": true,
                "machines": [{"title": "dev", "machine_id": "vm-0"}],
                "creating": [{"creation_id": "c-1", "name": "chat-fresh", "status": status,
                              "reason": "no capacity"}]}));
            let mut fake = Fake::new(vec![listed]);
            let Outcome::Failed { error, exit: got } = run(&mut fake, &request(&rerun)) else {
                panic!("{case}, {status}: {:?}", fake.ran)
            };
            assert_eq!(
                (error["code"].as_str(), got),
                (Some(code), exit),
                "{case}, {status}: {error}"
            );
            assert_eq!(fake.ran.len(), 1, "{case}, {status}: nothing made: {:?}", fake.ran);
        }
    }
}

/// The removal of the run's own prompt file after a failed upload or send is never a step past `--timeout`: with a
/// deadline it is left (mode 0600, in ~/.cmux/prompts on the person's own machine), however slow `cloud exec`
/// would be; without one it runs as before.
#[test]
pub(super) fn a_cleanup_never_holds_the_command_past_its_deadline() {
    let secs = Duration::from_secs;
    let refused = |code: &str| Ran {
        code: 1,
        stderr: json!({"code": code, "message": "no"}).to_string(),
        ..Ran::default()
    };
    let big = "a".repeat(400 * 1024);
    let on_vm_1 = |words: &[&str]| {
        let mut all = vec!["--prompt", big.as_str(), "--target", "machine:vm-1"];
        all.extend_from_slice(words);
        request(&all)
    };

    // The upload fails in time with 45 s left; the cleanup would take 120 s.
    let mut fake = Fake::new(vec![signed_in(), started(), refused("app.failed"), exec_out("")]);
    fake.slow.push((3, secs(120)));
    let began = fake.clock;
    let Outcome::Failed { error, .. } = run(&mut fake, &on_vm_1(&["--wait", "--timeout", "60"]))
    else {
        panic!("{:?}", fake.ran)
    };
    assert_eq!(error["code"], "chat.send_failed", "{error}");
    assert_eq!(fake.ran.len(), 3, "{:?}", fake.ran);
    assert!(fake.clock <= began + secs(60), "ran {:?} past the deadline", fake.clock - began);

    // The send was refused before it started, after the upload; the cleanup would take 120 s.
    let mut fake = Fake::new(vec![
        signed_in(),
        started(),
        exec_out("@@size 393216\n"),
        exec_out("@@size 409600\n"),
        refused("vm_busy"),
        exec_out(""),
    ]);
    fake.slow.push((5, secs(120)));
    let began = fake.clock;
    let Outcome::Failed { error, .. } = run(&mut fake, &on_vm_1(&["--wait", "--timeout", "60"]))
    else {
        panic!("{:?}", fake.ran)
    };
    // A refused send is the machine not answering (sent_failure), as before this change.
    assert_eq!(error["code"], "chat.unreachable", "{error}");
    assert_eq!(fake.ran.len(), 5, "{:?}", fake.ran);
    assert!(fake.clock <= began + secs(60), "ran {:?} past the deadline", fake.clock - began);

    // No --wait, so no deadline: the failed upload's file is removed as before.
    let mut fake = Fake::new(vec![signed_in(), started(), refused("app.failed"), exec_out("")]);
    let Outcome::Failed { error, .. } = run(&mut fake, &on_vm_1(&[])) else {
        panic!("{:?}", fake.ran)
    };
    assert_eq!(error["code"], "chat.send_failed", "{error}");
    assert!(fake.ran[3][5].contains("rm -f"), "{:?}", fake.ran[3]);
    assert_eq!(fake.ran.len(), 4);
}

#[test]
pub(super) fn a_harness_sign_in_failure_is_not_the_cmux_account_signed_out() {
    // acpmux's Cloud text for a Claude with no sign-in (claude_auth.rs `compose_cloud`) and its typed kind:
    // the machine's Claude, never the person's cmux account, so no `cmux cloud sign-in`.
    let claude = "Claude is not signed in here. This Cloud machine has no Claude sign-in (Claude home ~/.claude). \
        Set one up with `cmux inference setup`, then send the message again. \
        (Claude said: Not logged in · Please run /login)";
    for error in [
        json!({"code": "cloud_start_failed", "message": claude}),
        json!({"code": "runtime", "errorKind": "auth.signed_out", "message": "Not logged in · Please run /login"}),
        json!({"code": "chat.failed", "error_kind": "auth.expired", "message": "sign in again"}),
        json!({"code": "auth.signed_out", "message": "Not logged in"}),
    ] {
        assert!(!signed_out(&error), "{error}");
    }
    // The cmux account's own refusals stay signed out.
    for error in [
        json!({"code": "unavailable", "message": "Sign in to use Cloud machines: run Sign In from the command palette, or `cmux cloud sign-in`."}),
        json!({"code": "not_signed_in", "message": "x"}),
        json!({"code": "auth.required", "message": "x"}),
        json!({"code": "cloud_signed_out", "message": "x"}),
    ] {
        assert!(signed_out(&error), "{error}");
    }
}

/// The account's machines, as `cloud list-machines` lists them.
pub(super) fn listed_machines(rows: Value) -> Ran {
    ok(json!({"account": {"signed_in": true}, "machines": rows}))
}

#[test]
pub(super) fn a_start_the_plans_running_cap_refuses_names_the_machines_and_how_to_make_room() {
    let mut fake = Fake::new(vec![
        listed_machines(json!([
            {"machine_id": "vm-a", "title": "api", "status": "running"},
            {"machine_id": "vm-b", "title": "web", "status": "paused"},
            {"machine_id": "vm-x", "title": "broken", "status": "failed"},
        ])),
        Ran {
            code: 1,
            stderr: json!({"code": "cmux.cloud.quota_exceeded",
                           "message": "this plan allows 5 active machines"})
            .to_string(),
            ..Ran::default()
        },
    ]);
    let Outcome::Failed { error, .. } = run(&mut fake, &request(&["--prompt", "hi"])) else {
        panic!("{:?}", fake.ran)
    };
    assert_eq!(error["code"], "cloud.machine_cap");
    let message = error["message"].as_str().unwrap();
    assert!(
        message.starts_with(
            "Cloud could not start a new machine: too many machines are running at once"
        ),
        "{message}"
    );
    // A paid plan has no machine count: the guard's number stays in the app's answer, out of the lead.
    assert!(!message.contains("plan allows"), "{message}");
    assert_eq!(error["details"]["app"]["message"], "this plan allows 5 active machines");
    assert!(
        message.contains("api (running): `cmux cloud start-chat --target vm:vm-a --prompt TEXT --json` or `cmux cloud pause-machine --target vm:vm-a`"),
        "{message}"
    );
    assert!(message.contains("web (paused)"), "{message}");
    // A failed machine is no room: never named.
    assert!(!message.contains("broken"), "{message}");
    assert_eq!(error["details"]["cap"], "running");
    assert_eq!(
        error["details"]["machines"][1]["delete"],
        "cmux cloud kill-machine --target vm:vm-b --confirm"
    );
}

#[test]
pub(super) fn a_new_machine_the_vm_apis_cap_failed_names_the_machines_and_how_to_delete_one() {
    let cap = "VM API: this team has its limit of 20 machines (paused ones count); delete one to make another";
    let mut fake = Fake::new(vec![
        listed_machines(json!([{"machine_id": "vm-b", "title": "web", "status": "paused"}])),
        ok(json!({"pending": true, "machine_id": "vm-new", "machine_name": "chat-fresh"})),
        listed_machines(json!([
            {"machine_id": "vm-b", "title": "web", "status": "paused"},
            {"machine_id": "vm-new", "title": "chat-fresh", "status": "failed",
             "error": {"code": "cloud.provider.unavailable", "message": cap}},
        ])),
    ]);
    let Outcome::Failed { error, .. } = run(&mut fake, &request(&["--prompt", "hi"])) else {
        panic!("{:?}", fake.ran)
    };
    assert_eq!(error["code"], "cloud.machine_cap");
    let message = error["message"].as_str().unwrap();
    assert!(
        message
            .starts_with("Cloud could not start a new machine: too many machines are kept at once"),
        "{message}"
    );
    assert!(!message.contains("limit of 20"), "{message}");
    assert!(
        message.contains("web (paused): `cmux cloud start-chat --target vm:vm-b --prompt TEXT --json` or `cmux cloud kill-machine --target vm:vm-b --confirm`"),
        "{message}"
    );
    assert_eq!(error["details"]["cap"], "held");
    assert_eq!(error["details"]["reason"], cap);
}

#[test]
pub(super) fn a_start_the_spending_cap_refuses_says_so_and_names_only_running_machines() {
    let mut fake = Fake::new(vec![
        listed_machines(json!([
            {"machine_id": "vm-a", "title": "api", "status": "running"},
            {"machine_id": "vm-b", "title": "web", "status": "paused"},
        ])),
        Ran {
            code: 1,
            stderr: json!({"code": "cloud.spend_cap.reached",
                           "message": "this team is at its spending cap"})
            .to_string(),
            ..Ran::default()
        },
    ]);
    let Outcome::Failed { error, .. } = run(&mut fake, &request(&["--prompt", "hi"])) else {
        panic!("{:?}", fake.ran)
    };
    assert_eq!(error["code"], "cloud.spend_cap");
    let message = error["message"].as_str().unwrap();
    assert!(
        message
            .starts_with("Cloud could not start a new machine: your team reached its spending cap"),
        "{message}"
    );
    assert!(message.contains("nothing is lost"), "{message}");
    assert!(message.contains("api (running)"), "{message}");
    // A paused machine cannot start at the cap: never offered.
    assert!(!message.contains("web (paused)"), "{message}");
    assert_eq!(error["details"]["cap"], "spend");
}

#[test]
pub(super) fn a_start_refused_for_a_used_up_claude_limit_answers_its_code_and_when_it_resets() {
    // cmuxterm-hq run 43633859557 (2026-11-14 19:51Z): the app refused every start before its lease, and the
    // JSON said only `unavailable` and the words. The code and the reset now reach the caller as they are.
    let words =
        "Claude's weekly limit is used up until Nov 18, 3am UTC. Pick Codex, or start after then.";
    let mut fake = Fake::new(vec![
        listed_machines(json!([])),
        Ran {
            code: 1,
            stderr: json!({"code": "agent.limit_reached", "message": words,
                           "data": {"action": "cloudStartSession", "reason": words,
                                    "until_at": "2026-11-18T03:00:00Z"}})
            .to_string(),
            ..Ran::default()
        },
    ]);
    let Outcome::Failed { error, .. } = run(&mut fake, &request(&["--prompt", "hi"])) else {
        panic!("{:?}", fake.ran)
    };
    assert_eq!(error["code"], "agent.limit_reached", "{error}");
    assert_eq!(error["message"], words);
    assert_eq!(error["details"]["until_at"], "2026-11-18T03:00:00Z", "{error}");
    // Nothing else is started after a refusal before the lease.
    assert_eq!(fake.ran.len(), 2, "{:?}", fake.ran);
}

#[test]
pub(super) fn only_a_cap_refusal_reads_as_a_cap() {
    use super::cap::{Cap, cap_of};
    assert_eq!(cap_of("cmux.cloud.quota_exceeded", "x", None), Some(Cap::Running));
    assert_eq!(cap_of("cloud.quota.exceeded", "x", None), Some(Cap::Running));
    assert_eq!(cap_of("", "this plan allows 5 active machines", None), Some(Cap::Running));
    assert_eq!(
        cap_of(
            "cloud.provider.unavailable",
            "VM API: this team has its limit of 20 machines (paused ones count); delete one to make another",
            None
        ),
        Some(Cap::Held)
    );
    assert_eq!(
        cap_of(
            "cloud.quota.exceeded",
            "this plan allows 200 machines in all, paused ones included; delete one first",
            None
        ),
        Some(Cap::Held)
    );
    assert_eq!(cap_of("cloud.spend_cap.reached", "x", None), Some(Cap::Spend));
    assert_eq!(cap_of("cmux.cloud.spend_cap_reached", "x", None), Some(Cap::Spend));
    assert_eq!(cap_of("cloud.provider.unavailable", "VM API: HTTP 429", None), None);
    assert_eq!(cap_of("app.unreachable", "no app", None), None);
    // cmux-platform's `details.resource` decides over its words.
    assert_eq!(cap_of("cloud.quota.exceeded", "any words", Some("machines")), Some(Cap::Held));
    // The VM limit by its own code, whatever its words.
    assert_eq!(cap_of("cloud.quota.vm_limit", "any words", None), Some(Cap::Held));
    assert_eq!(cap_of("cmux.cloud.vm_limit", "any words", None), Some(Cap::Held));
    assert_eq!(cap_of("cloud.quota.exceeded", "any words", Some("active")), Some(Cap::Running));
    assert_eq!(
        cap_of("cloud.quota.exceeded", "this plan keeps 200 saved snapshots", Some("saved")),
        None
    );
    assert_eq!(
        cap_of(
            "cloud.quota.exceeded",
            "a team keeps at most 50 environments",
            Some("environments")
        ),
        None
    );
    assert_eq!(cap_of("cloud.spend_cap.reached", "x", Some("active")), Some(Cap::Spend));
    // The app's string-only failure and a stage's reason carry cmux-platform's words, not its code.
    assert_eq!(
        cap_of(
            "unavailable",
            "could not create machine \"w\": this team has reached its spending cap; an admin can raise it",
            None
        ),
        Some(Cap::Spend)
    );
    assert_eq!(
        cap_of(
            "",
            "this team has spent 40.00 USD of its 40.00 USD spending cap; an admin can raise it",
            None
        ),
        Some(Cap::Spend)
    );
}

/// The held cap's refusal, with the machine the platform offers to free (`details.free_up`).
pub(super) fn held_refusal(free_up: Value) -> Ran {
    Ran {
        code: 1,
        stderr: json!({"code": "cmux.cloud.quota_exceeded",
                       "message": "VM API: this team has its limit of 3 machines (paused ones count)",
                       "details": {"resource": "machines", "free_up": free_up}})
        .to_string(),
        ..Ran::default()
    }
}

pub(super) fn three_machines() -> Ran {
    listed_machines(json!([
        {"machine_id": "vm-a", "title": "api", "status": "running"},
        {"machine_id": "vm-b", "title": "web", "status": "paused", "last_active_at": 20},
        {"machine_id": "vm-c", "title": "old", "status": "paused", "last_active_at": 10},
    ]))
}

/// The Cloud app's own records (`cloud.machine.list`): keep and last use on each; the kept one is
/// used longest ago and is never the pick.
pub(super) fn records() -> Ran {
    ok(json!({"machines": [
        {"id": "vm-a", "name": "api", "status": "running", "keep": false, "last_active_at": 30},
        {"id": "vm-b", "name": "web", "status": "paused", "keep": false, "last_active_at": 20},
        {"id": "vm-c", "name": "old", "status": "paused", "keep": false, "last_active_at": 10},
        {"id": "vm-k", "name": "pinned", "status": "paused", "keep": true, "last_active_at": 1},
    ]}))
}

#[test]
pub(super) fn a_cap_refusal_offers_make_room_with_the_machine_the_platform_names() {
    let free = json!({"machine": "vm-b", "name": "web", "reason": "never_used"});
    let mut fake = Fake::new(vec![three_machines(), held_refusal(free)]);
    let Outcome::Failed { error, .. } = run(&mut fake, &request(&["--prompt", "hi"])) else {
        panic!("{:?}", fake.ran)
    };
    assert_eq!(error["code"], "cloud.machine_cap");
    let message = error["message"].as_str().unwrap();
    assert!(
        message.contains(
            "Make room: `cmux cloud start-chat --prompt TEXT --json --make-room` deletes web first"
        ),
        "{message}"
    );
    assert_eq!(error["details"]["make_room"]["how"], "delete");
    assert_eq!(
        error["details"]["make_room"]["command"],
        "cmux vm kill-machine --target vm:vm-b --confirm"
    );
    // Nothing was deleted without --make-room.
    assert_eq!(fake.ran.len(), 2, "{:?}", fake.ran);
}

#[test]
pub(super) fn make_room_deletes_the_offered_machine_and_starts_again_once() {
    let free = json!({"machine": "vm-b", "name": "web", "reason": "failed_create"});
    let sent = exec_out("@@history\n{\"turns\":[]}\n@@send\ndelivery-1\n@@exit 0\n");
    let mut fake = Fake::new(vec![
        three_machines(),
        held_refusal(free),
        ok(json!({"deleted": true})),
        three_machines(),
        started(),
        sent,
    ]);
    let Outcome::Done(answer) = run(&mut fake, &request(&["--prompt", "hi", "--make-room"])) else {
        panic!("{:?}", fake.ran)
    };
    assert_eq!(answer["session_id"], "sess-1");
    assert_eq!(
        fake.ran[2],
        strings(&["cloud", "kill-machine", "--target", "machine:vm-b", "--confirm", "--json"])
    );
}

/// The offered machine is already gone (deleted in the meantime, or the fault drill's id no machine has): the room is
/// made all the same, so the start runs again. Both shapes: the Cloud app's own code, and the app action's `not_found`
/// that `cloud kill-machine` answers for an id no machine has (app-chat-fault-production `machine_cap`, 2026-11-28
/// 11:10Z: "could not free vm_drill… to make room: … No Cloud machine has the id vm_drill…").
#[test]
pub(super) fn make_room_whose_offered_machine_is_already_gone_starts_again() {
    let shapes = [
        json!({"code": "cloud.machine.not_found", "message": "no such machine in this team"}),
        json!({"code": "not_found", "message": "No Cloud machine has the id vm-gone.",
               "data": {"action": "cloudKillMachine", "reason": "No Cloud machine has the id vm-gone."}}),
    ];
    for refused in shapes {
        let free = json!({"machine": "vm-gone", "name": "web", "reason": "failed_create"});
        let gone = Ran { code: 1, stderr: refused.to_string(), ..Ran::default() };
        let sent = exec_out("@@history\n{\"turns\":[]}\n@@send\ndelivery-1\n@@exit 0\n");
        let mut fake = Fake::new(vec![
            three_machines(),
            held_refusal(free),
            gone,
            three_machines(),
            started(),
            sent,
        ]);
        let Outcome::Done(answer) = run(&mut fake, &request(&["--prompt", "hi", "--make-room"]))
        else {
            panic!("{refused}: {:?}", fake.ran)
        };
        assert_eq!(answer["session_id"], "sess-1", "{refused}");
    }
}

#[test]
pub(super) fn make_room_with_nothing_named_archives_the_oldest_paused_machine_and_says_to_ask_again()
 {
    let mut fake = Fake::new(vec![
        three_machines(),
        held_refusal(Value::Null),
        records(),
        ok(json!({"machine": {}})),
    ]);
    let Outcome::Failed { error, .. } =
        run(&mut fake, &request(&["--prompt", "hi", "--make-room"]))
    else {
        panic!("{:?}", fake.ran)
    };
    assert_eq!(error["code"], "cloud.make_room_archiving");
    assert_eq!(fake.ran[2][..4], strings(&["apps", "run", "cmux/cloud", "cloud.machine.list"]));
    assert_eq!(
        fake.ran[3],
        strings(&["cloud", "archive-machine", "--target", "machine:vm-c", "--confirm", "--json"])
    );
    assert!(error["message"].as_str().unwrap().starts_with("archiving old:"), "{error}");
}

#[test]
pub(super) fn make_room_that_is_refused_says_so_and_starts_nothing() {
    let refused = Ran {
        code: 1,
        stderr: json!({"code": "cloud.gesture_required", "message": "archive and delete needs a person"})
            .to_string(),
        ..Ran::default()
    };
    let mut fake = Fake::new(vec![three_machines(), held_refusal(Value::Null), records(), refused]);
    let Outcome::Failed { error, .. } =
        run(&mut fake, &request(&["--prompt", "hi", "--make-room"]))
    else {
        panic!("{:?}", fake.ran)
    };
    assert_eq!(error["code"], "cloud.make_room_failed");
    assert_eq!(fake.ran.len(), 4, "{:?}", fake.ran);
}

#[test]
pub(super) fn make_room_deletes_only_a_machine_the_platform_names_by_id() {
    use super::cap::{Cap, room, used_ms};
    let listed = json!({"machines": [
        {"machine_id": "vm-c", "title": "old", "status": "paused", "created_at": "2026-01-02T00:00:00Z"},
        {"machine_id": "vm-s", "title": "scratch", "status": "running"},
    ]});
    // The running cap: only a named free_up.
    assert_eq!(room(Cap::Running, &json!({}), &listed), None);
    let named = room(Cap::Running, &json!({"free_up": {"machine": "vm-c", "name": null}}), &listed);
    assert_eq!(
        named.map(|room| (room.machine, room.name, room.archive)),
        Some(("vm-c".into(), "old".into(), false))
    );
    // Never a delete from the refusal's words: with no id, only an archive is offered, and its
    // machine is picked from the full records when it runs.
    let offered = room(Cap::Held, &json!({}), &listed).unwrap();
    assert!(offered.archive && offered.machine.is_empty(), "{offered:?}");
    // A kept machine is never archived.
    let kept = json!({"machines": [{"machine_id": "vm-c", "status": "paused", "keep": true}]});
    assert_eq!(room(Cap::Held, &json!({}), &kept), None);
    assert_eq!(used_ms(&json!({"created_at": "1970-01-01T00:00:01Z"})), Some(1000));
    assert_eq!(used_ms(&json!({"last_active_at": 5, "created_at": 9})), Some(5));
}

#[test]
pub(super) fn a_start_with_no_machine_named_says_the_machine_is_new_only_when_it_has_the_fresh_name()
 {
    let sent = || exec_out("@@history\n{\"turns\":[]}\n@@send\ndelivery-1\n@@exit 0\n");
    let mut fake = Fake::new(vec![signed_in(), started(), sent()]);
    let Outcome::Done(answer) = run(&mut fake, &request(&["--prompt", "x"])) else { panic!() };
    assert_eq!(&fake.ran[1][..4], &strings(&["cloud", "start-session", "--name", "chat-fresh"]));
    assert_eq!(answer["new_machine"], true);

    // start-session answered another machine than the fresh name's: nothing says this run made it.
    let other = ok(json!({"machine_id": "vm-2", "machine_name": "dev", "session_id": "sess-1"}));
    let mut fake = Fake::new(vec![signed_in(), other, sent()]);
    let Outcome::Done(answer) = run(&mut fake, &request(&["--prompt", "x"])) else { panic!() };
    assert!(answer.get("new_machine").is_none());
}

/// A name the run makes up is never one a machine or a create has, and never one the list could not say about:
/// a fresh name that is taken, or a list the app has not loaded, ends the run with a typed error before any
/// `start-session` or `new-machine`, so the run never attaches to a person's machine or makes a second of its
/// name (the sixth review of #37159).
#[test]
pub(super) fn a_fresh_name_that_is_taken_or_unread_never_reaches_a_start_or_a_create() {
    let lists = [
        (
            "a machine has it",
            json!({"machines": [{"title": "chat-fresh", "machine_id": "vm-9"}]}),
            "cloud.name_taken",
        ),
        (
            "a create has it",
            json!({"machines": [], "creating": [{"name": "chat-fresh", "status": "creating"}]}),
            "cloud.name_taken",
        ),
        ("the list is not loaded", json!({"loaded": false, "machines": []}), "cloud.list_unread"),
    ];
    let paths: [(&str, &[&str]); 4] = [
        ("start-session, no --wait", &["--prompt", "x"]),
        ("no prompt", &["--wait"]),
        ("start-session, --wait", &["--prompt", "x", "--wait"]),
        ("--environment's new-machine", &["--prompt", "x", "--environment", "env_1"]),
    ];
    for (list, mut listed, code) in lists {
        listed["account"] = json!({"signed_in": true});
        for (path, words) in paths {
            // With a deadline (`--wait`), an unread list is read again by the recovery table (recover.rs) until
            // `--timeout`: still only lists, and never a start.
            let mut answers = Vec::new();
            for _ in 0..40 {
                answers.extend(unloaded_lists(listed.clone()));
            }
            let mut fake = Fake::new(answers);
            let Outcome::Failed { error, exit } = run(&mut fake, &request(words)) else {
                panic!("{list}, {path}: {:?}", fake.ran)
            };
            assert_eq!((error["code"].as_str(), exit), (Some(code), 75), "{list}, {path}: {error}");
            assert!(only_lists(&fake), "{list}, {path}: nothing started or made: {:?}", fake.ran);
        }
    }
}

/// Leo's account, 2026-11-21: `cmux chat --on vm:new --harness claude --no-folder --wait` with no Cloud connection
/// serving claude. The app refuses before any machine (CloudStartSession's Set up Cloud gate), and its retry named
/// this run's fresh name (`cmux vm start-session --name chat-7626761eda3c4404`), a machine `cmux vm ls` never listed.
/// The refusal comes at once, nothing is made, and its retry is this run's own command, which names no machine. A
/// name some machine has, or a list that cannot be read, keeps the app's words.
#[test]
pub(super) fn a_start_refused_before_its_fresh_machine_retries_with_no_machine_named() {
    let setup = "No Cloud connection serves claude yet. Add one in Settings > Cloud (ChatGPT, Claude or an API key), \
                 then run `cmux cloud start-session --name chat-fresh --agent claude` again.";
    let refused = || Ran {
        code: 1,
        stdout: String::new(),
        stderr: json!({"code": "unavailable", "message": setup}).to_string(),
    };
    let asked = request(&["--prompt", "x", "--wait"]);
    let mut fake = Fake::new(vec![signed_in(), refused(), signed_in()]);
    let Outcome::Failed { error, exit } = run(&mut fake, &asked) else { panic!("{:?}", fake.ran) };
    let message = error["message"].as_str().unwrap();
    assert_eq!((exit, error["code"].as_str()), (1, Some("cloud.no_connection")), "{error}");
    let again = "cmux cloud start-chat --prompt TEXT --wait --json";
    assert_eq!(error["details"]["retry"], again, "{error}");
    assert!(message.contains(&format!("Then run `{again}` again.")), "{message}");
    assert!(!message.contains("chat-fresh"), "{message}");
    // At once: one start-session and the list reads, no wait, no new-machine and no second start.
    let verbs: Vec<&str> = fake.ran.iter().map(|step| step[1].as_str()).collect();
    assert_eq!(verbs, ["list-machines", "start-session", "list-machines"], "{:?}", fake.ran);
    assert_eq!(fake.paused, Duration::ZERO);

    // A machine has the name now: the app's command is the one that reaches it.
    let has = ok(json!({"account": {"signed_in": true}, "machines": [{"title": "chat-fresh"}]}));
    let mut fake = Fake::new(vec![signed_in(), refused(), has]);
    let Outcome::Failed { error, .. } = run(&mut fake, &asked) else { panic!("{:?}", fake.ran) };
    assert_eq!(error["details"]["app"]["message"], setup);
    // The list is not read: never refused on an unknown, the app's words stay.
    let unread = Ran { code: 1, stdout: String::new(), stderr: "boom".into() };
    let mut fake = Fake::new(vec![signed_in(), refused(), unread]);
    let Outcome::Failed { error, .. } = run(&mut fake, &asked) else { panic!("{:?}", fake.ran) };
    assert_eq!(error["details"]["app"]["message"], setup);
    // A start on a named machine is the person's own retry: no list is read for it.
    let mut fake = Fake::new(vec![signed_in(), refused()]);
    let Outcome::Failed { error, .. } =
        run(&mut fake, &request(&["--prompt", "x", "--name", "dev"]))
    else {
        panic!("{:?}", fake.ran)
    };
    assert_eq!(error["details"]["app"]["message"], setup);
    assert_eq!(fake.ran.len(), 2, "{:?}", fake.ran);
}

/// The real runner's fresh name: the run's prefix and 16 hex characters from the OS's random source, so two runs
/// (or a person's own machine) share one only by a negligible chance.
#[test]
pub(super) fn a_fresh_name_has_sixteen_random_hex_characters() {
    let mut runner = SelfRunner::new(&GlobalArgs::default());
    let names: Vec<String> = (0..64).map(|_| runner.fresh_name()).collect();
    for name in &names {
        let hex = name.strip_prefix("chat-").unwrap_or_else(|| panic!("{name}"));
        assert!(hex.len() >= 16 && hex.chars().all(|c| c.is_ascii_hexdigit()), "{name}");
    }
    let mut unique = names.clone();
    unique.sort();
    unique.dedup();
    assert_eq!(unique.len(), names.len());
}

#[test]
pub(super) fn a_prompt_to_a_running_chat_on_a_vm_sends_and_waits_without_a_start() {
    let mut fake = Fake::new(vec![
        exec_out(
            "@@history\n{\"turns\":[{\"seq\":3,\"status\":\"completed\",\"endedAt\":9}]}\n@@send\nd-2\n@@exit 0\n",
        ),
        exec_out(
            "@@wait 0\n@@history\n{\"turns\":[{\"seq\":4,\"status\":\"completed\",\"endedAt\":12}]}\n\
             @@last\n{\"sessionId\":\"sess-1\",\"replies\":[\"5\"]}\n@@lastexit 0\n",
        ),
    ]);
    let asked = Request {
        prompt: Some("And 2+3?".into()),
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
        machine: Machine::Target("vm-1".into()),
        wait: true,
        timeout: Duration::from_secs(60),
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
    let Outcome::Done(answer) = send_to(&mut fake, &asked, "vm-1", "sess-1") else {
        panic!("{:?}", fake.ran)
    };
    // The reply of the turn after the one before the send, never the older one.
    assert_eq!(answer["reply"], "5");
    assert_eq!(
        (answer["session_id"].as_str(), answer["sent"].as_bool()),
        (Some("sess-1"), Some(true))
    );
    // No list, no start: only the two runs on the machine.
    assert_eq!(fake.ran.len(), 2, "{:?}", fake.ran);
    assert!(
        fake.ran
            .iter()
            .all(|ran| ran[..4] == strings(&["cloud", "exec", "--target", "machine:vm-1"]))
    );
}

/// `cmux chat send SESSION --wait` with its deadline gone before the send sends nothing, and the command to ask
/// again is that send to that session, never a `start-chat` (which would start another session): with no time
/// at all, and when the upload of a big prompt took the rest of it (the seventh review of #37159).
#[test]
pub(super) fn a_send_to_a_running_chat_past_its_deadline_sends_nothing_and_says_how_to_send_again()
{
    let asked = |prompt: String, secs: u64| Request {
        prompt: Some(prompt),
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
        machine: Machine::Target("vm-1".into()),
        wait: true,
        timeout: Duration::from_secs(secs),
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
    let big = big_prompt(200 * 1024);
    let piece = exec_out(&format!("@@size {}\n", big.len()));
    let cases = [
        ("no time at all", asked("hi".into(), 0), vec![]),
        ("the upload took the rest", asked(big, 3), vec![piece]),
    ];
    for (case, request, answers) in cases {
        let uploads = answers.len();
        let mut fake = Fake::new(answers);
        let Outcome::Failed { error, exit } = send_to(&mut fake, &request, "vm-1", "sess-1") else {
            panic!("{case}: {:?}", fake.ran)
        };
        assert_eq!(
            (error["code"].as_str(), exit),
            (Some("cloud.start_pending"), 75),
            "{case}: {error}"
        );
        assert_eq!(fake.ran.len(), uploads, "{case}: no send: {:?}", fake.ran);
        let again = error["details"]["again"].as_str().unwrap_or_default();
        assert!(again.starts_with("cmux chat send sess-1 --on vm:vm-1 "), "{case}: {again}");
        assert!(again.contains("--wait") && !again.contains("start-chat"), "{case}: {again}");
        assert!(
            !again.contains("hi") && !again.contains("naïve"),
            "{case}: the prompt stays out: {again}"
        );
    }
}
