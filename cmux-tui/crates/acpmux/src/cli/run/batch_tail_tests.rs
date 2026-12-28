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
