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
    for provider in ["gcp", "freestyle"] {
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
    let asked = request(&["--provider", "gcp", "--name", "dev"]);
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
        let (mut global, command) = crate::host::parse_globals(&strings(&args)).ok().unwrap();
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

#[path = "part2_tests.rs"]
mod part2_tests;
#[path = "part3_tests.rs"]
mod part3_tests;
#[path = "part4_tests.rs"]
mod part4_tests;
