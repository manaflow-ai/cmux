use std::collections::VecDeque;
use std::time::{Duration, Instant};

use cmux_cloud_start_core::list_wait::{LIST_LOAD_POLL, LIST_LOAD_WAIT};
use serde_json::{Value, json};

use super::*;

fn strings(words: &[&str]) -> Vec<String> {
    words.iter().map(|word| (*word).to_owned()).collect()
}

fn request(words: &[&str]) -> Request {
    match parse(&strings(words), || Ok("from stdin".to_owned())) {
        Ok(Parsed::Run(request)) => *request,
        other => panic!("{words:?}: {other:?}"),
    }
}

#[path = "clone_wait_tests.rs"]
mod clone_wait;
#[path = "cloud_options_tests.rs"]
mod cloud_options;
#[path = "direct_tests.rs"]
mod direct_route;
#[path = "drill_start_tests.rs"]
mod drill_start;
#[path = "folder_tests.rs"]
mod folder;
#[path = "fresh_tests.rs"]
mod fresh;
#[path = "no_connection_tests.rs"]
mod no_connection;
#[path = "recover_tests.rs"]
mod recover;
#[path = "refusal_tests.rs"]
mod refusal_tests;
#[path = "send_wait_tests.rs"]
mod send_wait;
#[path = "settings_link_tests.rs"]
mod settings_link;
#[path = "stall_tests.rs"]
mod stall;
#[path = "start_fault_tests.rs"]
mod start_fault;

/// Leo, 2026-11-10: a Cloud chat runs the Claude model the person asked for. `--model`, or
/// `--agent claude/MODEL` as `acp ensure -m` reads it, is the run's model, asked again with it.
#[test]
fn the_model_is_taken_from_model_or_agent_and_checked() {
    let flag = request(&["--model", "claude-haiku-5-5", "-p", "go"]);
    assert_eq!((flag.agent.as_str(), flag.model.as_deref()), ("claude", Some("claude-haiku-5-5")));
    let joined = request(&["--agent", "claude/claude-sonnet-5-5", "-p", "go"]);
    assert_eq!(
        (joined.agent.as_str(), joined.model.as_deref()),
        ("claude", Some("claude-sonnet-5-5"))
    );
    assert!(
        again_command(&flag, &Machine::Target("vm-1".into())).contains("--model claude-haiku-5-5")
    );
    assert_eq!(request(&["-p", "go"]).model, None);
    for bad in ["", "-x", "a b", "$(id)", "a'b"] {
        assert!(
            parse(&strings(&["--model", bad, "-p", "go"]), || Ok(String::new())).is_err(),
            "{bad:?}"
        );
    }
    assert!(
        parse(&strings(&["--agent", "claude/x", "--model", "y", "-p", "go"]), || Ok(String::new()))
            .is_err()
    );
    assert!(TAKES_VALUE.contains(&"--model"));
}

#[test]
fn a_selected_connection_is_parsed_and_forwarded_to_start_session() {
    let asked = request(&["--connection", "personal-1", "--prompt", "go", "--name", "dev"]);
    assert_eq!(asked.connection.as_deref(), Some("personal-1"));
    assert!(
        again_command(&asked, &Machine::Named("dev".into())).contains("--connection personal-1")
    );
    let mut fake = Fake::new(vec![
        signed_in(),
        started(),
        exec_out("@@history\n{\"turns\":[]}\n@@send\nd\n@@exit 0\n"),
    ]);
    let Outcome::Done(_) = run(&mut fake, &asked) else { panic!("{:?}", fake.ran) };
    assert!(
        fake.ran[1].windows(2).any(|pair| pair == ["--connection", "personal-1"]),
        "{:?}",
        fake.ran[1]
    );
}

#[test]
fn explicit_provider_creates_before_starting_on_the_returned_machine() {
    for provider in ["gcp", "own-host", "freestyle"] {
        let asked = request(&["--provider", provider, "--name", "insurance", "--no-focus"]);
        let mut fake = Fake::new(vec![signed_in(), made(), started(), exec_out("")]);
        let outcome = run(&mut fake, &asked);
        assert!(matches!(outcome, Outcome::Done(_)), "{outcome:?}");
        assert_eq!(
            fake.ran[1],
            strings(&[
                "cloud",
                "new-machine",
                "--name",
                "insurance",
                "--provider",
                provider,
                "--no-focus",
                "--json"
            ])
        );
        assert_eq!(
            fake.ran[2],
            strings(&[
                "cloud",
                "start-session",
                "--target",
                "machine:vm-1",
                "--agent",
                "claude",
                "--no-focus",
                "--json"
            ])
        );
        let mut progress = Progress::default();
        assert_eq!(progress.rerun(&asked).provider.as_deref(), Some(provider));
        progress.created = Some("insurance".into());
        assert_eq!(progress.rerun(&asked).provider, None);
        assert!(
            !again_command(&progress.rerun(&asked), &Machine::Target("vm-1".into()))
                .contains("--provider")
        );
    }
}

#[test]
fn explicit_provider_does_not_reuse_an_unverified_machine() {
    assert!(
        parse(&strings(&["--provider", "gcp", "--target", "vm:vm-1"]), || Ok(String::new()))
            .is_err()
    );
    let asked = request(&["--provider", "own-host", "--name", "dev"]);
    let mut fake = Fake::new(vec![signed_in()]);
    let Outcome::Failed { error, exit } = run(&mut fake, &asked) else { panic!() };
    assert_eq!(exit, 2);
    assert!(error["message"].as_str().unwrap().contains("--provider"));
    assert_eq!(fake.ran.len(), 1);
}

#[test]
fn explicit_provider_pending_start_gives_a_parseable_retry_on_its_created_machine() {
    let asked = request(&["--provider", "gcp", "--name", "insurance"]);
    let mut fake = Fake::new(vec![
        signed_in(),
        made(),
        ok(json!({"pending": true, "machine_id": "vm-1", "text": "still starting"})),
        signed_in(),
    ]);
    let Outcome::Failed { error, exit } = run(&mut fake, &asked) else { panic!() };
    assert_eq!(exit, 75);
    assert_eq!(error["details"]["creation_accepted"], true);
    let again = error["details"]["again"].as_str().expect("retry command");
    let args = again
        .split_whitespace()
        .skip(3)
        .filter(|word| *word != "--json")
        .map(str::to_owned)
        .collect::<Vec<_>>();
    let Parsed::Run(retry) = parse(&args, || Ok(String::new())).expect("valid retry") else {
        panic!("{again}")
    };
    assert_eq!(retry.machine, Machine::Target("vm-1".into()));
    assert_eq!(retry.provider, None);
}

#[test]
fn parse_takes_the_prompt_and_defaults_to_claude_on_a_new_machine() {
    let parsed = request(&["--prompt", "hi there"]);
    assert_eq!(
        parsed,
        Request {
            prompt: Some("hi there".into()),
            agent: "claude".into(),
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
            machine: Machine::New,
            wait: false,
            timeout: Duration::from_secs(900),
            make_room: false,
            topic: None,
            bounded: false,
            until: None,
            allow_large: false,
            timings: false,
            no_focus: false,
            repo: None,
            chat_name: None,
        }
    );
    let parsed = request(&[
        "--prompt=go",
        "--agent",
        "codex",
        "--cwd",
        "/home/cmux/work",
        "--name",
        "dev",
        "--wait",
        "--timeout",
        "60",
    ]);
    assert_eq!(parsed.machine, Machine::Named("dev".into()));
    assert_eq!(parsed.agent, "codex");
    assert_eq!(parsed.cwd.as_deref(), Some("/home/cmux/work"));
    assert!(parsed.wait);
    assert_eq!(parsed.timeout, Duration::from_secs(60));
    assert_eq!(
        request(&["--target", "machine:vm-1", "-p", "x"]).machine,
        Machine::Target("vm-1".into())
    );
    assert_eq!(request(&["--prompt", "-"]).prompt.as_deref(), Some("from stdin"));
    // After `--`, the prompt is text: an output flag or `-` is what it says.
    assert_eq!(request(&["--wait", "--", "--json"]).prompt.as_deref(), Some("--json"));
    assert_eq!(request(&["--", "-"]).prompt.as_deref(), Some("-"));
}

#[test]
fn provider_is_closed_and_survives_retry_command() {
    let asked = request(&["--provider", "gcp", "--prompt", "go"]);
    assert_eq!(asked.provider.as_deref(), Some("gcp"));
    assert!(again_command(&asked, &Machine::Named("chat-1".into())).contains("--provider gcp"));
    assert!(parse(&strings(&["--provider", "aws"]), || Ok(String::new())).is_err());
    assert!(TAKES_VALUE.contains(&"--provider"));
}

/// `cmux cloud start-chat -- --json` (cmuxterm-hq#7487 item 4): the global scan and the output
/// lift leave `-- --json` to the parser, whose prompt it is.
#[test]
fn an_output_flag_after_the_separator_is_the_prompt() {
    for typed in [&["--"][..], &["--wait", "--"], &["--no-wait", "--"]] {
        let mut args = vec!["cloud", "start-chat"];
        args.extend_from_slice(typed);
        args.push("--json");
        let (mut global, command) = super::super::parse_globals(&strings(&args)).ok().unwrap();
        let words = lift_output(&command[2..], &mut global.output);
        assert_eq!(global.output, OutputMode::Human, "{args:?}");
        assert!(
            matches!(
                parse(&words, || Ok(String::new())),
                Ok(Parsed::Run(run)) if run.prompt.as_deref() == Some("--json")
            ),
            "{args:?}: {words:?}"
        );
    }
}

/// Leo (2026-11-06): "Like with an initial ... prompts. Or not?": with no --prompt the command starts the chat
/// and sends nothing. An empty --prompt is still a mistake, not "no prompt".
#[test]
fn parse_takes_no_prompt() {
    for words in [vec![], vec!["--name", "dev"], vec!["--wait"]] {
        assert!(
            matches!(parse(&strings(&words), || Ok(String::new())), Ok(Parsed::Run(_))),
            "{words:?}"
        );
    }
    assert!(parse(&strings(&["--prompt", ""]), || Ok(String::new())).is_err());
    assert!(parse(&strings(&["--prompt", "-"]), || Ok(" \n".to_owned())).is_err());
    assert_eq!(
        again_command(&request(&["--agent", "codex"]), &Machine::Named("chat-1".into())),
        "cmux cloud start-chat --name chat-1 --agent codex --json"
    );
}

/// Leo (2026-11-06): "Like with a ... environment": `--environment` takes an environment's id or its name, for a
/// new machine only.
#[test]
fn parse_takes_an_environment_for_a_new_machine() {
    for word in ["env_abc123", "python-dev"] {
        assert_eq!(request(&["--environment", word]).environment.as_deref(), Some(word));
    }
    assert_eq!(request(&["--environment=py", "--name", "n"]).environment.as_deref(), Some("py"));
    let refused =
        parse(&strings(&["--environment", "py", "--target", "machine:vm-1"]), || Ok(String::new()));
    assert!(refused.unwrap_err().0.contains("--target"));
    // The again command of a machine already made names it, so it leaves the environment out.
    let asked = request(&["--environment", "py", "--prompt", "x"]);
    assert_eq!(
        again_command(&asked, &Machine::Target("vm-1".into())),
        "cmux cloud start-chat --target machine:vm-1 --prompt TEXT --json"
    );
    assert_eq!(
        again_command(&asked, &Machine::New),
        "cmux cloud start-chat --environment py --prompt TEXT --json"
    );
}

#[test]
fn step_result_reads_the_app_answer_or_its_error() {
    let ok = Ran { code: 0, stdout: r#"{"action":"x","result":{"a":1}}"#.into(), ..Ran::default() };
    assert_eq!(step_result(&ok), Ok(json!({"a": 1})));
    let refused = Ran {
        code: 1,
        stdout: String::new(),
        stderr: "{\"code\":\"app.unreachable\",\"message\":\"no app\"}\n".into(),
    };
    assert_eq!(step_result(&refused).unwrap_err()["code"], "app.unreachable");
    let plain = Ran { code: 1, stdout: String::new(), stderr: "boom\n".into() };
    assert_eq!(step_result(&plain).unwrap_err(), json!({"code": "step.failed", "message": "boom"}));
}

#[test]
fn sections_split_the_scripts_output() {
    let out = "@@history\n{\"turns\":[]}\n@@send\ndelivery-1\n@@exit 0\n";
    let got = sections(out);
    assert_eq!(got["history"], "{\"turns\":[]}");
    assert_eq!(got["send"], "delivery-1");
    assert_eq!(got["exit"], "0");
}

#[test]
fn the_reply_is_the_newest_of_acp_last() {
    let last = r#"{"sessionId":"s","replies":["older","The answer is 4."]}"#.to_owned();
    assert_eq!(reply(Some(&last)).as_deref(), Some("The answer is 4."));
    assert_eq!(reply(Some(&"not json".to_owned())), None);
    let history = r#"{"turns":[{"seq":7,"status":"completed","endedAt":10}]}"#.to_owned();
    let turn = last_turn(Some(&history)).unwrap();
    assert_eq!((turn.seq, turn.ended, turn.failed()), (7, true, false));
    let running = r#"{"turns":[{"seq":9,"status":"running"}]}"#.to_owned();
    assert!(!last_turn(Some(&running)).unwrap().ended);
    let failed = r#"{"turns":[{"seq":9,"status":"failed","endedAt":3}]}"#.to_owned();
    assert!(last_turn(Some(&failed)).unwrap().failed());
}

#[test]
fn again_command_quotes_every_word() {
    // The prompt is never repeated in the command (it may be private): TEXT stands for it.
    let mut asked = request(&["--prompt", "it's done", "--cwd", "/a b", "--wait"]);
    asked.agent = "codex".into();
    assert_eq!(
        again_command(&asked, &Machine::Named("chat-1".into())),
        "cmux cloud start-chat --name chat-1 --agent codex --cwd '/a b' --prompt TEXT --wait --json"
    );
    let asked = request(&["--prompt", "x"]);
    assert_eq!(
        again_command(&asked, &Machine::Target("vm-1".into())),
        "cmux cloud start-chat --target machine:vm-1 --prompt TEXT --json"
    );
}

/// start-session is told about no login: the machine reaches models through its edge, and the app copies none.
#[test]
fn no_login_goes_to_start_session() {
    let mut fake = Fake::new(vec![
        signed_in(),
        started(),
        exec_out("@@history\n{\"turns\":[]}\n@@send\nd\n@@exit 0\n"),
    ]);
    let Outcome::Done(_) = run(&mut fake, &request(&["--prompt", "x", "--name", "dev"])) else {
        panic!()
    };
    assert_eq!(
        fake.ran[1],
        strings(&["cloud", "start-session", "--name", "dev", "--agent", "claude", "--json"])
    );
    assert!(!fake.ran.iter().flatten().any(|word| word == "--login"), "{:?}", fake.ran);
}

/// A fake app: answers each step from a queue and records what ran.
struct Fake {
    answers: VecDeque<Ran>,
    ran: Vec<Vec<String>>,
    clock: Instant,
    paused: Duration,
    /// How long a verb (`cloud VERB`) takes, for one that takes longer than the 5 s every other step takes.
    costs: Vec<(&'static str, Duration)>,
    /// How long the step at this index of `ran` takes, before `costs`.
    slow: Vec<(usize, Duration)>,
    /// The app's link stream socket (`cloud.machine_stream`); None: no app answers.
    stream: Option<Result<Value, Value>>,
    /// Per app method, its answer, before `stream`.
    app_answers: Vec<(&'static str, Result<Value, Value>)>,
    /// The link sends' answers, in order; none left: no link ([`link_wait::SendFailure::NotSent`]).
    link_sends: VecDeque<Result<Value, link_wait::SendFailure>>,
    /// The link waits' answers, in order.
    pushes: VecDeque<Result<Value, link_wait::Failure>>,
    /// The app calls and link waits asked: what and its params.
    called: Vec<(String, Value)>,
    /// [`Runner::until`].
    until: Option<Instant>,
    /// Each copy estimate asked: how many steps had run then, and the folder.
    estimated: Vec<(usize, String)>,
    /// The progress lines the run said ([`Runner::say`]).
    said: Vec<String>,
    /// The steps the run said it began ([`Runner::step_begins`]), with when.
    began: Vec<(String, u128)>,
    /// The answer to a stuck machine's look (`fresh::LOOK`), which takes no time and no scripted answer; None:
    /// the exec route refuses it.
    look: Option<Ran>,
    /// The looks asked, apart from `ran`.
    looked: Vec<Vec<String>>,
}

impl Fake {
    /// How long the next step (`args`, at `ran`'s length) takes: a few seconds, or what `slow` says for it, or
    /// `costs` for its verb.
    fn cost(&self, args: &[String]) -> Duration {
        let index = self.ran.len();
        let verb = args.get(1).map(String::as_str);
        let cost = self.slow.iter().find(|(at, _)| *at == index).map(|(_, cost)| *cost);
        let cost = cost.or_else(|| {
            self.costs.iter().find(|(name, _)| Some(*name) == verb).map(|(_, cost)| *cost)
        });
        cost.unwrap_or(Duration::from_secs(5))
    }

    fn new(answers: Vec<Ran>) -> Self {
        Self {
            answers: answers.into(),
            ran: Vec::new(),
            clock: Instant::now(),
            paused: Duration::ZERO,
            costs: Vec::new(),
            slow: Vec::new(),
            stream: None,
            app_answers: Vec::new(),
            link_sends: VecDeque::new(),
            pushes: VecDeque::new(),
            called: Vec::new(),
            until: None,
            estimated: Vec::new(),
            said: Vec::new(),
            began: Vec::new(),
            look: None,
            looked: Vec::new(),
        }
    }

    /// A stuck machine's look ([`fresh::LOOK`]): answered apart from the scripted steps.
    fn looks(&mut self, args: &[String]) -> Option<Ran> {
        let look = args.get(1).map(String::as_str) == Some("exec")
            && args.iter().any(|word| word.contains("cmux stuck-machine look"));
        if !look {
            return None;
        }
        self.looked.push(args.to_vec());
        Some(self.look.clone().unwrap_or_else(|| Ran {
            code: 1,
            stdout: String::new(),
            stderr: json!({"code": "unavailable", "message": "no exec here"}).to_string(),
        }))
    }
}

impl Runner for Fake {
    fn cmux(&mut self, args: &[String]) -> Ran {
        if let Some(look) = self.looks(args) {
            return look;
        }
        self.clock += self.cost(args);
        self.ran.push(args.to_vec());
        self.answers
            .pop_front()
            .unwrap_or_else(|| panic!("no answer for {args:?}; ran {:?}", self.ran))
    }
    /// A step that would run past `until` is killed there, as `internal::bounded::output_by` kills it: its answer
    /// is used up and never seen.
    fn cmux_by(&mut self, args: &[String], until: Instant) -> Ran {
        if let Some(look) = self.looks(args) {
            return look;
        }
        if self.clock + self.cost(args) <= until {
            return self.cmux(args);
        }
        self.ran.push(args.to_vec());
        self.answers.pop_front().expect("an answer for every step");
        self.clock = self.clock.max(until);
        Ran {
            code: internal::bounded::PAST_DEADLINE,
            stdout: String::new(),
            stderr: internal::bounded::past_deadline().to_string(),
        }
    }
    /// [`Fake::cmux_by`], whose `until` may move as `internal::bounded::output_by_unless` moves it: the step's
    /// answer is taken when it starts, and `later` runs its own steps (taking their time) at each `until`.
    fn cmux_by_unless(
        &mut self,
        args: &[String],
        mut until: Instant,
        later: &mut dyn FnMut(&mut dyn Runner) -> Option<Instant>,
    ) -> Ran {
        if let Some(look) = self.looks(args) {
            return look;
        }
        let done = self.clock + self.cost(args);
        self.ran.push(args.to_vec());
        let answer = self.answers.pop_front().expect("an answer for every step");
        loop {
            if done <= until {
                self.clock = self.clock.max(done);
                return answer;
            }
            self.clock = self.clock.max(until);
            let moved = later(self);
            match moved.filter(|moved| *moved > self.clock) {
                Some(moved) => until = moved,
                None => {
                    return Ran {
                        code: internal::bounded::PAST_DEADLINE,
                        stdout: String::new(),
                        stderr: internal::bounded::past_deadline().to_string(),
                    };
                }
            }
        }
    }
    fn say(&mut self, line: &str) {
        self.said.push(line.to_owned());
    }
    fn step_begins(&mut self, step: &str, at_ms: u128) {
        self.began.push((step.to_owned(), at_ms));
    }
    fn pause(&mut self, duration: Duration) {
        self.paused += duration;
        self.clock += duration;
    }
    fn now(&mut self) -> Instant {
        self.clock
    }
    fn fresh_name(&mut self) -> String {
        "chat-fresh".into()
    }
    fn until(&mut self) -> Option<Instant> {
        self.until
    }
    fn app(
        &mut self,
        method: &str,
        params: Value,
        _timeout: Duration,
    ) -> Option<Result<Value, Value>> {
        self.called.push((method.to_owned(), params));
        self.clock += Duration::from_millis(5);
        if let Some((_, answer)) = self.app_answers.iter().find(|(name, _)| *name == method) {
            return Some(answer.clone());
        }
        self.stream.clone()
    }
    fn observe(
        &mut self,
        socket: &str,
        surface: u64,
        after: u64,
        _wait: Duration,
    ) -> Result<Value, link_wait::Failure> {
        self.called.push((
            "observe".to_owned(),
            json!({"socket": socket, "surface": surface, "after_seq": after}),
        ));
        self.clock += Duration::from_millis(400);
        self.pushes.pop_front().unwrap_or_else(|| Err(link_wait::Failure::Link("no link".into())))
    }
    fn send_link(
        &mut self,
        socket: &str,
        surface: u64,
        settings: &[link_wait::Setting],
        prompt: Option<(&str, &str)>,
        _wait: Duration,
    ) -> Result<Value, link_wait::SendFailure> {
        let settings: Vec<Value> = settings.iter().map(|set| set.frame(surface)).collect();
        self.called.push((
            "send_link".to_owned(),
            json!({"socket": socket, "surface": surface, "text": prompt.map(|(_, text)| text),
                   "settings": settings}),
        ));
        self.clock += Duration::from_millis(100);
        self.link_sends
            .pop_front()
            .unwrap_or_else(|| Err(link_wait::SendFailure::NotSent("no link".into())))
    }
    fn estimate(&mut self, folder: &str) -> Value {
        self.estimated.push((self.ran.len(), folder.to_owned()));
        json!({"mode": "first_pass", "files": 3, "bytes": 30, "seconds": 1})
    }
}

fn ok(result: Value) -> Ran {
    Ran { code: 0, stdout: json!({"result": result}).to_string(), ..Ran::default() }
}

fn exec_out(stdout: &str) -> Ran {
    ok(json!({"exit_code": 0, "stdout": stdout, "stderr": ""}))
}

fn signed_in() -> Ran {
    ok(json!({"account": {"signed_in": true}, "machines": [{"title": "dev"}]}))
}

/// `cloud new-machine`'s answer: the new machine.
fn made() -> Ran {
    ok(
        json!({"machine_id": "vm-1", "title": "chat-fresh", "status": "running", "target": "machine:vm-1"}),
    )
}

fn started() -> Ran {
    ok(started_value())
}

fn started_value() -> Value {
    json!({"machine_id": "vm-1", "machine_name": "chat-fresh", "session_id": "sess-1",
           "host": "registry:x", "agent": "claude", "workspace_id": "ws_1",
           "tab_id": "tab-1", "target": "machine:vm-1"})
}

#[test]
fn a_new_chat_starts_on_a_new_machine_sends_waits_and_answers_the_reply() {
    let mut fake = Fake::new(vec![
        signed_in(),
        started(),
        exec_out("@@history\n{\"turns\":[]}\n@@send\ndelivery-1\n@@exit 0\n"),
        // Not started yet: the wait answered at once.
        exec_out("@@wait 0\n@@history\n{\"turns\":[]}\n@@last\n{\"replies\":[]}\n"),
        exec_out(
            "@@wait 0\n@@history\n{\"turns\":[{\"seq\":3,\"status\":\"completed\",\"endedAt\":9}]}\n\
             @@last\n{\"sessionId\":\"sess-1\",\"replies\":[\"4\"]}\n@@lastexit 0\n",
        ),
    ]);
    let asked = request(&["--prompt", "What is 2+2?", "--wait"]);
    let Outcome::Done(answer) = run(&mut fake, &asked) else { panic!("{:?}", fake.ran) };
    assert_eq!(answer["reply"], "4");
    for (key, value) in [
        ("machine_id", "vm-1"),
        ("session_id", "sess-1"),
        ("workspace_id", "ws_1"),
        ("tab_id", "tab-1"),
        ("target", "machine:vm-1"),
    ] {
        assert_eq!(answer[key], value, "{key}");
    }
    assert_eq!(answer["sent"], true);
    assert_eq!(answer["new_machine"], true, "its start-session of the fresh name made vm-1");
    assert_eq!(answer["placement"], "vm:vm-1", "the answer names where it ran");
    assert_eq!(answer["follow_up"]["send"], json!("cmux chat send sess-1 'PROMPT' --wait"));
    // A new machine with a fresh name: `start-session --name` makes it.
    assert_eq!(
        fake.ran[1],
        strings(&["cloud", "start-session", "--name", "chat-fresh", "--agent", "claude", "--json"])
    );
    let send = &fake.ran[2];
    assert_eq!(&send[..4], &strings(&["cloud", "exec", "--target", "machine:vm-1"]));
    assert!(send[5].contains("printf '%s' 'What is 2+2?' | \"$c\" acp send --no-wait sess-1 -"));
    assert!(send[5].starts_with(GUEST_PRELUDE));
    assert_eq!(fake.paused, Duration::from_secs(2));
}

fn started_with_surface() -> Ran {
    let mut ran = started();
    let mut answer: Value = serde_json::from_str(&ran.stdout).unwrap();
    answer["result"]["surface_id"] = json!("7");
    ran.stdout = answer.to_string();
    ran
}

/// A fresh chat's turn: pushed over the machine's link (the app's stream socket, then the tab's records read
/// here), not `cloud exec ... acp wait` and `acp last` (Leo, 2026-11-10: "have we figured out where the 26.5
/// seconds were yet?"; the trailing two execs took 1091 + 2590 ms). The reply and the felt times come from the
/// records.
#[test]
fn a_fresh_chats_turn_is_pushed_over_the_link() {
    let mut fake = Fake::new(vec![
        signed_in(),
        started_with_surface(),
        exec_out("@@history\n{\"turns\":[]}\n@@send\ndelivery-1\n@@exit 0\n"),
    ]);
    fake.stream = Some(Ok(json!({"socket": "/tmp/link.sock"})));
    let update = |seq: u64, at: u64, text: &str| {
        json!({"seq": seq, "at": at, "dir": "in", "kind": "notification",
        "msg": {"method": "session/update", "params": {"sessionId": "s", "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": text}}}}})
    };
    fake.pushes.push_back(Ok(json!({"records": [
        {"seq": 0, "at": 500, "dir": "in", "kind": "claude.system.init", "msg": {}},
        {"seq": 1, "at": 1_000, "dir": "mux", "kind": "user_message", "msg": {"text": "pong"}},
        {"seq": 2, "at": 1_020, "dir": "out", "kind": "session/prompt", "msg": {}},
        {"seq": 3, "at": 1_400, "dir": "in", "kind": "claude.system.init", "msg": {}},
        update(4, 2_100, "po"), update(5, 2_200, "ng"),
    ], "last_seq": 5, "ended": "timeout"})));
    fake.pushes.push_back(Ok(json!({"records": [
        {"seq": 6, "at": 3_000, "dir": "mux", "kind": "turn_end", "msg": {"stopReason": "end_turn"}},
    ], "last_seq": 6, "ended": "turn_end"})));
    let Outcome::Done(answer) = run(&mut fake, &request(&["--prompt", "pong", "--wait"])) else {
        panic!("{:?}", fake.ran)
    };
    assert_eq!(answer["reply"], "pong");
    assert_eq!(answer["wait_route"], "link");
    assert_eq!(answer["turn"]["status"], "completed");
    // `prompt_at` is the prompt's own `at`, which the Cloud probe sets against the inference gateway's call line;
    // `written_at` and `init_at` split the wait before that call (a `system/init` before the prompt is none of it).
    assert_eq!(
        answer["turn_ms"],
        json!({"first_output": 1_100, "end": 2_000, "prompt_at": 1_000, "written_at": 1_020, "init_at": 1_400})
    );
    // No exec after the send; the second wait starts after the first one's newest seq. The link send found no
    // link here, so the prompt went by exec first (called[0] and [1] are its try).
    assert_eq!(fake.ran.len(), 3, "{:?}", fake.ran);
    assert_eq!(fake.called[0], ("cloud.machine_stream".to_owned(), json!({"machine": "vm-1"})));
    assert_eq!(fake.called[1].0, "send_link");
    assert_eq!(fake.called[2], ("cloud.machine_stream".to_owned(), json!({"machine": "vm-1"})));
    assert_eq!(fake.called[3].1, json!({"socket": "/tmp/link.sock", "surface": 7, "after_seq": 0}));
    assert_eq!(fake.called[4].1["after_seq"], 5);
}

/// The first prompt of a chat this run started goes over the machine's link in one round trip: no `cloud exec`
/// for the send, and the turn is then read from the same link from the first record.
#[test]
fn the_first_prompt_goes_over_the_link_not_cloud_exec() {
    let mut fake = Fake::new(vec![signed_in(), started_with_surface()]);
    fake.stream = Some(Ok(json!({"socket": "/tmp/link.sock"})));
    fake.link_sends.push_back(Ok(json!({"prompt_id": "p", "turn_id": "t", "queued": false})));
    let update = json!({"seq": 2, "at": 1_500, "dir": "in", "kind": "notification",
        "msg": {"method": "session/update", "params": {"sessionId": "s", "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "pong"}}}}});
    fake.pushes.push_back(Ok(json!({"records": [
        {"seq": 1, "at": 1_000, "dir": "mux", "kind": "user_message", "msg": {"text": "pong"}},
        update,
        {"seq": 3, "at": 2_000, "dir": "mux", "kind": "turn_end", "msg": {"stopReason": "end_turn"}},
    ], "last_seq": 3, "ended": "turn_end"})));
    let Outcome::Done(answer) = run(&mut fake, &request(&["--prompt", "pong", "--wait"])) else {
        panic!("{:?}", fake.ran)
    };
    assert_eq!(answer["reply"], "pong");
    assert_eq!(answer["send_route"], "link");
    assert_eq!(fake.ran.len(), 2, "no cloud exec: {:?}", fake.ran);
    let sent = fake.called.iter().find(|(name, _)| name == "send_link").unwrap();
    assert_eq!(sent.1["surface"], 7);
    assert_eq!(sent.1["text"], "pong");
}

/// Without `--wait` the link send is the whole step: sent, no exec.
#[test]
fn a_link_send_without_wait_is_done_with_no_exec() {
    let mut fake = Fake::new(vec![signed_in(), started_with_surface()]);
    fake.stream = Some(Ok(json!({"socket": "/tmp/link.sock"})));
    fake.link_sends.push_back(Ok(json!({"prompt_id": "p"})));
    let Outcome::Done(answer) = run(&mut fake, &request(&["--prompt", "pong"])) else {
        panic!("{:?}", fake.ran)
    };
    assert_eq!(answer["sent"], true);
    assert_eq!(answer["send_route"], "link");
    assert_eq!(fake.ran.len(), 2, "{:?}", fake.ran);
}

/// A link that took the prompt and never answered, and an exec read that settles nothing: it may have delivered it,
/// so no second send by exec.
#[test]
fn an_unanswered_link_send_is_not_sent_again() {
    let mut fake =
        Fake::new(vec![signed_in(), started_with_surface(), exec_out("@@history\nnot json\n")]);
    fake.stream = Some(Ok(json!({"socket": "/tmp/link.sock"})));
    fake.link_sends.push_back(Err(link_wait::SendFailure::Unsure("timeout".into())));
    let Outcome::Failed { error, .. } = run(&mut fake, &request(&["--prompt", "pong"])) else {
        panic!("{:?}", fake.ran)
    };
    assert_eq!(error["code"], "chat.send_failed");
    assert_eq!(fake.ran.len(), 3, "the read, no exec send: {:?}", fake.ran);
}

/// The link took the prompt and never answered (production 11-28 16:43Z, a link in a resume handshake), and the chat
/// this run started has a turn: the prompt went in, so the run goes on instead of failing.
#[test]
fn an_unanswered_link_send_whose_turn_is_there_was_sent() {
    let mut fake = Fake::new(vec![
        signed_in(),
        started_with_surface(),
        exec_out("@@history\n{\"turns\":[{\"seq\":1,\"status\":\"running\"}]}\n"),
    ]);
    fake.stream = Some(Ok(json!({"socket": "/tmp/link.sock"})));
    fake.link_sends.push_back(Err(link_wait::SendFailure::Unsure("Timeout".into())));
    let Outcome::Done(answer) = run(&mut fake, &request(&["--prompt", "pong"])) else {
        panic!("{:?}", fake.ran)
    };
    assert_eq!(answer["sent"], true);
    assert_eq!(answer["send_checked"], "Timeout");
    assert_eq!(fake.ran.len(), 3, "one read, no second send: {:?}", fake.ran);
    assert!(fake.ran[2].iter().any(|arg| arg.contains("--until running")), "{:?}", fake.ran[2]);
}

/// The link took the prompt and never answered, and the chat has no turn: the prompt never reached it, so it goes
/// by exec once.
#[test]
fn an_unanswered_link_send_with_no_turn_goes_by_exec() {
    let mut fake = Fake::new(vec![
        signed_in(),
        started_with_surface(),
        exec_out("@@history\n{\"turns\":[]}\n"),
        exec_out("@@history\n{\"turns\":[]}\n@@send\ndelivery-1\n@@exit 0\n"),
    ]);
    fake.stream = Some(Ok(json!({"socket": "/tmp/link.sock"})));
    fake.link_sends.push_back(Err(link_wait::SendFailure::Unsure("Timeout".into())));
    let Outcome::Done(answer) = run(&mut fake, &request(&["--prompt", "pong"])) else {
        panic!("{:?}", fake.ran)
    };
    assert_eq!(answer["sent"], true);
    assert_eq!(answer["link_unsent"], "Timeout");
    assert_eq!(fake.ran.len(), 4, "{:?}", fake.ran);
}

/// A turn that fails writes `turn_error` and no `turn_end` (acpmux `hub/turns.rs`): the pushed wait ends there with
/// the agent's error, not at `--timeout`.
#[test]
fn a_pushed_turn_that_fails_answers_its_error() {
    let mut fake = Fake::new(vec![
        signed_in(),
        started_with_surface(),
        exec_out("@@history\n{\"turns\":[]}\n@@send\ndelivery-1\n@@exit 0\n"),
    ]);
    fake.stream = Some(Ok(json!({"socket": "/tmp/link.sock"})));
    fake.pushes.push_back(Ok(json!({"records": [
        {"seq": 1, "at": 1_000, "dir": "mux", "kind": "user_message", "msg": {"text": "pong"}},
        {"seq": 2, "at": 1_500, "dir": "mux", "kind": "turn_error", "msg": {"error": "agent process closed", "errorKind": "agent_exited"}},
    ], "last_seq": 2, "ended": "turn_end"})));
    let Outcome::Failed { error, exit } = run(&mut fake, &request(&["--prompt", "pong", "--wait"]))
    else {
        panic!("{:?}", fake.ran)
    };
    assert_eq!(exit, 1);
    assert_eq!(error["code"], "chat.turn_failed");
    assert_eq!(error["message"], "agent process closed");
    assert_eq!(error["details"]["errorKind"], "agent_exited");
    assert_eq!(error["details"]["turn"]["status"], "failed");
    assert_eq!(error["details"]["wait_route"], "link");
}

/// The link closes mid-turn after some records were read: the turn is read through exec instead.
#[test]
fn a_link_that_closes_mid_turn_falls_back_to_exec() {
    let mut fake = Fake::new(vec![
        signed_in(),
        started_with_surface(),
        exec_out("@@history\n{\"turns\":[]}\n@@send\ndelivery-1\n@@exit 0\n"),
        exec_out(
            "@@wait 0\n@@history\n{\"turns\":[{\"seq\":3,\"status\":\"completed\",\"endedAt\":9}]}\n\
             @@last\n{\"sessionId\":\"sess-1\",\"replies\":[\"4\"]}\n@@lastexit 0\n",
        ),
    ]);
    fake.stream = Some(Ok(json!({"socket": "/tmp/link.sock"})));
    fake.pushes.push_back(Ok(json!({"records": [
        {"seq": 1, "at": 1_000, "dir": "mux", "kind": "user_message", "msg": {"text": "x"}},
    ], "last_seq": 1, "ended": "closed"})));
    let Outcome::Done(answer) = run(&mut fake, &request(&["--prompt", "x", "--wait"])) else {
        panic!("{:?}", fake.ran)
    };
    assert_eq!(answer["reply"], "4");
    assert_eq!(answer["wait_route"], "exec");
    assert!(answer.get("turn_ms").is_none(), "no first output was read: {answer}");
}

/// The link read the reply's first output, then closed before the turn ended (hq run 45241258907): the exec
/// route reads the end, and the answer keeps the first output the link saw, the only first-text time there is.
#[test]
fn a_link_that_closes_after_the_first_output_keeps_it_on_the_exec_route() {
    let mut fake = Fake::new(vec![
        signed_in(),
        started_with_surface(),
        exec_out("@@history\n{\"turns\":[]}\n@@send\ndelivery-1\n@@exit 0\n"),
        exec_out(
            "@@wait 0\n@@history\n{\"turns\":[{\"seq\":3,\"status\":\"completed\",\"endedAt\":9}]}\n\
             @@last\n{\"sessionId\":\"sess-1\",\"replies\":[\"4\"]}\n@@lastexit 0\n",
        ),
    ]);
    fake.stream = Some(Ok(json!({"socket": "/tmp/link.sock"})));
    let chunk = json!({"seq": 2, "at": 3_200, "dir": "in", "kind": "notification",
        "msg": {"method": "session/update", "params": {"sessionId": "s", "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "4"}}}}});
    fake.pushes.push_back(Ok(json!({"records": [
        {"seq": 1, "at": 1_000, "dir": "mux", "kind": "user_message", "msg": {"text": "x"}},
    ], "last_seq": 1, "ended": "timeout"})));
    fake.pushes.push_back(Ok(json!({"records": [chunk], "last_seq": 2, "ended": "closed"})));
    let Outcome::Done(answer) = run(&mut fake, &request(&["--prompt", "x", "--wait"])) else {
        panic!("{:?}", fake.ran)
    };
    assert_eq!(answer["reply"], "4");
    assert_eq!(answer["wait_route"], "exec");
    assert_eq!(answer["turn_ms"], json!({"first_output": 2_200}));
}

/// No app answers the link's socket (an older app) or the link cannot be observed: the turn is read through the
/// Cloud API's exec as before, and the answer says which route it took.
#[test]
fn without_the_link_the_turn_is_read_through_exec() {
    for stream in [None, Some(Ok(json!({"socket": "/tmp/link.sock"})))] {
        let mut fake = Fake::new(vec![
            signed_in(),
            started_with_surface(),
            exec_out("@@history\n{\"turns\":[]}\n@@send\ndelivery-1\n@@exit 0\n"),
            exec_out(
                "@@wait 0\n@@history\n{\"turns\":[{\"seq\":3,\"status\":\"completed\",\"endedAt\":9}]}\n\
                 @@last\n{\"sessionId\":\"sess-1\",\"replies\":[\"4\"]}\n@@lastexit 0\n",
            ),
        ]);
        fake.stream = stream;
        let Outcome::Done(answer) = run(&mut fake, &request(&["--prompt", "x", "--wait"])) else {
            panic!("{:?}", fake.ran)
        };
        assert_eq!(answer["reply"], "4");
        assert_eq!(answer["wait_route"], "exec");
    }
}

#[test]
fn the_answer_times_each_step_it_ran() {
    let mut fake = Fake::new(vec![
        signed_in(),
        started(),
        exec_out("@@history\n{\"turns\":[]}\n@@send\ndelivery-1\n@@exit 0\n"),
    ]);
    let Outcome::Done(answer) = run(&mut fake, &request(&["--prompt", "x", "--name", "dev"]))
    else {
        panic!()
    };
    // Each fake step takes 5 s.
    let stages = &answer["stages_ms"];
    assert_eq!(stages["total"], 15_000);
    assert_eq!(stages["more_steps"], 0);
    let steps: Vec<(&str, u64, u64)> = stages["steps"]
        .as_array()
        .unwrap()
        .iter()
        .map(|s| {
            (s["step"].as_str().unwrap(), s["at"].as_u64().unwrap(), s["ms"].as_u64().unwrap())
        })
        .collect();
    assert_eq!(
        steps,
        [
            ("cloud list-machines", 0, 5_000),
            ("cloud start-session", 5_000, 5_000),
            ("cloud exec", 10_000, 5_000)
        ]
    );
}

/// Leo, 2026-11-10: "have we figured out where the 26.5 seconds were yet?". The app's own split of
/// `cloud start-session` (its steps and the machine's start phases) rides under that step as `detail`; an
/// app that reports none leaves the step as it was.
#[test]
fn the_start_sessions_own_split_rides_under_its_step() {
    let split = json!({"steps": [{"step": "machine", "ms": 7100}, {"step": "connect.link", "ms": 2800}],
                       "machine": {"session_new": 1800}, "total": 22_826});
    let mut with_split = started();
    let mut answer: Value = serde_json::from_str(&with_split.stdout).unwrap();
    answer["result"]["stages_detail_ms"] = split.clone();
    with_split.stdout = answer.to_string();
    let mut fake = Fake::new(vec![
        signed_in(),
        with_split,
        exec_out("@@history\n{\"turns\":[]}\n@@send\ndelivery-1\n@@exit 0\n"),
    ]);
    let Outcome::Done(answer) = run(&mut fake, &request(&["--prompt", "x", "--name", "dev"]))
    else {
        panic!()
    };
    let steps = answer["stages_ms"]["steps"].as_array().unwrap();
    assert_eq!(steps[1]["step"], "cloud start-session");
    assert_eq!(steps[1]["detail"], split);
    assert!(steps[0].get("detail").is_none() && steps[2].get("detail").is_none(), "{steps:?}");
}

/// `cloud start-session`'s own split (the app's `stages_ms`) goes under that step's `parts`, so its 20-odd seconds
/// name the machine, the connect, the login, the tab and the start (cmuxterm-hq#8658: "no breakdown of it yet").
#[test]
fn the_start_sessions_own_stages_are_its_parts() {
    let parts = json!([{"step": "machine", "ms": 8_100}, {"step": "connect", "ms": 9_400},
                       {"step": "login", "ms": 2_100}, {"step": "tab", "ms": 700}, {"step": "start", "ms": 2_500}]);
    let mut session = started_value();
    session["stages_ms"] = parts.clone();
    let mut fake = Fake::new(vec![
        signed_in(),
        ok(session),
        exec_out("@@history\n{\"turns\":[]}\n@@send\ndelivery-1\n@@exit 0\n"),
    ]);
    let Outcome::Done(answer) = run(&mut fake, &request(&["--prompt", "x", "--name", "dev"]))
    else {
        panic!()
    };
    let steps = answer["stages_ms"]["steps"].as_array().unwrap();
    assert_eq!(steps[1]["step"], "cloud start-session");
    assert_eq!(steps[1]["parts"], parts);
    assert!(steps[0].get("parts").is_none() && steps[2].get("parts").is_none(), "{steps:?}");
}

/// Leo, 2026-11-19: "do we have tools for measuring cloud startup at various stages?". The answer's `stages` are
/// cloud-journey.ts's marks, each the milliseconds from the command's start: start-session's own parts in order
/// (a dotted sub-step is inside the step after it), then the send this run marked itself.
#[test]
fn the_answer_names_the_journeys_start_marks() {
    let parts = json!([{"step": "machine", "ms": 2_000}, {"step": "connect", "ms": 1_500},
                       {"step": "login.machine", "ms": 200}, {"step": "login", "ms": 500},
                       {"step": "tab", "ms": 300}, {"step": "start", "ms": 600}]);
    let mut session = started_value();
    session["stages_ms"] = parts;
    let mut fake = Fake::new(vec![
        signed_in(),
        ok(session),
        exec_out("@@history\n{\"turns\":[]}\n@@send\ndelivery-1\n@@exit 0\n"),
    ]);
    let Outcome::Done(answer) = run(&mut fake, &request(&["--prompt", "x", "--name", "dev"]))
    else {
        panic!()
    };
    // The list 0-5 s, the start from 5 s, the send's exec 10-15 s; no --wait, so no turn was read.
    assert_eq!(
        answer["stages"],
        json!({"created": 7_000, "connect": 8_500, "session_start": 9_300, "session_ready": 9_900,
               "send": 10_000, "sent": 15_000, "total": 15_000})
    );
    // One trace id for the start, and its spans from the same marks (no `running`: `vm_running` ends at the create).
    let id = answer["trace_id"].as_str().unwrap();
    assert_eq!(id.len(), 32);
    assert_eq!(answer["trace"]["trace_id"], id);
    assert_eq!(
        answer["trace"]["phases_ms"],
        json!({"select": 0, "vm_running": 7_000, "session_start": 2_300, "session_ready": 600, "sent": 5_100})
    );
}

#[test]
fn a_failure_carries_the_steps_it_ran() {
    let mut fake = Fake::new(vec![ok(json!({"account": {"signed_in": false}, "machines": []}))]);
    let Outcome::Failed { error, .. } = run(&mut fake, &request(&["--prompt", "x"])) else {
        panic!()
    };
    assert_eq!(error["details"]["stages_ms"]["steps"][0]["step"], "cloud list-machines");
    assert_eq!(error["details"]["trace_id"].as_str().map(str::len), Some(32));
}

/// A run that made its machine and then failed still names it, so its caller can delete what it
/// made (the start matrix, `cmux chat --on vm:new`); a failure on a machine it did not make does not.
#[test]
fn a_failure_after_making_the_machine_names_it() {
    let refused = || Ran {
        code: 1,
        stderr: json!({"code": "unavailable", "message": "Machine didn't connect"}).to_string(),
        ..Ran::default()
    };
    // A new machine: `start-session --name` of the fresh name makes it, then the send fails.
    let mut fake = Fake::new(vec![signed_in(), started(), refused()]);
    let Outcome::Failed { error, .. } = run(&mut fake, &request(&["--prompt", "x", "--wait"]))
    else {
        panic!("{:?}", fake.ran)
    };
    assert_eq!(fake.ran[1][..4], strings(&["cloud", "start-session", "--name", "chat-fresh"]));
    assert_eq!(error["details"]["machine_id"], "vm-1");
    assert_eq!(error["details"]["new_machine"], true);

    let mut fake = Fake::new(vec![signed_in(), refused()]);
    let Outcome::Failed { error, .. } =
        run(&mut fake, &request(&["--prompt", "x", "--target", "machine:vm-9"]))
    else {
        panic!("{:?}", fake.ran)
    };
    assert!(error["details"].get("new_machine").is_none(), "{error}");
}

#[test]
fn without_wait_it_answers_once_the_prompt_is_sent() {
    let mut fake = Fake::new(vec![
        signed_in(),
        started(),
        exec_out("@@history\n{\"turns\":[]}\n@@send\ndelivery-1\n@@exit 0\n"),
    ]);
    let Outcome::Done(answer) = run(&mut fake, &request(&["--prompt", "x", "--name", "dev"]))
    else {
        panic!()
    };
    assert_eq!(answer["delivery"], "delivery-1");
    assert!(answer.get("reply").is_none());
    assert!(answer.get("new_machine").is_none(), "a named machine may be one that was there");
    assert_eq!(fake.ran[1][3], "dev");
    assert_eq!(fake.ran.len(), 3);
}

/// No prompt: start-session alone, with or without --wait (there is no turn to wait on). No new-machine
/// first, no exec: the answer is the chat's ids, how long it took to be ready, and how to send
/// the first message.
#[test]
fn without_a_prompt_it_starts_the_chat_and_sends_nothing() {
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
fn an_environment_makes_the_chats_machine_in_it_first() {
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
fn an_environment_for_a_machine_that_exists_or_is_still_being_made_says_so() {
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
fn unloaded_lists(listed: Value) -> Vec<Ran> {
    (0..LIST_LOAD_WAIT.as_secs()).map(|_| ok(listed.clone())).collect()
}

/// Whether every step the run took was a read of the machine list: nothing was started or made.
fn only_lists(fake: &Fake) -> bool {
    fake.ran.iter().all(|step| step.get(1).map(String::as_str) == Some("list-machines"))
}

/// An app just launched answers its machine list `loaded: false` until its first read lands (the
/// production chat probe on 2026-11-14 got `cloud.list_unread` right after sign-in). start-chat reads it
/// again, [`LIST_LOAD_POLL`] apart, and starts once it is loaded; a list still unread after
/// [`LIST_LOAD_WAIT`] (or `--timeout`) is `cloud.list_unread` with nothing started; a signed-out list is
/// not waited for.
#[test]
fn a_machine_list_the_app_loads_late_is_waited_for_within_its_bound() {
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
fn an_environment_never_makes_a_second_machine_of_its_name() {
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
fn a_signed_out_app_says_how_to_sign_in() {
    let mut fake = Fake::new(vec![ok(json!({"account": {"signed_in": false}, "machines": []}))]);
    let Outcome::Failed { error, exit } = run(&mut fake, &request(&["--prompt", "x"])) else {
        panic!()
    };
    assert_eq!((error["code"].as_str(), exit), (Some("cloud.signed_out"), 1));
    assert!(error["message"].as_str().unwrap().contains("cmux login"));
}

#[test]
fn a_pending_machine_names_the_command_that_waits_on() {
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
fn a_pending_start_on_a_running_machine_names_the_link_wait() {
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
fn a_pending_start_on_a_machine_not_listed_yet_says_so() {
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
fn a_pending_start_whose_machine_failed_is_final() {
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
fn a_pending_start_whose_list_fails_still_answers_pending() {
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
fn a_pending_start_whose_listed_machine_failed_is_final() {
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
fn a_permission_question_and_a_timeout_say_what_to_do() {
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
fn a_send_the_machine_refused_keeps_the_chat_ids() {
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
fn shell_quote_leaves_plain_words_and_quotes_the_rest() {
    assert_eq!(shell_quote("sess-1"), "sess-1");
    assert_eq!(shell_quote("a b"), "'a b'");
    assert_eq!(shell_quote(""), "''");
    assert_eq!(shell_quote("$(x)"), "'$(x)'");
}

/// A turn read through exec that failed before it said anything (the agent's usage limit) answers
/// its own error, never the turn before's reply that `acp last` still prints (Leo's Cloud chat
/// walkthrough, 2026-11-11: `chat send` answered "the turn ended failed" with reply "PONG-2350").
#[test]
fn a_failed_turn_read_through_exec_answers_its_error_not_the_last_reply() {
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
    // The turn's own error, read as what happened to the account (account_limit.rs, cmux#55066),
    // never the turn before's reply; its words stay in details.
    let message = error["message"].as_str().unwrap();
    assert!(message.starts_with("Claude's account hit its weekly usage limit"), "{message}");
    assert!(!message.contains("PONG-2350"), "{message}");
    assert_eq!(error["details"]["agent_error"], "You've hit your weekly limit");
    assert_eq!(error["details"]["turn"]["status"], "failed");
    assert!(error["details"].get("reply").is_none(), "{error}");
}

#[test]
fn a_reply_that_cannot_be_read_is_an_error_not_an_empty_reply() {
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
fn a_failed_turn_without_a_reply_is_a_turn_failure_with_its_reason() {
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
fn a_turn_failed_on_a_used_up_usage_limit_says_what_happened_and_the_way_on() {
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
fn a_pushed_turn_failed_on_an_account_limit_says_what_happened_and_the_way_on() {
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
        (
            "You've hit your weekly, limit: resets 7am",
            "usage.limit",
            "Codex's account hit its weekly usage limit; it resets 7am.",
        ),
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
            assert_eq!(message, starts);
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
fn a_pushed_turn_that_ends_cancelled_without_a_reply_is_a_turn_failure() {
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

/// The SR2 gateway's capacity error (production probe cloud-chat-replies-production, 2026-11-25 19:40Z), which
/// the guest's acpmux waits out and continues in the same chat (`hub/auto_resume.rs`).
const CAPACITY: &str = "API Error: 503 no non-exhausted claude accounts available; next account frees up in \
                        18m (retry after 1055s)";

fn capacity_failed_history(seq: u64) -> String {
    format!(
        "@@wait 0\n@@history\n{{\"turns\":[{{\"seq\":{seq},\"endedAt\":9,\"status\":\"failed\",\
         \"error\":\"{CAPACITY}\"}}]}}\n@@last\nno reply\n@@lastexit 1\n"
    )
}

/// Leo: "Fix the cause". A turn that failed on capacity is not the chat's end: the wait goes on for the
/// continuation acpmux runs by itself, its reply is the answer, and the answer says a capacity wait happened.
#[test]
fn a_capacity_failure_waits_for_the_resumed_turn() {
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
fn a_capacity_failure_with_no_resume_before_the_deadline_is_a_wait_timeout() {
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
fn a_non_capacity_failure_is_failed_at_once() {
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

fn pushed_capacity_failure(fake: &mut Fake) {
    fake.stream = Some(Ok(json!({"socket": "/tmp/link.sock"})));
    fake.pushes.push_back(Ok(json!({"records": [
        {"seq": 1, "at": 1_000, "dir": "mux", "kind": "user_message", "msg": {"text": "x"}},
        {"seq": 2, "at": 1_500, "dir": "mux", "kind": "turn_error", "msg": {"error": CAPACITY}},
        {"seq": 3, "at": 1_600, "dir": "mux", "kind": "turn_end", "msg": {"stopReason": "error"}},
    ], "last_seq": 3, "ended": "turn_end"})));
}

/// The link route: the capacity failure's continuation (`<id>~resume-1`) ends well, and its reply is the answer.
#[test]
fn a_pushed_capacity_failure_waits_for_the_resumed_turn() {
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
fn a_pushed_capacity_failure_with_no_resume_is_a_wait_timeout() {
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
fn a_pushed_typed_failure_is_failed_at_once() {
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
fn each_wait_is_bounded_by_the_time_left() {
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
fn output_flags_are_lifted_but_a_flag_value_stays() {
    let mut output = OutputMode::Human;
    let words = lift_output(&strings(&["--prompt", "--json", "--wait", "--json"]), &mut output);
    assert_eq!(words, strings(&["--prompt", "--json", "--wait"]));
    assert_eq!(output, OutputMode::Json);
    assert_eq!(request(&["--prompt", "--json", "--wait"]).prompt.as_deref(), Some("--json"));
}

#[test]
fn a_session_that_stops_answering_fails_at_once() {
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
fn unanswered() -> Ran {
    Ran {
        code: 1,
        stdout: String::new(),
        stderr: json!({"code": "daemon_error", "data": {"action": "cloudExec"},
                       "message": "exec on Cloud machine: cmux Cloud didn't answer in time. Try again; if it \
                                   keeps happening, run `cmux cloud diagnostics`."})
        .to_string(),
    }
}

const SENT: &str = "@@history\n{\"turns\":[]}\n@@send\nqueued for delivery d-1\n@@exit 0\n";
const REPLIED: &str = "@@wait 0\n@@history\n{\"turns\":[{\"seq\":3,\"status\":\"completed\",\"endedAt\":9}]}\n\
                       @@last\n{\"sessionId\":\"sess-1\",\"replies\":[\"4\"]}\n@@lastexit 0\n";

/// `cloud chat status` on a failed turn answers why (the turn's own error and recovery), not only `state: failed`.
#[test]
fn status_of_a_failed_turn_says_why() {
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
fn an_unanswered_read_of_the_turn_is_asked_again() {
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
fn unanswered_reads_are_asked_again_until_the_deadline() {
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
fn a_machine_that_answers_after_30_s_of_unanswered_reads_gets_its_reply_read() {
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
fn unanswered_pauses_back_off_to_a_cap() {
    let pauses: Vec<u64> = (1..=6).map(|n| unanswered_pause(n).as_secs()).collect();
    assert_eq!(pauses, [2, 4, 8, 15, 15, 15]);
}

/// A read refused because the machine is gone or is not the caller's, or for its length, fails at once: another
/// read would be refused the same way. The app reports these as `daemon_error` with the server's text, so both
/// envelopes are refused without a second read. (A stopped or paused machine is resumed instead: see
/// `a_read_or_send_on_a_paused_machine_resumes_it`.)
#[test]
fn a_read_refused_for_the_machine_fails_at_once() {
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
fn a_read_or_send_on_a_paused_machine_resumes_it() {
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
fn a_resumed_machine_that_never_runs_is_given_up_within_the_bound() {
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
fn an_unanswered_read_past_the_deadline_fails() {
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
struct Guest {
    home: tempfile::TempDir,
    command_cap: Option<usize>,
    answers: VecDeque<Ran>,
    execs: Vec<String>,
}

impl Guest {
    fn new(command_cap: Option<usize>) -> Self {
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

    fn received(&self) -> Option<Vec<u8>> {
        std::fs::read(self.home.path().join("received")).ok()
    }

    fn prompts_left(&self) -> usize {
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
fn big_prompt(bytes: usize) -> String {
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

#[test]
fn a_prompt_of_several_mib_reaches_the_chat_whole() {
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
fn a_route_that_takes_64_kib_commands_gets_small_pieces_and_the_whole_prompt() {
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
fn a_short_prompt_still_goes_inside_the_send() {
    let mut machine = Guest::new(Some(64 * 1024));
    let asked = request(&["--prompt", "What is 2+2? It's $5 `now`", "--name", "dev"]);
    let Outcome::Done(_) = run(&mut machine, &asked) else { panic!("not sent") };
    assert_eq!(machine.execs.len(), 1);
    assert_eq!(machine.received().as_deref(), Some(&b"What is 2+2? It's $5 `now`"[..]));
}

#[test]
fn a_prompt_the_machine_did_not_take_whole_fails_with_the_chat_ids() {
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
fn a_send_refused_after_the_upload_removes_the_prompt_file() {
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
fn a_send_with_no_answer_keeps_the_prompt_file_for_a_send_still_reading_it() {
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
fn creating() -> Ran {
    ok(json!({"pending": true, "status": "creating", "creation_id": "c-1"}))
}

/// `cloud list-machines` while create `c-1` is still on its way.
fn still_creating(status: &str) -> Ran {
    ok(json!({"account": {"signed_in": true}, "machines": [{"machine_id": "vm-0", "title": "dev"}],
              "creating": [{"creation_id": "c-1", "name": null, "status": status, "reason": "no capacity"}]}))
}

/// `--wait` covers a slow create in `--environment`: it reads the app's list until the create's machine is there,
/// then starts the chat on it.
#[test]
fn wait_covers_a_create_slower_than_the_apps_answer() {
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
fn every_step_fits_in_one_timeout_from_the_start() {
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
fn each_wait_on_a_new_machine_is_bounded_by_the_time_left() {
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
fn a_late_answer_of_any_step_is_its_phases_timeout() {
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
fn a_pending_new_machine_with_an_id_is_asked_again_by_that_id() {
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
fn a_pending_create_with_no_id_is_asked_again_by_its_name_and_never_made_twice() {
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
fn a_cleanup_never_holds_the_command_past_its_deadline() {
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
fn a_harness_sign_in_failure_is_not_the_cmux_account_signed_out() {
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
fn listed_machines(rows: Value) -> Ran {
    ok(json!({"account": {"signed_in": true}, "machines": rows}))
}

#[test]
fn a_start_the_plans_running_cap_refuses_names_the_machines_and_how_to_make_room() {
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
fn a_new_machine_the_vm_apis_cap_failed_names_the_machines_and_how_to_delete_one() {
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
fn a_start_the_spending_cap_refuses_says_so_and_names_only_running_machines() {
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
fn a_start_refused_for_a_used_up_claude_limit_answers_its_code_and_when_it_resets() {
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
fn only_a_cap_refusal_reads_as_a_cap() {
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
fn held_refusal(free_up: Value) -> Ran {
    Ran {
        code: 1,
        stderr: json!({"code": "cmux.cloud.quota_exceeded",
                       "message": "VM API: this team has its limit of 3 machines (paused ones count)",
                       "details": {"resource": "machines", "free_up": free_up}})
        .to_string(),
        ..Ran::default()
    }
}

fn three_machines() -> Ran {
    listed_machines(json!([
        {"machine_id": "vm-a", "title": "api", "status": "running"},
        {"machine_id": "vm-b", "title": "web", "status": "paused", "last_active_at": 20},
        {"machine_id": "vm-c", "title": "old", "status": "paused", "last_active_at": 10},
    ]))
}

/// The Cloud app's own records (`cloud.machine.list`): keep and last use on each; the kept one is
/// used longest ago and is never the pick.
fn records() -> Ran {
    ok(json!({"machines": [
        {"id": "vm-a", "name": "api", "status": "running", "keep": false, "last_active_at": 30},
        {"id": "vm-b", "name": "web", "status": "paused", "keep": false, "last_active_at": 20},
        {"id": "vm-c", "name": "old", "status": "paused", "keep": false, "last_active_at": 10},
        {"id": "vm-k", "name": "pinned", "status": "paused", "keep": true, "last_active_at": 1},
    ]}))
}

#[test]
fn a_cap_refusal_offers_make_room_with_the_machine_the_platform_names() {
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
fn make_room_deletes_the_offered_machine_and_starts_again_once() {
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
fn make_room_whose_offered_machine_is_already_gone_starts_again() {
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
fn make_room_with_nothing_named_archives_the_oldest_paused_machine_and_says_to_ask_again() {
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
fn make_room_that_is_refused_says_so_and_starts_nothing() {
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
fn make_room_deletes_only_a_machine_the_platform_names_by_id() {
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
fn a_start_with_no_machine_named_says_the_machine_is_new_only_when_it_has_the_fresh_name() {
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
fn a_fresh_name_that_is_taken_or_unread_never_reaches_a_start_or_a_create() {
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
fn a_start_refused_before_its_fresh_machine_retries_with_no_machine_named() {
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
fn a_fresh_name_has_sixteen_random_hex_characters() {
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
fn a_prompt_to_a_running_chat_on_a_vm_sends_and_waits_without_a_start() {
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
fn a_send_to_a_running_chat_past_its_deadline_sends_nothing_and_says_how_to_send_again() {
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

/// The drill's prompt send past its deadline sends nothing: it never runs a step.
#[test]
fn a_drill_send_past_its_deadline_runs_nothing() {
    let asked = request(&["--prompt", "count", "--wait"]);
    // An app socket nobody serves: a send that ran a step would say so in its error, not the deadline.
    let global = GlobalArgs {
        app_socket: Some(std::path::PathBuf::from("/nonexistent/cmux-drill-test.sock")),
        ..GlobalArgs::default()
    };
    let past = Instant::now() - Duration::from_millis(1);
    let send = fault::prompt_send(
        SelfRunner::new(&global),
        &asked,
        "count".into(),
        ("vm-1".into(), "sess-1".into()),
        past,
    );
    assert_eq!(send(), Err("--timeout ran out before the prompt was sent".to_owned()));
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

/// The drill's real runner ends a start-session that stalls at the drill's deadline: the step's child (and the
/// child it started, its process group) is killed there, the drill answers then, and nothing after it runs, so no
/// prompt is sent. Without the bound the step waited for its child to finish, past any `--timeout`.
#[cfg(target_os = "linux")]
#[test]
fn a_drill_s_start_session_that_stalls_is_killed_at_the_deadline_and_nothing_is_sent() {
    use crate::carrier::fault::{FaultPlan, FaultSpec, Route};
    let dir = tempfile::tempdir().unwrap();
    let cmux = stalling_cmux(dir.path(), "start-session");
    let asked = request(&["--prompt", "count", "--wait", "--timeout", "2"]);
    let caps = json!({"routes": ["relay", "ssh"], "faults": ["kill-route"]});
    let spec = FaultSpec { kill: Route::Relay, after_events: 3 };
    let plan = FaultPlan::new(spec, vec![Route::Relay, Route::Ssh], &caps).unwrap();
    let global = GlobalArgs::default();
    let began = Instant::now();
    let until = began + Duration::from_secs(2);
    let mut runner = SelfRunner::new(&global).running(cmux).until(until);
    let answered = fault::drill_source(&mut runner, &global, &asked, false, (&plan, &caps, until));
    let took = began.elapsed();
    assert!(answered.is_err(), "a killed start went on");
    assert!(took < Duration::from_secs(6), "answered {took:?} after a 2 s deadline");
    assert!(gone(&dir.path().join("child.pid")), "the stalled step's child outlived the deadline");
    assert!(!dir.path().join("sent").exists(), "the stalled step finished");
    let steps = std::fs::read_to_string(dir.path().join("steps")).unwrap();
    let after: Vec<&str> =
        steps.lines().skip_while(|step| !step.contains("cloud start-session")).skip(1).collect();
    assert!(after.is_empty(), "steps ran after the deadline: {after:?}");
}

/// The drill's prompt send whose `cloud exec` stalls is killed at the drill's deadline and never sends: the step's
/// child goes with its process group, and the send answers the deadline then, not when the exec would have ended.
#[cfg(target_os = "linux")]
#[test]
fn a_drill_send_whose_exec_stalls_is_killed_and_never_sends() {
    let dir = tempfile::tempdir().unwrap();
    let cmux = stalling_cmux(dir.path(), "exec");
    let asked = request(&["--prompt", "count", "--wait"]);
    let began = Instant::now();
    let send = fault::prompt_send(
        SelfRunner::new(&GlobalArgs::default()).running(cmux),
        &asked,
        "count".into(),
        ("vm-1".into(), "sess-1".into()),
        // Room for one exec after the remote limit's grace and dispatch margin (`remote_script`).
        began + Duration::from_millis(4_500),
    );
    let sent = std::thread::spawn(send).join().unwrap();
    let took = began.elapsed();
    assert!(sent.is_err(), "a killed send answered sent");
    assert!(took < Duration::from_secs(8), "answered {took:?} after a 4.5 s deadline");
    assert!(gone(&dir.path().join("child.pid")), "the stalled exec's child outlived the deadline");
    assert!(!dir.path().join("sent").exists(), "the stalled exec finished");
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
    assert!(super::super::cloud_help::START_CHAT_USAGE.contains("[--no-focus]"));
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
    let stage = super::start_stage(&mut fake, &json!({"machine_id": "vm-7"}));
    assert_eq!(stage.reason.as_deref(), Some(retrying));
    assert!(!stage.is_final(), "a retrying create is still pending");
    assert_eq!(stage.describe(), format!("the machine is provisioning: {retrying}"));
    // A failed machine's own error stands first.
    let mut fake = Fake::new(vec![ok(json!({"account": {"signed_in": true}, "creating": [],
        "machines": [{"machine_id": "vm-7", "title": "chat-1", "status": "failed",
                      "error": {"code": "c", "message": "the VM API's machine cap"},
                      "pending_error": {"code": "cloud.provider.unavailable", "message": retrying}}]}))]);
    let stage = super::start_stage(&mut fake, &json!({"machine_id": "vm-7"}));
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
