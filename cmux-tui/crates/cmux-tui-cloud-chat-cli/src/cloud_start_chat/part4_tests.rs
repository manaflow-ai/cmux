use super::part2_tests::*;
use super::part3_tests::*;
use super::*;

/// A create the app answered pending for and that then fails is answered as an immediate refusal is: a cap
/// reason is the cap answer (the account's machines and the commands that free one), whether the failure is
/// on the create's row or on a machine row the create became; a failed machine is never the chat's machine
/// (the eighth review of #37159).
#[test]
fn a_pending_create_that_fails_later_is_answered_as_a_refusal_never_started_on() {
    let held = "VM API: this team has its limit of 20 machines (paused ones count); delete one to make another";
    let running = "this plan allows 5 active machines";
    let web = json!({"machine_id": "vm-b", "title": "web", "status": "paused"});
    let first = || ok(json!({"account": {"signed_in": true}, "machines": [web.clone()]}));
    let row_failed = |reason: &str| {
        ok(json!({"account": {"signed_in": true}, "machines": [web.clone()],
                  "creating": [{"creation_id": "c-1", "name": "chat-fresh", "status": "failed",
                                "reason": reason}]}))
    };
    let machine_failed = |message: &str| {
        ok(json!({"account": {"signed_in": true}, "creating": [], "machines": [web.clone(),
                  {"machine_id": "vm-1", "title": "chat-fresh", "status": "failed",
                   "error": {"code": "cloud.provider.unavailable", "message": message}}]}))
    };
    let cases = [
        ("the create's row, the team's cap", row_failed(held), Some("held")),
        ("the create's row, the plan's cap", row_failed(running), Some("running")),
        ("a failed machine, the team's cap", machine_failed(held), Some("held")),
        ("a failed machine, no cap", machine_failed("the machine did not boot"), None),
    ];
    for (case, later, cap) in cases {
        let mut fake = Fake::new(vec![first(), creating(), later]);
        let Outcome::Failed { error, exit } =
            run(&mut fake, &request(&["--prompt", "x", "--environment", "env_1", "--wait"]))
        else {
            panic!("{case}: {:?}", fake.ran)
        };
        let steps: Vec<&str> = fake.ran.iter().map(|words| words[1].as_str()).collect();
        assert_eq!(
            steps,
            ["list-machines", "new-machine", "list-machines"],
            "{case}: nothing started"
        );
        match cap {
            Some(cap) => {
                assert_eq!(
                    (error["code"].as_str(), exit),
                    (Some("cloud.machine_cap"), 1),
                    "{case}: {error}"
                );
                assert_eq!(error["details"]["cap"], cap, "{case}: {error}");
                let message = error["message"].as_str().unwrap_or_default();
                assert!(message.contains("vm-b"), "{case}: the account's machines: {message}");
            }
            None => {
                assert_eq!(
                    (error["code"].as_str(), exit),
                    (Some("cloud.start_failed"), 1),
                    "{case}: {error}"
                );
                assert!(
                    error["message"].as_str().unwrap_or_default().contains("did not boot"),
                    "{case}: {error}"
                );
            }
        }
    }
}

/// A create still on its way when `--timeout` runs out answers with the name the rerun uses (`machine_name`)
/// beside its `creation_id`, as every other pending answer does (the eighth review of #37159).
#[test]
fn a_late_creation_timeout_names_the_machine_to_ask_again_by() {
    let mut fake = Fake::new(vec![signed_in(), creating(), still_creating("creating")]);
    let asked = request(&["--prompt", "x", "--environment", "env_1", "--wait", "--timeout", "14"]);
    let Outcome::Failed { error, exit } = run(&mut fake, &asked) else { panic!("{:?}", fake.ran) };
    assert_eq!((error["code"].as_str(), exit), (Some("cloud.start_pending"), 75), "{error}");
    assert_eq!(error["details"]["creation_id"], "c-1", "{error}");
    assert_eq!(error["details"]["machine_name"], "chat-fresh", "{error}");
    assert!(
        error["details"]["again"].as_str().unwrap_or_default().contains("--name chat-fresh"),
        "{error}"
    );
}

#[test]
fn from_folder_is_an_existing_folder_of_this_mac_answered_canonical() {
    let dir = tempfile::tempdir().unwrap();
    let canonical = std::fs::canonicalize(dir.path()).unwrap().to_string_lossy().into_owned();
    // A spelling with `.` and `..` parts is the folder's canonical path.
    let spelled = format!("{}/./sub/..", dir.path().display());
    std::fs::create_dir(dir.path().join("sub")).unwrap();
    let parsed = request(&["--prompt", "x", "--from-folder", spelled.as_str()]);
    assert_eq!(parsed.from_folder.as_deref(), Some(canonical.as_str()));
    assert_eq!(parsed.cwd, None);
    let inline = format!("--from-folder={canonical}");
    assert_eq!(
        request(&["--prompt", "x", inline.as_str()]).from_folder.as_deref(),
        Some(canonical.as_str())
    );
    let file = dir.path().join("file.txt");
    std::fs::write(&file, "x").unwrap();
    let missing = dir.path().join("gone");
    for words in [
        vec!["--prompt", "x", "--from-folder", "relative/app"],
        vec!["--prompt", "x", "--from-folder", missing.to_str().unwrap()],
        vec!["--prompt", "x", "--from-folder", file.to_str().unwrap()],
        vec!["--prompt", "x", "--from-folder"],
        // `--cwd` is a folder on the machine; `--from-folder` already names where the chat starts.
        vec!["--prompt", "x", "--from-folder", canonical.as_str(), "--cwd", "/home/cmux/work"],
        vec!["--prompt", "x", "--cwd", "/home/cmux/work", "--from-folder", canonical.as_str()],
    ] {
        assert!(parse(&strings(&words), || Ok(String::new())).is_err(), "{words:?}");
    }
    // `--from-folder --json`: the output flag is never taken as its value.
    let mut output = OutputMode::Human;
    let words = lift_output(&strings(&["--from-folder", "--json"]), &mut output);
    assert_eq!((words.len(), output), (2, OutputMode::Human));
}

#[test]
fn from_folder_goes_to_start_session_as_its_own_argument() {
    let dir = tempfile::tempdir().unwrap();
    let folder = std::fs::canonicalize(dir.path()).unwrap().to_string_lossy().into_owned();
    let mut fake = Fake::new(vec![
        signed_in(),
        started(),
        exec_out("@@history\n{\"turns\":[]}\n@@send\ndelivery-1\n@@exit 0\n"),
        exec_out(
            "@@wait 0\n@@history\n{\"turns\":[{\"seq\":1,\"status\":\"completed\",\"endedAt\":9}]}\n\
             @@last\n{\"sessionId\":\"sess-1\",\"replies\":[\"done\"]}\n@@lastexit 0\n",
        ),
    ]);
    let asked = request(&[
        "--prompt",
        "Run the tests",
        "--from-folder",
        folder.as_str(),
        "--name",
        "dev",
        "--wait",
    ]);
    let Outcome::Done(answer) = run(&mut fake, &asked) else { panic!("{:?}", fake.ran) };
    assert_eq!(answer["reply"], "done");
    // The start names the folder as its own argument.
    assert_eq!(
        fake.ran[1],
        strings(&[
            "cloud",
            "start-session",
            "--name",
            "dev",
            "--agent",
            "claude",
            "--from-folder",
            folder.as_str(),
            "--json"
        ])
    );
    assert_eq!(
        again_command(&asked, &asked.machine),
        format!(
            "cmux cloud start-chat --name dev --from-folder {} --prompt TEXT --wait --json",
            shell_quote(&folder)
        )
    );
}

/// The folder's copy is estimated and decided before any machine is made or taken for it, on every
/// machine a start can name (Leo's 2026-11-10 start at ~/Projects began a 20 GB copy after a machine
/// was already leased): right after the sign-in check, before `cloud new-machine` and `cloud
/// start-session`, and the answer carries it.
#[test]
fn a_folder_start_estimates_its_copy_before_any_machine() {
    let dir = tempfile::tempdir().unwrap();
    let folder = std::fs::canonicalize(dir.path()).unwrap().to_string_lossy().into_owned();
    let cwd = || exec_out("@@cwd\n[]\n");
    for (words, answers, lease) in [
        (vec![], vec![signed_in(), started(), cwd()], "start-session"),
        (vec!["--name", "dev"], vec![signed_in(), started(), cwd()], "start-session"),
        (vec!["--target", "machine:vm-1"], vec![signed_in(), started(), cwd()], "start-session"),
        (
            vec!["--environment", "env_1"],
            vec![signed_in(), made(), started(), cwd()],
            "new-machine",
        ),
    ] {
        let mut fake = Fake::new(answers);
        let mut asked = vec!["--from-folder", folder.as_str()];
        asked.extend(words.iter().copied());
        let Outcome::Done(answer) = run(&mut fake, &request(&asked)) else {
            panic!("{words:?}: {:?}", fake.ran)
        };
        assert_eq!(fake.estimated, vec![(1, folder.clone())], "{words:?}: {:?}", fake.ran);
        assert_eq!(fake.ran[0], strings(&["cloud", "list-machines", "--json"]), "{words:?}");
        assert_eq!(fake.ran[1][1], lease, "{words:?}: the first step after the estimate");
        assert_eq!(answer["estimate"]["mode"], "first_pass", "{words:?}: {answer}");
    }
    // No folder: nothing to estimate, and the answer says nothing of one.
    let mut fake = Fake::new(vec![signed_in(), started(), cwd()]);
    let Outcome::Done(answer) = run(&mut fake, &request(&[])) else { panic!("{:?}", fake.ran) };
    assert!(fake.estimated.is_empty());
    assert!(answer.get("estimate").is_none(), "{answer}");
}

/// A start signed out stops before the estimate: nothing is listed for a start that cannot run.
#[test]
fn a_signed_out_folder_start_lists_nothing() {
    let dir = tempfile::tempdir().unwrap();
    let folder = std::fs::canonicalize(dir.path()).unwrap().to_string_lossy().into_owned();
    let mut fake = Fake::new(vec![ok(json!({"account": {"signed_in": false}, "machines": []}))]);
    let Outcome::Failed { error, .. } =
        run(&mut fake, &request(&["--from-folder", folder.as_str()]))
    else {
        panic!("{:?}", fake.ran)
    };
    assert_eq!(error["code"], "cloud.signed_out");
    assert!(fake.estimated.is_empty());
}

#[test]
fn a_pending_start_from_a_folder_says_the_copy_may_still_run() {
    let dir = tempfile::tempdir().unwrap();
    let folder = std::fs::canonicalize(dir.path()).unwrap().to_string_lossy().into_owned();
    let mut fake = Fake::new(vec![
        signed_in(),
        ok(json!({"pending": true, "machine_id": "vm-9", "text": "still starting"})),
        ok(json!({"machines": [{"title": "dev", "machine_id": "vm-9", "status": "running"}]})),
    ]);
    let asked =
        request(&["--prompt", "x", "--target", "machine:vm-9", "--from-folder", folder.as_str()]);
    let Outcome::Failed { error, exit } = run(&mut fake, &asked) else { panic!() };
    assert_eq!(exit, 75);
    assert!(error["message"].as_str().unwrap().contains(&format!("or copying {folder} to it")));
    assert!(error["details"]["again"].as_str().unwrap().contains("--from-folder"));
}

/// `cloud list-machines` signed in as `user` on `team`, listing `machines` by id.
fn listed_as(user: &str, team: Option<&str>, machines: &[&str]) -> Ran {
    let rows: Vec<Value> =
        machines.iter().map(|id| json!({"machine_id": id, "title": id})).collect();
    ok(json!({"loaded": true, "account": {"signed_in": true, "user_id": user, "team_id": team},
              "machines": rows}))
}

/// A sandboxed Run's `--account` (the fifth review of #39022): nothing starts on another account,
/// and the prompt goes only to a machine the Run's own account lists, read after the start.
#[test]
fn an_account_run_starts_and_sends_only_on_that_account() {
    let asked = request(&["--prompt", "secret", "--wait", "--account", "user:u1|team:t1"]);
    assert_eq!(asked.account.as_deref(), Some("user:u1|team:t1"));
    assert!(parse(&strings(&["--account", "team:t1"]), || Ok(String::new())).is_err());

    // Another person (same team) at the start: nothing starts.
    let mut fake = Fake::new(vec![listed_as("u2", Some("t1"), &["dev"])]);
    let Outcome::Failed { error, .. } = run(&mut fake, &asked) else { panic!("{:?}", fake.ran) };
    assert_eq!(error["code"], "cloud.account_changed");
    assert_eq!(fake.ran.len(), 1, "{:?}", fake.ran);

    // The app switched between the first list and the start: the machine is not the Run's
    // account's, so nothing is sent, and the failure names the machine this run made.
    let mut fake = Fake::new(vec![
        listed_as("u1", Some("t1"), &[]),
        started(),
        listed_as("u2", None, &["vm-1"]),
    ]);
    let Outcome::Failed { error, .. } = run(&mut fake, &asked) else { panic!("{:?}", fake.ran) };
    assert_eq!(error["code"], "cloud.account_changed");
    assert_eq!(error["details"]["machine_id"], "vm-1");
    assert_eq!(error["details"]["app_account"], "user:u2|personal");
    assert!(fake.ran.iter().all(|ran| ran[1] != "exec"), "{:?}", fake.ran);

    // The account's list shows the machine only on a later read: then the prompt goes.
    let mut fake = Fake::new(vec![
        listed_as("u1", Some("t1"), &[]),
        started(),
        listed_as("u1", Some("t1"), &[]),
        listed_as("u1", Some("t1"), &["vm-1"]),
        exec_out("@@history\n{\"turns\":[]}\n@@send\ndelivery-1\n@@exit 0\n"),
        exec_out(
            "@@wait 0\n@@history\n{\"turns\":[{\"seq\":3,\"status\":\"completed\",\"endedAt\":9}]}\n\
             @@last\n{\"sessionId\":\"sess-1\",\"replies\":[\"done\"]}\n@@lastexit 0\n",
        ),
    ]);
    let Outcome::Done(answer) = run(&mut fake, &asked) else { panic!("{:?}", fake.ran) };
    assert_eq!(answer["reply"], "done");

    // A list that never shows it: nothing is sent.
    let mut answers = vec![listed_as("u1", Some("t1"), &[]), started()];
    answers.extend((0..5).map(|_| listed_as("u1", Some("t1"), &["other"])));
    let mut fake = Fake::new(answers);
    let Outcome::Failed { error, .. } = run(&mut fake, &asked) else { panic!("{:?}", fake.ran) };
    assert_eq!(error["code"], "cloud.account_changed");
    assert!(fake.ran.iter().all(|ran| ran[1] != "exec"), "{:?}", fake.ran);

    // Without --account nothing extra is read.
    let mut fake = Fake::new(vec![
        signed_in(),
        started(),
        exec_out("@@history\n{\"turns\":[]}\n@@send\nd\n@@exit 0\n"),
    ]);
    assert!(matches!(run(&mut fake, &request(&["--prompt", "x"])), Outcome::Done(_)));
    assert_eq!(fake.ran.len(), 3, "{:?}", fake.ran);
}

/// A Run's start names its machine (`--name sandbox-run_…`): when the app switched account between
/// the first list and the start, nothing is sent, nothing is deleted here (a free name in one
/// account's list proves nothing in another's: Codex's review of #39022 at 8c2c83b0), and the
/// refusal names the account the app is on, where the Run's cleanup deletes its own machine.
#[test]
fn a_named_machine_on_another_account_gets_nothing_and_names_that_account() {
    let asked = request(&[
        "--prompt",
        "secret",
        "--wait",
        "--name",
        "sandbox-run_1",
        "--account",
        "user:u1|team:t1",
    ]);
    let made =
        ok(json!({"machine_id": "vm-1", "machine_name": "sandbox-run_1", "session_id": "sess-1",
                         "target": "machine:vm-1"}));
    let mut fake =
        Fake::new(vec![listed_as("u1", Some("t1"), &[]), made, listed_as("u2", None, &["vm-1"])]);
    let Outcome::Failed { error, .. } = run(&mut fake, &asked) else { panic!("{:?}", fake.ran) };
    assert_eq!(error["code"], "cloud.account_changed");
    assert_eq!(error["details"]["app_account"], "user:u2|personal");
    assert_eq!(fake.ran.len(), 3, "no send and no delete: {:?}", fake.ran);
}

/// A read the app could not get to the Cloud API at all is asked again, like one it did not answer in time.
#[test]
fn an_unreachable_read_of_the_turn_is_asked_again() {
    let unreachable = Ran {
        code: 1,
        stdout: String::new(),
        stderr: json!({"code": "daemon_error", "data": {"action": "cloudExec"},
                       "message": "exec on Cloud machine: Couldn't reach cmux Cloud (The network connection was \
                                   lost.). Check your network, then try again."})
        .to_string(),
    };
    let mut fake =
        Fake::new(vec![signed_in(), started(), exec_out(SENT), unreachable, exec_out(REPLIED)]);
    let Outcome::Done(answer) = run(&mut fake, &request(&["--prompt", "x", "--wait"])) else {
        panic!("{:?}", fake.ran)
    };
    assert_eq!(answer["unanswered_reads"], 1);
}

/// Leo (2026-11-09): "this no folder selected should be, like, good as well". A start with no
/// `--cwd` and no `--from-folder` is a first-class one: the answer says the chat runs in a fresh
/// folder of its own (`folder: fresh`), names that folder as the machine reports it (`cwd`, read in
/// the send's own exec, so no extra round trip), and gives the way to a repository later
/// (`follow_up.cd`). Nothing waits on a folder: the same steps as any start.
#[test]
fn a_folderless_start_is_fresh_and_reports_the_folder_the_machine_made() {
    let mut fake = Fake::new(vec![
        signed_in(),
        started(),
        exec_out(
            "@@cwd\n{\"sessions\":[{\"sessionId\":\"other\",\"cwd\":\"/home/cmux/work/api\"},\
             {\"sessionId\":\"sess-1\",\"cwd\":\"/home/cmux/chats/peer-7\"}]}\n\
             @@history\n{\"turns\":[]}\n@@send\ndelivery-1\n@@exit 0\n",
        ),
    ]);
    let Outcome::Done(answer) = run(&mut fake, &request(&["--prompt", "hi"])) else {
        panic!("{:?}", fake.ran)
    };
    assert_eq!(answer["folder"], "fresh");
    assert_eq!(answer["cwd"], "/home/cmux/chats/peer-7");
    assert_eq!(answer["follow_up"]["cd"], "cmux chat cd sess-1 DIR|--repo OWNER/NAME");
    // start-session gets no folder, and the send reads where the chat runs in the same exec.
    assert_eq!(
        fake.ran[1],
        strings(&["cloud", "start-session", "--name", "chat-fresh", "--agent", "claude", "--json"])
    );
    assert_eq!(fake.ran.len(), 3, "no step waits on a folder: {:?}", fake.ran);
    assert!(fake.ran[2][5].contains("acp ls --live --machine local --json --fields sessionId,cwd"));
}

#[test]
fn the_folder_kind_and_the_session_folder_read() {
    assert_eq!(folder_kind(None, None), "fresh");
    assert_eq!(folder_kind(Some("/home/cmux/work/api"), None), "given");
    assert_eq!(folder_kind(None, Some("/Users/you/src/cmux")), "copied");
    let rows = "[{\"id\":\"s-2\",\"cwd\":\"/root/chats/s-2\"}]".to_owned();
    assert_eq!(session_cwd(Some(&rows), "s-2").as_deref(), Some("/root/chats/s-2"));
    assert_eq!(session_cwd(Some(&rows), "s-3"), None);
    assert_eq!(session_cwd(Some(&"not json".to_owned()), "s-2"), None);
    assert_eq!(session_cwd(None, "s-2"), None);
    // A start with no read (an older machine's ls) still answers: given keeps its --cwd.
    let mut fake = Fake::new(vec![
        signed_in(),
        started(),
        exec_out("@@history\n{\"turns\":[]}\n@@send\ndelivery-1\n@@exit 0\n"),
    ]);
    let given = request(&["--prompt", "hi", "--cwd", "/home/cmux/work/api"]);
    let Outcome::Done(answer) = run(&mut fake, &given) else { panic!("{:?}", fake.ran) };
    assert_eq!(answer["folder"], "given");
    assert_eq!(answer["cwd"], "/home/cmux/work/api");
}

/// `cmux chat read SESSION` of a chat on a Cloud VM reads its records there (one exec of `acp tail`, no
/// attach) and answers `cmux chat read`'s page: the prompt and the reply as items.
#[test]
fn a_vm_chats_read_is_its_transcript_from_the_machine() {
    let records = [
        json!({"seq": 1, "at": 1_000, "dir": "mux", "kind": "user_message", "msg": {"text": "hi"}}),
        json!({"seq": 2, "at": 1_100, "dir": "in", "kind": "update",
               "msg": {"method": "session/update",
                       "params": {"update": {"sessionUpdate": "agent_message_chunk",
                                             "content": {"type": "text", "text": "hello"}}}}}),
        json!({"seq": 3, "at": 1_200, "dir": "mux", "kind": "turn_result", "msg": {"status": "completed"}}),
    ];
    let lines: Vec<String> = records.iter().map(Value::to_string).collect();
    let mut fake =
        Fake::new(vec![exec_out(&format!("@@events\n{}\n@@exit 0\n", lines.join("\n")))]);
    let Outcome::Done(page) = read_on(&mut fake, "vm-1", "s-1", 0, 50) else {
        panic!("{:?}", fake.ran)
    };
    assert_eq!(fake.ran.len(), 1, "{:?}", fake.ran);
    let script = fake.ran[0].last().cloned().unwrap_or_default();
    assert!(fake.ran[0].iter().any(|word| word.contains("acp tail s-1 --last 2000")), "{script}");
    assert_eq!(page["machine_id"], "vm-1");
    assert_eq!(page["chat"], "s-1");
    let items = page["items"].as_array().cloned().unwrap_or_default();
    let texts: Vec<&str> = items.iter().filter_map(|item| item["text"].as_str()).collect();
    assert!(texts.contains(&"hi") && texts.contains(&"hello"), "{page}");
}

/// A chat the machine cannot read is `chat.read_failed` naming the VM, not an empty page.
#[test]
fn a_vm_chat_the_machine_cannot_read_is_an_error() {
    let mut fake = Fake::new(vec![exec_out("@@events\nno session s-9\n@@exit 1\n")]);
    let Outcome::Failed { error, exit } = read_on(&mut fake, "vm-1", "s-9", 0, 50) else {
        panic!()
    };
    assert_eq!(exit, 1);
    assert_eq!(error["code"], "chat.read_failed");
    assert!(error["message"].as_str().unwrap_or_default().contains("vm:vm-1"), "{error}");
}

/// `cmux chat wait SESSION` of a chat on a Cloud VM waits there for its newest turn and answers its reply.
#[test]
fn a_vm_chats_wait_answers_the_newest_turns_reply() {
    let mut fake = Fake::new(vec![exec_out(
        "@@wait 0\n@@history\n{\"turns\":[{\"seq\":4,\"endedAt\":9,\"status\":\"completed\"}]}\n\
         @@last\n{\"sessionId\":\"s-1\",\"replies\":[\"done\"]}\n@@lastexit 0\n",
    )]);
    let Outcome::Done(answer) = wait_on(&mut fake, "vm-1", "s-1", Duration::from_secs(60)) else {
        panic!("{:?}", fake.ran)
    };
    assert_eq!(answer["reply"], "done");
    assert_eq!(answer["session_id"], "s-1");
    assert_eq!(answer["machine_id"], "vm-1");
}

/// A stand-in `cmux` for the drill's real runner: it logs each step's words to `steps`, answers `cloud
/// list-machines` signed in, and on `stall` (a verb) starts a child that sleeps far past any deadline, writing its
/// pid to `child.pid`, and only after it ends writes `sent`: what the step would have done.
#[cfg(target_os = "linux")]
fn stalling_cmux(dir: &std::path::Path, stall: &str) -> std::path::PathBuf {
    use std::os::unix::fs::PermissionsExt as _;
    let dir = dir.display();
    let script = format!(
        "#!/bin/sh\n\
         echo \"$*\" >> '{dir}/steps'\n\
         case \"$*\" in\n\
         *list-machines*) echo '{{\"result\":{{\"account\":{{\"signed_in\":true}},\"machines\":[{{\"title\":\"dev\"}}]}}}}' ;;\n\
         *'cloud {stall}'*) sleep 600 & echo $! > '{dir}/child.pid'; wait; echo done > '{dir}/sent' ;;\n\
         *) echo '{{\"result\":{{}}}}' ;;\n\
         esac\n"
    );
    let path = std::path::PathBuf::from(format!("{dir}/cmux"));
    std::fs::write(&path, script).unwrap();
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755)).unwrap();
    path
}

/// Whether `pid` (read from `file`) still runs: a gone or zombie process does not.
#[cfg(target_os = "linux")]
fn still_runs(file: &std::path::Path) -> bool {
    let pid =
        std::fs::read_to_string(file).unwrap_or_else(|error| panic!("{}: {error}", file.display()));
    let stat = std::fs::read_to_string(format!("/proc/{}/stat", pid.trim())).unwrap_or_default();
    stat.rsplit_once(") ").is_some_and(|(_, rest)| !rest.starts_with('Z'))
}

/// Polls `still_runs` for up to 2 s: the killed group's processes go as soon as the kernel delivers SIGKILL.
#[cfg(target_os = "linux")]
fn gone(file: &std::path::Path) -> bool {
    let until = Instant::now() + Duration::from_secs(2);
    while Instant::now() < until {
        if !still_runs(file) {
            return true;
        }
        std::thread::sleep(Duration::from_millis(20));
    }
    false
}

/// A bounded step that exits at once but leaves a backgrounded grandchild holding its stdout answers right away
/// with its own output, and the grandchild is killed with the step's group: neither the pipe nor the leftover
/// outlives the step. Without it, reading the output waited on the grandchild, past any deadline.
#[cfg(target_os = "linux")]
#[test]
fn a_bounded_step_that_exits_leaving_a_grandchild_on_its_pipe_answers_and_leaves_nothing() {
    let dir = tempfile::tempdir().unwrap();
    let pid_file = dir.path().join("child.pid");
    let mut command = cmux_process::Command::new("sh");
    command.arg("-c").arg(format!("sleep 600 & echo $! > '{}'; echo hi", pid_file.display()));
    let began = Instant::now();
    let ran = internal::bounded::output_by(command, began + Duration::from_secs(5));
    let took = began.elapsed();
    assert_eq!((ran.code, ran.stdout.as_str()), (0, "hi\n"), "{}", ran.stderr);
    assert!(took < Duration::from_secs(3), "answered {took:?} after the step exited");
    assert!(gone(&pid_file), "the step's grandchild outlived it");
}

/// A runner with a deadline gives each `cloud exec` what is left of it, less the KILL grace and the exec's dispatch,
/// as the remote command's own limit (the machine's `timeout`, which kills the script's whole group there), so
/// nothing runs on the machine past it; with too little left no exec is asked. A runner without one sends the
/// script as it is.
#[test]
fn a_remote_exec_gets_the_deadline_s_remaining_budget() {
    let mut fake = Fake::new(vec![exec_out("hi\n"), exec_out("hi\n")]);
    assert_eq!(exec(&mut fake, "vm-1", "echo hi"), Ok("hi\n".to_owned()));
    let command = |ran: &Vec<String>| {
        let at = ran.iter().position(|word| word == "--command").unwrap();
        ran[at + 1].clone()
    };
    assert_eq!(command(&fake.ran[0]), "echo hi", "no deadline: the script as it is");
    fake.until = Some(fake.clock + Duration::from_millis(30_400));
    assert_eq!(exec(&mut fake, "vm-1", "echo hi"), Ok("hi\n".to_owned()));
    assert_eq!(command(&fake.ran[1]), "timeout -k 1 27 sh -c 'echo hi'");
    fake.until = Some(fake.clock + Duration::from_millis(3_400));
    assert!(
        exec(&mut fake, "vm-1", "echo hi").is_err(),
        "under a second left after the grace and the dispatch: nothing is asked"
    );
    assert_eq!(fake.ran.len(), 2);
    // A send on such a runner bounds every exec of its run the same way.
    let mut fake = Fake::new(vec![exec_out("@@history\n{\"turns\":[]}\n@@send\nd-1\n@@exit 0\n")]);
    fake.until = Some(fake.clock + Duration::from_secs(60));
    let asked = request(&["--prompt", "count"]);
    let _ = send_to(&mut fake, &asked, "vm-1", "sess-1");
    let first = command(&fake.ran[0]);
    assert!(first.starts_with("timeout -k 1 57 sh -c "), "{first}");
}

/// The remote limit holds even when the exec reaches the machine late and the script ignores TERM: run as the
/// machine runs it, after a 0.7 s dispatch, a script that writes a timestamp every 50 ms never writes one past the
/// deadline, and nothing after. A budget that only the grace and the dispatch would fill sends nothing (the
/// reviewer's 1.1 s budget, whose marker landed at 1.402 s, and 1.502 s with TERM ignored).
#[cfg(target_os = "linux")]
#[test]
fn a_remote_script_ends_by_the_deadline_when_it_starts_late_or_ignores_term() {
    assert_eq!(internal::bounded::remote_script("true", Duration::from_millis(1_100)), None);
    for (case, trap) in [("dispatch delay", ""), ("TERM ignored", "trap '' TERM; ")] {
        let dir = tempfile::tempdir().unwrap();
        let marker = dir.path().join("marker");
        let budget = Duration::from_millis(4_500);
        let deadline = std::time::SystemTime::now() + budget;
        let script =
            format!("{trap}while :; do date +%s%N >> '{}'; sleep 0.05; done", marker.display());
        let wrapped = internal::bounded::remote_script(&script, budget).unwrap();
        // The exec's way to the machine.
        std::thread::sleep(Duration::from_millis(700));
        let ran = cmux_process::Command::new("sh").arg("-c").arg(&wrapped).output().unwrap();
        assert!(!ran.status.success(), "{case}: the limit ended it");
        let stamps = std::fs::read_to_string(&marker).unwrap();
        let last: u128 = stamps.lines().last().unwrap().trim().parse().unwrap();
        let deadline = deadline.duration_since(std::time::UNIX_EPOCH).unwrap().as_nanos();
        assert!(
            last <= deadline,
            "{case}: a stamp {} ms past the deadline",
            (last - deadline) / 1_000_000
        );
        std::thread::sleep(Duration::from_millis(300));
        assert_eq!(std::fs::read_to_string(&marker).unwrap(), stamps, "{case}: it wrote on");
    }
}

/// The drill's app requests (its `auth.token`) stop at its deadline, however long the app keeps answering the
/// liveness ping the request asks between read windows; past the deadline none is asked. Without it the request
/// waited as long as the app lived.
#[cfg(unix)]
#[test]
fn a_drill_s_slow_auth_token_stops_at_its_deadline() {
    use std::io::{BufRead as _, Write as _};
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("app.sock");
    let listener = std::os::unix::net::UnixListener::bind(&path).unwrap();
    std::thread::spawn(move || {
        for stream in listener.incoming() {
            let Ok(stream) = stream else { return };
            std::thread::spawn(move || {
                let mut writer = stream.try_clone().unwrap();
                let mut reader = std::io::BufReader::new(stream);
                let mut line = String::new();
                // The app is alive (it answers every ping) and never answers the request itself.
                while reader.read_line(&mut line).is_ok_and(|read| read > 0) {
                    if line.trim() == "ping" {
                        let _ = writer.write_all(b"PONG\n");
                    }
                    line.clear();
                }
            });
        }
    });
    let global = GlobalArgs { app_socket: Some(path), ..GlobalArgs::default() };
    let began = Instant::now();
    let mut runner = SelfRunner::new(&global).until(began + Duration::from_secs(1));
    let answer = runner.app("auth.token", json!({}), Duration::from_millis(200));
    let took = began.elapsed();
    assert!(matches!(answer, Some(Err(_))), "{answer:?}");
    assert!(took < Duration::from_secs(4), "answered {took:?} after a 1 s deadline");
    assert_eq!(
        runner.app("auth.token", json!({}), Duration::from_secs(30)),
        Some(Err(internal::bounded::past_deadline())),
        "past the deadline nothing is asked"
    );
}

/// Turns the test below into its own child process.
#[cfg(target_os = "linux")]
const EXIT_CHILD: &str = "CMUX_TEST_DRILL_EXIT_CHILD";

/// A step a thread still runs when the drill ends (a send it gave up on) is killed on the drill's exit path, before
/// the process exits: a real process starts the step on its own thread, takes that path and exits with the thread
/// still waiting, and the step's child is gone. Without it the process exited first and the step ran on.
#[cfg(target_os = "linux")]
#[test]
fn the_drill_s_exit_kills_a_step_its_threads_still_run() {
    if let Some(dir) = std::env::var_os(EXIT_CHILD) {
        let dir = std::path::PathBuf::from(dir);
        let cmux = stalling_cmux(&dir, "exec");
        std::thread::spawn(move || {
            let until = Instant::now() + Duration::from_secs(600);
            let mut runner = SelfRunner::new(&GlobalArgs::default()).running(cmux).until(until);
            let _ = exec(&mut runner, "vm-1", "true");
        });
        let started = Instant::now();
        while !dir.join("child.pid").exists() && started.elapsed() < Duration::from_secs(10) {
            std::thread::sleep(Duration::from_millis(20));
        }
        internal::bounded::kill_steps();
        std::process::exit(0);
    }
    let dir = tempfile::tempdir().unwrap();
    let ran = cmux_process::Command::new(std::env::current_exe().unwrap())
        .arg("the_drill_s_exit_kills_a_step_its_threads_still_run")
        .arg("--nocapture")
        .env(EXIT_CHILD, dir.path())
        .output()
        .unwrap();
    assert!(ran.status.success(), "{}", String::from_utf8_lossy(&ran.stderr));
    assert!(gone(&dir.path().join("child.pid")), "the step outlived the drill's exit");
    assert!(!dir.path().join("sent").exists(), "the step finished after the drill's exit");
}

/// A promptless start answers the chat tab's number on the machine's daemon as `daemon_tab` (start-session's
/// `surface_id`), what the carrier fault drill attaches to; a start-session that names none leaves it out.
#[test]
fn a_promptless_start_answers_the_chat_s_daemon_tab() {
    let mut named = started_value();
    named["surface_id"] = json!("7");
    for (started, tab) in [(named, json!(7)), (started_value(), Value::Null)] {
        let mut fake = Fake::new(vec![signed_in(), ok(started), exec_out("@@cwd\n")]);
        let Outcome::Done(answer) = run(&mut fake, &request(&[])) else { panic!("{:?}", fake.ran) };
        assert_eq!(answer.get("daemon_tab").cloned().unwrap_or(Value::Null), tab);
    }
}

/// A list the app never loaded says why (cmuxterm-hq run 43553290380): its refresh failed, and that failure
/// reaches only the app's last Cloud error (`cloud.machines`' `last_error`), which `cloud.list_unread` now names.
/// An app with no last error, or none that answers, refuses as before.
#[test]
fn an_unread_list_names_the_apps_last_cloud_error() {
    let unread =
        json!({"account": {"signed_in": true}, "loaded": false, "machines": [], "creating": []});
    let why = "machine list failed: the cmux app did not answer in time";
    let paths: [(&str, &[&str]); 2] = [
        ("a fresh name", &["--prompt", "x"]),
        ("--environment's name", &["--prompt", "x", "--environment", "env_1", "--name", "py-1"]),
    ];
    for (path, words) in paths {
        for (stream, said) in [
            (Some(Ok(json!({"loaded": false, "last_error": why}))), Some(why)),
            (Some(Ok(json!({"loaded": false, "last_error": null}))), None),
            (Some(Err(json!({"code": "policy_refused"}))), None),
            (None, None),
        ] {
            let mut fake = Fake::new(unloaded_lists(unread.clone()));
            fake.stream = stream;
            let Outcome::Failed { error, exit } = run(&mut fake, &request(words)) else {
                panic!("{path}: {:?}", fake.ran)
            };
            assert_eq!((error["code"].as_str(), exit), (Some("cloud.list_unread"), 75), "{path}");
            assert_eq!(error["details"]["last_error"].as_str(), said, "{path}: {error}");
            let message = error["message"].as_str().unwrap();
            assert_eq!(message.contains(why), said.is_some(), "{path}: {message}");
            assert!(
                message.contains("run this command again")
                    || message.contains("Run this command again")
            );
            assert_eq!(fake.called[0].0, "cloud.machines", "{path}");
            assert!(only_lists(&fake), "{path}: nothing started or made: {:?}", fake.ran);
        }
    }
}

/// An app that is not connected (the relay's `unavailable`: closed, or a locked or asleep Mac) never loads its
/// list however long one waits, so the refusal names it and says to open or unlock the app, not to run it again
/// in a moment, and is not retryable; a connected app still loading is retryable, as its message says
/// (ask-259986a6c4: interim-coord's 3 NIGHTLY readbacks read `cloud.list_unread` from an app not connected).
#[test]
fn an_app_not_connected_says_so_and_a_loading_one_is_retryable() {
    let unread =
        json!({"account": {"signed_in": true}, "loaded": false, "machines": [], "creating": []});
    let paths: [(&str, &[&str]); 2] = [
        ("a fresh name", &["--prompt", "x"]),
        ("--environment's name", &["--prompt", "x", "--environment", "env_1", "--name", "py-1"]),
    ];
    for (path, words) in paths {
        let gone = json!({"code": "unavailable", "message": "needs the cmux Mac app connected"});
        let mut fake = Fake::new(unloaded_lists(unread.clone()));
        fake.stream = Some(Err(gone));
        let Outcome::Failed { error, exit } = run(&mut fake, &request(words)) else {
            panic!("{path}: {:?}", fake.ran)
        };
        assert_eq!((error["code"].as_str(), exit), (Some("cloud.app_not_connected"), 75), "{path}");
        assert_eq!(error["retryable"], false, "{path}");
        assert_eq!(error["details"]["app"], "not_connected", "{path}");
        let message = error["message"].as_str().unwrap();
        assert!(message.contains("open or unlock the app"), "{path}: {message}");
        assert!(!message.contains("in a moment"), "{path}: {message}");
        assert!(only_lists(&fake), "{path}: nothing started or made: {:?}", fake.ran);

        let mut fake = Fake::new(unloaded_lists(unread.clone()));
        fake.stream = Some(Ok(json!({"loaded": false, "last_error": null})));
        let Outcome::Failed { error, .. } = run(&mut fake, &request(words)) else {
            panic!("{path}: {:?}", fake.ran)
        };
        assert_eq!(error["code"], "cloud.list_unread", "{path}");
        assert_eq!(error["retryable"], true, "{path}");
    }
}

/// Leo: "you guys kept fighting focus". `--no-focus` is an agent's or a probe's start that leaves the
/// person's app as it is: every app step it runs (`new-machine`, `start-session`) says `--no-focus`, and
/// so does the command to ask again. Without it every step is today's, word for word.
#[test]
fn no_focus_reaches_every_app_step_and_the_command_again() {
    let app_steps = |asked: &Request| {
        let mut fake = Fake::new(vec![
            signed_in(),
            made(),
            started(),
            exec_out("@@history\n{\"turns\":[]}\n@@send\nd\n@@exit 0\n"),
        ]);
        let Outcome::Done(_) = run(&mut fake, asked) else { panic!("{:?}", fake.ran) };
        let steps: Vec<Vec<String>> = fake
            .ran
            .into_iter()
            .filter(|step| matches!(step[1].as_str(), "new-machine" | "start-session"))
            .collect();
        assert_eq!(steps.len(), 2, "{steps:?}");
        steps
    };
    let quiet = request(&["--prompt", "x", "--environment", "python-dev", "--no-focus"]);
    for step in app_steps(&quiet) {
        assert!(step.iter().any(|word| word == "--no-focus"), "{step:?}");
    }
    assert!(again_command(&quiet, &Machine::Target("vm-1".into())).contains(" --no-focus"));

    let plain = request(&["--prompt", "x", "--environment", "python-dev"]);
    for step in app_steps(&plain) {
        assert!(!step.iter().any(|word| word == "--no-focus"), "{step:?}");
    }
    assert!(!again_command(&plain, &Machine::Target("vm-1".into())).contains("--no-focus"));
    // `cmux cloud start-chat --help` lists it: an install that keys on it finds it there.
    assert!(crate::host::START_CHAT_USAGE.contains("[--no-focus]"));
}

/// cmux#46701: the composer's Cloud start picks the harness, model, effort and mode, and a folder
/// or No folder; `cloud start-chat` (and `cmux chat --on cloud`) takes each of them.
#[test]
fn effort_mode_and_no_folder_are_parsed_checked_and_asked_again() {
    let asked = request(&[
        "--agent",
        "codex",
        "--model",
        "gpt-x",
        "--effort",
        "high",
        "--mode",
        "plan",
        "--no-folder",
        "-p",
        "go",
    ]);
    assert_eq!(asked.agent, "codex");
    assert_eq!(asked.effort.as_deref(), Some("high"));
    assert_eq!(asked.mode.as_deref(), Some("plan"));
    assert_eq!((asked.cwd.as_deref(), asked.from_folder.as_deref()), (None, None));
    let again = again_command(&asked, &Machine::Target("vm-1".into()));
    assert!(again.contains("--effort high") && again.contains("--mode plan"), "{again}");
    assert_eq!(request(&["-p", "go"]).effort, None);
    let long = "e".repeat(65);
    for bad in ["", "-x", "a b", "$(id)", "a'b", long.as_str()] {
        assert!(parse(&strings(&["--effort", bad, "-p", "go"]), || Ok(String::new())).is_err());
        assert!(parse(&strings(&["--mode", bad, "-p", "go"]), || Ok(String::new())).is_err());
    }
    let refused =
        parse(&strings(&["--no-folder", "--cwd", "/w", "-p", "go"]), || Ok(String::new()));
    assert_eq!(refused.unwrap_err().0, NO_FOLDER_WITH_FOLDER);
    assert!(TAKES_VALUE.contains(&"--effort") && TAKES_VALUE.contains(&"--mode"));
    assert!(!TAKES_VALUE.contains(&"--no-folder"));
}

#[test]
fn the_settings_script_sets_mode_then_effort_quoted() {
    assert_eq!(settings_script(&request(&["-p", "go"]), "sess-1"), None);
    let script =
        settings_script(&request(&["--effort", "xhigh", "--mode", "plan", "-p", "go"]), "s 1")
            .unwrap();
    assert!(script.starts_with(GUEST_PRELUDE));
    let mode = script.find("acp session set 's 1' mode=plan").expect(&script);
    let effort = script.find("acp session set 's 1' effort=xhigh").expect(&script);
    assert!(mode < effort, "{script}");
    assert!(script.contains("&&"), "the first refusal stops it: {script}");
}

/// A Cloud start with an effort: the session is set before the prompt is sent, in its own exec,
/// and the answer names the effort and the fresh folder.
#[test]
fn a_cloud_start_sets_effort_and_mode_before_the_first_prompt() {
    let mut fake = Fake::new(vec![
        signed_in(),
        started(),
        exec_out("@@set\nok\nok\n@@exit 0\n"),
        exec_out("@@history\n{\"turns\":[]}\n@@send\ndelivery-1\n@@exit 0\n"),
    ]);
    let asked = request(&["--effort", "low", "--mode", "plan", "--no-folder", "-p", "1+1?"]);
    let Outcome::Done(answer) = run(&mut fake, &asked) else { panic!("{:?}", fake.ran) };
    assert_eq!((answer["effort"].as_str(), answer["mode"].as_str()), (Some("low"), Some("plan")));
    assert_eq!(answer["folder"], "fresh");
    assert_eq!(answer["sent"], true);
    assert_eq!(&fake.ran[2][..4], &strings(&["cloud", "exec", "--target", "machine:vm-1"]));
    assert!(fake.ran[2][5].contains("acp session set sess-1 effort=low"), "{:?}", fake.ran[2]);
    assert!(!fake.ran[2][5].contains("acp send"), "set before, never with, the send");
    assert!(fake.ran[3][5].contains("acp send --no-wait sess-1 -"));
}

/// The settings exec failing on the way (the service busy, no route) is asked again; the chat is not left
/// without its effort (`chat.settings_refused`, 32 of 33 in 24 h on 2026-11-28).
#[test]
fn a_settings_exec_that_fails_on_the_way_is_asked_again() {
    let busy = || Ran {
        code: 1,
        stdout: String::new(),
        stderr: "the Cloud service is busy; retry shortly".into(),
    };
    let mut fake = Fake::new(vec![
        signed_in(),
        started(),
        busy(),
        busy(),
        exec_out("@@set\nok\n@@exit 0\n"),
        exec_out("@@history\n{\"turns\":[]}\n@@send\ndelivery-1\n@@exit 0\n"),
    ]);
    let asked = request(&["--effort", "low", "--no-folder", "-p", "1+1?"]);
    let Outcome::Done(answer) = run(&mut fake, &asked) else { panic!("{:?}", fake.ran) };
    assert_eq!(answer["effort"].as_str(), Some("low"));
    assert_eq!(answer["sent"], true);
}

/// A settings exec the Cloud refused as final (a forbidden machine) is not asked again.
#[test]
fn a_settings_exec_refused_as_final_is_not_asked_again() {
    let forbidden = Ran {
        code: 1,
        stdout: String::new(),
        stderr: json!({"code": "vm_forbidden", "message": "you may not use this machine"})
            .to_string(),
    };
    let mut fake = Fake::new(vec![signed_in(), started(), forbidden]);
    let asked = request(&["--effort", "low", "--no-folder", "-p", "1+1?"]);
    let Outcome::Failed { error, .. } = run(&mut fake, &asked) else { panic!("{:?}", fake.ran) };
    assert_eq!(error["code"], "chat.settings_refused");
    assert_eq!(fake.ran.len(), 3, "one exec, no retry: {:?}", fake.ran);
}

/// A refused effort: the chat started, nothing is sent, and the answer says how to go on.
#[test]
fn a_refused_effort_sends_nothing_and_names_the_chat() {
    let mut fake = Fake::new(vec![
        signed_in(),
        started(),
        exec_out("@@set\nError: unknown value turbo for effort\n@@exit 1\n"),
    ]);
    let asked = request(&["--effort", "turbo", "-p", "1+1?"]);
    let Outcome::Failed { error, exit } = run(&mut fake, &asked) else { panic!("{:?}", fake.ran) };
    assert_eq!((error["code"].as_str(), exit), (Some("chat.settings_refused"), 1));
    let message = error["message"].as_str().unwrap();
    assert!(message.contains("unknown value turbo") && message.contains("sess-1"), "{message}");
    assert_eq!(error["details"]["answer"]["session_id"], "sess-1");
    assert_eq!(fake.ran.len(), 3, "no send after the refusal: {:?}", fake.ran);
}

// Leo, 2026-11-29: "autocloud needs to be able to be at least as good if not better than lane start".
#[test]
fn repo_is_one_ask_with_its_ref_and_no_other_folder() {
    let parse_ok = |words: &[&str]| parse(&strings(words), || Ok(String::new()));
    let Ok(Parsed::Run(asked)) = parse_ok(&["--repo", "manaflow-ai/cmux", "-p", "go"]) else {
        panic!("--repo parses");
    };
    assert_eq!(asked.repo, Some(("manaflow-ai/cmux".to_owned(), None)));
    for words in [
        &["--repo", "o/n@main", "-p", "go"][..],
        &["--repo", "o/n", "--ref", "main", "-p", "go"],
        &["--repo=o/n", "--ref=main", "-p", "go"],
    ] {
        let Ok(Parsed::Run(asked)) = parse_ok(words) else { panic!("{words:?} parses") };
        assert_eq!(asked.repo, Some(("o/n".to_owned(), Some("main".to_owned()))), "{words:?}");
    }
    for refused in [
        &["--repo", "o/n", "--cwd", "/w", "-p", "go"][..],
        &["--repo", "o/n", "--no-folder", "-p", "go"],
    ] {
        assert_eq!(parse_ok(refused).unwrap_err().0, REPO_WITH_FOLDER, "{refused:?}");
    }
    assert!(parse_ok(&["--ref", "main", "-p", "go"]).is_err());
    assert!(parse_ok(&["--repo", "nope", "-p", "go"]).is_err());
    assert!(parse_ok(&["--repo", "o/n@main", "--ref", "dev", "-p", "go"]).is_err());
    assert!(TAKES_VALUE.contains(&"--repo") && TAKES_VALUE.contains(&"--ref"));
}

// Leo, 2026-11-29: "now we need to have stuff better for autocloud": the first prompt runs in the clone.
#[test]
fn a_repo_start_clones_and_sends_the_first_prompt_to_the_chat_in_the_clone() {
    let attached = json!({"repo": "manaflow-ai/cmux", "folder": "/home/cmux/chats/sess-1/cmux",
                          "state": "done"});
    let forked = format!("@@fork\n{}\n@@exit 0", json!({"sessionId": "sess-2"}));
    let mut fake = Fake::new(vec![
        signed_in(),
        started(),
        exec_out("@@started\n"),
        exec_out(&format!("@@done\n{attached}\n")),
        exec_out(&forked),
        exec_out("@@exit 0\n"),
        exec_out("@@history\n{\"turns\":[]}\n@@send\ndelivery-1\n@@exit 0\n"),
    ]);
    let asked = request(&["--repo", "manaflow-ai/cmux", "--prompt", "pwd"]);
    let Outcome::Done(answer) = run(&mut fake, &asked) else { panic!("{:?}", fake.ran) };
    assert_eq!(answer["session_id"], "sess-2");
    assert_eq!(answer["started_as"], "sess-1");
    assert_eq!(answer["cwd"], "/home/cmux/chats/sess-1/cmux");
    assert_eq!(answer["repo"], attached);
    assert_eq!(answer["folder"], "repo");
    assert_eq!(answer["follow_up"]["send"], json!("cmux chat send sess-2 'PROMPT' --wait"));
    let script = |index: usize| fake.ran[index][5].clone();
    assert!(script(2).contains("cloud repo add --session sess-1 --repo manaflow-ai/cmux"));
    assert!(script(4).contains("acp session fork sess-1 --cwd /home/cmux/chats/sess-1/cmux"));
    assert!(script(5).contains("acp session stop sess-1 --if-idle"));
    assert!(script(6).contains("acp send --no-wait sess-2 -"), "{}", script(6));
}

#[test]
fn a_repo_start_whose_clone_fails_names_the_chat_and_the_cd_that_tries_again() {
    let mut fake = Fake::new(vec![
        signed_in(),
        started(),
        exec_out("@@started\n"),
        exec_out(&format!(
            "@@done\n{}\n",
            json!({"code": "repo.needs_github", "message": "connect GitHub"})
        )),
    ]);
    let asked = request(&["--repo", "o/n@main", "--prompt", "pwd"]);
    let Outcome::Failed { error, .. } = run(&mut fake, &asked) else { panic!("{:?}", fake.ran) };
    assert_eq!(error["code"], "repo.needs_github");
    assert_eq!(error["details"]["chat"]["session_id"], "sess-1");
    assert_eq!(error["details"]["again"], "cmux chat cd sess-1 --repo o/n --ref main --on vm:vm-1");
}

/// A machine whose create the server still retries (`list-machines`' `pending_error`, e.g. the provider's VM start
/// capacity) names that cause in a pending start, instead of only "the machine is provisioning" until the wait ends.
#[test]
fn a_pending_start_names_the_create_the_server_still_retries() {
    let retrying =
        "the provider's create is retrying (3 failed tries, next in 8 s): VM API: HTTP 503";
    let mut fake = Fake::new(vec![ok(json!({"account": {"signed_in": true}, "creating": [],
        "machines": [{"machine_id": "vm-7", "title": "chat-1", "status": "provisioning", "error": null,
                      "pending_error": {"code": "cloud.provider.unavailable", "message": retrying}}]}))]);
    let stage = start_stage(&mut fake, &json!({"machine_id": "vm-7"}));
    assert_eq!(stage.reason.as_deref(), Some(retrying));
    assert!(!stage.is_final(), "a retrying create is still pending");
    assert_eq!(stage.describe(), format!("the machine is provisioning: {retrying}"));
    // A failed machine's own error stands first.
    let mut fake = Fake::new(vec![ok(json!({"account": {"signed_in": true}, "creating": [],
        "machines": [{"machine_id": "vm-7", "title": "chat-1", "status": "failed",
                      "error": {"code": "c", "message": "the VM API's machine cap"},
                      "pending_error": {"code": "cloud.provider.unavailable", "message": retrying}}]}))]);
    let stage = start_stage(&mut fake, &json!({"machine_id": "vm-7"}));
    assert_eq!(stage.reason.as_deref(), Some("the VM API's machine cap"));
}

/// `--chat-name` names the chat, apart from `--name` (the machine); `--force` needs it, and a name
/// acpmux would refuse is refused before anything starts.
#[test]
fn chat_name_parses_apart_from_the_machine_name() {
    let asked = request(&["--name", "box", "--chat-name", "fix-login", "-p", "go"]);
    assert_eq!(asked.machine, Machine::Named("box".into()));
    assert_eq!(asked.chat_name, Some(ChatName { name: "fix-login".into(), force: false }));
    let forced = request(&["--chat-name=fix-login", "--force", "-p", "go"]);
    assert_eq!(forced.chat_name.as_ref().map(|chat| chat.force), Some(true));
    assert!(again_command(&forced, &Machine::New).contains("--chat-name fix-login --force"));
    let stdin = || Ok(String::new());
    assert!(parse(&strings(&["--force", "-p", "go"]), stdin).is_err());
    let spaced = parse(&strings(&["--chat-name", "two words", "-p", "go"]), stdin).unwrap_err();
    assert!(spaced.0.contains("--chat-name"), "{}", spaced.0);
    assert!(TAKES_VALUE.contains(&"--chat-name"));
    assert_eq!(
        name_tries(&forced.chat_name.unwrap())[1..3],
        strings(&["fix-login-2", "fix-login-3"])
    );
}

/// The name goes on in the settings exec, before the effort and the first prompt.
#[test]
fn the_name_script_renames_then_sets() {
    let asked = request(&["--chat-name", "fix-login", "--effort", "low", "-p", "go"]);
    let script = settings_script(&asked, "sess-1").unwrap();
    let rename = script.find("acp session rename sess-1 \"$m\"").expect(&script);
    let effort = script.find("acp session set sess-1 effort=low").expect(&script);
    assert!(rename < effort, "{script}");
    assert!(script.contains("for m in fix-login; do"), "no suffix without --force: {script}");
    assert!(script.contains("acp archive sess-1"), "{script}");
    let named = settings_script(&request(&["--chat-name", "n", "-p", "go"]), "s").unwrap();
    assert!(named.ends_with("echo \"@@exit 0\""), "{named}");
}

/// A Cloud start with `--chat-name`: renamed on the machine before the prompt, and the answer names it.
#[test]
fn a_cloud_start_names_the_chat_before_the_first_prompt() {
    let mut fake = Fake::new(vec![
        signed_in(),
        started(),
        exec_out("@@name\nrenamed\n@@chat_name fix-login\n@@exit 0\n"),
        exec_out("@@history\n{\"turns\":[]}\n@@send\ndelivery-1\n@@exit 0\n"),
    ]);
    let asked = request(&["--chat-name", "fix-login", "-p", "1+1?"]);
    let Outcome::Done(answer) = run(&mut fake, &asked) else { panic!("{:?}", fake.ran) };
    assert_eq!(answer["chat_name"], "fix-login");
    assert_eq!(answer["sent"], true);
    assert!(fake.ran[2][5].contains("acp session rename sess-1"), "{:?}", fake.ran[2]);
    assert!(fake.ran[3][5].contains("acp send --no-wait sess-1 -"));
}

/// A name another chat on the machine holds: refused, nothing sent, and the refusal says `--force`.
#[test]
fn a_taken_chat_name_is_refused_without_force() {
    let mut fake = Fake::new(vec![
        signed_in(),
        started(),
        exec_out("@@name\nError: session name \"fix-login\" is taken\n@@exit 3\n"),
    ]);
    let asked = request(&["--chat-name", "fix-login", "-p", "1+1?"]);
    let Outcome::Failed { error, exit } = run(&mut fake, &asked) else { panic!("{:?}", fake.ran) };
    assert_eq!((error["code"].as_str(), exit), (Some("chat.name_taken"), 1));
    let message = error["message"].as_str().unwrap();
    assert!(message.contains("--force") && message.contains("archived"), "{message}");
    assert_eq!(fake.ran.len(), 3, "no send after the refusal: {:?}", fake.ran);
}

/// With `--force` the first free suffix is the chat's name, and the answer says which.
#[test]
fn a_forced_chat_name_takes_the_first_free_suffix() {
    let mut fake = Fake::new(vec![
        signed_in(),
        started(),
        exec_out(
            "@@name\nError: session name \"fix-login\" is taken\nrenamed\n@@chat_name fix-login-2\n@@exit 0\n",
        ),
        exec_out("@@history\n{\"turns\":[]}\n@@send\ndelivery-1\n@@exit 0\n"),
    ]);
    let asked = request(&["--chat-name", "fix-login", "--force", "-p", "1+1?"]);
    let Outcome::Done(answer) = run(&mut fake, &asked) else { panic!("{:?}", fake.ran) };
    assert_eq!(answer["chat_name"], "fix-login-2");
    assert!(fake.ran[2][5].contains("for m in fix-login fix-login-2"), "{:?}", fake.ran[2]);
}

/// Probe cloud-chat-replies-production, 2026-11-29 11:30Z and 12:42Z: the gateway's whole Claude
/// pool was spent and said so with a 429. The guest's acpmux continues that turn as a capacity
/// outage, so start-chat waits for the continuation instead of answering `chat.turn_failed`.
#[test]
fn a_pool_exhausted_429_is_waited_out_like_a_503() {
    let error =
        "API Error: Request rejected (429) \u{b7} no non-exhausted claude accounts available";
    let wait = capacity_wait(error, None, &json!({})).expect("a capacity wait");
    assert_eq!(wait["failed_turns"], 1, "{wait}");
    let own = "API Error: Request rejected (429) \u{b7} This request would exceed your account's rate limit";
    assert!(capacity_wait(own, None, &json!({})).is_none());
}
