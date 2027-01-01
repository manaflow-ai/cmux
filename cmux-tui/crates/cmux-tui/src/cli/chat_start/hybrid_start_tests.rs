use std::collections::VecDeque;

use cmux_cloud_start_core::hybrid::{
    self, AutoStore, Cloud, Event, HOLDER_MOVE_VERSION, Home, MoveRoute, Off, Refusal,
};
use serde_json::{Value, json};

use super::super::super::GlobalArgs;
use super::super::super::cloud_start_chat::Machine;
use super::super::{Parsed, cloud_words, here_words, parse};
use super::hybrid_plan::cached_plan;
use super::{
    Drive, TURN_END_FLAG, account, boot_tags, drive, drive_args, drive_words, end_stage, here_of,
    local_harness, move_outcome, move_words, pause_words, plan_of, read_plan_answer, takes,
    tool_event, turn_end_of,
};

fn words(list: &[&str]) -> Vec<String> {
    list.iter().map(|word| (*word).to_owned()).collect()
}

fn start(list: &[&str]) -> super::Start {
    match parse(&words(list), None).unwrap() {
        Parsed::Run(start) => start,
        Parsed::Help => panic!("help"),
    }
}

#[test]
fn a_plain_cloud_start_is_the_hybrid_ones_and_every_cloud_only_option_is_not() {
    let plain = start(&["--on", "vm:new", "--prompt", "hi"]);
    assert_eq!(takes(&plain, &Machine::New, false).as_deref(), Some("new"));
    assert_eq!(takes(&plain, &Machine::Target("m1".into()), false).as_deref(), Some("m1"));
    assert_eq!(takes(&plain, &Machine::Named("dev".into()), false), None);
    for extra in [
        &["--cwd", "/w"][..],
        &["--from-folder", "."],
        &["--no-folder"],
        &["--environment", "env_1"],
        &["--wait"],
        &["--timings"],
        &["--attach", "f.txt"],
        &["--allow-large"],
        &["--account", "team:t1"],
        &["--make-room"],
        &["--no-focus"],
    ] {
        let mut list = vec!["--on", "vm:new"];
        list.extend_from_slice(extra);
        list.extend(["--prompt", "hi"]);
        assert_eq!(takes(&start(&list), &Machine::New, false), None, "{extra:?}");
    }
    assert_eq!(takes(&start(&["--on", "vm:new"]), &Machine::New, false), None);
}

#[test]
fn a_named_cloud_start_is_hybrid_and_its_chat_here_carries_the_name() {
    let named = start(&["--on", "vm:new", "--name", "triage", "--prompt", "hi"]);
    assert_eq!(takes(&named, &Machine::New, false).as_deref(), Some("new"));
    // Off, the Cloud start names the Cloud chat with it (#67401).
    let cloud = cloud_words(&named, &Machine::New).unwrap();
    assert!(cloud.windows(2).any(|pair| pair == ["--chat-name", "triage"]), "{cloud:?}");
    // On, the chat here is started with it.
    let here = here_words(&[], &here_of(&named, "/fresh")).unwrap();
    let at = here.iter().position(|word| word == "--name").expect("--name");
    assert_eq!(here[at + 1], "triage");
}

#[test]
fn off_the_cloud_start_has_todays_words_and_on_the_chat_here_has_the_starts_settings() {
    let plain = start(&["--on", "cloud", "--harness", "codex", "--model", "m", "--prompt", "hi"]);
    // Off: the Cloud start's words are what they were.
    assert_eq!(
        cloud_words(&plain, &Machine::New).unwrap()[..2],
        ["--prompt".to_owned(), "hi".to_owned()]
    );
    // On: `agents chat new` here, in the start's fresh folder, with the same settings.
    let here = here_words(&words(&["--json"]), &here_of(&plain, "/state/hybrid-start/f")).unwrap();
    assert_eq!(
        here,
        words(&[
            "--json",
            "agents",
            "chat",
            "new",
            "--harness",
            "codex",
            "--model",
            "m",
            "--cwd",
            "/state/hybrid-start/f",
            "--",
            "hi",
        ])
    );
}

#[test]
fn the_driver_is_spawned_with_its_session_and_machine_and_moves_without_interrupt() {
    let global = GlobalArgs { socket: Some("/s".into()), ..GlobalArgs::default() };
    assert_eq!(
        drive_words(&global, "chat-1", "new", 12, false),
        words(&["--socket", "/s", "cloud", "hybrid-drive", "chat-1", "new", "--gate-ms", "12"])
    );
    let moved = move_words("chat-1", "m1");
    assert_eq!(moved, words(&["move", "chat-1", "--to", "vm:m1", "--json"]));
    assert!(!moved.iter().any(|word| word == "--interrupt"));
    assert_eq!(
        pause_words("m1"),
        words(&["cloud", "pause-machine", "--target", "machine:m1", "--json"])
    );
}

/// The staging first run: the global parser took `--session` and `--machine` as the daemon's, the
/// driver saw neither and ended on its usage line, and no machine was ever started.
#[test]
fn the_spawned_driver_reads_back_its_own_words_past_the_global_parser() {
    let global = GlobalArgs {
        socket: Some("/s".into()),
        app_socket: Some("/a".into()),
        ..GlobalArgs::default()
    };
    for target in ["new", "vm_091afb1dad8bb63bc43a"] {
        let spawned =
            drive_words(&global, "01a20aaf-df27-72bc-93c9-2263cfd30106", target, 12, false);
        let Ok((read, command)) = super::super::super::parse_globals(&spawned) else {
            panic!("the driver's words do not parse: {spawned:?}");
        };
        assert_eq!(
            (read.socket, read.app_socket),
            (global.socket.clone(), global.app_socket.clone())
        );
        assert_eq!((read.session, read.machine), (None, None), "a daemon was named");
        assert_eq!(command[..2], ["cloud", "hybrid-drive"]);
        assert_eq!(
            drive_args(&command[2..]),
            Some(("01a20aaf-df27-72bc-93c9-2263cfd30106".into(), target.into(), "12".into()))
        );
    }
    assert_eq!(drive_args(&words(&["--session", "c", "--machine", "new"])), None);
    assert_eq!(drive_args(&words(&["c"])), None);
}

/// `--attach` on a hybrid start: off by default (the Cloud start refuses the files, as before);
/// on, the start is the hybrid one, its chat here carries the files, and its driver moves it only
/// at the first turn's end.
#[test]
fn an_attached_cloud_start_is_hybrid_only_when_its_flag_is_on_and_moves_at_the_turn_end() {
    let attached = start(&["--on", "vm:new", "--attach", "f.txt", "--prompt", "hi"]);
    assert_eq!(takes(&attached, &Machine::New, false), None);
    assert_eq!(takes(&attached, &Machine::New, true).as_deref(), Some("new"));
    assert_eq!(takes(&attached, &Machine::Named("dev".into()), true), None);
    // The flag lets only --attach in: every other Cloud-only option still keeps the Cloud start.
    let waited = start(&["--on", "vm:new", "--attach", "f.txt", "--wait", "--prompt", "hi"]);
    assert_eq!(takes(&waited, &Machine::New, true), None);
    // The chat here is started with the files.
    let here = here_words(&[], &here_of(&attached, "/fresh")).unwrap();
    assert!(here.iter().any(|word| word == "--attach=f.txt"), "{here:?}");
    // Its driver is a turn-end one, and reads that back past the global parser.
    let global = GlobalArgs { socket: Some("/s".into()), ..GlobalArgs::default() };
    let spawned = drive_words(&global, "chat-1", "new", 12, true);
    assert_eq!(spawned.last().map(String::as_str), Some(TURN_END_FLAG));
    let (_, command) = super::super::super::parse_globals(&spawned).unwrap();
    assert!(turn_end_of(&command[2..]));
    assert_eq!(drive_args(&command[2..]), Some(("chat-1".into(), "new".into(), "12".into())));
    let plain = drive_words(&global, "chat-1", "new", 12, false);
    let (_, command) = super::super::super::parse_globals(&plain).unwrap();
    assert!(!turn_end_of(&command[2..]));
    // A chat or machine named like the flag is not the flag.
    assert!(!turn_end_of(&words(&["--turn-end", "new"])));
}

#[test]
fn the_attach_flag_is_off_unless_its_env_says_on_and_a_policy_can_still_turn_it_off() {
    use crate::feature_flags::{HYBRID_ATTACH, HYBRID_ATTACH_ENV, hybrid_attach_enabled};
    let env = |value: Option<&'static str>| {
        move |name: &str| (name == HYBRID_ATTACH_ENV).then_some(value).flatten().map(str::to_owned)
    };
    let none = |_: &str| false;
    assert!(!hybrid_attach_enabled(&env(None), &none));
    assert!(!hybrid_attach_enabled(&env(Some("0")), &none));
    assert!(!hybrid_attach_enabled(&env(Some("maybe")), &none));
    for on in ["1", "true", "on", "yes", " 1 "] {
        assert!(hybrid_attach_enabled(&env(Some(on)), &none), "{on}");
    }
    assert!(!hybrid_attach_enabled(&env(Some("1")), &|feature| feature == HYBRID_ATTACH));
}

#[test]
fn the_plan_is_read_at_the_top_or_under_plan() {
    // `cloud.plan.get` over `/v1/read`: `{value: {plan_id, ...}}`.
    let read = json!({"value": {"plan_id": "team", "upgrade_plan": "max", "limits": {}}});
    assert_eq!(plan_of(&read).as_deref(), Some("team"));
    assert_eq!(plan_of(&json!({"plan_id": "next_pro"})).as_deref(), Some("next_pro"));
    assert_eq!(plan_of(&json!({"planId": "pro"})).as_deref(), Some("pro"));
    assert_eq!(plan_of(&json!({"plan": {"id": "next_max"}})).as_deref(), Some("next_max"));
    assert_eq!(plan_of(&json!({"plan": {"planId": "next_pro"}})).as_deref(), Some("next_pro"));
    assert_eq!(plan_of(&json!({"plan": "max"})).as_deref(), Some("max"));
    assert_eq!(plan_of(&json!({"status": "active"})), None);
}

#[test]
fn the_env_flag_and_plan_table_decides_as_hybrid_enabled_says() {
    let signed_in = || Ok(json!({"account": {"signed_in": true}, "machines": []}));
    let decide = |flag, listed: Result<Value, Value>, plan: Option<&str>| {
        hybrid::enabled(&account(flag, listed, || plan.map(str::to_owned)))
    };
    assert_eq!(decide(None, signed_in(), Some("pro")), Ok(()));
    assert_eq!(decide(None, signed_in(), Some("team")), Ok(()));
    assert_eq!(decide(None, signed_in(), Some("next_max")), Ok(()));
    for plan in ["go", "next_plus", "next_intro", "next_taste", "free"] {
        assert_eq!(decide(None, signed_in(), Some(plan)), Err(Off::Plan), "{plan}");
    }
    assert_eq!(decide(None, signed_in(), None), Err(Off::Plan));
    assert_eq!(decide(Some(true), signed_in(), None), Ok(()));
    assert_eq!(decide(Some(false), signed_in(), Some("pro")), Err(Off::Flag));
    let signed_out = Ok(json!({"account": {"signed_in": false}}));
    assert_eq!(decide(Some(true), signed_out, Some("pro")), Err(Off::NoCloud));
    let disabled = Err(json!({"code": "cloud_disabled", "message": "no"}));
    assert_eq!(decide(Some(true), disabled, None), Err(Off::NoCloud));
    // A flag decides: the plan is not read.
    let read = std::cell::Cell::new(false);
    let _ = account(Some(true), signed_in(), || {
        read.set(true);
        None
    });
    assert!(!read.get());
}

/// A driver whose events are scripted and whose effects are recorded.
#[derive(Default)]
struct Fake {
    events: VecDeque<Event>,
    moves: VecDeque<Result<(), (String, bool)>>,
    /// The Auto store as the daemon names it; default: none, as every start today.
    store: AutoStore,
    /// The store's answers to holder moves, in order; none left: given at epoch 2.
    answers: VecDeque<Event>,
    did: Vec<String>,
    clock: u64,
}

impl Drive for Fake {
    fn now_ms(&mut self) -> u64 {
        self.clock += 10;
        self.clock
    }
    fn create_machine(&mut self) {
        self.did.push("create".into());
    }
    fn next(&mut self) -> Option<Event> {
        self.events.pop_front()
    }
    fn move_chat(&mut self) -> Result<(), (String, bool)> {
        self.did.push("move".into());
        self.moves.pop_front().unwrap_or(Ok(()))
    }
    fn auto_store(&mut self) -> AutoStore {
        self.store
    }
    fn ask_holder_move(&mut self) -> Event {
        self.did.push("ask holder".into());
        self.answers.pop_front().unwrap_or(Event::HolderGiven { epoch: 2 })
    }
    fn pause_machine(&mut self) {
        self.did.push("pause".into());
    }
    fn show(&mut self, cloud: Cloud, _reason: Option<&str>) {
        self.did.push(format!("show {}", serde_json::to_value(cloud).unwrap().as_str().unwrap()));
    }
    fn log(&mut self, _line: &str) {}
}

fn fake(events: Vec<Event>) -> Fake {
    Fake { events: events.into(), ..Fake::default() }
}

#[test]
fn a_machine_ready_mid_turn_waits_for_the_turns_end_then_moves() {
    let mut driver = fake(vec![Event::MachineReady, Event::TurnEnded]);
    let state = drive(&mut driver);
    assert_eq!(state.home, Home::Cloud);
    assert_eq!(
        driver.did,
        ["create", "show booting", "show ready", "show moving", "move", "show live"]
    );
}

#[test]
fn a_turn_over_before_the_machine_moves_the_chat_as_soon_as_it_is_ready() {
    let mut driver = fake(vec![Event::TurnEnded, Event::MachineReady]);
    let state = drive(&mut driver);
    assert_eq!((state.home, state.cloud), (Home::Cloud, Cloud::Live));
    assert_eq!(driver.did.iter().filter(|did| *did == "move").count(), 1);
}

#[test]
fn a_failed_machine_leaves_the_chat_here_with_nothing_to_pause() {
    let mut driver = fake(vec![Event::MachineFailed { reason: "quota".into() }]);
    let state = drive(&mut driver);
    assert_eq!((state.home, state.cloud), (Home::Here, Cloud::Failed));
    assert_eq!(state.reason.as_deref(), Some("quota"));
    assert!(!driver.did.iter().any(|did| did == "move" || did == "pause"));
}

#[test]
fn a_move_that_fails_for_good_pauses_the_machine_and_one_to_retry_goes_again() {
    let mut driver = fake(vec![Event::TurnEnded, Event::MachineReady]);
    driver.moves =
        VecDeque::from([Err(("busy".to_owned(), true)), Err(("gone".to_owned(), false))]);
    let state = drive(&mut driver);
    assert_eq!((state.home, state.cloud), (Home::Here, Cloud::Failed));
    assert_eq!(driver.did.iter().filter(|did| *did == "move").count(), 2);
    assert_eq!(driver.did.last().map(String::as_str), Some("pause"));
}

#[test]
fn a_chat_closed_or_a_deadline_passed_while_booting_pauses_the_machine_once_it_comes() {
    let mut driver = fake(vec![Event::Stop, Event::MachineReady]);
    let state = drive(&mut driver);
    assert_eq!(state.home, Home::Here);
    assert!(!driver.did.iter().any(|did| did == "move"));
    assert_eq!(driver.did.last().map(String::as_str), Some("pause"));
    // No event before the deadline: stopped, and the drive ends.
    let mut driver = fake(vec![]);
    let state = drive(&mut driver);
    assert!(state.stopped);
    assert!(!driver.did.iter().any(|did| did == "move"));
}

#[test]
fn a_cached_plan_decides_the_start_only_while_it_grants_it_and_is_fresh() {
    let now = 10 * 24 * 60 * 60 * 1000;
    let cache = |plan: &str, read_at: u64| json!({"plan": plan, "read_at_ms": read_at});
    assert_eq!(cached_plan(&cache("team", now - 1000), now).as_deref(), Some("team"));
    // A plan that does not grant it is read again: one just bought counts at once.
    assert_eq!(cached_plan(&cache("go", now - 1000), now), None);
    // Older than a week, or from the future: read again.
    assert_eq!(cached_plan(&cache("pro", now - 8 * 24 * 60 * 60 * 1000), now), None);
    assert_eq!(cached_plan(&cache("pro", now + 1000), now), None);
    assert_eq!(cached_plan(&json!({"plan": "pro"}), now), None);
}

#[test]
fn a_session_update_is_a_tool_start_or_end_once_per_call() {
    let mut open = std::collections::BTreeSet::new();
    let call = |kind: &str, id: &str, status: &str| json!({"sessionId": "s", "update": {"sessionUpdate": kind, "toolCallId": id, "status": status}});
    assert_eq!(tool_event(&call("tool_call", "a", "pending"), &mut open), Some(Event::ToolStarted));
    assert_eq!(tool_event(&call("tool_call", "a", "in_progress"), &mut open), None);
    assert_eq!(tool_event(&call("tool_call_update", "a", "in_progress"), &mut open), None);
    assert_eq!(tool_event(&call("tool_call_update", "b", "completed"), &mut open), None);
    assert_eq!(
        tool_event(&call("tool_call_update", "a", "completed"), &mut open),
        Some(Event::ToolEnded)
    );
    assert_eq!(tool_event(&call("tool_call_update", "a", "failed"), &mut open), None);
    let text = json!({"update": {"sessionUpdate": "agent_message_chunk"}});
    assert_eq!(tool_event(&text, &mut open), None);
}

#[test]
fn a_long_first_turn_moves_at_its_next_tool_boundary_once_the_machine_is_ready() {
    let mut driver = fake(vec![Event::ToolStarted, Event::MachineReady, Event::ToolEnded]);
    let state = drive(&mut driver);
    assert_eq!((state.home, state.cloud), (Home::Cloud, Cloud::Live));
    // Not under the tool: the move runs only after it ended.
    assert_eq!(
        driver.did,
        ["create", "show booting", "show ready", "show moving", "move", "show live"]
    );
}

#[test]
fn a_move_refused_for_the_login_leaves_the_chat_here_with_the_reason() {
    // The app's Move to Cloud refuses when the owner's chosen login cannot be read; its reason
    // names the step and the cause, and is not one to try again.
    let reason = "reading the agent login for the move: the keychain item is missing";
    let refused = move_outcome(Err(json!({"code": "cloud_move.login", "message": reason})));
    assert_eq!(refused, Err((reason.to_owned(), false)));
    assert_eq!(move_outcome(Ok(json!({"moved": true}))), Ok(()));
    let mut driver = fake(vec![Event::TurnEnded, Event::MachineReady]);
    driver.moves = VecDeque::from([refused]);
    let state = drive(&mut driver);
    assert_eq!((state.home, state.cloud), (Home::Here, Cloud::Failed));
    assert_eq!(state.reason.as_deref(), Some(reason));
    assert_eq!(driver.did.iter().filter(|did| *did == "move").count(), 1);
    assert_eq!(driver.did.last().map(String::as_str), Some("pause"));
}

/// The tags each Show sets, read back as acpmux's gate reads them: a Bash call made while the
/// machine boots is held, then runs on the machine once its Show says ready, and every drive's end
/// leaves a stage no call waits on.
#[test]
fn each_show_tags_the_stage_a_held_call_waits_on_and_the_end_frees_it() {
    use cmux_cloud_start_core::hybrid_tools::{self, Boot, Call, MACHINE_TAG, Route, STAGE_TAG};
    let routed = |tags: &Value| {
        let boot = Boot {
            stage: hybrid_tools::stage_of(tags[STAGE_TAG].as_str()),
            machine: tags[MACHINE_TAG].as_str(),
        };
        hybrid_tools::route(&boot, &Call { kind: "execute", held_ms: 0 })
    };
    assert_eq!(boot_tags(Cloud::Booting, None), json!({STAGE_TAG: "booting"}));
    assert_eq!(routed(&boot_tags(Cloud::Booting, None)), Route::Hold);
    let ready = boot_tags(Cloud::Ready, Some("vm-1"));
    assert_eq!(ready, json!({STAGE_TAG: "ready", MACHINE_TAG: "vm-1"}));
    assert_eq!(routed(&ready), Route::OnMachine { machine: "vm-1".into() });
    // The drive's end: live and failed stay; anything else is `none`, a chat here as before.
    let mut driver = fake(vec![Event::ToolStarted, Event::MachineReady, Event::ToolEnded]);
    assert_eq!(end_stage(&drive(&mut driver)), Cloud::Live);
    let mut driver = fake(vec![Event::MachineFailed { reason: "quota".into() }]);
    assert_eq!(end_stage(&drive(&mut driver)), Cloud::Failed);
    let mut driver = fake(vec![]);
    let stopped = end_stage(&drive(&mut driver));
    assert_eq!(stopped, Cloud::None);
    assert!(matches!(routed(&boot_tags(stopped, None)), Route::Here { .. }));
}

/// What this machine's acpmux answers `_acpmux/harnesses` with Claude Code and Codex found.
fn catalog() -> Value {
    json!({
        "harnesses": {"claude": {"family": "claude"}, "codex": {"family": "codex"},
                      "codex-acp": {"family": "codex"}},
        "families": {"claude": ["claude"], "codex": ["codex", "codex-acp"]},
        "defaultHarness": "claude",
        "defaults": {},
    })
}

/// A new person's Mac with neither Claude Code nor Codex: acpmux configures none, so a chat here
/// would fail with "no harnesses configured" (staging run 45276902076); the Cloud start runs.
#[test]
fn a_start_runs_here_only_when_the_local_acpmux_has_the_agent_it_names() {
    let found = catalog();
    // Names one that exists: a profile, or a family that resolves to one.
    assert_eq!(local_harness(Some(&found), Some("claude")), Ok(()));
    assert_eq!(local_harness(Some(&found), Some("codex-acp")), Ok(()));
    // A family of several with neither a preference nor a profile named like it is refused by
    // acpmux, so it is no harness here; with a preference it is.
    let mut several = found.clone();
    several["families"]["gpt"] = json!(["codex", "codex-acp"]);
    assert_eq!(local_harness(Some(&several), Some("gpt")), Err(Off::NoLocalHarness));
    several["defaults"]["gpt"] = json!({"prefer": ["codex-acp"]});
    assert_eq!(local_harness(Some(&several), Some("gpt")), Ok(()));
    assert_eq!(local_harness(Some(&found), Some("codex")), Ok(()));
    // Names one that does not exist here, or one acpmux marks unavailable.
    assert_eq!(local_harness(Some(&found), Some("gemini")), Err(Off::NoLocalHarness));
    let mut unavailable = found.clone();
    unavailable["harnesses"]["claude"]["unavailable"] = json!("not signed in");
    assert_eq!(local_harness(Some(&unavailable), Some("claude")), Err(Off::NoLocalHarness));
    // Names none: the default decides.
    assert_eq!(local_harness(Some(&found), None), Ok(()));
    let mut codex_only = found;
    codex_only["defaultHarness"] = json!("codex");
    assert_eq!(local_harness(Some(&codex_only), None), Ok(()));
    // Names none and no harness at all: acpmux's "no harnesses configured".
    let none = json!({"harnesses": {}, "families": {}, "defaultHarness": null, "defaults": {}});
    assert_eq!(local_harness(Some(&none), None), Err(Off::NoLocalHarness));
    assert_eq!(local_harness(Some(&none), Some("claude")), Err(Off::NoLocalHarness));
    // The daemon could not be asked: the Cloud start, as before.
    assert_eq!(local_harness(None, None), Err(Off::NoLocalHarness));
    assert_eq!(local_harness(None, Some("claude")), Err(Off::NoLocalHarness));
}

/// `cmux cloud hybrid-status --json` says why: the account's reason first, then the machine's.
#[test]
fn hybrid_status_names_a_missing_local_harness_after_the_accounts_reasons() {
    let pro = account(None, Ok(json!({})), || Some("next_pro".to_owned()));
    let none = json!({"harnesses": {}, "families": {}, "defaultHarness": null});
    let off = hybrid::enabled(&pro).and(local_harness(Some(&none), None));
    assert_eq!(off, Err(Off::NoLocalHarness));
    assert_eq!(json!(off.err()), json!("no-local-harness"));
    let plain = account(None, Ok(json!({})), || None);
    assert_eq!(hybrid::enabled(&plain).and(local_harness(Some(&none), None)), Err(Off::Plan));
    assert_eq!(hybrid::enabled(&pro).and(local_harness(Some(&catalog()), None)), Ok(()));
}

fn daemon(version: Option<u32>) -> AutoStore {
    AutoStore { registered: true, move_version: version }
}

/// The old daemon against the new driver, and the new against the new: a daemon that names no
/// holder-move version, or an older one, gets today's transfer and nothing is asked of the store;
/// one that names this build's gets one holder move and no transfer.
#[test]
fn an_old_daemon_gets_the_transfer_and_a_new_one_the_holder_move() {
    for old in [None, Some(HOLDER_MOVE_VERSION - 1)] {
        let mut driver = fake(vec![Event::TurnEnded, Event::MachineReady]);
        driver.store = daemon(old);
        let state = drive(&mut driver);
        assert_eq!(
            (state.home, state.cloud, state.route),
            (Home::Cloud, Cloud::Live, MoveRoute::Transfer)
        );
        assert!(driver.did.iter().any(|did| did == "move"), "{old:?}");
        assert!(!driver.did.iter().any(|did| did == "ask holder"), "{old:?}");
    }
    let mut driver = fake(vec![Event::TurnEnded, Event::MachineReady]);
    driver.store = daemon(Some(HOLDER_MOVE_VERSION));
    let state = drive(&mut driver);
    assert_eq!((state.home, state.cloud, state.epoch), (Home::Cloud, Cloud::Live, Some(2)));
    assert_eq!(
        driver.did,
        ["create", "show booting", "show ready", "show moving", "ask holder", "show live"]
    );
}

#[test]
fn a_store_without_a_machine_hands_the_move_back_to_the_transfer() {
    let mut driver = fake(vec![Event::TurnEnded, Event::MachineReady]);
    driver.store = daemon(Some(HOLDER_MOVE_VERSION));
    driver.answers = VecDeque::from([Event::HolderRefused { code: Refusal::NoMachine }]);
    let state = drive(&mut driver);
    assert_eq!((state.home, state.route), (Home::Cloud, MoveRoute::Transfer));
    let asked = driver.did.iter().position(|did| did == "ask holder").unwrap();
    let moved = driver.did.iter().position(|did| did == "move").unwrap();
    assert!(asked < moved);
}

#[test]
fn a_store_that_lacks_the_copy_is_asked_again_at_the_turns_end() {
    let mut driver =
        fake(vec![Event::TurnEnded, Event::MachineReady, Event::TurnStarted, Event::TurnEnded]);
    driver.store = daemon(Some(HOLDER_MOVE_VERSION));
    driver.answers = VecDeque::from([Event::HolderRefused { code: Refusal::NotCopied }]);
    let state = drive(&mut driver);
    assert_eq!((state.home, state.cloud), (Home::Cloud, Cloud::Live));
    assert_eq!(driver.did.iter().filter(|did| *did == "ask holder").count(), 2);
    assert!(!driver.did.iter().any(|did| did == "move"));
}

#[test]
fn the_live_driver_has_no_store_so_every_start_keeps_the_transfer() {
    assert_eq!(hybrid::route(&AutoStore::default()), MoveRoute::Transfer);
}

/// The person's own team pays; the team picked in the app has no plan. The plan shown and checked
/// is the one this Mac's Cloud machines run on, so the person who pays never reads as having none.
#[cfg(unix)]
#[test]
fn a_person_who_pays_has_their_plan_whatever_team_the_app_has_picked() {
    use std::io::{BufRead as _, BufReader, Read as _, Write as _};

    const OWN: &str = "team_aaaaaaaaaaaaaaaaaaaa";
    const PICKED: &str = "team_bbbbbbbbbbbbbbbbbbbb";

    let platform = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let origin = format!("http://{}", platform.local_addr().unwrap());
    let served = std::thread::spawn(move || {
        let (mut stream, _) = platform.accept().unwrap();
        let mut reader = BufReader::new(stream.try_clone().unwrap());
        let (mut team, mut length) = (String::new(), 0);
        loop {
            let mut line = String::new();
            reader.read_line(&mut line).unwrap();
            if line.trim_end().is_empty() {
                break;
            }
            let Some((name, value)) = line.split_once(':') else { continue };
            match name.to_ascii_lowercase().as_str() {
                "x-cmux-team" => team = value.trim().to_owned(),
                "content-length" => length = value.trim().parse().unwrap(),
                _ => {}
            }
        }
        reader.read_exact(&mut vec![0; length]).unwrap();
        let plan = if team == OWN { "pro" } else { "none" };
        let body = json!({"value": {"plan_id": plan}}).to_string();
        let length = body.len();
        write!(
            stream,
            "HTTP/1.1 200 OK\r\ncontent-length: {length}\r\nconnection: close\r\n\r\n{body}"
        )
        .unwrap();
        team
    });

    let dir = cmux_unix_socket::short_test_dir("cmux-plan");
    let socket = dir.path().join("app.sock");
    let app = std::os::unix::net::UnixListener::bind(&socket).unwrap();
    std::thread::spawn(move || {
        let (mut stream, _) = app.accept().unwrap();
        let mut line = String::new();
        BufReader::new(stream.try_clone().unwrap()).read_line(&mut line).unwrap();
        let asked: Value = serde_json::from_str(&line).unwrap();
        // As the app answers (`CloudAccessToken`): the machines' team when asked for it, else the
        // one picked.
        let machines = asked["params"]["purpose"] == "machine-routes";
        let team = if machines { OWN } else { PICKED };
        let result = json!({"access_token": "t", "team": team, "api_origin": origin});
        writeln!(stream, "{}", json!({"id": asked["id"], "ok": true, "result": result})).unwrap();
    });

    let global = GlobalArgs { app_socket: Some(socket), ..Default::default() };
    let answer = read_plan_answer(&global).expect("the plan was read");
    assert_eq!(served.join().unwrap(), OWN);
    assert_eq!(plan_of(&answer).as_deref(), Some("pro"));
}
