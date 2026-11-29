//! A start that stalls names the step it stalled in.

use super::*;

/// A start that stalls in one step says each step as it begins (the last one said is where it stalled, for a caller
/// that kills it), and its deadline names that step (`details.stopped_at`, the message), never only that time ran
/// out (Leo: "WE CANNOT AFFORD TO BE UNRELIABLE WHEN STARTING FUCKING WORK").
#[test]
fn a_start_that_stalls_names_the_step_it_stalled_in() {
    // A fresh name: past the deadline the run reads its machines again for the stage, and the step named is still the
    // one that ate the time.
    let mut answers = vec![signed_in(), started()];
    answers.extend(std::iter::repeat_with(signed_in).take(6));
    let mut fake = Fake::new(answers);
    fake.costs.push(("start-session", Duration::from_secs(900)));
    let asked = request(&["--prompt", "x", "--name", "py-new", "--timeout", "40"]);
    let Outcome::Failed { error, exit } = run(&mut fake, &asked) else { panic!("{:?}", fake.ran) };
    assert_eq!((error["code"].as_str(), exit), (Some("cloud.start_pending"), 75), "{error}");
    let stopped = &error["details"]["stopped_at"];
    assert_eq!(stopped["step"], "cloud start-session", "{error}");
    assert_eq!(stopped["at_ms"], 5000, "{error}");
    assert_eq!(stopped["running_ms"], 35000, "{error}");
    let message = error["message"].as_str().unwrap();
    assert!(message.ends_with("(stopped in `cloud start-session`, 35s into it)"), "{message}");
    let began: Vec<&str> = fake.began.iter().map(|(step, _)| step.as_str()).collect();
    assert_eq!(began[..3], ["cloud list-machines", "cloud start-session", "cloud list-machines"]);
    assert_eq!(fake.began[1].1, 5000);
}

/// Every step that does I/O or pauses fits in the one deadline: past it nothing more runs, and a step that answers
/// late is a timeout, never a success (the second re-review of #37159). Before the send that is
/// `cloud.start_pending` (75) with the command to ask again; after it, `chat.wait_timeout` (3).
#[test]
fn a_step_that_overruns_the_deadline_ends_the_command() {
    let secs = Duration::from_secs;
    let on_vm_1 = |timeout: &str| {
        request(&["--prompt", "x", "--target", "machine:vm-1", "--wait", "--timeout", timeout])
    };
    let pending = |fake: &Fake, outcome: Outcome| {
        let Outcome::Failed { error, exit } = outcome else { panic!("{:?}", fake.ran) };
        assert_eq!((error["code"].as_str(), exit), (Some("cloud.start_pending"), 75), "{error}");
        error
    };

    // The list took the whole 30 s: no machine is made in the environment.
    let mut fake = Fake::new(vec![signed_in()]);
    fake.costs.push(("list-machines", secs(30)));
    let asked = request(&["--prompt", "x", "--environment", "env_1", "--wait", "--timeout", "30"]);
    let outcome = run(&mut fake, &asked);
    pending(&fake, outcome);
    assert_eq!(fake.ran.len(), 1, "{:?}", fake.ran);

    // start-session answered the chat after the deadline: nothing is uploaded or sent.
    let mut fake = Fake::new(vec![signed_in(), started()]);
    fake.costs.push(("start-session", secs(30)));
    let outcome = run(&mut fake, &on_vm_1("30"));
    let error = pending(&fake, outcome);
    assert!(
        error["details"]["again"].as_str().unwrap().contains("--target machine:vm-1"),
        "{error}"
    );
    assert_eq!(error["details"]["answer"]["session_id"], "sess-1");
    assert_eq!(fake.ran.len(), 2, "{:?}", fake.ran);

    // start-session answered pending after the deadline: the machine list is not read for its stage.
    let mut fake = Fake::new(vec![
        signed_in(),
        ok(json!({"pending": true, "machine_name": "chat-fresh", "text": "still starting"})),
    ]);
    fake.costs.push(("start-session", secs(30)));
    let outcome = run(&mut fake, &on_vm_1("30"));
    pending(&fake, outcome);
    assert_eq!(fake.ran.len(), 2, "{:?}", fake.ran);

    // A prompt that goes to a file in pieces: the first piece took the time left, so no second piece and no send.
    let big = "a".repeat(400 * 1024);
    let mut fake = Fake::new(vec![signed_in(), started(), exec_out("@@size 393216\n")]);
    fake.costs.push(("exec", secs(25)));
    let asked =
        request(&["--prompt", &big, "--target", "machine:vm-1", "--wait", "--timeout", "30"]);
    let outcome = run(&mut fake, &asked);
    pending(&fake, outcome);
    assert_eq!(fake.ran.len(), 3, "{:?}", fake.ran);

    // The pause before asking again for a turn not started yet is what is left (1 s), not its own 2 s.
    let not_started = "@@wait 3\n@@history\n{\"turns\":[]}\n";
    let sent = exec_out("@@history\n{\"turns\":[]}\n@@send\nd\n@@exit 0\n");
    let mut fake = Fake::new(vec![signed_in(), started(), sent, exec_out(not_started)]);
    let Outcome::Failed { error, exit } = run(&mut fake, &on_vm_1("21")) else {
        panic!("{:?}", fake.ran)
    };
    assert_eq!((error["code"].as_str(), exit), (Some("chat.wait_timeout"), 3), "{error}");
    assert_eq!(fake.paused, secs(1));
    assert_eq!(fake.ran.len(), 4, "{:?}", fake.ran);
}
