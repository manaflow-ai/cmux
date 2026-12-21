//! https://github.com/manaflow-ai/cmux/issues/36026: Home showed "The
//! Chief's memory cannot summarize line 1634+1 (a request error)" while the
//! compactor's acpmux sessions only timed out under load (`session/new: no
//! answer within 200 s`). A transient failure that ran out of tries is a
//! quiet wait the host logs and retries; only a setup error or a request
//! error that repeats on every try posts the notice, named by its class.

use optchat_chief::brain::{stuck_notice, stuck_notice_for};
use optchat_core::NodeId;
use optchat_host::{Failure, Status};

fn status(node: NodeId, error: &str) -> Status {
    Status {
        messages: 1700,
        view_lines: 40,
        view_size: 6_000,
        budget: 8_000,
        unbuilt: 1,
        built: 3_000,
        busy: vec![node],
        failures: vec![Failure {
            node,
            error: error.to_owned(),
        }],
        stuck: vec![node],
        recovered: false,
        fatal: None,
        closed: false,
    }
}

const LINE: NodeId = NodeId::new(0, 1634);

#[test]
fn a_session_timeout_past_its_tries_posts_no_notice() {
    for error in [
        "starting a compactor session: session/new: no answer within 200 s",
        "the compactor session did not answer within 300 s",
        "starting a compactor session: session/new: agent_start did not finish within 90s; \
         its agent process (pid 26742) is alive",
        "API Error: 500 {\"type\":\"error\",\"error\":{\"type\":\"api_error\",\"message\":\"Internal\"}}",
    ] {
        assert_eq!(
            stuck_notice(&status(LINE, error), "claude"),
            None,
            "{error}"
        );
    }
}

#[test]
fn a_repeating_request_error_names_its_class() {
    let text = stuck_notice(
        &status(
            LINE,
            "API Error: 400 {\"type\":\"error\",\"error\":{\"type\":\"invalid_request_error\",\
         \"message\":\"A maximum of 4 blocks with cache_control may be provided.\"}}",
        ),
        "claude",
    )
    .expect("a notice");
    assert!(text.contains("line 1634+1"), "{text}");
    assert!(text.contains("400 invalid_request_error"), "{text}");
    assert!(!text.contains("(a request error)"), "{text}");
}

#[test]
fn a_setup_error_posts_the_notice() {
    let text = stuck_notice(
        &status(
            LINE,
            "setup error: the compactor preset claude-haiku is missing in acpmux",
        ),
        "claude",
    )
    .expect("a notice");
    assert!(text.contains("a setup error"), "{text}");
}

mod common;

use cmux_conversation::Op;
use common::{Harness, default_script};
use optchat_chief::brain::Input;

fn notice_harness() -> Harness {
    let mut h = Harness::new(default_script());
    h.brain = h.brain.with_compactor_messages(true);
    h.connect();
    h
}

fn retracts(h: &Harness) -> usize {
    h.owner
        .lock()
        .unwrap()
        .ops
        .iter()
        .filter(|(_, op)| matches!(op, Op::MessageRetract { .. }))
        .count()
}

fn sends(h: &Harness) -> Vec<String> {
    h.owner
        .lock()
        .unwrap()
        .sends()
        .into_iter()
        .map(|(_, t)| t)
        .collect()
}

#[test]
fn a_stuck_lines_notice_is_retracted_when_no_lasting_line_is_left() {
    // Line A failed with a repeating 400 and posted the notice; then it was
    // built while line B still waits out session timeouts (silent, but it
    // kept `recovered` false, so the notice stayed up: issue 36026).
    let mut h = notice_harness();
    let text = "The Chief's memory cannot summarize line 1634+1 (400 invalid_request_error).";
    h.brain.step(Input::CompactorStuck(Some(text.to_owned())));
    h.brain.step(Input::CompactorStuck(Some(text.to_owned())));
    h.settle_posts();
    assert_eq!(
        sends(&h).iter().filter(|t| t.contains("1634+1")).count(),
        1,
        "one notice, posted once"
    );
    h.brain.step(Input::CompactorStuck(None));
    h.settle_posts();
    assert_eq!(retracts(&h), 1, "the notice is retracted");
}

#[test]
fn a_stuck_clear_leaves_the_probes_notice() {
    let mut h = notice_harness();
    h.brain.step(Input::CompactorStatus(Err(
        "The memory compactor cannot build summaries (setup error).".to_owned(),
    )));
    h.settle_posts();
    assert_eq!(sends(&h).len(), 1, "{:?}", sends(&h));
    h.brain.step(Input::CompactorStuck(None));
    h.settle_posts();
    assert_eq!(retracts(&h), 0, "only a working probe answers its notice");
    h.brain.step(Input::CompactorStatus(Ok(())));
    h.settle_posts();
    assert_eq!(retracts(&h), 1);
}

/// A notice harness whose Chief turns run on `turn_harness` and compactor on `compactor_harness`.
fn turns_with_compactor(
    turn_harness: &str,
    compactor_harness: Option<&str>,
    state: &std::path::Path,
) -> Harness {
    let dir = tempfile::tempdir().unwrap();
    let settings = optchat_chief::brain::Settings {
        harness: turn_harness.to_owned(),
        ..common::settings(dir.path())
    };
    let owner = std::sync::Arc::new(std::sync::Mutex::new(common::Owner {
        summary: Some(common::summary()),
        ..common::Owner::default()
    }));
    let mut h = Harness::configured(
        dir,
        default_script(),
        owner,
        settings,
        std::sync::Arc::new(|_: &str| {}),
    );
    h.brain = h
        .brain
        .with_compactor_messages(true)
        .with_compactor_harness(compactor_harness.map(str::to_owned))
        .with_settle_status(optchat_chief::settle_status::SettleStatus::new(
            &state.join("state/settle.json"),
        ));
    h.connect();
    h
}

/// A notice harness whose Chief turns run on `turn_harness`.
fn turns_on(turn_harness: &str, state: &std::path::Path) -> Harness {
    turns_with_compactor(turn_harness, Some("claude"), state)
}

/// What the compactor probe said on a clean Mac (first-run findings, macOS 26 VM): Claude Code
/// was not installed yet.
const NO_CLAUDE_CODE: &str = "The memory compactor cannot build summaries (acpmux route: the compactor model: the Chief runs Claude only through acpmux's own Claude Code adapter (kind claude-stdio), and claude asks for one running `claude`; acpmux has none: acpmux has no harness named claude). Replies go on and read the lines it cannot summarize unsummarized (a turn waits at most 10 s on compaction) until it can.";

/// First-run findings: a clean Mac's Chief conversation showed "Chief memory summaries are
/// paused. The Chief still answers." under the Set Up card from the first launch on. A compactor
/// whose agent is not installed writes no fault for the app and posts no notice; the Set Up card
/// says Claude Code is missing. Any other setup error still does.
#[test]
fn a_missing_claude_code_is_the_set_up_cards_not_a_memory_notice() {
    let dir = tempfile::tempdir().unwrap();
    let fault = dir.path().join("state/compactor.json");
    let mut h = turns_on("claude", dir.path());
    h.brain
        .step(Input::CompactorStatus(Err(NO_CLAUDE_CODE.to_owned())));
    h.settle_posts();
    assert!(!fault.exists(), "no memory notice in the app");
    assert!(sends(&h).is_empty(), "{:?}", sends(&h));
    assert_eq!(
        stuck_notice(
            &status(LINE, &format!("setup error: {NO_CLAUDE_CODE}")),
            "claude"
        ),
        None,
        "a stuck line for the same reason is quiet too"
    );

    h.brain.step(Input::CompactorStatus(Err(
        "The memory compactor cannot build summaries (setup error).".to_owned(),
    )));
    h.settle_posts();
    assert!(fault.exists(), "another setup error is still shown");
}

/// Review of the first-run fixes: a Chief that answers through Codex compacts on Claude Code
/// (`host::default_compactor_harness`). With Claude Code missing, no Set Up card shows (the turns'
/// agent is there), so the memory notice and the app's fault stay.
#[test]
fn a_missing_compactor_agent_the_turns_do_not_use_keeps_the_notice() {
    let dir = tempfile::tempdir().unwrap();
    let fault = dir.path().join("state/compactor.json");
    let mut h = turns_on("codex", dir.path());
    h.brain
        .step(Input::CompactorStatus(Err(NO_CLAUDE_CODE.to_owned())));
    h.settle_posts();
    assert!(fault.exists(), "the memory notice is shown");
    assert!(
        stuck_notice(
            &status(LINE, &format!("setup error: {NO_CLAUDE_CODE}")),
            "codex"
        )
        .is_some(),
        "a stuck line for it posts its notice"
    );
}

/// When the Chief's turns run on Claude and Claude's OAuth session expired (or is signed out),
/// Chief cannot answer either — posting "Chief memory summaries are paused. The Chief still
/// answers." is false and noisy. A Chief running on Codex still keeps the notice because its
/// turns still answer while the Claude compactor is paused.
#[test]
fn a_signed_out_turn_agent_posts_no_compactor_memory_notice() {
    let expired = "The memory compactor cannot build summaries (acpmux route: the compactor model: Failed to authenticate: OAuth session expired and could not be refreshed). Replies go on and read the lines it cannot summarize unsummarized (a turn waits at most 10 s on compaction) until it can.";

    let claude_dir = tempfile::tempdir().unwrap();
    let claude_fault = claude_dir.path().join("state/compactor.json");
    let mut claude_chief = turns_on("claude", claude_dir.path());
    claude_chief
        .brain
        .step(Input::CompactorStatus(Err(expired.to_owned())));
    claude_chief.settle_posts();
    assert!(
        !claude_fault.exists(),
        "no misleading memory notice when Chief's own agent is signed out"
    );
    assert!(
        sends(&claude_chief).is_empty(),
        "{:?}",
        sends(&claude_chief)
    );
    assert_eq!(
        stuck_notice_for(
            &status(
                LINE,
                "setup error: Failed to authenticate: OAuth session expired and could not be refreshed"
            ),
            "claude",
            Some("claude"),
        ),
        None
    );

    // A Claude Chief whose compactor runs on Codex still keeps the notice: the Codex compactor's
    // auth failure does not stop Claude turns from answering.
    let split_dir = tempfile::tempdir().unwrap();
    let split_fault = split_dir.path().join("state/compactor.json");
    let mut split_chief = turns_with_compactor("claude", Some("codex"), split_dir.path());
    split_chief
        .brain
        .step(Input::CompactorStatus(Err(expired.to_owned())));
    split_chief.settle_posts();
    assert!(
        split_fault.exists(),
        "a different compactor harness's auth failure must keep the memory notice"
    );
    assert!(
        stuck_notice_for(
            &status(
                LINE,
                "setup error: Failed to authenticate: OAuth session expired and could not be refreshed"
            ),
            "claude",
            Some("codex"),
        )
        .is_some()
    );

    // An API Error: 503 with auth wording is a transient outage, not a sign-out.
    let outage_dir = tempfile::tempdir().unwrap();
    let outage_fault = outage_dir.path().join("state/compactor.json");
    let mut outage_chief = turns_with_compactor("claude", Some("claude"), outage_dir.path());
    outage_chief.brain.step(Input::CompactorStatus(Err(
        "The memory compactor cannot build summaries (acpmux route: API Error: 503: Failed to authenticate: OAuth session expired).".to_owned(),
    )));
    outage_chief.settle_posts();
    assert!(
        outage_fault.exists(),
        "a 503 outage must not be suppressed as a sign-out"
    );

    let codex_dir = tempfile::tempdir().unwrap();
    let codex_fault = codex_dir.path().join("state/compactor.json");
    let mut codex_chief = turns_on("codex", codex_dir.path());
    codex_chief
        .brain
        .step(Input::CompactorStatus(Err(expired.to_owned())));
    codex_chief.settle_posts();
    assert!(
        codex_fault.exists(),
        "a Codex Chief still answers while its Claude compactor is paused"
    );
}

#[test]
fn background_summary_clears_the_banner_and_a_late_probe_cannot_restore_it() {
    use optchat_chief::settle_status::SettleStatus;
    use std::sync::Arc;
    use std::time::Duration;
    let mut h = notice_harness();
    let state = h.dir.path().join("state");
    let banner = state.join("compactor.json");
    h.brain = h
        .brain
        .with_settle_status(SettleStatus::new(&state.join("settle.json")));
    let fault = || Input::StartupProbe(Err("Unavailable summary profile.".into()));
    h.brain.step(fault());
    assert!(banner.is_file());
    h.chat.compactor_changed();
    assert!(banner.is_file(), "saving a setting does not prove recovery");
    let tx = h.tx.clone();
    h.chat.observe_summaries(Arc::new(move || {
        let _ = tx.send(Input::SummaryProgress);
    }));
    h.chat
        .append(
            optchat_core::Kind::User,
            &"remember the blue label ".repeat(180),
        )
        .unwrap();
    assert!(h.chat.wait_idle(None, Some(Duration::from_secs(4))));
    assert!(h.chat.summaries_verified());
    let end = std::time::Instant::now() + Duration::from_secs(4);
    while banner.exists() {
        let event =
            h.rx.recv_timeout(end.saturating_duration_since(std::time::Instant::now()))
                .unwrap();
        h.brain.step(event);
    }
    h.brain.step(fault());
    assert!(!banner.exists());
    assert!(
        h.agents.inner.lock().unwrap().prompts.is_empty(),
        "recovery cannot require another chat turn"
    );
}

mod mirrored {
    use super::*;
    use common::{Owner, settings, summary};
    use optchat_chief::acpmux::Family;
    use optchat_chief::compactor_follow::Route;
    use optchat_chief::engine::{self, EngineChoice};
    use optchat_host::{
        CompactModel, CompactRequest, Config, Followup, ModelError, OptChat, Reply, SystemClock,
    };
    use std::path::PathBuf;
    use std::sync::atomic::{AtomicUsize, Ordering};
    use std::sync::{Arc, Mutex};
    use std::time::Duration;

    struct Picker {
        file: PathBuf,
        changes: AtomicUsize,
        attempts: AtomicUsize,
    }

    impl Picker {
        fn route(&self) -> Route {
            let choice = engine::load(&self.file);
            let harness = choice.compactor_harness.or(choice.harness).unwrap();
            Route {
                family: if harness == "pi" {
                    Family::Other
                } else {
                    Family::Codex
                },
                harness,
                model: None,
                fast: false,
            }
        }

        // A named Chief profile update writes the turn selection directly
        // without going through the engine control channel.
        fn select(&self, turn: &str, pinned: Option<&str>) {
            let choice = EngineChoice {
                harness: Some(turn.into()),
                compactor_harness: pinned.map(str::to_owned),
                ..EngineChoice::default()
            };
            engine::save(&self.file, &choice).unwrap();
        }
    }

    impl CompactModel for Picker {
        fn call(&self, req: &CompactRequest, _: &[Followup]) -> Result<Reply, ModelError> {
            self.attempts.fetch_add(1, Ordering::SeqCst);
            if self.route().harness == "pi" {
                Err(ModelError::setup("Pi cannot run a tool-free session"))
            } else {
                Ok(Reply::text(format!("summary of {}", req.node.name())))
            }
        }
        fn route_changed(&self) {
            self.changes.fetch_add(1, Ordering::SeqCst);
        }
    }

    fn paused() -> (Harness, Arc<Picker>) {
        let dir = tempfile::tempdir().unwrap();
        let picker = Arc::new(Picker {
            file: dir.path().join("engine.json"),
            changes: AtomicUsize::new(0),
            attempts: AtomicUsize::new(0),
        });
        picker.select("pi", None);
        let mut cfg = settings(dir.path());
        cfg.engine_file = Some(picker.file.clone());
        let chat = Arc::new(
            OptChat::open_with(
                dir.path().join("chat"),
                Config {
                    reporter: Arc::new(|_| {}),
                    ..Config::default()
                },
                picker.clone(),
                Arc::new(SystemClock),
            )
            .unwrap(),
        );
        let owner = Arc::new(Mutex::new(Owner {
            summary: Some(summary()),
            ..Owner::default()
        }));
        let mut h = Harness::over_chat(dir, default_script(), owner, cfg, Arc::new(|_| {}), chat);
        let read = picker.clone();
        h.brain = h
            .brain
            .with_summary_route(Some(Box::new(move || read.route())));
        h.connect();
        let tx = h.tx.clone();
        h.chat.observe_summaries(Arc::new(move || {
            let _ = tx.send(Input::SummaryProgress);
        }));
        h.chat
            .append(
                optchat_core::Kind::User,
                &"remember the blue label ".repeat(180),
            )
            .unwrap();
        let end = std::time::Instant::now() + Duration::from_secs(6);
        loop {
            let input =
                h.rx.recv_timeout(end.saturating_duration_since(std::time::Instant::now()))
                    .unwrap();
            let progress = matches!(input, Input::SummaryProgress);
            h.brain.step(input);
            if progress && !h.chat.status().stuck.is_empty() {
                break;
            }
        }
        assert_eq!(picker.changes.load(Ordering::SeqCst), 0);
        (h, picker)
    }

    #[test]
    fn a_mirrored_switch_wakes_paused_summaries_while_idle() {
        let (mut h, picker) = paused();
        let deadline = h
            .brain
            .next_timer()
            .expect("a paused follower must notice a profile edit");
        picker.select("codex", None);
        let wait = deadline.saturating_duration_since(std::time::Instant::now());
        assert!(wait <= Duration::from_secs(10));
        std::thread::sleep(wait);
        h.brain.step(Input::Tick);
        assert!(h.chat.wait_idle(None, Some(Duration::from_secs(5))));
        assert!(h.chat.summaries_verified());
        h.brain.step(Input::SummaryProgress);
        assert_eq!(picker.changes.load(Ordering::SeqCst), 1);
        assert!(h.brain.next_timer().is_none());
        assert!(h.agents.inner.lock().unwrap().prompts.is_empty());
    }

    #[test]
    fn a_paused_pin_survives_an_idle_poll_and_wakes_only_on_the_summary_edit() {
        let (mut h, picker) = paused();
        let attempts = picker.attempts.load(Ordering::SeqCst);
        picker.select("codex", Some("pi"));
        let poll = |h: &mut Harness| {
            let at = h.brain.next_timer().expect("watch the paused route");
            let wait = at.saturating_duration_since(std::time::Instant::now());
            assert!(wait <= Duration::from_secs(10));
            std::thread::sleep(wait);
            h.brain.on_timer();
        };
        poll(&mut h);
        assert_eq!(picker.attempts.load(Ordering::SeqCst), attempts);
        assert_eq!(picker.changes.load(Ordering::SeqCst), 0);
        assert!(!h.chat.status().stuck.is_empty());
        assert!(!h.chat.summaries_verified());
        // Same turn model. Only the selection for summaries changes.
        picker.select("codex", Some("codex"));
        poll(&mut h);
        assert!(h.chat.wait_idle(None, Some(Duration::from_secs(5))));
        assert!(h.chat.summaries_verified());
        h.brain.step(Input::SummaryProgress);
        assert_eq!(picker.changes.load(Ordering::SeqCst), 1);
        assert!(h.brain.next_timer().is_none());
        assert!(h.agents.inner.lock().unwrap().prompts.is_empty());
    }

    #[test]
    fn a_mirrored_switch_checks_the_effective_route_before_the_next_turn() {
        for pinned in [true, false] {
            let (mut h, picker) = paused();
            picker.select("codex", pinned.then_some("pi"));
            let before = picker.attempts.load(Ordering::SeqCst);
            h.say("user_local", "Which color did I pick?");
            h.step_to_prompts(1);
            assert_eq!(picker.changes.load(Ordering::SeqCst), usize::from(!pinned));
            if pinned {
                assert!(!h.chat.status().stuck.is_empty());
                assert_eq!(picker.attempts.load(Ordering::SeqCst), before);
            } else {
                assert!(h.chat.wait_idle(None, Some(Duration::from_secs(5))));
                assert!(h.chat.summaries_verified());
            }
        }
    }
}
