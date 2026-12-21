//! The Chief on local ACP with the harness as a setting (README, Harnesses
//! and cache layout), against the fake acpmux port:
//!
//! - Claude harnesses: each turn sets the turn preset's system prompt to the
//!   system text (acpmux writes it into its own preset directory), and the
//!   prompt carries the frozen view, then the delta after it (spec 5a: the
//!   new messages are its last lines), with marks on the `<chat>` header,
//!   the view's end and the delta's end; the session directory then holds no CLAUDE.md (the system
//!   prompt carries it). A 4-breakpoint refusal reruns the turn without the
//!   marker. An acpmux without `systemPrompt` keeps the old layout.
//! - Any other harness (codex): no system prompt and no marker; the view
//!   first and the delta last, byte-stable for automatic prefix
//!   caching, instructions in the session directory's AGENTS.md with the
//!   memory tools as `chief zoom` / `chief date` commands.
//! - Usage lines for both answer shapes; the harness switch.

mod common;

use std::sync::{Arc, Mutex};

use common::*;
use optchat_chief::brain::Settings;
use optchat_chief::fold::{Usage, answer_usage};
use optchat_chief::prompt::{CacheTtl, Tools, claude_md, input_blocks, input_layout, system_text};
use optchat_core::Kind;
use serde_json::{Value, json};

/// About `n` 110-byte notes, each its own verbatim view line.
fn fill(chat: &optchat_host::OptChat, n: usize) {
    for i in 0..n {
        chat.append(
            Kind::Note,
            &format!(
                "note {i:04}: the build cache for project {i} lives in /srv/cache/{i} on host b{i}"
            ),
        )
        .unwrap();
    }
    assert!(chat.wait_idle(None, Some(WAIT)));
}

/// A turn's input without its trailing clock line (`Now: ...`, the
/// person's local time, which changes by the minute) and the turn checks
/// every main turn ends with (#54039); panics when either is missing or the
/// checks are not last.
fn sans_now(blocks: &[Value]) -> Vec<Value> {
    let checks = format!(
        "\n\n<turn-checks>\n{}\n</turn-checks>",
        chief_kernel::TURN_CHECKS.trim()
    );
    let last = blocks
        .last()
        .and_then(|b| b["text"].as_str())
        .unwrap_or_default();
    let last = last
        .strip_suffix(checks.as_str())
        .unwrap_or_else(|| panic!("the turn checks are not last: {last:?}"));
    let (head, tail) = last
        .split_once("Now: ")
        .unwrap_or_else(|| panic!("no clock line: {last:?}"));
    let mut out = blocks.to_vec();
    let n = out.len() - 1;
    let rest = tail.split_once("\n\n").map(|(_, r)| r).unwrap_or("");
    let text = format!("{head}{rest}");
    if text.is_empty() {
        out.pop();
    } else {
        out[n]["text"] = Value::String(text);
    }
    out
}

fn texts(blocks: &[Value]) -> Vec<String> {
    blocks
        .iter()
        .map(|b| b["text"].as_str().unwrap_or_default().to_owned())
        .collect()
}

fn markers(blocks: &[Value]) -> Vec<usize> {
    blocks
        .iter()
        .enumerate()
        .filter(|(_, b)| b.get("cache_control").is_some())
        .map(|(i, _)| i)
        .collect()
}

/// The log id of the user message `text`.
fn logged(h: &Harness, text: &str) -> u64 {
    h.log()
        .iter()
        .position(|(kind, t)| kind == "user" && t == text)
        .expect("the message is logged") as u64
}

fn owner() -> Arc<Mutex<Owner>> {
    Arc::new(Mutex::new(Owner {
        summary: Some(summary()),
        ..Owner::default()
    }))
}

fn harness_with(settings: impl FnOnce(&std::path::Path) -> Settings) -> Harness {
    let dir = tempfile::tempdir().unwrap();
    let s = settings(dir.path());
    Harness::configured(dir, default_script(), owner(), s, Arc::new(|_: &str| {}))
}

/// Spec 3.3 (gist 3c190e0): the view goes in blocks of 4 lines, one marker
/// on the last whole block; the system prompt is the constant text alone, so
/// turns and compactions send the same one. A turn also marks the `<chat>`
/// header (the system prompt's own entry, as the reference marks its
/// system): soak at 80935c94f722, turns during an import read nothing at all,
/// not even the system prompt, once the view changed near its start.
#[test]
fn a_claude_turn_sends_the_frozen_view_then_the_delta_with_three_marks() {
    let mut h = harness_with(settings);
    h.agents.inner.lock().unwrap().system_prompts = true;
    fill(&h.chat, 1_200);
    let view = h.chat.render_view().text;
    let pieces = optchat_core::block_pieces(&view);
    h.connect();
    h.say("user_local", "where is project 7?");
    h.settle();
    let id = logged(&h, "where is project 7?");
    let inner = h.agents.inner.lock().unwrap();
    assert_eq!(inner.specs[0].preset.as_deref(), Some(TURN_PRESET));
    assert_eq!(
        inner.prompt_sets,
        vec![(TURN_PRESET.to_owned(), claude_md(None))]
    );
    assert_eq!(inner.systems[0].as_deref(), Some(claude_md(None).as_str()));
    let blocks = &sans_now(&inner.prompts[0]);
    let t = texts(blocks);
    // Spec 5a: the view (rendered at this first turn, before the message),
    // then the delta: the new message as a line after </chat>.
    assert_eq!(t[..pieces.len()].concat(), view);
    let delta = t[pieces.len()..].to_vec();
    assert_eq!(
        delta.last().unwrap(),
        &format!("{id}+1|user: where is project 7?\n")
    );
    // The header, the view's end and the delta's end, at 1 hour.
    assert_eq!(markers(blocks), vec![0, pieces.len() - 1, t.len() - 1]);
    for m in markers(blocks) {
        assert_eq!(
            blocks[m]["cache_control"],
            json!({"type": "ephemeral", "ttl": "1h"})
        );
    }
    let expected = input_layout(
        &claude_md(None),
        &view,
        &delta,
        None,
        &[],
        "",
        Some(CacheTtl::OneHour),
    )
    .blocks;
    assert_eq!(*blocks, expected);
    assert!(!h.dir.path().join("session").join("CLAUDE.md").exists());
}

#[test]
fn consecutive_claude_turns_find_the_last_turns_marker_within_the_lookback() {
    let mut h = harness_with(settings);
    h.agents.inner.lock().unwrap().system_prompts = true;
    fill(&h.chat, 1_200);
    h.connect();
    h.say("user_local", "one");
    h.settle();
    h.say("user_local", "two");
    h.settle();
    let inner = h.agents.inner.lock().unwrap();
    assert_eq!(inner.prompts.len(), 2);
    assert_eq!(inner.prompt_sets[0], inner.prompt_sets[1]);
    // The second turn has the first turn's marked block at the same place,
    // and its own marker at most 20 blocks later (the API's lookback).
    let (a, b) = (&sans_now(&inner.prompts[0]), &sans_now(&inner.prompts[1]));
    let (ma, mb) = (*markers(a).last().unwrap(), *markers(b).last().unwrap());
    assert_eq!(texts(a)[..=ma], texts(b)[..=ma]);
    assert!(mb >= ma && mb - ma <= 20, "markers {ma} then {mb}");
}

#[test]
fn without_system_prompt_support_a_claude_turn_keeps_the_old_layout_and_its_claude_md() {
    let mut h = harness_with(settings);
    fill(&h.chat, 1_200);
    let view = h.chat.render_view().text;
    h.connect();
    h.say("user_local", "hello");
    h.settle();
    let id = logged(&h, "hello");
    let inner = h.agents.inner.lock().unwrap();
    assert!(inner.prompt_sets.is_empty());
    assert_eq!(inner.systems[0], None);
    assert_eq!(inner.specs[0].preset, None);
    assert_eq!(
        sans_now(&inner.prompts[0]),
        input_blocks(&view, &[format!("{id}+1|user: hello\n")], &[], "")
    );
    assert_eq!(
        std::fs::read_to_string(h.dir.path().join("session").join("CLAUDE.md")).unwrap(),
        claude_md(None)
    );
}

#[test]
fn a_codex_turn_sends_the_view_first_and_the_messages_last_with_no_marker_and_no_system_prompt() {
    let mut h = harness_with(|dir| Settings {
        harness: "codex".into(),
        turn_preset: None,
        system_text: system_text(None, &Tools::Cli("/h/optchat/bin/chief".into())),
        ..settings(dir)
    });
    h.agents.inner.lock().unwrap().system_prompts = true;
    fill(&h.chat, 1_200);
    let view = h.chat.render_view().text;
    h.connect();
    h.say("user_local", "one");
    h.settle();
    h.say("user_local", "two");
    h.settle();
    let id = logged(&h, "one");
    let inner = h.agents.inner.lock().unwrap();
    assert!(
        inner.prompt_sets.is_empty(),
        "a codex turn sets no system prompt"
    );
    assert_eq!(inner.specs[0].harness, "codex");
    assert_eq!(inner.specs[0].preset, None);
    assert_eq!(
        sans_now(&inner.prompts[0]),
        input_blocks(&view, &[format!("{id}+1|user: one\n")], &[], "")
    );
    assert!(
        inner
            .prompts
            .iter()
            .all(|b| markers(&sans_now(b)).is_empty())
    );
    // Automatic prefix caching (spec 5a): the second turn's input starts
    // with the first turn's whole input, block for block.
    let first = texts(&sans_now(&inner.prompts[0]));
    let second = texts(&sans_now(&inner.prompts[1]));
    assert_eq!(second[..first.len()], first[..]);
    assert!(second.last().unwrap().ends_with("|user: two\n"));
}

#[test]
fn a_recovered_tool_is_never_reissued_for_a_claude_cache_error() {
    for error in [
        MARKER_LIMIT,
        "a ttl='1h' cache_control block must not come after a ttl='5m' cache_control block",
    ] {
        let dir = tempfile::tempdir().unwrap();
        let cfg = settings(dir.path());
        let script: Script = Box::new(move |turn, blocks| {
            if turn > 0 {
                return default_script()(turn, blocks);
            }
            vec![
                json!({"dir": "mux", "kind": "turn_started", "msg": {}}),
                update(
                    "tool_call",
                    json!({"toolCallId":"job","title":"Bash","status":"in_progress","rawInput":{"command":"run-once"}}),
                ),
                update(
                    "tool_call_update",
                    json!({"toolCallId":"job","status":"completed","rawOutput":"receipt-477"}),
                ),
                json!({"dir": "mux", "kind": "turn_error", "msg": {"error":error}}),
            ]
        });
        let (tx, rx) = std::sync::mpsc::channel();
        let mut h = Harness::configured(
            dir,
            script,
            owner(),
            cfg,
            Arc::new(move |line| {
                if line.contains("gap before cache failure") {
                    let _ = tx.send(());
                }
            }),
        );
        h.agents.hold(true);
        {
            let mut inner = h.agents.inner.lock().unwrap();
            inner.system_prompts = true;
            inner.answer_error = Some(error.to_owned());
            inner.events_error = Some("gap before cache failure".into());
        }
        fill(&h.chat, 1200);
        h.connect();
        h.say("user_local", "run one job");
        h.step_to_prompts(1);
        h.agents.push_events("s1", vec![]);
        rx.recv_timeout(WAIT).expect("the reader observed the gap");
        h.agents.inner.lock().unwrap().events_error = None;
        h.agents.hold(false);
        h.settle();
        let inner = h.agents.inner.lock().unwrap();
        assert_eq!(markers(&sans_now(&inner.prompts[0])).len(), 3);
        assert_eq!(inner.prompt_ids.len(), 1, "replayed after {error}");
        drop(inner);
        assert_eq!(
            h.log()
                .iter()
                .filter(|(k, v)| k == "echo" && v.contains("receipt-477"))
                .count(),
            1
        );
    }
}

#[test]
fn a_four_breakpoint_refusal_reruns_the_turn_without_the_marker_and_later_turns_skip_it() {
    let lines = Arc::new(Mutex::new(Vec::<String>::new()));
    let sink = lines.clone();
    let dir = tempfile::tempdir().unwrap();
    let s = settings(dir.path());
    // The refused request: acpmux records the turn's error, then answers
    // the prompt with it (no reply, no tool call).
    let script: Script = Box::new(|turn, blocks| {
        if turn == 0 {
            vec![
                json!({"dir": "mux", "kind": "turn_started", "msg": {}}),
                json!({"dir": "mux", "kind": "turn_error", "msg": {"error": MARKER_LIMIT}}),
            ]
        } else {
            default_script()(turn, blocks)
        }
    });
    let mut h = Harness::configured(
        dir,
        script,
        owner(),
        s,
        Arc::new(move |l: &str| sink.lock().unwrap().push(l.to_owned())),
    );
    {
        let mut inner = h.agents.inner.lock().unwrap();
        inner.system_prompts = true;
        inner.answer_error = Some(MARKER_LIMIT.into());
    }
    fill(&h.chat, 1_200);
    h.connect();
    h.say("user_local", "one");
    h.settle();
    {
        let inner = h.agents.inner.lock().unwrap();
        assert_eq!(
            inner.prompts.len(),
            2,
            "the refused prompt, then the same turn again"
        );
        // The header's mark, the view's end and the delta's end.
        assert_eq!(markers(&sans_now(&inner.prompts[0])).len(), 3);
        assert!(markers(&sans_now(&inner.prompts[1])).is_empty());
        assert_eq!(
            texts(&sans_now(&inner.prompts[0])),
            texts(&sans_now(&inner.prompts[1]))
        );
        assert_ne!(
            inner.prompt_ids[0], inner.prompt_ids[1],
            "acpmux runs a prompt id once"
        );
    }
    // The second run answered: the reply is posted, not the 400.
    let sends = h.owner.lock().unwrap().sends();
    assert_eq!(sends.len(), 1, "{sends:?}");
    assert!(!sends[0].1.contains("cache_control"), "{sends:?}");
    assert!(
        lines
            .lock()
            .unwrap()
            .iter()
            .any(|l| l.contains("cache_control") && l.contains("without")),
        "{:?}",
        lines.lock().unwrap()
    );
    h.say("user_local", "two");
    h.settle();
    let inner = h.agents.inner.lock().unwrap();
    assert_eq!(inner.prompts.len(), 3);
    assert!(
        markers(&sans_now(&inner.prompts[2])).is_empty(),
        "later turns skip the marker"
    );
}

#[test]
fn each_turn_logs_its_cache_use_for_both_answer_shapes() {
    // Claude Code through acpmux: the whole turn's Anthropic usage.
    let claude = json!({"stopReason": "end_turn", "_meta": {"claude": {"usage": {"input_tokens": 3, "cache_read_input_tokens": 40000, "cache_creation_input_tokens": 900, "output_tokens": 50}}}});
    assert_eq!(
        answer_usage(&claude),
        Some((
            Usage {
                input: 3,
                cache_read: 40_000,
                cache_write: 900,
                output: 50
            },
            "turn total"
        ))
    );
    // codex-acp: ACP `usage` of the turn's last model request (cached input
    // reported as cache reads; OpenAI writes no separate cache-write count).
    let codex = json!({"stopReason": "end_turn", "usage": {"totalTokens": 30063, "inputTokens": 10, "cachedReadTokens": 30000, "outputTokens": 53, "thoughtTokens": 40}});
    assert_eq!(
        answer_usage(&codex),
        Some((
            Usage {
                input: 10,
                cache_read: 30_000,
                cache_write: 0,
                output: 53
            },
            "last request"
        ))
    );
    assert_eq!(answer_usage(&json!({"stopReason": "end_turn"})), None);
    // The turn's host.log line says what the numbers cover.
    let line = optchat_chief::turn::usage_line("turn:optchat:1:2", None, answer_usage(&codex));
    assert!(
        line.contains("last request read 30000 written 0 uncached 10 output 53"),
        "{line}"
    );
}

#[test]
fn the_harness_is_one_setting_for_turns_and_the_compactor() {
    use optchat_chief::host::harness_choice;
    assert_eq!(
        harness_choice(None, None, None),
        ("claude".to_owned(), "claude".to_owned()),
        "our Claude Code adapter on the user's own login, never the subrouter by default"
    );
    assert_eq!(
        harness_choice(Some("codex"), None, None),
        ("codex".to_owned(), "codex".to_owned()),
        "the compactor follows the Chief's harness"
    );
    assert_eq!(
        harness_choice(Some("codex"), Some("claude"), Some("claude-sr")),
        ("codex".to_owned(), "claude-sr".to_owned())
    );
    assert_eq!(
        harness_choice(None, Some("claude"), None),
        ("claude".to_owned(), "claude".to_owned()),
        "MUX_HARNESS still names the turn harness"
    );
}

#[test]
fn a_non_claude_harness_reads_its_instructions_from_agents_md_with_cli_memory_tools() {
    let text = system_text(None, &Tools::Cli("/h/optchat/bin/chief".into()));
    assert!(text.starts_with("You are Chief, an AI agent"));
    assert!(text.contains("`/h/optchat/bin/chief zoom ID N`"), "{text}");
    assert!(text.contains("`/h/optchat/bin/chief date ID`"), "{text}");
    assert!(
        text.contains("`/h/optchat/bin/chief spawn [--cwd DIR] \"task\""),
        "{text}"
    );
    assert!(text.contains("/h/optchat/bin/chief tell ID"), "{text}");
    assert!(!text.contains("MCP server `optchat`"), "{text}");
    assert_eq!(system_text(None, &Tools::Mcp), claude_md(None));
    let dir = tempfile::tempdir().unwrap();
    let paths = optchat_chief::paths::Paths::new(dir.path());
    paths.create().unwrap();
    let setup = optchat_chief::session_dir::SessionSetup {
        exe: "/x/optchat-chief".into(),
        env: Default::default(),
        instructions: None,
        tools: Tools::Cli(paths.bin.join("chief").display().to_string()),
        user_env: Default::default(),
        profile_tool: false,
        chiefs_tool: false,
    };
    optchat_chief::session_dir::write(&paths, &setup).unwrap();
    let agents_md = std::fs::read_to_string(paths.session.join("AGENTS.md")).unwrap();
    assert_eq!(agents_md, system_text(None, &setup.tools));
    assert!(!paths.session.join("CLAUDE.md").exists());
    // The Chief's own tools never wait on an approval: acpmux takes an
    // allow only from the person's app (2026-10-20 stuck turn).
    for name in ["settings.json", "settings.local.json"] {
        let settings: serde_json::Value = serde_json::from_str(
            &std::fs::read_to_string(paths.session.join(".claude").join(name)).unwrap(),
        )
        .unwrap();
        // If cmux MCP is disabled or an older acpmux cannot fold servers,
        // the standalone server must not expose bg_* or team_* to the turn.
        let deny = settings["permissions"]["deny"].as_array().unwrap();
        assert!(deny.iter().any(|v| v == "mcp__acpmux"), "{name}: {deny:?}");
        let allow = settings["permissions"]["allow"].as_array().unwrap();
        for tool in optchat_chief::approval::turn_allowed_tools() {
            assert!(allow.iter().any(|v| v == tool), "{name}: {tool}");
        }
    }
}

#[test]
fn chief_zoom_and_date_answer_from_the_live_memory() {
    use std::process::Command;
    let dir = tempfile::tempdir().unwrap();
    let chat = open_chat(&dir.path().join("chat"));
    chat.append(Kind::User, "hello\nworld").unwrap();
    chat.append(Kind::Talk, "hi").unwrap();
    assert!(chat.wait_idle(None, Some(WAIT)));
    let socket = dir.path().join("tools.sock");
    optchat_chief::tools::serve(&socket, chat.clone()).unwrap();
    let run = |args: &[&str]| {
        let out = Command::new(env!("CARGO_BIN_EXE_optchat-chief"))
            .args(args)
            .arg("--socket")
            .arg(&socket)
            .output()
            .unwrap();
        (
            out.status.success(),
            String::from_utf8_lossy(&out.stdout).into_owned(),
        )
    };
    let (ok, text) = run(&["zoom", "0", "1"]);
    assert!(ok, "{text}");
    assert!(text.contains("hello\nworld"), "{text}");
    let (ok, text) = run(&["date", "0"]);
    assert!(ok, "{text}");
    assert!(text.contains("20"), "a date: {text}");
    let (ok, _) = run(&["zoom", "x", "1"]);
    assert!(!ok, "a bad id fails");
}

/// The durable-sessions lead excludes the Chief's own sessions from quit
/// counts and endAgents by tag: every turn session and every compactor
/// session carries `cmux.chief=<home id>` and `cmux.chief.role`; a child
/// keeps `mux.parent` only.
#[test]
fn the_chiefs_turn_and_compactor_sessions_carry_cmux_chief_and_children_do_not() {
    use optchat_chief::acpmux::{CHIEF_PARTICIPANT_TAG, CHIEF_ROLE_TAG, CHIEF_TAG};
    let mut h = harness_with(settings);
    h.connect();
    h.say("user_local", "hello");
    h.settle();
    {
        let inner = h.agents.inner.lock().unwrap();
        let tags = &inner.specs[0].tags;
        assert_eq!(tags.get(CHIEF_TAG).map(String::as_str), Some("h0me"));
        assert_eq!(tags.get(CHIEF_ROLE_TAG).map(String::as_str), Some("turn"));
        // The Chief's participant id, which acpmux stamps as `fromChief` (#27935).
        assert_eq!(
            tags.get(CHIEF_PARTICIPANT_TAG).map(String::as_str),
            Some(cmux_chief::rules::AGENT_MUX)
        );
        // Plus its names on an approval card (approval_display_tags.rs), never `mux.parent`.
        assert_eq!(tags.len(), 5);
        assert!(!tags.contains_key(cmux_chief::rules::PARENT_TAG));
    }
    let dir = tempfile::tempdir().unwrap();
    let agents = FakeAgents::new(Box::new(|_, _| {
        vec![
            json!({"dir": "mux", "kind": "turn_started", "msg": {}}),
            update(
                "agent_message_chunk",
                json!({"content": {"type": "text", "text": "user: hi"}}),
            ),
            json!({"dir": "mux", "kind": "turn_end", "msg": {"stopReason": "end_turn"}}),
        ]
    }));
    let paths = optchat_chief::paths::Paths::new(&dir.path().join("mux"));
    let spec = optchat_chief::compactor::CompactorSpec {
        work: dir.path().join("work"),
        ..optchat_chief::compactor::compactor_spec(
            &paths,
            &dir.path().join("mux"),
            "claude-sr",
            optchat_chief::acpmux::Family::Claude,
            Some("claude-sonnet-5-5"),
        )
    };
    let home_id = spec.chief.clone();
    assert_eq!(
        home_id,
        optchat_chief::paths::home_id(&dir.path().join("mux"))
    );
    let compactor = optchat_chief::compactor::AcpmuxCompactor::new(agents.clone(), spec, slots());
    let request = optchat_host::CompactRequest {
        imported: false,
        node: optchat_host::NodeId::new(0, 0),
        system: "SYS".into(),
        context: "<chat>\n</chat>".into(),
        step: "STEP".into(),
        cut: None,
    };
    optchat_host::run_node(&compactor, &request).unwrap();
    let tags = agents.inner.lock().unwrap().specs[0].tags.clone();
    assert_eq!(tags.get(CHIEF_TAG), Some(&home_id));
    assert_eq!(
        tags.get(CHIEF_ROLE_TAG).map(String::as_str),
        Some("compactor")
    );
    // A child: no tags at creation; `agents spawn` then sets mux.parent.
    let flags = optchat_chief::cli::Flags::default();
    let child = optchat_chief::agents::child_spec(&flags, "kid", "/tmp");
    assert!(child.tags.is_empty(), "{:?}", child.tags);
}

#[test]
fn the_default_is_the_users_own_login_even_with_a_coderouter_route() {
    use optchat_chief::host::{DEFAULT_HARNESS, default_harness};
    // `MUX_HARNESS` unset in the test process: the child takes the default.
    let flags = optchat_chief::cli::Flags::default();
    if std::env::var_os("MUX_HARNESS").is_none() {
        let child = optchat_chief::agents::child_spec(&flags, "kid", "/tmp");
        assert_eq!(child.harness, DEFAULT_HARNESS);
    }
    // No route configured (acpmux has no claude-cr): the user's own login,
    // never the subrouter even when it is installed.
    let plain = json!({"harnesses": {
        "claude": {"kind": "claude-stdio", "argv": ["/u/bin/claude"]},
        "claude-sr": {"kind": "claude-stdio", "argv": ["/u/bin/sr", "claude", "proxy"]},
    }});
    assert_eq!(default_harness(&plain), "claude");
    let admitted = optchat_chief::harness_gate::admit(&plain, default_harness(&plain)).unwrap();
    assert_eq!(admitted.argv0, "/u/bin/claude");
    // A host may keep the default profile name while wrapping Claude Code in
    // its coordinator and gateway launcher. The exact `claude` profile is
    // still the default Claude adapter even though its argv0 is not `claude`.
    let wrapped = json!({"harnesses": {
        "claude": {
            "kind": "claude-stdio",
            "family": "claude",
            "argv": [
                "/Users/cmux/.local/bin/claude-coord-cap",
                "--autocompact", "/Users/cmux/bin/sr2", "claude2"
            ]
        },
        "claude-sr2": {
            "kind": "claude-stdio",
            "family": "claude-sr2",
            "argv": [
                "/Users/cmux/.local/bin/claude-coord-cap",
                "--autocompact", "/Users/cmux/bin/sr2", "claude2"
            ]
        }
    }});
    let admitted = optchat_chief::harness_gate::admit(&wrapped, "claude").unwrap();
    assert_eq!(admitted.profile, "claude");
    assert_eq!(admitted.argv0, "/Users/cmux/.local/bin/claude-coord-cap");
    assert!(
        optchat_chief::harness_gate::plan(&wrapped, "claude")
            .admitted
            .is_ok()
    );
    let renamed = json!({"harnesses": {
        "wrapped-claude": {
            "kind": "claude-stdio",
            "argv": ["/Users/cmux/.local/bin/claude-coord-cap", "/Users/cmux/bin/sr2", "claude2"]
        }
    }});
    assert!(optchat_chief::harness_gate::admit(&renamed, "claude").is_err());
    // A CodeRouter route acpmux still lists: never the default (Leo: "For
    // cmux next, just rip it out for now then"); asked for by name it runs.
    let routed = json!({"harnesses": {
        "claude": {"kind": "claude-stdio", "argv": ["/u/bin/claude"]},
        "claude-cr": {"kind": "claude-stdio", "argv": ["/u/bin/coderouter", "team-route"]},
        "claude-sr": {"kind": "claude-stdio", "argv": ["/u/bin/sr", "claude", "proxy"]},
    }});
    assert_eq!(default_harness(&routed), "claude");
    let admitted = optchat_chief::harness_gate::admit(&routed, "claude-cr").unwrap();
    assert_eq!(admitted.profile, "claude-cr");
    // A route asked for by name that acpmux could not run: refused with its
    // reason (posted in the Chief chat), never a silent move to another account.
    let down = json!({"harnesses": {
        "claude": {"kind": "claude-stdio", "argv": ["/u/bin/claude"]},
        "claude-cr": {"kind": "claude-stdio", "argv": ["/u/bin/cr", "team-route"],
                      "unavailable": "`cr team-route --version` failed: unknown command"},
    }});
    assert_eq!(default_harness(&down), "claude");
    let refused = optchat_chief::harness_gate::admit(&down, "claude-cr").unwrap_err();
    assert!(
        refused.contains("unavailable") && refused.contains("unknown command"),
        "{refused}"
    );
    let shown = optchat_chief::harness_gate::refusal(&refused);
    assert!(shown.starts_with("refused: "), "{shown}");
    assert!(!shown.contains("Authentication"), "{shown}");
    // The subrouter still answers when it is asked for by name.
    assert_eq!(
        optchat_chief::harness_gate::admit(&routed, "claude-sr")
            .unwrap()
            .profile,
        "claude-sr"
    );
    // Older catalogs replace the failing `sr claude proxy` launcher with a
    // direct Claude profile pointed at the team gateway. That fallback
    // belongs to the adapter, while shared policy stays independent of
    // fleet addresses.
    let legacy_url =
        crate::common::acpx_catalog()["harnesses"]["claude-sr"]["env"]["ANTHROPIC_BASE_URL"]
            .as_str()
            .unwrap()
            .to_owned();
    let routed_fallback = json!({"harnesses": {
        "claude": {
            "kind": "claude-stdio",
            "argv": ["/u/bin/claude"],
            "env": {"ANTHROPIC_BASE_URL": legacy_url}
        }
    }});
    let admitted = optchat_chief::harness_gate::admit(&routed_fallback, "claude-sr").unwrap();
    assert_eq!(admitted.profile, "claude");
    assert_eq!(admitted.argv0, "/u/bin/claude");
    let unrelated_url = json!({"harnesses": {
        "claude": {
            "kind": "claude-stdio",
            "argv": ["/u/bin/claude"],
            "env": {"ANTHROPIC_BASE_URL": "http://router.example.test:31415"}
        }
    }});
    assert!(optchat_chief::harness_gate::admit(&unrelated_url, "claude-sr").is_err());
}

/// Live check 2026-10-04: acpmux records `turn_end` before it answers the
/// prompt, and only the answer carries the usage (Claude Code's
/// `_meta.claude.usage`, codex-acp's ACP `usage`); the turn's host.log line
/// still gets it.
#[test]
fn the_turn_line_reports_the_answers_usage_after_turn_end() {
    for (answer, expected) in [
        (
            json!({"stopReason": "end_turn", "usage": {"inputTokens": 10, "cachedReadTokens": 30000, "outputTokens": 53}}),
            "last request read 30000 written 0 uncached 10 output 53",
        ),
        (
            json!({"stopReason": "end_turn", "_meta": {"claude": {"usage": {"input_tokens": 2, "cache_read_input_tokens": 64893, "cache_creation_input_tokens": 11084, "output_tokens": 5}}}}),
            "turn total read 64893 written 11084 uncached 2 output 5",
        ),
    ] {
        let lines = Arc::new(Mutex::new(Vec::<String>::new()));
        let sink = lines.clone();
        let dir = tempfile::tempdir().unwrap();
        let s = settings(dir.path());
        let mut h = Harness::configured(
            dir,
            default_script(),
            owner(),
            s,
            Arc::new(move |l: &str| sink.lock().unwrap().push(l.to_owned())),
        );
        {
            let mut inner = h.agents.inner.lock().unwrap();
            inner.answer = Some(answer);
            inner.answer_delay = Some(std::time::Duration::from_millis(300));
        }
        h.connect();
        h.say("user_local", "hello");
        h.settle();
        let lines = lines.lock().unwrap();
        assert!(
            lines
                .iter()
                .any(|l| l.contains(" cache: ") && l.contains(expected)),
            "{expected}: {lines:?}"
        );
    }
}

/// The family (layout, isolation, cache key) comes from acpmux's harness
/// metadata, never from the harness's name: a `claude-*` name that runs
/// codex-acp is codex, and a Claude Code harness named anything is Claude.
#[test]
fn the_harness_family_comes_from_acpmuxs_metadata_not_the_name() {
    use optchat_chief::acpmux::{Family, harness_family};
    let answer = json!({"harnesses": {
        "claude-sr": {"kind": "claude-stdio", "argv": ["sr", "claude", "proxy"], "family": "claude"},
        "codex": {"argv": ["/u/.local/share/cmux-acp/current/bin/codex-acp"], "family": "codex"},
        "claude-router": {"argv": ["/opt/bin/codex-acp"], "family": "codex"},
        "work": {"kind": "claude-stdio", "argv": ["/opt/cc"]},
        "cx": {"argv": ["/opt/bin/codex-acp", "--profile", "x"]},
        "pi": {"argv": ["pi-acp"], "family": "pi"},
    }});
    for (name, family) in [
        ("claude-sr", Family::Claude),
        ("codex", Family::Codex),
        ("claude-router", Family::Codex),
        ("work", Family::Claude),
        ("cx", Family::Codex),
        ("pi", Family::Other),
    ] {
        assert_eq!(harness_family(&answer, name), Ok(family), "{name}");
    }
    let missing = harness_family(&answer, "claude").unwrap_err();
    assert!(missing.contains("claude"), "{missing}");
}

/// A codex turn session gets the Chief's stable turn cache key through the
/// turn preset's env (the cmux codex fork sends it as `prompt_cache_key`),
/// with or without the isolation; a Claude turn keeps its system prompt and
/// no key; another harness without isolation needs no preset.
#[test]
fn a_codex_turn_preset_carries_the_chiefs_turn_cache_key() {
    use optchat_chief::acpmux::Family;
    use optchat_chief::host::turn_preset;
    let dir = tempfile::tempdir().unwrap();
    let home = dir.path().join("mux");
    let paths = optchat_chief::paths::Paths::new(&home);
    let id = optchat_chief::paths::home_id(&home);
    let key = format!("optchat-{id}-turn");
    let codex = turn_preset(&paths, &home, "codex", Family::Codex, true, "SYS").unwrap();
    assert_eq!(codex.name, format!("optchat-chief-codex-{id}"));
    assert_eq!(codex.env["CODEX_PROMPT_CACHE_KEY"], key);
    assert_eq!(codex.env["CODEX_ACP_PROMPT_SUGGESTIONS"], "false");
    // An isolated codex turn runs on the Chief's own CODEX_HOME, whose config
    // turns codex's native subagents off: the Chief's subagents are `chief
    // spawn` sessions (live proof subp3: a codex Chief answered "use spawn"
    // with its own spawn_agent, and no cmux subagent started).
    assert_eq!(
        codex.env.get("CODEX_HOME").map(std::path::PathBuf::from),
        Some(paths.turn_codex.clone())
    );
    assert!(
        codex.args.is_empty(),
        "the preset args allowlist is untouched"
    );
    assert_eq!(codex.system_prompt, None);
    let bare = turn_preset(&paths, &home, "codex", Family::Codex, false, "SYS").unwrap();
    // cmux, its folded acpmux server and agent memory in a turn (cx-4a5w2),
    // and in cmux only the Chief's cmux tools (no code mode).
    assert_eq!(
        bare.env,
        std::collections::BTreeMap::from([
            (
                "ACPMUX_AGENT_TOOL_SERVERS".to_owned(),
                "cmux,acpmux,cmux-agent-memory".to_owned()
            ),
            (
                "CMUX_CHIEF_ENGINE".to_owned(),
                optchat_chief::engine::path(&home).display().to_string(),
            ),
            (
                "CMUX_MCP_TOOLS".to_owned(),
                optchat_chief::session_dir::CHIEF_CMUX_TOOLS.join(","),
            ),
            (
                "CODEX_ACP_PROMPT_SUGGESTIONS".to_owned(),
                "false".to_owned()
            ),
            ("CODEX_PROMPT_CACHE_KEY".to_owned(), key),
        ])
    );
    let claude = turn_preset(&paths, &home, "claude-sr", Family::Claude, false, "SYS").unwrap();
    assert_eq!(claude.system_prompt.as_deref(), Some("SYS"));
    assert!(!claude.env.contains_key("CODEX_PROMPT_CACHE_KEY"));
    assert!(!claude.env.contains_key("CODEX_ACP_PROMPT_SUGGESTIONS"));
    // claude-sr: one sticky subrouter account per Chief (subrouter PR 511),
    // so a turn reads the prompt cache the previous turn wrote.
    assert_eq!(
        claude.env.get("SUBROUTER_SESSION_KEY").map(String::as_str),
        Some(format!("optchat-{id}-turn").as_str())
    );
    // acpmux sends that key as X-Subrouter-Session on every route (sr2 too).
    assert_eq!(
        claude
            .env
            .get("SUBROUTER_SESSION_HEADER")
            .map(String::as_str),
        Some("1")
    );
    assert_eq!(
        turn_preset(&paths, &home, "pi", Family::Other, false, "SYS"),
        None
    );
    let other = turn_preset(&paths, &home, "gemini", Family::Other, true, "SYS").unwrap();
    assert_eq!(other.name, format!("optchat-chief-other-{id}"));
    assert!(other.args.is_empty(), "{:?}", other.args);
    assert_eq!(other.system_prompt, None);
    assert_eq!(
        other.env["ACPMUX_AGENT_TOOL_SERVERS"],
        "cmux,acpmux,cmux-agent-memory"
    );
    assert_eq!(
        other.env["CMUX_MCP_TOOLS"],
        optchat_chief::session_dir::CHIEF_CMUX_TOOLS.join(",")
    );
    assert!(!other.env.contains_key("CLAUDE_CODE_DISABLE_CLAUDE_MDS"));
    assert!(!other.env.contains_key("CLAUDE_CODE_AUTO_MODE_SERVER"));
    assert!(!other.env.contains_key("SUBROUTER_SESSION_KEY"));
    assert!(!other.env.contains_key("CODEX_HOME"));
    assert!(!other.env.contains_key("CODEX_PROMPT_CACHE_KEY"));
}

/// A plain `claude` turn signs in with the user's own Claude login. That
/// login is found through the user's Claude home: with `CLAUDE_CONFIG_DIR`
/// pointed at an empty directory, Claude Code reports `loggedIn: false`
/// (checked 2026-10-08 with `claude auth status`), so an isolated turn
/// preset must not set it. Isolation stays: no auto-memory, no CLAUDE.md
/// files (the preset's system prompt carries the instructions), and the
/// session directory's project settings (no hooks, denied tools).
#[test]
fn an_isolated_claude_turn_keeps_the_users_login() {
    use optchat_chief::acpmux::Family;
    use optchat_chief::host::turn_preset;
    let dir = tempfile::tempdir().unwrap();
    let home = dir.path().join("mux");
    let paths = optchat_chief::paths::Paths::new(&home);
    for harness in ["claude", "claude-sr"] {
        let preset = turn_preset(&paths, &home, harness, Family::Claude, true, "SYS").unwrap();
        assert!(
            !preset.env.contains_key("CLAUDE_CONFIG_DIR"),
            "{harness}: {:?}",
            preset.env
        );
        assert_eq!(preset.env["CLAUDE_CODE_DISABLE_AUTO_MEMORY"], "1");
        assert_eq!(preset.env["CLAUDE_CODE_DISABLE_CLAUDE_MDS"], "1");
        assert_eq!(preset.system_prompt.as_deref(), Some("SYS"));
    }
    let codex = turn_preset(&paths, &home, "codex", Family::Codex, true, "SYS").unwrap();
    assert!(
        !codex.env.contains_key("CLAUDE_CONFIG_DIR"),
        "{:?}",
        codex.env
    );
}

/// The reference's Claude Code path: Chief turns and compactor nodes load
/// no user settings, user MCP servers, user skills or slash commands
/// (`--setting-sources project` or `project,local` for turns, and
/// `--disable-slash-commands`; checked on Claude
/// Code 2.1.287: a user MCP server and a user skill leave the session's
/// init, the session directory's .mcp.json and denied tools stay).
/// Subagents keep the user's environment: they do real work.
#[test]
fn turns_and_the_compactor_load_no_user_settings_but_subagents_do() {
    use optchat_chief::acpmux::Family;
    use optchat_chief::host::{subagent_preset, turn_preset};
    let dir = tempfile::tempdir().unwrap();
    let home = dir.path().join("mux");
    let paths = optchat_chief::paths::Paths::new(&home);
    let isolated = ["--setting-sources", "project", "--disable-slash-commands"];
    for harness in ["claude", "claude-sr"] {
        let turn = turn_preset(&paths, &home, harness, Family::Claude, true, "SYS").unwrap();
        // An allowlist of built-ins (checked on Claude Code 2.1.287: the
        // session's init lists exactly these built-ins), so a built-in a
        // later Claude Code adds is not offered to a turn. ToolSearch loads
        // the cmux MCP tools that wait behind it (cx-l0vf8).
        assert_eq!(
            turn.args,
            [
                "--setting-sources",
                "project,local",
                "--tools",
                "Bash,Read,Edit,Write,WebFetch,WebSearch,ToolSearch,Skill"
            ],
            "{harness}"
        );
    }
    for preset in
        optchat_chief::compactor::compactor_presets(&paths, &home, "claude", Family::Claude)
    {
        for word in isolated {
            assert!(
                preset.args.iter().any(|a| a == word),
                "{}: {:?}",
                preset.name,
                preset.args
            );
        }
    }
    let sub = subagent_preset(
        &paths,
        &home,
        "optchat-sub-x".into(),
        "claude",
        Family::Claude,
        true,
        "SUB",
        &Default::default(),
    );
    // Only the deny list (tests/subagent_preset_tools.rs): no setting-source limit.
    for word in isolated {
        assert!(!sub.args.iter().any(|a| a == word), "{:?}", sub.args);
    }
    assert!(!sub.env.contains_key("CLAUDE_CODE_DISABLE_CLAUDE_MDS"));
}

/// A turn that loads no user setting source still gets the env of the
/// user's Claude Code settings (the user's API route, for one: a Mac whose
/// subrouter route lives only in ~/.claude/settings.json). The session's own
/// env wins over it.
#[test]
fn the_session_settings_carry_the_users_settings_env() {
    use optchat_chief::prompt::Tools;
    use optchat_chief::session_dir::{SessionSetup, settings_json, user_settings_env};
    let dir = tempfile::tempdir().unwrap();
    let claude_home = dir.path().join("claude-home");
    std::fs::create_dir_all(&claude_home).unwrap();
    std::fs::write(
        claude_home.join("settings.json"),
        r#"{"env": {"ANTHROPIC_BASE_URL": "http://router:31415", "PATH": "/user/bin", "N": 3}, "hooks": {}}"#,
    )
    .unwrap();
    let user_env = user_settings_env(&claude_home);
    assert_eq!(
        user_env.get("ANTHROPIC_BASE_URL").map(String::as_str),
        Some("http://router:31415")
    );
    assert!(!user_env.contains_key("N"), "string values only");
    assert!(user_settings_env(&dir.path().join("none")).is_empty());
    let paths = optchat_chief::paths::Paths::new(&dir.path().join("mux"));
    let setup = SessionSetup {
        exe: "/x/optchat-chief".into(),
        env: [("PATH".to_owned(), "/ours".to_owned())].into(),
        instructions: None,
        tools: Tools::Mcp,
        user_env,
        profile_tool: false,
        chiefs_tool: false,
    };
    let settings = settings_json(&setup, &paths, &[]);
    assert_eq!(settings["env"]["ANTHROPIC_BASE_URL"], "http://router:31415");
    assert_eq!(
        settings["env"]["PATH"],
        format!("{}:/ours", paths.bin.display()),
        "the session's own env wins"
    );
}

/// The session's project settings may hold the user's settings env (an
/// API token among it): both settings files are the user's alone (0600);
/// the copy happens only on a macOS host (the user's own Mac, never a Linux
/// VM or dev backend image) and `OPTCHAT_COPY_USER_ENV=0` turns it off.
#[test]
fn the_session_settings_files_are_private_and_the_copy_is_gated() {
    use optchat_chief::prompt::Tools;
    use optchat_chief::session_dir::{SessionSetup, copy_user_env_allowed, write};
    use std::os::unix::fs::PermissionsExt;
    let dir = tempfile::tempdir().unwrap();
    let paths = optchat_chief::paths::Paths::new(&dir.path().join("mux"));
    paths.create().unwrap();
    let setup = SessionSetup {
        exe: "/x/optchat-chief".into(),
        env: Default::default(),
        instructions: None,
        tools: Tools::Mcp,
        user_env: [("ANTHROPIC_AUTH_TOKEN".to_owned(), "t".to_owned())].into(),
        profile_tool: false,
        chiefs_tool: false,
    };
    write(&paths, &setup).unwrap();
    for name in ["settings.json", "settings.local.json"] {
        let file = paths.session.join(".claude").join(name);
        let mode = std::fs::metadata(&file).unwrap().permissions().mode() & 0o777;
        assert_eq!(mode, 0o600, "{name}: {mode:o}");
    }
    assert!(!copy_user_env_allowed(Some("0")));
    assert_eq!(copy_user_env_allowed(None), cfg!(target_os = "macos"));
    assert_eq!(copy_user_env_allowed(Some("1")), cfg!(target_os = "macos"));
}

/// No Chief project settings file carries a key Claude Code applies to the
/// whole store: turns, subagents and compactor slots run on the user's own
/// Claude home, and `cleanupPeriodDays: 2` in a turn's project settings made
/// every Chief turn delete the user's other chats' transcripts older than 2
/// days (Claude Code's retention sweep walks every project of the store).
/// The isolated configuration, a store of the Chief's own, keeps its
/// retention.
#[test]
fn chief_project_settings_never_set_the_stores_retention() {
    use optchat_chief::compactor::compactor_settings_with;
    use optchat_chief::session_dir::{
        PROJECT_SETTINGS_STORE_WIDE_KEYS, SessionSetup, claude_settings, write, write_subagent,
    };
    let dir = tempfile::tempdir().unwrap();
    let paths = optchat_chief::paths::Paths::new(&dir.path().join("mux"));
    paths.create().unwrap();
    let setup = SessionSetup {
        exe: "/x/optchat-chief".into(),
        env: Default::default(),
        instructions: None,
        tools: Tools::Mcp,
        user_env: Default::default(),
        profile_tool: false,
        chiefs_tool: false,
    };
    write(&paths, &setup).unwrap();
    write_subagent(&paths, &setup, "subagent").unwrap();
    let read = |path: std::path::PathBuf| -> Value {
        serde_json::from_str(&std::fs::read_to_string(&path).unwrap()).unwrap()
    };
    let mut project: Vec<(String, Value)> = Vec::new();
    for cwd in [&paths.session, &paths.subagent] {
        for name in ["settings.json", "settings.local.json"] {
            let file = cwd.join(".claude").join(name);
            project.push((file.display().to_string(), read(file)));
        }
    }
    for ttl in [CacheTtl::OneHour, CacheTtl::FiveMinutes] {
        for ours in [false, true] {
            project.push((
                format!("compactor slot ({ttl:?}, {ours})"),
                compactor_settings_with(ttl, ours),
            ));
        }
    }
    for (what, settings) in &project {
        for key in PROJECT_SETTINGS_STORE_WIDE_KEYS {
            assert!(settings.get(key).is_none(), "{what} sets {key}: {settings}");
        }
    }
    let isolated = read(paths.claude_config.join("settings.json"));
    assert_eq!(isolated, claude_settings());
    assert!(isolated["cleanupPeriodDays"].as_u64().is_some());
}

/// Taelin: "opus 5.5 medium is the one I use, it scores better". Turns run
/// at medium effort on both engines unless `OPTCHAT_CHIEF_EFFORT` names
/// another; on acpmux a harness of another family keeps its own default
/// (its effort names are not known).
#[test]
fn turns_run_at_medium_effort_on_both_engines() {
    use optchat_chief::acpmux::Family;
    use optchat_chief::effort::{native_effort, turn_effort};
    assert_eq!(turn_effort(None, Family::Claude).as_deref(), Some("medium"));
    assert_eq!(turn_effort(None, Family::Codex).as_deref(), Some("medium"));
    assert_eq!(turn_effort(None, Family::Other), None);
    assert_eq!(
        turn_effort(Some("high".into()), Family::Other).as_deref(),
        Some("high")
    );
    assert_eq!(native_effort(None), "medium");
    assert_eq!(native_effort(Some("high".into())), "high");
    // The turn session gets the setting's effort.
    let mut h = harness_with(settings);
    h.connect();
    h.say("user_local", "hello");
    h.settle();
    let inner = h.agents.inner.lock().unwrap();
    assert_eq!(inner.specs[0].effort.as_deref(), Some("medium"));
}

/// Section 8 for a view of any size: our one marker sits at the end of the
/// stable older part of the view (a line end on a fixed grid, counted from
/// the view's start), and the next turn's request has a block boundary at
/// that same offset with the same bytes before it, so the API's lookback
/// from the next marker reads it. Measured 2026-10-06 on cmux-lawrence-2: a
/// small view had no marker, and each turn wrote the whole view again
/// (~8,000 tokens) while 90% of it was unchanged.
#[test]
fn the_next_turn_repeats_the_whole_last_input_and_marks_its_ends_within_the_lookback() {
    let mut h = harness_with(settings);
    h.agents.inner.lock().unwrap().system_prompts = true;
    fill(&h.chat, 120);
    h.connect();
    h.say("user_local", "one");
    h.settle();
    h.say("user_local", "two");
    h.settle();
    let inner = h.agents.inner.lock().unwrap();
    assert_eq!(inner.prompts.len(), 2);
    let (a, b) = (
        texts(&sans_now(&inner.prompts[0])),
        texts(&sans_now(&inner.prompts[1])),
    );
    // Spec 5a: nothing before the last delta's end changes, so the first
    // turn's input is a prefix of the second's, block for block, and the
    // provider reads it from the first turn's last mark.
    assert_eq!(b[..a.len()], a[..]);
    let (ma, mb) = (
        markers(&sans_now(&inner.prompts[0])),
        markers(&sans_now(&inner.prompts[1])),
    );
    assert_eq!(
        ma.len(),
        3,
        "the header, the view's end and the delta's end"
    );
    assert_eq!(ma[2], a.len() - 1, "the first input's end is marked");
    // The second turn marks the same view end, the first turn's end (the
    // exact entry it wrote: Bedrock has no look-back) and its own end.
    assert_eq!(mb.len(), 3, "marks {ma:?} then {mb:?}");
    assert_eq!(mb[..2], ma[1..], "the view's end and the first input's end");
    assert_eq!(mb[2], b.len() - 1, "and its own end");
}

/// The Chief's own codex (the cmux codex fork, which reads the Chief's
/// `CODEX_PROMPT_CACHE_KEY`; the user's PATH codex may be upstream, which
/// ignores it and never reads the view back): installed at
/// `paths.codex_bin`, it is the `CODEX_PATH` codex-acp runs in every codex
/// turn and compactor session. Not installed: no CODEX_PATH, the PATH codex.
#[test]
fn codex_sessions_run_the_chiefs_own_codex_when_installed() {
    use optchat_chief::acpmux::Family;
    use optchat_chief::compactor::compactor_presets;
    use optchat_chief::host::turn_preset;
    let dir = tempfile::tempdir().unwrap();
    let home = dir.path().join("mux");
    let paths = optchat_chief::paths::Paths::new(&home);
    let turn = turn_preset(&paths, &home, "codex", Family::Codex, true, "SYS").unwrap();
    assert!(
        !turn.env.contains_key("CODEX_PATH"),
        "not installed: PATH codex"
    );
    std::fs::create_dir_all(paths.codex_bin.parent().unwrap()).unwrap();
    std::fs::write(&paths.codex_bin, "#!/bin/sh\n").unwrap();
    let want = paths.codex_bin.display().to_string();
    let turn = turn_preset(&paths, &home, "codex", Family::Codex, true, "SYS").unwrap();
    assert_eq!(turn.env.get("CODEX_PATH"), Some(&want));
    let bare = turn_preset(&paths, &home, "codex", Family::Codex, false, "SYS").unwrap();
    assert_eq!(bare.env.get("CODEX_PATH"), Some(&want));
    for slot in compactor_presets(&paths, &home, "codex", Family::Codex) {
        assert_eq!(slot.env.get("CODEX_PATH"), Some(&want), "{}", slot.name);
        assert_eq!(slot.env["CODEX_ACP_PROMPT_SUGGESTIONS"], "false");
    }
    let claude = turn_preset(&paths, &home, "claude-sr", Family::Claude, true, "SYS").unwrap();
    assert!(!claude.env.contains_key("CODEX_PATH"));
}

/// Lawrence 2026-10-09: "ensure the subagents are the ACP subagents so it
/// will be visible in the cmux UI". A Chief turn can start a subagent only
/// with `spawn` (an acpmux session with its own workspace): Claude Code's
/// Task/Agent tools are not offered, and an isolated codex turn runs with
/// codex's native subagents off. This test fails if either comes back.
#[test]
fn a_chief_turn_starts_subagents_only_through_spawn() {
    use optchat_chief::acpmux::Family;
    use optchat_chief::host::{TURN_TOOLS, turn_isolation_args, turn_preset};
    for native in ["Task", "Agent"] {
        assert!(
            !TURN_TOOLS.contains(&native),
            "{native} must stay out of TURN_TOOLS"
        );
    }
    let args = turn_isolation_args();
    let tools = args
        .iter()
        .position(|a| a == "--tools")
        .and_then(|k| args.get(k + 1))
        .expect("an isolated Claude turn passes an explicit tool allowlist");
    assert!(
        tools.split(',').all(|t| t != "Task" && t != "Agent"),
        "{tools}"
    );
    let dir = tempfile::tempdir().unwrap();
    let home = dir.path().join("mux");
    let paths = optchat_chief::paths::Paths::new(&home);
    let codex = turn_preset(&paths, &home, "codex", Family::Codex, true, "SYS").unwrap();
    assert_eq!(
        codex.env.get("CODEX_HOME").map(std::path::PathBuf::from),
        Some(paths.turn_codex.clone()),
        "an isolated codex turn runs on the Chief's own CODEX_HOME"
    );
    let config: toml::Table = optchat_chief::codex_home::codex_turn_config(None)
        .unwrap()
        .parse()
        .unwrap();
    assert_eq!(
        config["features"]["multi_agent"].as_bool(),
        Some(false),
        "codex native subagents stay off on Chief turns"
    );
}

/// DEV and NIGHTLY app builds bundle the cmux codex fork next to the brain
/// host (`Resources/bin/chief-codex/codex`): without a copy in the Chief
/// home, the Chief runs the bundled one. The Chief home's copy wins.
#[test]
fn the_bundled_codex_is_the_fallback_for_the_chiefs_own_codex() {
    use optchat_chief::codex_home::chief_codex_in;
    let dir = tempfile::tempdir().unwrap();
    let paths = optchat_chief::paths::Paths::new(&dir.path().join("mux"));
    let exe_dir = dir.path().join("Resources").join("bin");
    assert_eq!(
        chief_codex_in(&paths, &exe_dir),
        None,
        "neither: PATH codex"
    );
    let bundled = exe_dir.join("chief-codex").join("codex");
    std::fs::create_dir_all(bundled.parent().unwrap()).unwrap();
    std::fs::write(&bundled, "#!/bin/sh\n").unwrap();
    assert_eq!(chief_codex_in(&paths, &exe_dir), Some(bundled));
    std::fs::create_dir_all(paths.codex_bin.parent().unwrap()).unwrap();
    std::fs::write(&paths.codex_bin, "#!/bin/sh\n").unwrap();
    assert_eq!(
        chief_codex_in(&paths, &exe_dir),
        Some(paths.codex_bin.clone()),
        "the Chief home's copy wins"
    );
}

/// cosmic-gray 2026-10-14 (cg-steward): a Chief whose engine.json picks
/// `claude-sr`, on a machine with no `claude` login of its own, compacted on
/// `claude` and every node failed "not signed in". With no compactor harness
/// set, the compactor follows the turns' engine harness when it is a Claude
/// one; a codex engine still compacts on a Claude route, and a set compactor
/// harness wins.
#[test]
fn the_compactor_follows_the_engines_claude_harness() {
    use optchat_chief::engine::EngineChoice;
    use optchat_chief::host::compactor_harness_for;
    let answer = json!({"harnesses": {
        "claude": {"kind": "claude-stdio", "argv": ["/u/bin/claude"]},
        "claude-sr": {"kind": "claude-stdio", "argv": ["/u/bin/sr", "claude", "proxy"]},
        "codex": {"argv": ["/u/.local/share/cmux-acp/current/bin/codex-acp"], "family": "codex"},
    }});
    let engine = |harness: Option<&str>| EngineChoice {
        harness: harness.map(str::to_owned),
        ..EngineChoice::default()
    };
    for (set, engine_harness, turn, compactor) in [
        (None, Some("claude-sr"), "claude", "claude-sr"),
        (None, None, "claude", "claude"),
        (None, Some("codex"), "claude", "claude"),
        (None, Some("codex"), "claude-sr", "claude-sr"),
        (None, None, "codex", "claude"),
        (Some("codex"), Some("claude-sr"), "claude", "codex"),
    ] {
        assert_eq!(
            compactor_harness_for(&answer, set, turn, &engine(engine_harness)),
            compactor,
            "set {set:?}, engine.json harness {engine_harness:?}, host turn {turn}"
        );
    }
}

/// Spec 5a.2: a block once sent is sent again byte for byte. A user entry
/// logged right after a turn's messages (a turn that logged no reply, then
/// an approval answer or a resume note) must not join the last turn's last
/// block: the next turn's input starts with the whole last input.
#[test]
fn a_user_entry_right_after_the_last_turns_messages_keeps_its_input_a_prefix() {
    let silent: Script = Box::new(|_, _| {
        vec![
            json!({"dir": "mux", "kind": "turn_started", "msg": {}}),
            json!({"dir": "mux", "kind": "turn_end", "msg": {}}),
        ]
    });
    let dir = tempfile::tempdir().unwrap();
    let s = settings(dir.path());
    let mut h = Harness::configured(dir, silent, owner(), s, Arc::new(|_: &str| {}));
    h.agents.inner.lock().unwrap().system_prompts = true;
    fill(&h.chat, 120);
    h.connect();
    h.say("user_local", "one");
    h.settle();
    h.chat.append(Kind::User, "yes").unwrap();
    h.say("user_local", "two");
    h.settle();
    let inner = h.agents.inner.lock().unwrap();
    assert_eq!(inner.prompts.len(), 2);
    let (a, b) = (
        texts(&sans_now(&inner.prompts[0])),
        texts(&sans_now(&inner.prompts[1])),
    );
    assert_eq!(b[..a.len()], a[..], "the first turn's input is a prefix");
}

#[test]
fn a_failed_turn_closes_its_messages_so_the_next_turn_answers_only_the_new_one() {
    // 2026-10-18: "can u make some subagents" failed on 10-08 ("(turn
    // failed: ...)" posted); a "hi" ten days later got the answer to it,
    // because the memory log still showed the old request as open.
    const ERROR: &str = "agent process closed (claude): No conversation found with session ID: x";
    let script: Script = Box::new(|turn, blocks| {
        if turn == 0 {
            vec![
                json!({"dir": "mux", "kind": "turn_started", "msg": {}}),
                json!({"dir": "mux", "kind": "turn_error", "msg": {"error": ERROR}}),
            ]
        } else {
            default_script()(turn, blocks)
        }
    });
    let mut h = Harness::new(script);
    h.agents.inner.lock().unwrap().answer_error = Some(ERROR.into());
    h.connect();
    h.say("user_local", "can u make some subagents");
    h.settle();
    let sends = h.owner.lock().unwrap().sends();
    assert_eq!(sends.len(), 1, "{sends:?}");
    assert!(
        sends[0].1.contains("turn failed"),
        "the failure is posted: {sends:?}"
    );
    // The memory log: the request, then the note that closes it.
    let log = h.log();
    let asked = log
        .iter()
        .position(|(_, t)| t == "can u make some subagents")
        .expect("the request is logged");
    let note = log
        .iter()
        .position(|(k, t)| k == "note" && t.starts_with("the turn failed ("))
        .unwrap_or_else(|| panic!("no failure note: {log:?}"));
    assert!(note > asked, "{log:?}");
    assert!(log[note].1.contains("answer only messages after this note"));
    h.say("user_local", "hi");
    h.settle_posts();
    let sends = h.owner.lock().unwrap().sends();
    assert_eq!(sends.len(), 2, "{sends:?}");
    assert_eq!(sends[1].1, "answer 1");
    // The next turn's input shows the old request closed before the new one.
    let inner = h.agents.inner.lock().unwrap();
    let input = texts(inner.prompts.last().unwrap()).join("");
    let closed = input
        .find("note: the turn failed (")
        .unwrap_or_else(|| panic!("{input}"));
    let hi = input
        .rfind("|user: hi")
        .unwrap_or_else(|| panic!("{input}"));
    assert!(closed < hi, "{input}");
}

/// acpmux's built-in Chief turn presets set the same cmux tool allowlist
/// (`agent_tools::CHIEF_TURN_TOOLS`) as this crate's own presets; the two
/// workspaces share no crate, so the source pins them equal.
#[test]
fn acpmux_built_in_turns_allow_the_same_cmux_tools() {
    const ACPMUX: &str = include_str!("../../../../cmux-tui/crates/acpmux/src/agent_tools.rs");
    let start = ACPMUX
        .find("pub const CHIEF_TURN_TOOLS: &str = \"")
        .expect("acpmux defines CHIEF_TURN_TOOLS");
    let rest = &ACPMUX[start..];
    let rest = &rest[rest.find('"').unwrap() + 1..];
    let literal = &rest[..rest.find('"').unwrap()];
    // A Rust string continuation (`\` at a line end) drops the newline and
    // the next line's leading spaces.
    let names: Vec<&str> = literal
        .split(',')
        .map(|name| name.trim_start_matches(|c: char| c == '\\' || c.is_whitespace()))
        .map(|name| name.trim_end_matches(|c: char| c == '\\' || c.is_whitespace()))
        .collect();
    assert_eq!(names, optchat_chief::session_dir::CHIEF_CMUX_TOOLS);
}
