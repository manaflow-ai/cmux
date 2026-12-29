use super::*;
use crate::cli::command::{Cli, Command};
use clap::Parser;

#[test]
fn parses_single_multi_and_stdin_tail_and_wait_any() -> Result<()> {
    let single = Cli::try_parse_from(["acpmux", "tail", "s1", "-n", "10", "-f"])?;
    let Some(Command::Tail(args)) = single.command else {
        bail!("expected Tail");
    };
    assert_eq!(args.sessions, vec!["s1"]);
    assert_eq!(args.last, 10);
    assert!(args.follow);

    let multi =
        Cli::try_parse_from(["acpmux", "session", "tail", "s1", "host-a/s2", "--since", "seen"])?;
    let Some(Command::Session(crate::cli::command_session::SessionCmd::Tail(sargs))) =
        multi.command
    else {
        bail!("expected Session(Tail)");
    };
    assert_eq!(sargs.sessions, vec!["s1", "host-a/s2"]);
    assert_eq!(sargs.since.as_deref(), Some("seen"));

    let dash = Cli::try_parse_from(["acpmux", "tail", "-", "-n", "5"])?;
    let Some(Command::Tail(dargs)) = dash.command else {
        bail!("expected Tail");
    };
    assert_eq!(dargs.sessions, vec!["-"]);
    assert_eq!(dargs.last, 5);

    let wait_any = Cli::try_parse_from(["acpmux", "wait", "-", "--any"])?;
    let Some(Command::Wait { sessions, all, any, .. }) = wait_any.command else {
        bail!("expected Wait");
    };
    assert_eq!(sessions, vec!["-"]);
    assert!(!all);
    assert!(any);

    assert!(Cli::try_parse_from(["acpmux", "wait", "s1", "--any", "--all"]).is_err());
    Ok(())
}

#[test]
fn validates_batch_tail_flag_constraints() -> Result<()> {
    validate_batch_tail_flags(1, true, Some("42"))?;
    validate_batch_tail_flags(3, false, None)?;
    validate_batch_tail_flags(3, false, Some("seen"))?;
    assert!(validate_batch_tail_flags(2, true, None).is_err());
    assert!(validate_batch_tail_flags(2, false, Some("42")).is_err());
    assert!(validate_batch_tail_flags(2, false, Some("sid-1:10")).is_err());
    Ok(())
}

#[test]
fn formats_tail_batch_items_for_ok_truncated_and_error() {
    let ok = tail_batch_item("s1", Ok(("sid-1".into(), vec![json!({"seq": 7})], false)));
    assert_eq!(ok["session"], json!("s1"));
    assert_eq!(ok["ok"], json!(true));
    assert_eq!(ok["sessionId"], json!("sid-1"));
    assert!(ok.get("truncated").is_none());
    assert_eq!(ok["events"], json!([{"seq": 7}]));

    let trunc = tail_batch_item("s2", Ok(("sid-2".into(), vec![json!({"seq": 1})], true)));
    assert_eq!(trunc["ok"], json!(true));
    assert_eq!(trunc["truncated"], json!(true));

    let err = tail_batch_item("gone", Err("not found".into()));
    assert_eq!(err["session"], json!("gone"));
    assert_eq!(err["ok"], json!(false));
    assert_eq!(err["error"], json!("not found"));
}

#[test]
fn bounded_event_sink_stops_at_byte_budget_and_marks_truncated() -> Result<()> {
    let mut out = crate::session_tail::Out::new(
        "sid-1",
        false,
        crate::session_tail::BoundedEventSink::new(64),
    );
    let flow = out.events(vec![
        json!({"seq": 1, "text": "a"}),
        json!({"seq": 2, "text": "this second event pushes past the 64 byte budget"}),
        json!({"seq": 3, "text": "never reached"}),
    ])?;
    assert_eq!(flow, Flow::Stop);
    let (events, used, truncated) = out.into_writer().into_parts();
    assert_eq!(events.len(), 1);
    assert_eq!(events[0]["seq"], json!(1));
    assert!(used <= 64);
    assert!(truncated);
    Ok(())
}

#[test]
fn parses_tail_kind_contains_and_compact_flags() -> Result<()> {
    let parsed = Cli::try_parse_from([
        "acpmux",
        "tail",
        "s1",
        "s2",
        "--kind",
        "user_message,turn_end",
        "--contains",
        "greptile",
        "--compact",
    ])?;
    let Some(Command::Tail(args)) = parsed.command else {
        bail!("expected Tail");
    };
    assert_eq!(args.sessions, vec!["s1", "s2"]);
    assert_eq!(args.kinds, vec!["user_message", "turn_end"]);
    assert_eq!(args.contains.as_deref(), Some("greptile"));
    assert!(args.compact);
    Ok(())
}

#[test]
fn tail_filter_handles_real_history_and_live_event_shapes_and_preserves_spaces() -> Result<()> {
    // History event with `msg.text` (normal daemon `user_message` shape).
    let history_user = json!({
        "seq": 42,
        "dir": "mux",
        "kind": "user_message",
        "msg": {"text": "check greptile\nscore"}
    });
    // History event with nested `msg.params.update.content.text`.
    let history_chunk = json!({
        "seq": 43,
        "dir": "out",
        "kind": "agent_message_chunk",
        "msg": {
            "method": "session/update",
            "params": {
                "sessionId": "sid-1",
                "update": {
                    "sessionUpdate": "agent_message_chunk",
                    "content": {"type": "text", "text": "hello from history"}
                }
            }
        }
    });
    // Live `session/update` notification wrapped by `Out::live`, with `params._meta.acpmux.kind`.
    let live_reply = json!({
        "method": "session/update",
        "params": {
            "_meta": {"acpmux": {"seq": 44, "kind": "agent_message_chunk"}},
            "update": {
                "sessionUpdate": "agent_message_chunk",
                "content": {"type": "text", "text": "live agent reply"}
            }
        }
    });
    let wrong_kind = json!({"seq": 45, "kind": "tool_call_delta", "msg": {"text": "greptile"}});

    let filter =
        TailFilter::new(&["user_message".into(), "agent_message_chunk".into()], None, true)?;
    assert!(filter.matches(&history_user));
    assert!(filter.matches(&history_chunk));
    assert!(filter.matches(&live_reply));
    assert!(!filter.matches(&wrong_kind));

    let compact_user = crate::session_tail::format_compact_event(&history_user);
    assert!(compact_user.contains("#42"), "{compact_user}");
    assert!(compact_user.contains("user_message"), "{compact_user}");
    assert!(compact_user.contains("check greptile score"), "{compact_user}");

    let compact_live = crate::session_tail::format_compact_event(&live_reply);
    assert!(compact_live.contains("#44"), "{compact_live}");
    assert!(compact_live.contains("agent_message_chunk"), "{compact_live}");
    assert!(compact_live.contains("live agent reply"), "{compact_live}");

    // `--contains` must preserve caller whitespace (e.g. `"error "` must not match `"errors"`).
    let space_filter = TailFilter::new(&[], Some("error "), false)?;
    assert!(
        space_filter
            .matches(&json!({"seq": 1, "kind": "user_message", "msg": {"text": "error happened"}}))
    );
    assert!(
        !space_filter.matches(
            &json!({"seq": 2, "kind": "user_message", "msg": {"text": "errors happened"}})
        )
    );

    // Any blank `--kind` entry (alone or mixed with valid kinds) must be rejected.
    assert!(TailFilter::new(&["   ".into()], None, false).is_err());
    assert!(TailFilter::new(&["user_message".into(), " ".into()], None, false).is_err());
    Ok(())
}

#[test]
fn out_with_filter_skips_unmatched_events_before_budget_and_renders_compact() -> Result<()> {
    let filter = TailFilter::new(&["turn_end".into()], None, false)?;
    let mut out = crate::session_tail::Out::with_filter(
        "sid-1",
        false,
        filter,
        crate::session_tail::BoundedEventSink::new(128),
    );
    let flow = out.events(vec![
        json!({"seq": 1, "kind": "chunk", "msg": {"text": "x".repeat(200)}}),
        json!({"seq": 2, "kind": "turn_end", "msg": {"text": "ok"}}),
    ])?;
    assert_eq!(flow, Flow::Go);
    let (events, _used, truncated) = out.into_writer().into_parts();
    assert!(!truncated);
    assert_eq!(events.len(), 1);
    assert_eq!(events[0]["seq"], json!(2));

    let compact_filter = TailFilter::new(&[], Some("hello"), true)?;
    let mut buf: Vec<u8> = Vec::new();
    let mut compact_out =
        crate::session_tail::Out::with_filter("sid-1", false, compact_filter, &mut buf);
    compact_out.events(vec![
        json!({"seq": 10, "kind": "user_message", "msg": {"text": "hello world"}}),
        json!({"seq": 11, "kind": "user_message", "msg": {"text": "skip me"}}),
    ])?;
    let rendered = String::from_utf8(buf)?;
    let lines: Vec<&str> = rendered.lines().collect();
    assert_eq!(lines.len(), 1);
    assert!(lines[0].contains("#10"), "{rendered}");
    assert!(lines[0].contains("hello world"), "{rendered}");
    Ok(())
}

#[test]
fn format_compact_event_strips_terminal_control_and_escape_sequences() {
    let escaped = json!({
        "seq": 99,
        "kind": "agent_message_chunk\x1b[31m",
        "msg": {
            "text": "\x1b[2J\x1b[Hhello \x1b]0;evil-title\x07\x1b]52;c;abc\x1b\\\u{009b}32mworld\x07\r\nnext\u{202e}line"
        }
    });
    let compact = crate::session_tail::format_compact_event(&escaped);
    assert!(!compact.chars().any(|c| c.is_control() || c == '\u{202e}'), "{compact:?}");
    assert!(!compact.contains("evil-title"), "{compact:?}");
    assert!(!compact.contains("2J"), "{compact:?}");
    assert!(compact.contains("#99"), "{compact:?}");
    assert!(compact.contains("agent_message_chunk"), "{compact:?}");
    assert!(compact.contains("hello world nextline"), "{compact:?}");
}

#[test]
fn sanitize_terminal_text_stops_osc_at_c1_st_without_dropping_reply() {
    let text = "\x1b]0;title\u{009c}actual reply \u{009d}0;c1-osc\u{009c}kept";
    let clean = crate::session_tail::sanitize_terminal_text(text);
    assert_eq!(clean, "actual reply kept");
}
