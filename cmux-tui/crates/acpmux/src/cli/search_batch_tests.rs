use super::*;
use crate::cli::command::{Cli, Command};
use clap::Parser;

#[test]
fn parses_global_and_multi_session_search_flags() -> Result<()> {
    let global = Cli::try_parse_from(["acpmux", "search", "greptile", "score"])?;
    let Some(Command::Search(args)) = global.command else {
        bail!("expected Search");
    };
    assert_eq!(args.query, vec!["greptile", "score"]);
    assert!(args.sessions.is_empty());

    let targeted = Cli::try_parse_from([
        "acpmux",
        "search",
        "-s",
        "s1,s2",
        "--session",
        "host/s3",
        "--role",
        "assistant",
        "--since",
        "24h",
        "-n",
        "15",
        "merge",
        "commit",
    ])?;
    let Some(Command::Search(targs)) = targeted.command else {
        bail!("expected Search");
    };
    assert_eq!(clean_sessions(&targs.sessions), vec!["s1", "s2", "host/s3"]);
    assert_eq!(targs.role.as_deref(), Some("assistant"));
    assert_eq!(targs.since.as_deref(), Some("24h"));
    assert_eq!(targs.limit, 15);
    assert_eq!(targs.query, vec!["merge", "commit"]);
    Ok(())
}

#[test]
fn clean_sessions_trims_and_deduplicates_preserving_order() {
    let got = clean_sessions(&[
        " s1 ".into(),
        "".into(),
        "s2".into(),
        "s1".into(),
        "  ".into(),
        "host/s3".into(),
    ]);
    assert_eq!(got, vec!["s1", "s2", "host/s3"]);
}

#[test]
fn builds_params_and_formats_batch_items() {
    let p = session_search_params("sid-1", "hello world", Some("user"), Some(1234), 10);
    assert_eq!(
        p,
        json!({
            "sessionId": "sid-1",
            "query": "hello world",
            "role": "user",
            "sinceMs": 1234,
            "limit": 10,
        })
    );

    let ok_item = search_batch_item("s1", Ok(json!({"sessionId": "sid-1", "hits": [{"seq": 9}]})));
    assert_eq!(ok_item["ok"], json!(true));
    assert_eq!(ok_item["sessionId"], json!("sid-1"));
    assert_eq!(ok_item["hits"], json!([{"seq": 9}]));

    let err_item = search_batch_item("bad", Err("not found".into()));
    assert_eq!(err_item["ok"], json!(false));
    assert_eq!(err_item["error"], json!("not found"));
}

#[test]
fn rejects_role_without_session() {
    assert!(Cli::try_parse_from(["acpmux", "search", "--role", "user", "hello"]).is_err());
}

#[test]
fn format_hits_renders_daemon_snippet_field() {
    let rendered = format_hits(&[json!({
        "seq": 42,
        "at": 1,
        "role": "assistant",
        "snippet": "Greptile confidence 5/5"
    })]);
    assert!(rendered.contains("42"), "{rendered}");
    assert!(rendered.contains("assistant"), "{rendered}");
    assert!(rendered.contains("Greptile confidence 5/5"), "{rendered}");
    assert_eq!(format_hits(&[]), "no message holds every word");
}

#[test]
fn parses_dash_stdin_session_flag_for_search() -> Result<()> {
    let parsed = Cli::try_parse_from(["acpmux", "search", "-s", "-", "greptile", "score"])?;
    let Some(Command::Search(args)) = parsed.command else {
        bail!("expected Search");
    };
    assert_eq!(args.sessions, vec!["-"]);
    assert_eq!(args.query, vec!["greptile", "score"]);
    Ok(())
}
