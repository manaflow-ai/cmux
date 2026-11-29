use super::*;
use crate::notify_content::{Place, PlaceMap};
use serde_json::json;

fn places() -> Places {
    let places = Places::default();
    let mut map = PlaceMap::default();
    let place = |tab: &str, terminal: bool| Place {
        workspace_id: "ws_a".into(),
        workspace: "cmux-next".into(),
        tab_id: tab.into(),
        terminal,
    };
    map.surfaces.insert(7, place("s7", true));
    map.surfaces.insert(8, place("s8", false));
    places.set(map);
    places
}

fn event(n: u64, surface: Option<u64>, source: &str) -> Value {
    json!({"event":"notification","notification":n,"title":"Build done","subtitle":"","body":"All 12 targets\u{0007} passed",
        "level":"info","surface":surface,"workspace_id":null,"source":source,"desktop":true,"reply":false})
}

#[test]
fn an_osc_notification_becomes_a_terminal_push() {
    let mut c = TerminalClassifier::default();
    let e = c.handle_at(&event(41, Some(7), "terminal"), &places(), Instant::now()).unwrap();
    assert_eq!(
        e,
        NotifyEvent {
            event_id: "n-41".into(),
            kind: "terminal".into(),
            agent: Some("Terminal".into()),
            workspace: Some("cmux-next".into()),
            place: Some("cmux-next".into()),
            workspace_id: Some("ws_a".into()),
            tab_id: Some("s7".into()),
            notification_id: Some("41".into()),
            title: Some("Build done".into()),
            body: Some("All 12 targets passed".into()),
            state: Some("notified".into()),
            replyable: Some(false),
            ..NotifyEvent::default()
        }
    );
    // Each notification once (a resubscribe never repeats one).
    assert!(
        c.handle_at(&event(41, Some(7), "terminal"), &places(), Instant::now() + ECHO_WINDOW * 2).is_none()
    );
}

#[test]
fn cli_notifications_and_replies() {
    let mut c = TerminalClassifier::default();
    let mut e = event(1, Some(7), "cli");
    e["reply"] = json!(true);
    e["subtitle"] = json!("main");
    let pushed = c.handle_at(&e, &places(), Instant::now()).unwrap();
    assert_eq!(pushed.replyable, Some(true));
    // The subtitle leads the body.
    assert_eq!(pushed.body.as_deref(), Some("main · All 12 targets passed"));
    // A workspace-level `cmux notify` (no terminal) still pushes, with its workspace.
    let mut ws = event(2, None, "cli");
    ws["workspace_id"] = json!("ws_b");
    let pushed = c.handle_at(&ws, &places(), Instant::now()).unwrap();
    assert_eq!((pushed.workspace_id.as_deref(), pushed.tab_id.as_deref()), (Some("ws_b"), None));
}

#[test]
fn what_is_not_pushed() {
    let mut c = TerminalClassifier::default();
    let now = Instant::now();
    // An agent chat tab: acpmux pushes it.
    assert!(c.handle_at(&event(1, Some(8), "agent"), &places(), now).is_none());
    assert!(c.handle_at(&event(2, Some(8), "terminal"), &places(), now).is_none());
    // No banner wanted.
    let mut quiet = event(3, Some(7), "cli");
    quiet["desktop"] = json!(false);
    assert!(c.handle_at(&quiet, &places(), now).is_none());
    // The daemon's own.
    assert!(c.handle_at(&event(4, Some(7), "daemon"), &places(), now).is_none());
    // An agent hook on an unknown tab may be an agent chat's: not pushed.
    assert!(c.handle_at(&event(5, Some(99), "agent"), &places(), now).is_none());
    // Other events.
    assert!(c.handle_at(&json!({"event":"tree-changed"}), &places(), now).is_none());
}

#[test]
fn an_agent_hook_in_a_terminal_pushes_once_with_its_echo() {
    let mut c = TerminalClassifier::default();
    let t0 = Instant::now();
    let mut hook = event(10, Some(7), "agent");
    hook["title"] = json!("Codex needs approval");
    hook["level"] = json!("warning");
    let pushed = c.handle_at(&hook, &places(), t0).unwrap();
    assert_eq!(
        (pushed.kind.as_str(), pushed.agent.as_deref(), pushed.state.as_deref()),
        ("permission", Some("Codex"), Some("waiting"))
    );
    // Codex's own OSC 9 for the same event: not again.
    assert!(c.handle_at(&event(11, Some(7), "terminal"), &places(), t0 + Duration::from_secs(2)).is_none());
    // Either order.
    assert!(c.handle_at(&event(12, Some(7), "terminal"), &places(), t0 + Duration::from_secs(60)).is_some());
    // The agent's hook after the terminal's own alert is what happened: it still pushes.
    assert!(c.handle_at(&hook_n(13), &places(), t0 + Duration::from_secs(61)).is_some());
    // Two OSC notifications in a row are two events, once the tab's gap is over.
    assert!(c.handle_at(&event(14, Some(7), "terminal"), &places(), t0 + Duration::from_secs(62)).is_none());
    assert!(c.handle_at(&event(16, Some(7), "terminal"), &places(), t0 + Duration::from_secs(72)).is_some());
    // Past the window both push.
    assert!(c.handle_at(&hook_n(15), &places(), t0 + Duration::from_secs(120)).is_some());
}

fn hook_n(n: u64) -> Value {
    let mut hook = event(n, Some(7), "agent");
    hook["title"] = json!("Codex finished");
    hook
}

fn hook(n: u64, title: &str, level: &str, body: &str) -> Value {
    let mut hook = event(n, Some(7), "agent");
    hook["title"] = json!(title);
    hook["level"] = json!(level);
    hook["body"] = json!(body);
    hook
}

/// A terminal agent's hook pushes as the kind an agent chat's event of the same meaning
/// does, so "Needed and finished" reaches Claude Code and Codex in a terminal. The daemon
/// sets the level from the hook (`agent_hook_notification`): info is a finished turn,
/// warning an approval or a plan review, error an error. A program's alert stays `terminal`.
#[test]
fn a_terminal_agent_hook_pushes_as_what_happened() {
    let t0 = Instant::now();
    let mut c = TerminalClassifier::default();
    let finished = c.handle_at(&hook(20, "Claude finished", "info", ""), &places(), t0).unwrap();
    assert_eq!(
        finished,
        NotifyEvent {
            event_id: "n-20".into(),
            kind: "completed".into(),
            agent: Some("Claude".into()),
            workspace: Some("cmux-next".into()),
            place: Some("cmux-next".into()),
            workspace_id: Some("ws_a".into()),
            tab_id: Some("s7".into()),
            notification_id: Some("20".into()),
            state: Some("finished".into()),
            replyable: Some(false),
            ..NotifyEvent::default()
        }
    );
    let mut c = TerminalClassifier::default();
    let approval = c.handle_at(&hook(21, "Claude needs approval", "warning", "Bash"), &places(), t0).unwrap();
    assert_eq!(
        (
            approval.kind.as_str(),
            approval.title.as_deref(),
            approval.body.as_deref(),
            approval.state.as_deref()
        ),
        ("permission", Some("Bash"), None, Some("waiting"))
    );
    let mut c = TerminalClassifier::default();
    // A failed tool call while the agent works on: the terminal's alert, not "stopped".
    let error = c.handle_at(&hook(22, "Codex reported an error", "error", ""), &places(), t0).unwrap();
    assert_eq!((error.kind.as_str(), error.state.as_deref()), ("terminal", Some("failed")));
    // A question whose options could not be read: a question, with no options.
    let mut c = TerminalClassifier::default();
    let bare = c
        .handle_at(&hook(24, "Claude asked a question", "warning", "AskUserQuestion"), &places(), t0)
        .unwrap();
    assert_eq!((bare.kind.as_str(), bare.title.as_deref()), ("question", None));
    assert!(bare.questions.is_empty());
    // A program's own alert is still a terminal notification.
    let mut c = TerminalClassifier::default();
    assert_eq!(c.handle_at(&event(23, Some(7), "terminal"), &places(), t0).unwrap().kind, "terminal");
}

/// The same hook twice on a tab (a harness that reports one approval through two hooks)
/// is one push; a different one, or the same past the window, is another.
#[test]
fn one_terminal_agent_event_pushes_once() {
    let t0 = Instant::now();
    let mut c = TerminalClassifier::default();
    assert!(c.handle_at(&hook(30, "Claude needs approval", "warning", "Bash"), &places(), t0).is_some());
    let again = t0 + Duration::from_secs(1);
    assert!(c.handle_at(&hook(31, "Claude needs approval", "warning", "Bash"), &places(), again).is_none());
    assert!(
        c.handle_at(&hook(32, "Claude finished", "info", ""), &places(), t0 + Duration::from_secs(2))
            .is_some()
    );
    // Another tool's approval right after the first was granted is another event.
    let edit = t0 + Duration::from_secs(3);
    assert!(c.handle_at(&hook(34, "Claude needs approval", "warning", "Edit"), &places(), edit).is_some());
    let later = t0 + ECHO_WINDOW + Duration::from_secs(1);
    assert!(c.handle_at(&hook(33, "Claude needs approval", "warning", "Bash"), &places(), later).is_some());
}

/// The per-minute cap is for programs that loop OSC 9: agents finishing in many
/// workspaces at once all push.
#[test]
fn terminal_agent_events_are_not_capped_like_program_alerts() {
    let t0 = Instant::now();
    let mut c = TerminalClassifier::default();
    let mut map = PlaceMap::default();
    for tab in 0..(TERMINAL_PER_MINUTE as u64 + 5) {
        map.surfaces.insert(
            100 + tab,
            Place {
                workspace_id: "ws_a".into(),
                workspace: "w".into(),
                tab_id: format!("t{tab}"),
                terminal: true,
            },
        );
    }
    let many = Places::default();
    many.set(map);
    let pushed = (0..(TERMINAL_PER_MINUTE as u64 + 5))
        .filter(|tab| {
            let mut h = hook(40 + tab, "Claude finished", "info", "");
            h["surface"] = json!(100 + tab);
            c.handle_at(&h, &many, t0).is_some()
        })
        .count();
    assert_eq!(pushed, TERMINAL_PER_MINUTE + 5);
}

#[test]
fn an_error_level_is_failed() {
    let mut c = TerminalClassifier::default();
    let mut e = event(1, Some(7), "terminal");
    e["level"] = json!("error");
    assert_eq!(c.handle_at(&e, &places(), Instant::now()).unwrap().state.as_deref(), Some("failed"));
}

#[test]
fn wants_filters_for_a_minute_then_asks_again() {
    let mut w = Wants::default();
    let t0 = Instant::now();
    assert!(w.allows("terminal", t0), "unknown: send");
    w.learn(&json!({"sent":1,"wants":["question","permission","completed","chief"]}), t0);
    assert!(!w.allows("terminal", t0 + Duration::from_secs(5)));
    assert!(w.allows("question", t0 + Duration::from_secs(5)));
    // Past the TTL the next one goes, and its answer is the new word.
    assert!(w.allows("terminal", t0 + WANTS_TTL));
    // An answer without `wants` (an older Worker) changes nothing.
    w.learn(&json!({"sent":1}), t0 + WANTS_TTL);
    assert!(w.allows("terminal", t0 + WANTS_TTL));
    w.learn(&json!({"wants":["terminal"]}), t0 + WANTS_TTL);
    assert!(!w.allows("failed", t0 + WANTS_TTL));
}

/// Claude Code fires PreToolUse and PermissionRequest for one AskUserQuestion, and the
/// daemon posts a notification for each (review B2): the question pushes once, named by
/// its tool use, so the phone matches an answer to it and the Worker collapses repeats.
#[test]
fn one_terminal_question_pushes_once_named_by_its_tool_use() {
    let mut c = TerminalClassifier::default();
    let t0 = Instant::now();
    let ask = |n: u64, tool: &str| {
        let mut hook = event(n, Some(7), "agent");
        hook["title"] = json!("Claude asked a question");
        hook["question"] = json!({"harness":"claude","tool_use_id":tool,"questions":[
            {"question":"Which branch?","multiSelect":false,"options":[{"label":"main"},{"label":"dev"}]}]});
        hook
    };
    let first = c.handle_at(&ask(70, "toolu_A1"), &places(), t0).expect("the question pushes");
    // Named by what it asks (the phone computes the same: TerminalFeed.Entry.eventID).
    assert_eq!(first.event_id, "q-16b02b79af1ebede");
    assert!(c.handle_at(&ask(71, "toolu_A1"), &places(), t0 + Duration::from_millis(200)).is_none());
    // Another question is new.
    let mut other = ask(72, "toolu_B2");
    other["question"]["questions"][0]["question"] = json!("Which tag?");
    assert!(c.handle_at(&other, &places(), t0 + Duration::from_secs(1)).is_some());
}

/// Live (Claude Code 2.1.309): the PermissionRequest hook of an AskUserQuestion carries
/// no `tool_use_id`, so its notification names no tool use. The same questions on the
/// same tab as the pushed one are that ask, not a new push.
#[test]
fn the_second_hook_without_a_tool_use_id_is_the_same_question() {
    let mut c = TerminalClassifier::default();
    let t0 = Instant::now();
    let ask = |n: u64, tool: Option<&str>| {
        let mut hook = event(n, Some(7), "agent");
        hook["title"] = json!("Claude asked a question");
        let mut q = json!({"harness":"claude","questions":[
            {"question":"Which branch next?","multiSelect":false,"options":[{"label":"main"},{"label":"dev"}]}]});
        if let Some(tool) = tool {
            q["tool_use_id"] = json!(tool);
        }
        hook["question"] = q;
        hook
    };
    assert_eq!(c.handle_at(&ask(1, Some("toolu_X")), &places(), t0).unwrap().event_id, "q-396d98c066fa8647");
    assert!(c.handle_at(&ask(3, None), &places(), t0 + Duration::from_millis(300)).is_none());
    // Either order (the hooks are detached): the one without a tool use first.
    let mut d = TerminalClassifier::default();
    assert_eq!(d.handle_at(&ask(5, None), &places(), t0).unwrap().event_id, "q-396d98c066fa8647");
    assert!(d.handle_at(&ask(6, Some("toolu_X")), &places(), t0 + Duration::from_millis(30)).is_none());
    // On another tab, or after the agent moved on (a while later), it is a new push.
    let mut later = ask(4, None);
    later["notification"] = json!(4);
    assert!(c.handle_at(&later, &places(), t0 + QUESTION_REPEAT_WINDOW + Duration::from_secs(1)).is_some());
}

/// Claude Code reports its own "asks a question" program status (an OSC the terminal
/// posts) before its hook's notification arrives with the question. The question is not
/// that OSC's echo: it still pushes, with its options (found live on the termq rig: the
/// phone only ever got "claude-code asks a question").
#[test]
fn a_question_after_the_terminals_own_alert_still_pushes() {
    let mut c = TerminalClassifier::default();
    let t0 = Instant::now();
    let mut osc = event(60, Some(7), "terminal");
    osc["title"] = json!("claude-code asks a question");
    osc["level"] = json!("warning");
    assert!(c.handle_at(&osc, &places(), t0).is_some());
    let mut asked = event(61, Some(7), "agent");
    asked["title"] = json!("Claude asked a question");
    asked["question"] = json!({"harness":"claude","questions":[
        {"question":"Which branch?","header":"Branch","multiSelect":false,
         "options":[{"label":"main"},{"label":"dev"},{"label":"release"}]}]});
    let e = c.handle_at(&asked, &places(), t0 + Duration::from_secs(1)).expect("the question pushes");
    assert_eq!(e.kind, "question");
    assert_eq!(e.questions[0].options.len(), 3);
    // The same ask from a hook whose options could not be read is that question again.
    let bare = hook(62, "Claude asked a question", "warning", "AskUserQuestion");
    assert!(c.handle_at(&bare, &places(), t0 + Duration::from_secs(2)).is_none());
    // An approval the person is asked for after answering it is a new event.
    let approval = hook(64, "Claude needs approval", "warning", "Bash");
    let pushed = c.handle_at(&approval, &places(), t0 + Duration::from_secs(8)).expect("the approval pushes");
    assert_eq!(pushed.kind, "permission");
    // The turn that follows still reports its end.
    assert!(c.handle_at(&hook_n(63), &places(), t0 + Duration::from_secs(40)).is_some());
}

/// A terminal agent's AskUserQuestion (the daemon's `question`, cmux-tui
/// `agent_hook_question.rs`) pushes as a question with its options, so the phone gets
/// option buttons and the long-press rows; its tab opens on a tap.
#[test]
fn a_terminal_agent_question_pushes_as_a_question() {
    let mut c = TerminalClassifier::default();
    let mut hook = event(50, Some(7), "agent");
    hook["title"] = json!("Claude asked a question");
    hook["body"] = json!("AskUserQuestion");
    hook["level"] = json!("warning");
    hook["question"] = json!({"harness":"claude","tool_use_id":"toolu_1","questions":[
        {"question":"Which branch?","header":"Branch","multiSelect":false,
         "options":[{"label":"main","description":"the default"},{"label":"dev"},{"label":"release"}]},
        {"question":"Which checks?","header":"Checks","multiSelect":true,"options":[{"label":"lint"},{"label":"tests"}]}]});
    let e = c.handle_at(&hook, &places(), Instant::now()).unwrap();
    assert_eq!(e.kind, "question");
    assert_eq!(e.agent.as_deref(), Some("Claude"));
    assert_eq!(e.tab_id.as_deref(), Some("s7"));
    assert_eq!(e.notification_id.as_deref(), Some("50"));
    assert_eq!(e.state.as_deref(), Some("waiting"));
    // The question, not the tool name, is the title.
    assert_eq!(e.title.as_deref(), Some("Which branch?"));
    assert_eq!(e.body, None);
    let questions = e.questions;
    assert_eq!(questions.len(), 2);
    assert_eq!(questions[0].options.len(), 3);
    assert_eq!(questions[0].options[0].description.as_deref(), Some("the default"));
    assert!(questions[1].multi_select);
    assert!(questions[0].allows_other);
    // A Codex one keeps its own Other rule.
    let mut codex = event(51, Some(7), "agent");
    codex["title"] = json!("Codex asked a question");
    codex["question"] = json!({"harness":"codex","questions":[{"id":"d","question":"Deploy?","isOther":false,
        "options":[{"label":"yes"},{"label":"no"}]}]});
    let e = c.handle_at(&codex, &places(), Instant::now() + Duration::from_secs(20)).unwrap();
    assert_eq!(e.kind, "question");
    assert!(!e.questions[0].allows_other);
    // Another question right after another push on the same tab is not held back by the
    // tab limit (the same question again is: `one_terminal_question_pushes_once_named_by_its_tool_use`).
    let mut again = hook.clone();
    again["notification"] = json!(53);
    again["question"]["questions"][0]["question"] = json!("Which tag?");
    assert_eq!(
        c.handle_at(&again, &places(), Instant::now() + Duration::from_secs(21)).unwrap().kind,
        "question"
    );
    // A question from a terminal program (not an agent hook) is never taken as one.
    let mut osc = event(52, Some(7), "terminal");
    osc["question"] = hook["question"].clone();
    let e = c.handle_at(&osc, &places(), Instant::now() + Duration::from_secs(40)).unwrap();
    assert_eq!(e.kind, "terminal");
    assert!(e.questions.is_empty());
}
