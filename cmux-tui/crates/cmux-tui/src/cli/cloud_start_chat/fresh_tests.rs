//! fresh.rs: a new machine that never comes up is given up within the bound, deleted, and the chat starts on a
//! fresh one (production 2026-11-17 22:11Z and 2026-11-18 00:21Z: `connect.link 180005 ms`, then failure).

use std::time::Duration;

use serde_json::{Value, json};

use super::super::fresh::{
    COLD_BOUND, LOOK_BOUND, RELEASE_WAIT, START_BOUND, STUCK_CODE, UP_BOUND,
};
use super::*;

/// A new machine with a folder on it: the start answers once start-session does (no read of where it runs).
const CWD: &[&str] = &["--cwd", "/home/cmux/w"];

/// The app's answer for a start whose machine never connected (CloudStartSessionStrings `notConnected`).
fn not_connected(name: &str, id: &str) -> Ran {
    let message = format!(
        "cloudStartSession unavailable: Machine `{name}` didn't connect, so no agent started there. Check it \
         with `cmux cloud machine-status --target machine:{id}`, then run `cmux cloud start-session --target \
         machine:{id} --agent claude` again."
    );
    Ran {
        code: 1,
        stderr: json!({"code": "unavailable", "message": message}).to_string(),
        ..Ran::default()
    }
}

/// The app's answer for a start whose agent never answered identify (`agentFailed`, timed out).
fn identify_timed_out(name: &str, id: &str) -> Ran {
    let message = format!(
        "cloudStartSession unavailable: Machine `{name}` started but its agent didn't (timed out: identify (no \
         reply within 10.0 seconds)). Run `cmux cloud start-session --target machine:{id} --agent claude` again."
    );
    Ran {
        code: 1,
        stderr: json!({"code": "unavailable", "message": message}).to_string(),
        ..Ran::default()
    }
}

/// The app's list with the stuck machine in it.
fn listed_stuck(id: &str) -> Ran {
    ok(json!({"account": {"signed_in": true},
              "machines": [{"title": "dev"}, {"title": "chat-fresh", "machine_id": id, "status": "running"}]}))
}

fn kill(id: &str) -> Vec<String> {
    strings(&["cloud", "kill-machine", "--target", &format!("machine:{id}"), "--confirm", "--json"])
}

fn starts(fake: &Fake) -> usize {
    fake.ran
        .iter()
        .filter(|words| words.get(1).map(String::as_str) == Some("start-session"))
        .count()
}

/// 22:11Z and 00:21Z: the new machine's start waited the app's whole 180 s connect and failed. It is given up at
/// the bound, deleted, and the chat starts on a fresh machine; the run says so while it goes on.
#[test]
fn a_new_machine_stuck_past_the_bound_is_deleted_and_the_chat_starts_on_a_fresh_one() {
    let mut fake = Fake::new(vec![
        signed_in(),
        not_connected("chat-fresh", "vm-stuck"),
        // At the bound the machine is read: running, so it is a hang, not a boot.
        listed_stuck("vm-stuck"),
        listed_stuck("vm-stuck"),
        ok(json!({"deleted": true})),
        signed_in(),
        started(),
    ]);
    // The first start would take the app's 180 s connect wait.
    fake.slow.push((1, Duration::from_secs(180)));
    let began = fake.clock;
    let Outcome::Done(answer) = run(&mut fake, &request(CWD)) else { panic!("{:?}", fake.ran) };
    assert_eq!(answer["machine_id"], "vm-1");
    assert_eq!(answer["session_id"], "sess-1");
    assert_eq!(fake.ran[2], strings(&["cloud", "list-machines", "--json"]), "read at the bound");
    assert_eq!(
        fake.ran[4],
        kill("vm-stuck"),
        "the stuck machine is deleted before the fresh start"
    );
    assert_eq!(starts(&fake), 2);
    let replaced = &answer["fresh_retry"][0];
    assert_eq!(replaced["machine_id"], "vm-stuck");
    assert_eq!(replaced["deleted"], true);
    assert_eq!(replaced["why"], "bound");
    // It names where it stopped: running, its session never up (a hang, not a boot).
    assert_eq!(replaced["stage"], "running", "{replaced}");
    // Given up at the bound, not after the app's 180 s: list 5 s, the start to the bound, its read there, then the
    // cleanup and the fresh start (5 s each).
    let spent = fake.clock.saturating_duration_since(began);
    assert_eq!(spent, Duration::from_secs(10) + START_BOUND + Duration::from_secs(20), "{spent:?}");
    assert_eq!(fake.said.len(), 1, "the retry is said, never a silent wait");
    assert!(fake.said[0].contains("chat-fresh"), "{:?}", fake.said);
}

/// 22:11Z's second half: the machine linked, then its agent's identify timed out. The app answered at once,
/// within the bound: that start is stuck too.
#[test]
fn an_identify_timeout_on_a_new_machine_is_retried_on_a_fresh_one() {
    let mut fake = Fake::new(vec![
        signed_in(),
        identify_timed_out("chat-fresh", "vm-stuck"),
        listed_stuck("vm-stuck"),
        ok(json!({"deleted": true})),
        signed_in(),
        started(),
    ]);
    let Outcome::Done(answer) = run(&mut fake, &request(CWD)) else { panic!("{:?}", fake.ran) };
    assert_eq!(answer["machine_id"], "vm-1");
    assert_eq!(answer["fresh_retry"][0]["why"], "app");
    assert_eq!(fake.ran[3], kill("vm-stuck"));
}

/// The fresh machine is stuck too: the run stops after one retry, both machines are deleted, and the answer
/// says so, with nothing left counting against the team's machines.
#[test]
fn a_second_stuck_machine_ends_the_run_with_both_deleted() {
    let mut fake = Fake::new(vec![
        signed_in(),
        not_connected("chat-fresh", "vm-a"),
        listed_stuck("vm-a"),
        ok(json!({"deleted": true})),
        signed_in(),
        not_connected("chat-fresh", "vm-b"),
        listed_stuck("vm-b"),
        ok(json!({"deleted": true})),
    ]);
    let Outcome::Failed { error, exit } = run(&mut fake, &request(CWD)) else {
        panic!("{:?}", fake.ran)
    };
    assert_eq!(exit, 1);
    assert_eq!(error["code"], STUCK_CODE);
    assert_eq!(fake.ran[3], kill("vm-a"));
    assert_eq!(fake.ran[7], kill("vm-b"));
    assert_eq!(fake.ran.len(), 8, "no third machine");
    let replaced: Vec<&Value> =
        error["details"]["fresh_retry"].as_array().unwrap().iter().collect();
    assert_eq!(replaced.len(), 2);
    assert!(replaced.iter().all(|row| row["deleted"] == true));
    assert!(error["message"].as_str().unwrap().contains("cmux deleted it"), "{error}");
    assert!(
        !error["message"].as_str().unwrap().contains("machine-status"),
        "no advice for a deleted machine: {error}"
    );
}

/// A machine that could not be deleted stops the retries (a fresh one would add a machine), and the answer
/// names the command that deletes it.
#[test]
fn a_stuck_machine_that_cannot_be_deleted_stops_the_retry_and_names_the_delete() {
    let mut fake = Fake::new(vec![
        signed_in(),
        not_connected("chat-fresh", "vm-stuck"),
        listed_stuck("vm-stuck"),
        Ran {
            code: 1,
            stderr: json!({"code": "unavailable", "message": "no"}).to_string(),
            ..Ran::default()
        },
    ]);
    let Outcome::Failed { error, .. } = run(&mut fake, &request(CWD)) else {
        panic!("{:?}", fake.ran)
    };
    assert_eq!(starts(&fake), 1);
    assert_eq!(error["details"]["fresh_retry"][0]["deleted"], false);
    assert!(
        error["message"]
            .as_str()
            .unwrap()
            .contains("cmux cloud kill-machine --target machine:vm-stuck --confirm"),
        "{error}"
    );
}

/// Production 2026-11-22 (job 137057804629): the Cloud service still held the stuck machine's create at
/// `approval.pending` when the bound passed, so the app listed it only as creating. The delete is tried again until
/// the machine is listed, then deleted, and the chat starts on a fresh machine.
#[test]
fn a_stuck_machine_whose_create_is_still_on_its_way_is_deleted_once_it_lands_and_replaced() {
    let creating = ok(json!({"account": {"signed_in": true}, "machines": [{"title": "dev"}],
                             "creating": [{"name": "chat-fresh"}]}));
    let mut fake = Fake::new(vec![
        signed_in(),
        not_connected("chat-fresh", "vm-stuck"),
        creating.clone(),
        creating,
        listed_stuck("vm-stuck"),
        ok(json!({"deleted": true})),
        signed_in(),
        started(),
    ]);
    let Outcome::Done(answer) = run(&mut fake, &request(CWD)) else { panic!("{:?}", fake.ran) };
    assert_eq!(fake.ran[5], kill("vm-stuck"));
    assert_eq!(starts(&fake), 2);
    assert_eq!(answer["fresh_retry"][0]["deleted"], true);
    assert_eq!(fake.paused, Duration::from_secs(6), "two waits before the create landed");
}

/// Production 2026-11-22 (job 137099694829): a long-idle spare began pausing just after its claim, and its delete
/// answered "This machine is pausing". The delete is tried again once it can be, then the chat starts on a fresh one.
#[test]
fn a_stuck_machine_that_is_pausing_is_deleted_once_it_can_be_and_replaced() {
    let pausing = Ran {
        code: 1,
        stderr: json!({"code": "unavailable",
                       "message": "This machine is pausing. Try again once it is paused."})
        .to_string(),
        ..Ran::default()
    };
    let mut fake = Fake::new(vec![
        signed_in(),
        not_connected("chat-fresh", "vm-stuck"),
        listed_stuck("vm-stuck"),
        pausing,
        listed_stuck("vm-stuck"),
        ok(json!({"deleted": true})),
        signed_in(),
        started(),
    ]);
    let Outcome::Done(answer) = run(&mut fake, &request(CWD)) else { panic!("{:?}", fake.ran) };
    assert_eq!(starts(&fake), 2);
    assert_eq!(answer["fresh_retry"][0]["deleted"], true);
    assert_eq!(answer["fresh_retry"][0]["machine_id"], "vm-stuck");
}

/// Production 2026-11-29 06:11Z: the app's list read failed ("Durable Object is overloaded") and omitted the stuck
/// machine. It was called gone, the retry made a second machine under the same name, and the first landed as an
/// orphan. A degraded list is waited on like a create on its way: once the machine is listed it is deleted, and only
/// then is a fresh one made.
#[test]
fn a_stuck_machine_missing_from_a_degraded_list_is_waited_on_not_called_gone() {
    let degraded = ok(json!({"account": {"signed_in": true}, "machines": [{"title": "dev"}],
                             "last_error": "Durable Object is overloaded"}));
    let mut fake = Fake::new(vec![
        signed_in(),
        not_connected("chat-fresh", "vm-stuck"),
        degraded,
        listed_stuck("vm-stuck"),
        ok(json!({"deleted": true})),
        signed_in(),
        started(),
    ]);
    let Outcome::Done(answer) = run(&mut fake, &request(CWD)) else { panic!("{:?}", fake.ran) };
    assert!(fake.ran.contains(&kill("vm-stuck")), "{:?}", fake.ran);
    assert_eq!(starts(&fake), 2);
    assert_eq!(answer["fresh_retry"][0]["deleted"], true);
    assert_eq!(answer["fresh_retry"][0]["machine_id"], "vm-stuck");
}

/// A list that stays degraded for the whole [`RELEASE_WAIT`] never makes a second machine under the same name: the
/// run stops, says the machine was not deleted, and keeps the list's error.
#[test]
fn a_list_degraded_for_the_whole_release_wait_never_duplicates_the_machine() {
    let degraded = ok(json!({"account": {"signed_in": true}, "machines": [],
                             "last_error": "Durable Object is overloaded"}));
    let mut answers = vec![signed_in(), not_connected("chat-fresh", "vm-stuck")];
    answers.extend(std::iter::repeat_n(degraded, 40));
    let mut fake = Fake::new(answers);
    let Outcome::Failed { error, .. } = run(&mut fake, &request(CWD)) else {
        panic!("{:?}", fake.ran)
    };
    assert_eq!(starts(&fake), 1, "no second machine: {:?}", fake.ran);
    let row = &error["details"]["fresh_retry"][0];
    assert_eq!(row["deleted"], false, "{error}");
    assert_eq!(row["error"]["list_error"], "Durable Object is overloaded", "{error}");
    // It read the list again (every 3 s, within the run's deadline), not gave up on the first degraded read.
    assert!(fake.paused >= Duration::from_secs(3), "{:?}", fake.paused);
    assert!(
        fake.ran.iter().filter(|step| step[1] == "list-machines").count() >= 2,
        "{:?}",
        fake.ran
    );
    assert!(fake.paused <= RELEASE_WAIT, "{:?}", fake.paused);
    assert!(error["message"].as_str().unwrap().contains("could not be deleted"), "{error}");
}

/// A machine still creating after [`RELEASE_WAIT`] is left as before: no fresh machine, and the answer says how to
/// delete it.
#[test]
fn a_create_that_never_lands_within_the_release_wait_stops_the_retry() {
    let creating = ok(json!({"account": {"signed_in": true}, "machines": [],
                             "creating": [{"name": "chat-fresh", "stage": "approval.pending", "token": "x"}]}));
    let mut answers = vec![signed_in(), not_connected("chat-fresh", "vm-stuck")];
    answers.extend(std::iter::repeat_n(creating, 40));
    let mut fake = Fake::new(answers);
    let Outcome::Failed { error, .. } = run(&mut fake, &request(CWD)) else {
        panic!("{:?}", fake.ran)
    };
    assert_eq!(starts(&fake), 1);
    assert_eq!(error["details"]["fresh_retry"][0]["deleted"], false);
    // How far the create got is kept; a field not on the list is not.
    assert_eq!(
        error["details"]["fresh_retry"][0]["error"]["creating"],
        json!({"stage": "approval.pending"}),
        "{error}"
    );
    assert!(fake.paused <= RELEASE_WAIT, "{:?}", fake.paused);
    assert!(error["message"].as_str().unwrap().contains("could not be deleted"), "{error}");
}

/// A machine the caller named (`--name`, `--target`) is never given up or deleted: the app's answer stands,
/// and the start is not bounded.
#[test]
fn a_named_machine_is_never_replaced_or_deleted() {
    let mut fake = Fake::new(vec![signed_in(), not_connected("dev", "vm-dev")]);
    fake.slow.push((1, Duration::from_secs(180)));
    let Outcome::Failed { error, .. } = run(&mut fake, &request(&["--name", "dev"])) else {
        panic!("{:?}", fake.ran)
    };
    assert_eq!(error["code"], "unavailable");
    assert_eq!(fake.ran.len(), 2, "no delete and no second start: {:?}", fake.ran);
    assert!(fake.said.is_empty());
}

/// A `--name` no machine has yet is made by this run, so it is as new as a fresh name's: AutoCloud 2026-11-27,
/// `start-chat --name lane-X` (tools/product_cloud_lanes.py) got the app's "didn't connect" and stopped there.
/// Now that machine is deleted and the chat starts on one made again under the same name.
#[test]
fn a_named_machine_this_run_makes_is_replaced_when_it_never_connects() {
    let listed_lane = |id: &str| {
        ok(json!({"account": {"signed_in": true},
                  "machines": [{"title": "dev"}, {"title": "lane-x", "machine_id": id, "status": "running"}]}))
    };
    let mut fake = Fake::new(vec![
        signed_in(),
        not_connected("lane-x", "vm-stuck"),
        listed_lane("vm-stuck"),
        ok(json!({"deleted": true})),
        signed_in(),
        started(),
        // Folderless, so the start reads where the chat runs (one exec after it is ready).
        exec_out("@@cwd\n[]\n"),
    ]);
    let Outcome::Done(answer) = run(&mut fake, &request(&["--name", "lane-x"])) else {
        panic!("{:?}", fake.ran)
    };
    assert_eq!(answer["machine_id"], "vm-1");
    assert_eq!(answer["fresh_retry"][0]["why"], "app");
    assert_eq!(fake.ran[3], kill("vm-stuck"));
    assert_eq!(starts(&fake), 2);
    let second = fake
        .ran
        .iter()
        .filter(|w| w.get(1).map(String::as_str) == Some("start-session"))
        .nth(1)
        .unwrap();
    assert!(
        second.windows(2).any(|w| w[0] == "--name" && w[1] == "lane-x"),
        "made again under its name: {second:?}"
    );
}

/// A `--name` whose machine is listed is the caller's: never bounded, deleted or replaced, even on "didn't connect".
#[test]
fn a_listed_named_machine_that_never_connects_is_kept() {
    let mut fake = Fake::new(vec![
        ok(
            json!({"account": {"signed_in": true}, "machines": [{"title": "lane-x", "machine_id": "vm-lane"}]}),
        ),
        not_connected("lane-x", "vm-lane"),
    ]);
    fake.slow.push((1, Duration::from_secs(180)));
    let Outcome::Failed { error, .. } = run(&mut fake, &request(&["--name", "lane-x"])) else {
        panic!("{:?}", fake.ran)
    };
    assert_eq!(error["code"], "unavailable");
    assert_eq!(fake.ran.len(), 2, "no delete and no second start: {:?}", fake.ran);
}

fn agent_refused(code: &str) -> Ran {
    Ran {
        code: 1,
        stderr: json!({"code": "unavailable", "message": format!(
            "Machine `chat-fresh` started but its agent didn't ({code}). Run `cmux cloud start-session --target machine:vm-failed --agent codex` again."
        )}).to_string(),
        ..Ran::default()
    }
}

#[test]
fn a_refused_codex_start_deletes_its_new_machine_without_retrying() {
    let mut fake = Fake::new(vec![
        signed_in(),
        agent_refused("agent_session.bad_request"),
        listed_stuck("vm-failed"),
        ok(json!({"deleted": true})),
    ]);
    let Outcome::Failed { error, exit } = run(&mut fake, &request(&["--agent", "codex"])) else {
        panic!("{:?}", fake.ran)
    };
    assert_eq!(exit, 1);
    assert_eq!(error["code"], "unavailable");
    assert_eq!(error["details"]["cleanup"]["machine_id"], "vm-failed");
    assert_eq!(error["details"]["cleanup"]["deleted"], true);
    assert_eq!(fake.ran[3], kill("vm-failed"));
    assert_eq!(starts(&fake), 1, "a bad request is not a reason to create another machine");
    let message = error["message"].as_str().unwrap();
    assert!(message.contains("agent_session.bad_request") && message.contains("was deleted"));
    assert!(!message.contains("start-session --target"), "no retry on the deleted machine");
    assert!(
        error["details"]["app"]["message"].as_str().unwrap().contains("start-session --target")
    );
}

#[test]
fn a_refused_start_never_deletes_an_existing_named_or_targeted_machine() {
    for args in [&["--name", "dev"][..], &["--target", "machine:vm-existing"]] {
        let mut fake = Fake::new(vec![signed_in(), agent_refused("agent_session.bad_request")]);
        let Outcome::Failed { error, .. } = run(&mut fake, &request(args)) else {
            panic!("{:?}", fake.ran)
        };
        assert!(error["details"]["cleanup"].is_null());
        assert_eq!(fake.ran.len(), 2, "no delete: {:?}", fake.ran);
    }
}

#[test]
fn a_refused_start_deletes_the_machine_it_just_created_in_an_environment() {
    let mut fake = Fake::new(vec![
        signed_in(),
        made(),
        agent_refused("agent_session.bad_request"),
        ok(json!({"deleted": true})),
    ]);
    let Outcome::Failed { error, .. } =
        run(&mut fake, &request(&["--agent", "codex", "--environment", "env_1"]))
    else {
        panic!("{:?}", fake.ran)
    };
    assert_eq!(fake.ran[3], kill("vm-1"));
    assert_eq!(error["details"]["cleanup"]["machine_id"], "vm-1");
    assert_eq!(error["details"]["cleanup"]["deleted"], true);
    assert_eq!(starts(&fake), 1);
}

#[test]
fn cleanup_crossing_the_deadline_keeps_the_refusal_and_deletion_receipt() {
    let mut fake = Fake::new(vec![
        signed_in(),
        agent_refused("agent_session.bad_request"),
        listed_stuck("vm-failed"),
        ok(json!({"deleted": true})),
    ]);
    let Outcome::Failed { error, exit } = run(&mut fake, &request(&["--timeout", "15"])) else {
        panic!("{:?}", fake.ran)
    };
    assert_eq!(exit, 1);
    assert_eq!(error["code"], "unavailable");
    assert_eq!(error["details"]["cleanup"]["deleted"], true);
    assert_eq!(fake.ran[3], kill("vm-failed"));
    assert!(error["details"]["again"].is_null(), "no pending retry on a deleted machine");
}

#[test]
fn a_refused_start_reports_failed_cleanup_and_keeps_the_original_refusal() {
    let mut fake = Fake::new(vec![
        signed_in(),
        agent_refused("agent_session.harness_missing"),
        listed_stuck("vm-failed"),
        Ran { code: 1, stderr: "delete unavailable".to_owned(), ..Ran::default() },
    ]);
    let Outcome::Failed { error, .. } = run(&mut fake, &request(&["--agent", "codex"])) else {
        panic!("{:?}", fake.ran)
    };
    assert_eq!(error["details"]["cleanup"]["deleted"], false);
    let message = error["message"].as_str().unwrap();
    assert!(message.contains("agent_session.harness_missing"));
    assert!(message.contains("kill-machine --target machine:vm-failed --confirm"));
    assert_eq!(starts(&fake), 1);
}

#[test]
fn a_refused_start_does_not_call_an_unloaded_machine_list_cleaned_up() {
    let mut fake = Fake::new(vec![
        signed_in(),
        agent_refused("agent_session.bad_request"),
        ok(json!({"loaded": false, "machines": []})),
    ]);
    let Outcome::Failed { error, .. } = run(&mut fake, &request(&[])) else {
        panic!("{:?}", fake.ran)
    };
    assert_eq!(error["details"]["cleanup"]["deleted"], false);
    assert_eq!(fake.ran.len(), 3, "no guessed delete");
}

#[test]
fn a_lost_start_reply_never_deletes_a_machine_that_may_have_a_running_agent() {
    let mut fake = Fake::new(vec![
        signed_in(),
        Ran { code: 1, stderr: "app connection closed".to_owned(), ..Ran::default() },
    ]);
    assert!(matches!(run(&mut fake, &request(&[])), Outcome::Failed { .. }));
    assert_eq!(fake.ran.len(), 2);
}

/// 2026-11-23 (cmux-platform#1719): a stuck machine is asked why before its delete, over the exec route, and what
/// it said rides on its `fresh_retry` row and in the run's progress; the look is bounded and the start goes on.
#[test]
fn a_stuck_machine_is_looked_at_before_its_delete() {
    let mut fake = Fake::new(vec![
        signed_in(),
        not_connected("chat-fresh", "vm-stuck"),
        listed_stuck("vm-stuck"),
        ok(json!({"deleted": true})),
        signed_in(),
        started(),
    ]);
    let said = "resolv: nameserver 10.0.0.2 \nhost api.example dns=fail http=000\ncmux-host: activating\n\
                2026-11-23T22:08:01 cmux-host: relay connect failed: dns error\n";
    fake.look = Some(ok(json!({"exit_code": 0, "stdout": said, "stderr": ""})));
    let Outcome::Done(answer) = run(&mut fake, &request(CWD)) else { panic!("{:?}", fake.ran) };
    assert_eq!(fake.looked.len(), 1, "one look, at the stuck machine");
    let look = &fake.looked[0];
    assert_eq!(look[..4], strings(&["cloud", "exec", "--target", "machine:vm-stuck"]));
    let script = &look[5];
    assert!(script.starts_with("timeout -k 1 "), "bounded on the machine: {script}");
    let seconds: u64 = script.split_whitespace().nth(3).unwrap().parse().unwrap();
    assert!(seconds < LOOK_BOUND.as_secs(), "{script}");
    assert_eq!(fake.ran[3], kill("vm-stuck"), "deleted after the look");
    let guest = &answer["fresh_retry"][0]["guest"];
    assert_eq!(guest["stdout"], said);
    assert!(
        fake.said[0].contains("host api.example dns=fail http=000; cmux-host: activating"),
        "{:?}",
        fake.said
    );
}

/// A look the exec route refuses keeps its error as evidence and changes nothing else.
#[test]
fn a_refused_look_is_kept_and_the_delete_goes_on() {
    let mut fake = Fake::new(vec![
        signed_in(),
        not_connected("chat-fresh", "vm-stuck"),
        listed_stuck("vm-stuck"),
        ok(json!({"deleted": true})),
        signed_in(),
        started(),
    ]);
    let Outcome::Done(answer) = run(&mut fake, &request(CWD)) else { panic!("{:?}", fake.ran) };
    let guest = &answer["fresh_retry"][0]["guest"];
    assert_eq!(guest["error"]["message"], "no exec here", "{guest}");
    // What the service listed of it outlives the delete, when the machine itself cannot answer.
    assert_eq!(guest["listed"], json!({"status": "running"}), "{guest}");
    assert_eq!(fake.said.len(), 1, "only the retry is said: {:?}", fake.said);
}

/// The app's list with the new machine `chat-fresh` still coming up: its create on its way (no `status`), or listed
/// with `status`.
fn listed_booting(status: Option<&str>) -> Ran {
    match status {
        None => ok(json!({"account": {"signed_in": true}, "machines": [{"title": "dev"}],
                          "creating": [{"name": "chat-fresh"}]})),
        Some(status) => ok(json!({"account": {"signed_in": true},
                                  "machines": [{"title": "dev"},
                                               {"title": "chat-fresh", "machine_id": "vm-cold", "status": status}]})),
    }
}

/// Production 2026-11-26 (`app-chat-production`, run 45723457278): every stuck machine was a cold create (no spare),
/// whose create was still on its way at 90 s and whose guest daemon spawned at the 90 s mark; the start would have
/// answered at about 110 s. It is waited on while it boots, never deleted, and the chat starts on it.
#[test]
fn a_cold_machine_still_booting_at_the_bound_is_waited_on_and_starts_at_110_s() {
    let mut answers = vec![signed_in(), started()];
    // Read at the bound (create on its way), then 10 s on (provisioning); the start answers before the next read.
    answers.extend([listed_booting(None), listed_booting(Some("provisioning"))]);
    let mut fake = Fake::new(answers);
    fake.slow.push((1, Duration::from_secs(110)));
    let began = fake.clock;
    let Outcome::Done(answer) = run(&mut fake, &request(CWD)) else { panic!("{:?}", fake.ran) };
    assert_eq!(answer["machine_id"], "vm-1");
    assert_eq!(answer["session_id"], "sess-1");
    assert_eq!(starts(&fake), 1, "no second machine: {:?}", fake.ran);
    assert!(!fake.ran.iter().any(|step| step.get(1).map(String::as_str) == Some("kill-machine")));
    assert!(answer["fresh_retry"].is_null(), "{answer}");
    assert!(fake.said.is_empty(), "{:?}", fake.said);
    // The list, then the start's own 110 s.
    let spent = fake.clock.saturating_duration_since(began);
    assert_eq!(spent, Duration::from_secs(5) + Duration::from_secs(110), "{spent:?}");
}

/// Production 2026-12-01 (cloud-first-connect, 9 of 9 runs on a NIGHTLY): a create through our API took up to 198 s,
/// and the run gave up on (and deleted) every machine still on its way at 180 s. Leo: "normal cloud working is the
/// gate to launch". A machine whose create lands at 198 s and whose start answers at 240 s is waited on and kept.
#[test]
fn a_create_that_lands_at_198_s_is_waited_on_and_the_chat_starts_on_it() {
    let mut answers = vec![signed_in(), started()];
    answers.extend(std::iter::repeat_n(listed_booting(None), 8));
    answers.extend(std::iter::repeat_n(listed_booting(Some("provisioning")), 3));
    let mut fake = Fake::new(answers);
    fake.slow.push((1, Duration::from_secs(240)));
    let Outcome::Done(answer) = run(&mut fake, &request(CWD)) else { panic!("{:?}", fake.ran) };
    assert_eq!(answer["machine_id"], "vm-1");
    assert_eq!(starts(&fake), 1, "no second machine: {:?}", fake.ran);
    assert!(!fake.ran.iter().any(|step| step.get(1).map(String::as_str) == Some("kill-machine")));
    assert!(answer["fresh_retry"].is_null(), "{answer}");
}

/// A machine that boots and then never connects (the 11-17 hang, on a cold machine) is still given up: once it runs
/// it has [`UP_BOUND`], and the whole start never goes past [`COLD_BOUND`].
#[test]
fn a_cold_machine_that_boots_and_then_hangs_is_given_up_within_the_cold_bound() {
    let mut answers = vec![signed_in(), not_connected("chat-fresh", "vm-cold")];
    answers.push(listed_booting(Some("provisioning")));
    answers.extend(std::iter::repeat_n(listed_booting(Some("running")), 2));
    answers.extend([listed_stuck("vm-cold"), ok(json!({"deleted": true})), signed_in(), started()]);
    let mut fake = Fake::new(answers);
    fake.slow.push((1, Duration::from_secs(400)));
    let began = fake.clock;
    let Outcome::Done(answer) = run(&mut fake, &request(CWD)) else { panic!("{:?}", fake.ran) };
    let replaced = &answer["fresh_retry"][0];
    assert_eq!(replaced["why"], "bound");
    assert_eq!(replaced["deleted"], true);
    assert_eq!(replaced["stage"], "running", "booted, then hung: {replaced}");
    assert_eq!(starts(&fake), 2);
    // From the start: the bound at 90 s, read (provisioning) to 95 s, 10 s on; read (running) to 110 s, then
    // UP_BOUND on; read (running) again: given up 175 s after the start, inside COLD_BOUND. Before it the run's list,
    // after it the release's list and kill, the fresh list and start (5 s each).
    let start = START_BOUND + Duration::from_secs(5 + 10 + 5) + UP_BOUND + Duration::from_secs(5);
    assert!(start <= COLD_BOUND, "{start:?}");
    let spent = fake.clock.saturating_duration_since(began);
    assert_eq!(spent, Duration::from_secs(5) + start + Duration::from_secs(20), "{spent:?}");
}

fn listed_linked(id: &str) -> Ran {
    ok(json!({"account": {"signed_in": true},
              "machines": [{"title": "dev"},
                           {"title": "chat-fresh", "machine_id": id, "status": "running", "linked": true}]}))
}

/// Production 2026-11-29 (cmux `cloud-chat-proof`, run 46245954782): a cold machine was running and linked at the
/// 90 s bound, its start (approvals keyed restart and all) under way; the run deleted it about 2 s before the app's
/// start on it answered ok at about 100 s. A linked machine at the bound is up, not hung: it is waited on.
#[test]
fn a_linked_machine_still_starting_at_the_bound_is_waited_on_and_starts_on_it() {
    let mut fake = Fake::new(vec![signed_in(), started(), listed_linked("vm-cold")]);
    fake.slow.push((1, Duration::from_secs(100)));
    let began = fake.clock;
    let Outcome::Done(answer) = run(&mut fake, &request(CWD)) else { panic!("{:?}", fake.ran) };
    assert_eq!(answer["session_id"], "sess-1");
    assert_eq!(starts(&fake), 1, "no second machine: {:?}", fake.ran);
    assert!(!fake.ran.iter().any(|step| step.get(1).map(String::as_str) == Some("kill-machine")));
    assert!(answer["fresh_retry"].is_null(), "{answer}");
    let spent = fake.clock.saturating_duration_since(began);
    assert_eq!(spent, Duration::from_secs(5) + Duration::from_secs(100), "{spent:?}");
}

/// A linked machine whose start never answers is still given up: it gets one [`UP_BOUND`], not a wait per read.
#[test]
fn a_linked_machine_whose_start_never_answers_is_given_up_after_one_up_bound() {
    let mut answers = vec![signed_in(), not_connected("chat-fresh", "vm-cold")];
    answers.extend([listed_linked("vm-cold"), listed_linked("vm-cold")]);
    answers.extend([listed_stuck("vm-cold"), ok(json!({"deleted": true})), signed_in(), started()]);
    let mut fake = Fake::new(answers);
    fake.slow.push((1, Duration::from_secs(400)));
    let began = fake.clock;
    let Outcome::Done(answer) = run(&mut fake, &request(CWD)) else { panic!("{:?}", fake.ran) };
    let replaced = &answer["fresh_retry"][0];
    assert_eq!(replaced["why"], "bound");
    assert_eq!(replaced["deleted"], true);
    assert_eq!(starts(&fake), 2);
    // The bound at 90 s, read (running, linked) to 95 s, UP_BOUND on; read again: given up 160 s after the start.
    let start = START_BOUND + Duration::from_secs(5) + UP_BOUND + Duration::from_secs(5);
    assert!(start <= COLD_BOUND, "{start:?}");
    let spent = fake.clock.saturating_duration_since(began);
    assert_eq!(spent, Duration::from_secs(5) + start + Duration::from_secs(20), "{spent:?}");
}

/// Production 2026-11-29 03:30Z (`cloud-chat-replies-production`, run 46217072103): the app refused the start on
/// its new machine (Claude's model route not there) and was deleting it at the bound. The run waits for the app's
/// own answer instead of calling the machine stuck, so the failure names the refusal, not `cloud.machine_stuck`.
#[test]
fn a_machine_the_app_is_deleting_at_the_bound_answers_the_apps_reason_not_stuck() {
    let refused = Ran {
        code: 1,
        stderr: json!({"code": "unavailable", "message": "cloudStartSession unavailable: Machine `chat-fresh` \
            started, but Claude's model route isn't available on that machine. Its new machine `chat-fresh` was \
            deleted. Start a new chat to try again on a new machine."})
        .to_string(),
        ..Ran::default()
    };
    let mut fake = Fake::new(vec![signed_in(), refused, listed_booting(Some("deleting"))]);
    // The app answers 100 s after the start: 10 s after the bound's read saw the machine deleting.
    fake.slow.push((1, Duration::from_secs(100)));
    let Outcome::Failed { error, .. } = run(&mut fake, &request(CWD)) else {
        panic!("{:?}", fake.ran)
    };
    assert_ne!(error["code"], STUCK_CODE, "{error}");
    assert!(error.to_string().contains("model route"), "{error}");
    assert_eq!(starts(&fake), 1, "no second machine: {:?}", fake.ran);
    assert!(!fake.ran.iter().any(|step| step.get(1).map(String::as_str) == Some("kill-machine")));
}

/// A machine that never stops booting is given up at [`COLD_BOUND`] from its start, not left waiting.
#[test]
fn a_machine_that_never_finishes_booting_is_given_up_at_the_cold_bound() {
    let mut answers = vec![signed_in(), not_connected("chat-fresh", "vm-cold")];
    answers.extend(std::iter::repeat_n(listed_booting(None), 14));
    answers.extend([listed_stuck("vm-cold"), ok(json!({"deleted": true})), signed_in(), started()]);
    let mut fake = Fake::new(answers);
    fake.slow.push((1, Duration::from_secs(400)));
    let began = fake.clock;
    let Outcome::Done(answer) = run(&mut fake, &request(CWD)) else { panic!("{:?}", fake.ran) };
    assert_eq!(answer["fresh_retry"][0]["why"], "bound");
    // Its create never landed: the give-up says so, not just "didn't connect".
    assert_eq!(answer["fresh_retry"][0]["stage"], "creating", "{answer}");
    assert_eq!(starts(&fake), 2);
    let reads = fake
        .ran
        .iter()
        .take_while(|step| step.get(1).map(String::as_str) != Some("kill-machine"))
        .filter(|step| step.get(1).map(String::as_str) == Some("list-machines"))
        .count();
    // The run's first list, the reads at 90, 105, ..., 285 s after the start (each 5 s, then 10 s on), the release's.
    assert_eq!(reads, 1 + 14 + 1, "{:?}", fake.ran);
    let spent = fake.clock.saturating_duration_since(began);
    assert_eq!(spent, Duration::from_secs(5) + COLD_BOUND + Duration::from_secs(20), "{spent:?}");
}

/// The owner's Durable Object overloaded: the machine list read at the bound fails or comes back degraded.
fn list_unread(kind: &str) -> Ran {
    match kind {
        "failed" => Ran {
            code: 1,
            stderr: json!({"code": "unavailable", "message": "Durable Object is overloaded. Requests queued for too long."})
                .to_string(),
            ..Ran::default()
        },
        "loading" => ok(json!({"loaded": false, "machines": []})),
        _ => ok(json!({"account": {"signed_in": true}, "machines": [{"title": "dev"}],
                       "last_error": "Durable Object is overloaded"})),
    }
}

/// cmux#69837, production 2026-11-30 08:03Z to 14:06Z (air-blue NIGHTLY 0c52d57): the owner object was overloaded,
/// the reads at the 90 s bound came back unread, and every run deleted two machines still provisioning and answered
/// `cloud.machine_stuck` ("list unread"). An unread list is read again, not taken as stuck: the start answers at
/// 130 s on its one machine.
#[test]
fn an_unread_list_at_the_bound_is_read_again_and_the_start_lands_on_its_machine() {
    let mut answers = vec![signed_in(), started()];
    answers.extend([list_unread("failed"), list_unread("loading"), list_unread("degraded")]);
    answers.push(listed_booting(Some("provisioning")));
    let mut fake = Fake::new(answers);
    fake.slow.push((1, Duration::from_secs(130)));
    let Outcome::Done(answer) = run(&mut fake, &request(CWD)) else { panic!("{:?}", fake.ran) };
    assert_eq!(answer["session_id"], "sess-1");
    assert_eq!(starts(&fake), 1, "no second machine: {:?}", fake.ran);
    assert!(!fake.ran.iter().any(|step| step.get(1).map(String::as_str) == Some("kill-machine")));
    assert!(answer["fresh_retry"].is_null(), "{answer}");
}

/// A list that stays unread is still bounded: the start is given up at [`COLD_BOUND`], naming "list unread".
#[test]
fn a_list_unread_to_the_cold_bound_is_given_up_there() {
    let mut answers = vec![signed_in(), not_connected("chat-fresh", "vm-cold")];
    answers.extend(std::iter::repeat_n(list_unread("loading"), 14));
    answers.extend([listed_stuck("vm-cold"), ok(json!({"deleted": true})), signed_in(), started()]);
    let mut fake = Fake::new(answers);
    fake.slow.push((1, Duration::from_secs(400)));
    let began = fake.clock;
    let Outcome::Done(answer) = run(&mut fake, &request(CWD)) else { panic!("{:?}", fake.ran) };
    assert_eq!(answer["fresh_retry"][0]["why"], "bound");
    assert_eq!(answer["fresh_retry"][0]["stage"], "list unread", "{answer}");
    let spent = fake.clock.saturating_duration_since(began);
    assert_eq!(spent, Duration::from_secs(5) + COLD_BOUND + Duration::from_secs(20), "{spent:?}");
}

/// The owner's Durable Object overloaded: the machine list read at the bound fails or comes back degraded.
fn list_unread(kind: &str) -> Ran {
    match kind {
        "failed" => Ran {
            code: 1,
            stderr: json!({"code": "unavailable", "message": "Durable Object is overloaded. Requests queued for too long."})
                .to_string(),
            ..Ran::default()
        },
        "loading" => ok(json!({"loaded": false, "machines": []})),
        _ => ok(json!({"account": {"signed_in": true}, "machines": [{"title": "dev"}],
                       "last_error": "Durable Object is overloaded"})),
    }
}

/// cmux#69837, production 2026-11-30 08:03Z to 14:06Z (air-blue NIGHTLY 0c52d57): the owner object was overloaded,
/// the reads at the 90 s bound came back unread, and every run deleted two machines still provisioning and answered
/// `cloud.machine_stuck` ("list unread"). An unread list is read again, not taken as stuck: the start answers at
/// 130 s on its one machine.
#[test]
fn an_unread_list_at_the_bound_is_read_again_and_the_start_lands_on_its_machine() {
    let mut answers = vec![signed_in(), started()];
    answers.extend([list_unread("failed"), list_unread("loading"), list_unread("degraded")]);
    answers.push(listed_booting(Some("provisioning")));
    let mut fake = Fake::new(answers);
    fake.slow.push((1, Duration::from_secs(130)));
    let Outcome::Done(answer) = run(&mut fake, &request(CWD)) else { panic!("{:?}", fake.ran) };
    assert_eq!(answer["session_id"], "sess-1");
    assert_eq!(starts(&fake), 1, "no second machine: {:?}", fake.ran);
    assert!(!fake.ran.iter().any(|step| step.get(1).map(String::as_str) == Some("kill-machine")));
    assert!(answer["fresh_retry"].is_null(), "{answer}");
}

/// A list that stays unread is still bounded: the start is given up at [`COLD_BOUND`], naming "list unread".
#[test]
fn a_list_unread_to_the_cold_bound_is_given_up_there() {
    let mut answers = vec![signed_in(), not_connected("chat-fresh", "vm-cold")];
    answers.extend(std::iter::repeat_n(list_unread("loading"), 6));
    answers.extend([listed_stuck("vm-cold"), ok(json!({"deleted": true})), signed_in(), started()]);
    let mut fake = Fake::new(answers);
    fake.slow.push((1, Duration::from_secs(400)));
    let began = fake.clock;
    let Outcome::Done(answer) = run(&mut fake, &request(CWD)) else { panic!("{:?}", fake.ran) };
    assert_eq!(answer["fresh_retry"][0]["why"], "bound");
    assert_eq!(answer["fresh_retry"][0]["stage"], "list unread", "{answer}");
    let spent = fake.clock.saturating_duration_since(began);
    assert_eq!(spent, Duration::from_secs(5) + COLD_BOUND + Duration::from_secs(20), "{spent:?}");
}

/// cmux#47002 review, 2026-11-22: the app refused before any machine was made (no Cloud connection serves
/// claude, `agent_session.harness_missing`). The run already read the list and found no machine of its fresh
/// name, so nothing is deleted, no second list is read, and the answer keeps this run's own retry: it never
/// says a machine "was deleted" that never existed.
#[test]
fn a_refusal_before_any_machine_reports_no_deletion_and_keeps_its_retry() {
    let setup = "No Cloud connection serves claude yet (agent_session.harness_missing). Add one in Settings > \
                 Cloud, then run `cmux cloud start-session --name chat-fresh --agent claude` again.";
    let refused = Ran {
        code: 1,
        stderr: json!({"code": "unavailable", "message": setup}).to_string(),
        ..Ran::default()
    };
    let mut fake = Fake::new(vec![signed_in(), refused, signed_in(), signed_in()]);
    let Outcome::Failed { error, .. } = run(&mut fake, &request(&["--prompt", "x", "--wait"]))
    else {
        panic!("{:?}", fake.ran)
    };
    let message = error["message"].as_str().unwrap();
    assert!(!message.contains("was deleted"), "{message}");
    assert!(message.contains("cmux cloud start-chat --prompt TEXT --wait --json"), "{message}");
    assert!(error["details"]["cleanup"].is_null(), "{error}");
    let lists = fake.ran.iter().filter(|step| step[1] == "list-machines").count();
    assert_eq!(lists, 2, "one list before the start, one to prove no machine: {:?}", fake.ran);
}

/// cmux#47002 review, 2026-11-22: a machine the rollback deleted is not handed to the caller to delete again.
#[test]
fn a_rolled_back_machine_is_not_named_for_the_caller_to_delete() {
    let mut fake = Fake::new(vec![
        signed_in(),
        made(),
        agent_refused("agent_session.bad_request"),
        ok(json!({"deleted": true})),
    ]);
    let Outcome::Failed { error, .. } =
        run(&mut fake, &request(&["--agent", "codex", "--environment", "env_1"]))
    else {
        panic!("{:?}", fake.ran)
    };
    assert_eq!(error["details"]["cleanup"]["deleted"], true);
    assert!(error["details"]["new_machine"].is_null(), "{error}");
    assert!(error["details"]["machine_id"].is_null(), "{error}");
}

/// 2026-11-29 06:09Z (cmuxterm-hq `reaper-ends-live-work-it-cannot-see`): a loaded but short list let a
/// `--name lane-x` start take a live lane machine for one it makes. Stuck, it is deleted only when it is this run's:
/// a look that counts chats on it keeps it, and the run names it instead of starting another.
#[test]
fn a_stuck_machine_with_chats_on_it_is_kept_not_deleted() {
    let mut fake = Fake::new(vec![
        signed_in(),
        not_connected("chat-fresh", "vm-stuck"),
        listed_stuck("vm-stuck"),
    ]);
    fake.look =
        Some(ok(json!({"exit_code": 0, "stdout": "cmux-host: active\nchats: 2\n", "stderr": ""})));
    let Outcome::Failed { error, .. } = run(&mut fake, &request(CWD)) else {
        panic!("{:?}", fake.ran)
    };
    assert!(!fake.ran.contains(&kill("vm-stuck")), "never deleted: {:?}", fake.ran);
    assert_eq!(starts(&fake), 1, "no fresh machine in its place");
    let message = error["message"].as_str().unwrap();
    assert!(message.contains("It was kept, not deleted: it has 2 chat(s) on it"), "{message}");
    assert!(!message.contains("cmux deleted it"), "{message}");
    let row = &error["details"]["fresh_retry"][0];
    assert_eq!(
        (row["deleted"].as_bool(), row["error"]["kept"].is_string()),
        (Some(false), true),
        "{row}"
    );
    assert!(fake.said.iter().any(|said| said.contains("it was kept")), "{:?}", fake.said);
}

/// The same, read from the service's list: a machine made before this run began is not this run's.
#[test]
fn a_stuck_machine_made_before_the_run_is_kept_not_deleted() {
    let old = ok(json!({"account": {"signed_in": true},
                        "machines": [{"title": "chat-fresh", "machine_id": "vm-old", "status": "running",
                                      "createdAt": 1_795_000_000.0}]}));
    let mut fake = Fake::new(vec![signed_in(), not_connected("chat-fresh", "vm-old"), old]);
    let Outcome::Failed { error, .. } = run(&mut fake, &request(CWD)) else {
        panic!("{:?}", fake.ran)
    };
    assert!(!fake.ran.contains(&kill("vm-old")), "never deleted: {:?}", fake.ran);
    assert!(error["message"].as_str().unwrap().contains("made before this run began"), "{error}");
}

/// A stuck machine the service lists as made during this run, with no chats on it, is still deleted and replaced.
#[test]
fn a_stuck_machine_made_by_this_run_with_no_chats_is_still_deleted() {
    let now =
        std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_secs_f64();
    let fresh = || {
        ok(json!({"account": {"signed_in": true},
                  "machines": [{"title": "chat-fresh", "machine_id": "vm-stuck", "status": "running",
                                "createdAt": now}]}))
    };
    let mut fake = Fake::new(vec![
        signed_in(),
        not_connected("chat-fresh", "vm-stuck"),
        fresh(),
        ok(json!({"deleted": true})),
        signed_in(),
        started(),
    ]);
    fake.look = Some(ok(json!({"exit_code": 0, "stdout": "chats: 0\n", "stderr": ""})));
    let Outcome::Done(answer) = run(&mut fake, &request(CWD)) else { panic!("{:?}", fake.ran) };
    assert_eq!(fake.ran[3], kill("vm-stuck"));
    assert_eq!(answer["fresh_retry"][0]["deleted"], true);
}

/// The app's list of a machine made during this run: `linked` is the row's link of the app's to it.
fn listed_made_now(id: &str, linked: bool) -> Ran {
    let now =
        std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_secs_f64();
    ok(json!({"account": {"signed_in": true},
              "machines": [{"title": "chat-fresh", "machine_id": id, "status": "running",
                            "linked": linked, "createdAt": now}]}))
}

/// Lane `cloud-lane-vm-vanishes` (2026-11-29): a stuck start must never delete a machine with a chat on it, even one
/// the service lists as made by this run.
#[test]
fn a_stuck_machine_made_by_this_run_with_a_chat_attached_is_never_deleted() {
    let mut fake = Fake::new(vec![
        signed_in(),
        not_connected("chat-fresh", "vm-chat"),
        listed_made_now("vm-chat", false),
    ]);
    fake.look = Some(ok(json!({"exit_code": 0, "stdout": "chats: 1\n", "stderr": ""})));
    let Outcome::Failed { error, .. } = run(&mut fake, &request(CWD)) else {
        panic!("{:?}", fake.ran)
    };
    assert!(!fake.ran.contains(&kill("vm-chat")), "never deleted: {:?}", fake.ran);
    assert_eq!(starts(&fake), 1, "no fresh machine in its place");
    let message = error["message"].as_str().unwrap();
    assert!(message.contains("It was kept, not deleted: it has 1 chat(s) on it"), "{message}");
}

/// A stuck machine whose link the app holds is someone's to use: kept even when its look could not count its chats
/// (the exec route refused), and even when the service lists it as made by this run.
#[test]
fn a_stuck_machine_whose_access_is_held_is_never_deleted() {
    let mut fake = Fake::new(vec![
        signed_in(),
        not_connected("chat-fresh", "vm-held"),
        listed_made_now("vm-held", true),
    ]);
    // `fake.look` left unset: the look is refused, so it counts no chats.
    let Outcome::Failed { error, .. } = run(&mut fake, &request(CWD)) else {
        panic!("{:?}", fake.ran)
    };
    assert!(!fake.ran.iter().any(|step| step.get(1).map(String::as_str) == Some("kill-machine")));
    assert_eq!(starts(&fake), 1, "no fresh machine in its place");
    let message = error["message"].as_str().unwrap();
    assert!(
        message.contains("It was kept, not deleted: the app's link to it is held"),
        "{message}"
    );
    let row = &error["details"]["fresh_retry"][0];
    assert_eq!(
        (row["machine_id"].as_str(), row["deleted"].as_bool()),
        (Some("vm-held"), Some(false))
    );
}

/// A linked machine the agent refused is still rolled back: the hold spares only a stuck start's machine.
#[test]
fn a_refused_start_still_deletes_its_new_linked_machine() {
    let mut fake = Fake::new(vec![
        signed_in(),
        agent_refused("agent_session.bad_request"),
        listed_made_now("vm-failed", true),
        ok(json!({"deleted": true})),
    ]);
    let Outcome::Failed { error, .. } = run(&mut fake, &request(&["--agent", "codex"])) else {
        panic!("{:?}", fake.ran)
    };
    assert_eq!(fake.ran[3], kill("vm-failed"));
    assert_eq!(error["details"]["cleanup"]["deleted"], true);
}

/// A truly stuck machine (made by this run, no link, its look counting no chats) is still deleted and replaced.
#[test]
fn a_truly_stuck_empty_unlinked_machine_is_still_deleted() {
    let mut fake = Fake::new(vec![
        signed_in(),
        not_connected("chat-fresh", "vm-stuck"),
        listed_made_now("vm-stuck", false),
        ok(json!({"deleted": true})),
        signed_in(),
        started(),
    ]);
    fake.look = Some(ok(
        json!({"exit_code": 0, "stdout": "cmux-host: inactive\nchats: 0\n", "stderr": ""}),
    ));
    let Outcome::Done(answer) = run(&mut fake, &request(CWD)) else { panic!("{:?}", fake.ran) };
    assert_eq!(fake.ran[3], kill("vm-stuck"));
    assert_eq!(answer["fresh_retry"][0]["deleted"], true);
    assert_eq!(starts(&fake), 2);
}

/// A chat's work machine (cmux-platform `CloudDO.startWorkMachine`) has its agent machine's title and is made after
/// it. Listed first, it alone was deleted, and the agent machine kept counting against the team's machines. The agent
/// machine (made first) is deleted first, then the work machine the list still names.
#[test]
fn a_stuck_chat_deletes_its_agent_machine_and_its_work_machine_with_the_same_title() {
    let now =
        std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_secs_f64();
    let work = json!({"title": "chat-fresh", "machine_id": "vm-work", "status": "running", "createdAt": now});
    let agent = json!({"title": "chat-fresh", "machine_id": "vm-agent", "status": "running", "createdAt": now - 5.0});
    let mut fake = Fake::new(vec![
        signed_in(),
        not_connected("chat-fresh", "vm-agent"),
        // The work machine is listed first.
        ok(
            json!({"account": {"signed_in": true}, "machines": [{"title": "dev"}, work.clone(), agent]}),
        ),
        ok(json!({"deleted": true})),
        // The agent machine's delete has not taken the work machine yet.
        ok(json!({"account": {"signed_in": true}, "machines": [work]})),
        ok(json!({"deleted": true})),
        signed_in(),
        started(),
    ]);
    let Outcome::Done(answer) = run(&mut fake, &request(CWD)) else { panic!("{:?}", fake.ran) };
    assert_eq!(fake.ran[3], kill("vm-agent"), "the agent machine first: {:?}", fake.ran);
    assert_eq!(fake.ran[5], kill("vm-work"), "then the work machine still listed");
    let replaced = &answer["fresh_retry"][0];
    assert_eq!(replaced["machine_id"], "vm-agent", "{replaced}");
    assert_eq!(replaced["also_deleted"], json!(["vm-work"]), "{replaced}");
    assert_eq!(replaced["deleted"], true);
    assert_eq!(starts(&fake), 2);
}

/// The agent machine's delete took its work machine with it (cmux-platform `CloudDO.afterOp`): no second delete.
#[test]
fn a_work_machine_its_agent_machines_delete_took_is_not_deleted_again() {
    let now =
        std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_secs_f64();
    let mut fake = Fake::new(vec![
        signed_in(),
        not_connected("chat-fresh", "vm-agent"),
        ok(json!({"account": {"signed_in": true}, "machines": [
            {"title": "chat-fresh", "machine_id": "vm-work", "status": "running", "createdAt": now},
            {"title": "chat-fresh", "machine_id": "vm-agent", "status": "running", "createdAt": now - 5.0}]})),
        ok(json!({"deleted": true})),
        ok(json!({"account": {"signed_in": true}, "machines": [{"title": "dev"}]})),
        signed_in(),
        started(),
    ]);
    let Outcome::Done(answer) = run(&mut fake, &request(CWD)) else { panic!("{:?}", fake.ran) };
    assert_eq!(fake.ran[3], kill("vm-agent"));
    assert!(!fake.ran.contains(&kill("vm-work")), "{:?}", fake.ran);
    assert!(answer["fresh_retry"][0]["also_deleted"].is_null(), "{answer}");
}

/// A work machine made before the run is someone's: one kept machine with the title keeps the agent machine too.
#[test]
fn a_same_titled_machine_made_before_the_run_keeps_every_machine_with_the_title() {
    let now =
        std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_secs_f64();
    let mut fake = Fake::new(vec![
        signed_in(),
        not_connected("chat-fresh", "vm-new"),
        ok(json!({"account": {"signed_in": true}, "machines": [
            {"title": "chat-fresh", "machine_id": "vm-new", "status": "running", "createdAt": now},
            {"title": "chat-fresh", "machine_id": "vm-old", "status": "running", "createdAt": 1_795_000_000.0}]})),
    ]);
    let Outcome::Failed { error, .. } = run(&mut fake, &request(CWD)) else {
        panic!("{:?}", fake.ran)
    };
    assert!(
        !fake.ran.iter().any(|step| step.get(1).map(String::as_str) == Some("kill-machine")),
        "{:?}",
        fake.ran
    );
    assert!(error["message"].as_str().unwrap().contains("made before this run began"), "{error}");
}

/// The look tells a name with no record (`nxdomain`) from a resolver that did not answer (`timeout`), asks the
/// `cmux` user's cmux-server (the system scope always said `inactive`), and reads whether cmux-dns-scope stopped
/// watching (`start-limit-hit`): app-chat probes 2026-11-26..30 read `dns=fail` and `cmux-server: inactive` on
/// every stuck machine, booted or not, which named neither cause.
#[test]
fn the_look_names_how_a_name_failed_and_the_units_it_can_see() {
    let look = super::super::fresh::LOOK;
    let ok = std::process::Command::new("bash").args(["-n", "-c", look]).status().expect("bash");
    assert!(ok.success(), "the look parses");
    for want in [
        "2) a=nxdomain",
        "124) a=timeout",
        "timeout 3 getent hosts",
        "systemctl --user is-active cmux-server",
        "cmux-dns-scope.path cmux-dns-scope.service -p Id,ActiveState,Result",
    ] {
        assert!(look.contains(want), "{want}");
    }
    assert!(!look.contains("for u in cmux-host cmux-server"), "cmux-server is a user unit");
    // Four hosts, each at most a 3 s lookup or a 3 s fetch after a quick one, inside the bound.
    assert!(4 * 4 < LOOK_BOUND.as_secs());
}
