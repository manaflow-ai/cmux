use std::collections::VecDeque;

use super::*;
use crate::cli::chat_start::TAKES_VALUE;

fn words(list: &[&str]) -> Vec<String> {
    list.iter().map(|word| (*word).to_owned()).collect()
}

/// Steps that answer from a script, on a clock that moves only by each step's own cost.
struct Script {
    answers: VecDeque<(Ran, Duration)>,
    asked: Vec<Vec<String>>,
    clock: Instant,
    paused: Vec<Duration>,
}

impl Script {
    fn new(answers: Vec<(Ran, Duration)>) -> Self {
        Self {
            answers: answers.into(),
            asked: Vec::new(),
            clock: Instant::now(),
            paused: Vec::new(),
        }
    }
    fn targets(&self) -> Vec<Option<String>> {
        self.asked
            .iter()
            .map(|args| args.iter().position(|word| word == "--on").map(|at| args[at + 1].clone()))
            .collect()
    }
}

impl Steps for Script {
    fn run(&mut self, args: &[String], _until: Instant) -> Ran {
        self.asked.push(args.to_vec());
        let (ran, cost) = self.answers.pop_front().expect("an attempt nobody scripted");
        self.clock += cost;
        ran
    }
    fn now(&mut self) -> Instant {
        self.clock
    }
    fn pause(&mut self, duration: Duration) {
        self.paused.push(duration);
        self.clock += duration;
    }
}

fn ok(answer: Value) -> (Ran, Duration) {
    (Ran { code: 0, stdout: answer.to_string(), stderr: String::new() }, Duration::from_secs(2))
}

fn refused(code: &str, exit: i32, details: Value) -> (Ran, Duration) {
    let envelope = json!({"code": code, "message": format!("{code} said"), "details": details});
    (
        Ran {
            code: exit,
            stdout: String::new(),
            stderr: format!("{{\"progress\":\"x\"}}\n{envelope}\n"),
        },
        Duration::from_secs(2),
    )
}

fn ladder(fallbacks: &[&str], secs: u64) -> Ladder {
    Ladder { fallbacks: words(fallbacks), timeout: Duration::from_secs(secs) }
}

fn climb_with(script: &mut Script, on: Option<&str>, ladder: &Ladder) -> Placed {
    climb(&words(&["--prompt", "hi"]), on, ladder, script, &mut |_| {})
}

/// The flags come out of the start's words (inline or not, repeated `--fallback` adds), and a
/// value of another flag that looks like one is left alone.
#[test]
fn fallback_and_place_timeout_come_out_of_the_start_words() {
    let (rest, ladder) = take(
        &words(&[
            "--on",
            "auto",
            "--fallback",
            "host-a,vm:new",
            "--fallback=here",
            "--place-timeout",
            "90s",
            "--prompt",
            "--fallback",
        ]),
        TAKES_VALUE,
    )
    .unwrap();
    assert_eq!(rest, words(&["--on", "auto", "--prompt", "--fallback"]));
    let ladder = ladder.unwrap();
    assert_eq!(ladder.fallbacks, words(&["host-a", "vm:new", "here"]));
    assert_eq!(ladder.timeout, Duration::from_secs(90));
    let (_, ladder) = take(&words(&["--fallback", "here"]), TAKES_VALUE).unwrap();
    assert_eq!(ladder.unwrap().timeout, DEFAULT_PLACE_TIMEOUT);
    let (rest, ladder) = take(&words(&["--prompt", "hi"]), TAKES_VALUE).unwrap();
    assert_eq!((rest, ladder), (words(&["--prompt", "hi"]), None));
    assert!(take(&words(&["--fallback", " , "]), TAKES_VALUE).is_err());
    assert!(take(&words(&["--place-timeout", "soon"]), TAKES_VALUE).is_err());
    assert!(take(&words(&["--place-timeout"]), TAKES_VALUE).is_err());
}

/// The start's own `--on` comes out of its words; each attempt names its own target.
#[test]
fn each_attempt_names_its_own_target() {
    let (rest, on) = split_on(&words(&["--on", "auto", "--name", "--on", "-p", "x"]), TAKES_VALUE);
    assert_eq!((rest, on.as_deref()), (words(&["--name", "--on", "-p", "x"]), Some("auto")));
    let args = attempt_words(&words(&["--prompt", "hi"]), Some("vm:new"));
    assert_eq!(args, words(&["chat", "new", "--json", "--on", "vm:new", "--prompt", "hi"]));
}

/// A prompt from stdin is read once and every attempt carries the same text.
#[test]
fn a_stdin_prompt_is_read_once_for_every_attempt() {
    let read = || Ok("from stdin".to_owned());
    assert_eq!(
        with_stdin_prompt(&words(&["--name", "-", "--prompt", "-"]), TAKES_VALUE, read).unwrap(),
        words(&["--name", "-", "--prompt", "from stdin"])
    );
    assert_eq!(
        with_stdin_prompt(&words(&["--name", "x", "-"]), TAKES_VALUE, || Ok("-a".into())).unwrap(),
        words(&["--name", "x", "--prompt", "-a"])
    );
    let untouched = words(&["--prompt", "hi"]);
    assert_eq!(
        with_stdin_prompt(&untouched, TAKES_VALUE, || panic!("read stdin")).unwrap(),
        untouched
    );
}

/// cmux#65940: `chat.settings_refused` after the chat is up is a retry of the same step, and
/// the answer names where it landed and every attempt.
#[test]
fn settings_refused_is_asked_again_where_it_was_and_every_attempt_is_named() {
    let mut script = Script::new(vec![
        refused("chat.settings_refused", 1, json!({})),
        ok(json!({"session_id": "s1"})),
    ]);
    let Placed::Done(answer) = climb_with(&mut script, Some("vm:new"), &ladder(&["host-a"], 120))
    else {
        panic!("not placed")
    };
    assert_eq!(script.targets(), vec![Some("vm:new".into()), Some("vm:new".into())]);
    assert_eq!(answer["placement"], "vm:new");
    assert_eq!(answer["session_id"], "s1");
    let attempts = answer["attempts"].as_array().unwrap();
    assert_eq!(attempts.len(), 2);
    assert_eq!(attempts[0]["code"], "chat.settings_refused");
    assert_eq!((attempts[1]["ok"].clone(), attempts[1]["try"].clone()), (json!(true), json!(2)));
    assert_eq!(script.paused, vec![RETRY_PAUSE]);
}

/// A pending start is asked again on its own machine (no second one made), at most
/// [`TRIES_PER_STEP`] times, then the named fallback takes the chat.
#[test]
fn a_pending_start_waits_on_its_machine_then_the_fallback_takes_it() {
    let pending = || refused("cloud.start_pending", 75, json!({"machine_id": "vm_8a"}));
    let mut script =
        Script::new(vec![pending(), pending(), pending(), ok(json!({"session_id": "h"}))]);
    let Placed::Done(answer) = climb_with(&mut script, None, &ladder(&["host-a"], 120)) else {
        panic!("not placed")
    };
    assert_eq!(
        script.targets(),
        vec![None, Some("vm:vm_8a".into()), Some("vm:vm_8a".into()), Some("host-a".into())]
    );
    assert_eq!(answer["placement"], "host-a");
    assert_eq!(answer["attempts"][0]["step"], "auto");
    assert_eq!(answer["attempts"].as_array().unwrap().len(), 4);
    assert_eq!(
        placed_line(&answer),
        "Started h on host-a (after: auto cloud.start_pending, \
        vm:vm_8a cloud.start_pending, vm:vm_8a cloud.start_pending)"
    );
}

/// Any other refusal moves on at once; every target failing is `chat.unplaced`, exit 1, with
/// all attempts, never 255.
#[test]
fn every_target_failing_is_unplaced_with_all_attempts() {
    let mut script = Script::new(vec![
        refused("vm-provider.quota", 1, json!({})),
        (
            Ran { code: 255, stdout: String::new(), stderr: "ssh: no route\n".into() },
            Duration::ZERO,
        ),
    ]);
    let Placed::Failed { error, exit } =
        climb_with(&mut script, Some("auto"), &ladder(&["host-a"], 120))
    else {
        panic!("placed")
    };
    assert_eq!(exit, 1);
    assert_eq!(error["code"], "chat.unplaced");
    let attempts = error["details"]["attempts"].as_array().unwrap();
    assert_eq!(attempts.len(), 2);
    assert_eq!(attempts[0]["code"], "vm-provider.quota");
    assert_eq!(attempts[1]["code"], "chat.start_failed");
    assert_eq!(attempts[1]["exit"], 255);
    assert!(script.paused.is_empty());
}

/// Past `--place-timeout` nothing more starts: exit 3, `chat.place_timeout`, with what was
/// tried.
#[test]
fn past_the_place_timeout_nothing_more_starts() {
    let slow = (refused("cloud.start_pending", 75, json!({})).0, Duration::from_secs(50));
    let mut script = Script::new(vec![slow]);
    let Placed::Failed { error, exit } = climb_with(&mut script, None, &ladder(&["host-a"], 40))
    else {
        panic!("placed")
    };
    assert_eq!((exit, error["code"].as_str()), (3, Some("chat.place_timeout")));
    assert_eq!(script.asked.len(), 1);
    assert_eq!(error["details"]["attempts"][0]["code"], "cloud.start_pending");
}
