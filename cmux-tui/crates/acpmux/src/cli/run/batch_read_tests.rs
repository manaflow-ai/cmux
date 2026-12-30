use super::*;
use crate::cli::command::{Cli, Command};
use clap::Parser;

#[test]
fn parses_single_and_multi_session_last_and_info() -> Result<()> {
    let single = Cli::try_parse_from(["acpmux", "last", "s1", "-n", "2"])?;
    let Some(Command::Last(LastArgs { sessions, count })) = single.command else {
        bail!("expected Last");
    };
    assert_eq!(sessions, vec!["s1"]);
    assert_eq!(count, 2);

    let multi = Cli::try_parse_from(["acpmux", "last", "s1", "s2", "host/s3"])?;
    let Some(Command::Last(LastArgs { sessions, count })) = multi.command else {
        bail!("expected Last");
    };
    assert_eq!(sessions, vec!["s1", "s2", "host/s3"]);
    assert_eq!(count, 1);

    let info_multi =
        Cli::try_parse_from(["acpmux", "session", "info", "s1", "s2", "--fields", "status,cwd"])?;
    let Some(Command::Session(crate::cli::command_session::SessionCmd::Info(InfoArgs {
        sessions,
        fields,
    }))) = info_multi.command
    else {
        bail!("expected Session(Info)");
    };
    assert_eq!(sessions, vec!["s1", "s2"]);
    assert_eq!(fields.as_deref(), Some("status,cwd"));
    Ok(())
}

#[test]
fn formats_last_and_info_batch_items_with_errors_and_fields() -> Result<()> {
    let ok_last = last_batch_item("s1", Ok(("id-1".into(), vec!["hello".into()])));
    assert_eq!(ok_last["ok"], json!(true));
    assert_eq!(ok_last["sessionId"], json!("id-1"));
    assert_eq!(ok_last["replies"], json!(["hello"]));

    let err_last = last_batch_item("missing", Err("not found".into()));
    assert_eq!(err_last["ok"], json!(false));
    assert_eq!(err_last["error"], json!("not found"));

    let paths = select::parse_fields("status,cwd")?;
    let ok_info = info_batch_item(
        "s1",
        Ok(json!({"status": "running", "cwd": "/tmp/a", "extra": 123})),
        Some(&paths),
    );
    assert_eq!(ok_info["ok"], json!(true));
    assert_eq!(ok_info["info"], json!({"status": "running", "cwd": "/tmp/a"}));
    assert!(ok_info["info"].get("extra").is_none());

    let err_info = info_batch_item("bad", Err("offline".into()), None);
    assert_eq!(err_info["ok"], json!(false));
    assert_eq!(err_info["error"], json!("offline"));
    Ok(())
}

#[test]
fn expand_session_targets_reads_stdin_deduplicates_and_rejects_empty() -> Result<()> {
    let raw = vec!["-".to_owned()];
    let got = expand_session_targets_with(&raw, "  s1 \n\n host-a/s2  s1 \n".as_bytes())?;
    assert_eq!(got, vec!["s1", "host-a/s2"]);

    let mixed = vec!["first".to_owned(), "-".to_owned(), "last".to_owned(), "-".to_owned()];
    let got_mixed = expand_session_targets_with(&mixed, "mid1\nmid2\n".as_bytes())?;
    assert_eq!(got_mixed, vec!["first", "mid1", "mid2", "last"]);

    let passthrough = vec!["s1".to_owned(), "s2".to_owned()];
    let got_pass = expand_session_targets_with(&passthrough, "ignored\n".as_bytes())?;
    assert_eq!(got_pass, vec!["s1", "s2"]);

    assert!(expand_session_targets_with(&raw, "   \n\n".as_bytes()).is_err());
    Ok(())
}

#[test]
fn parses_dash_stdin_target_for_last_and_info() -> Result<()> {
    let last_dash = Cli::try_parse_from(["acpmux", "last", "-"])?;
    let Some(Command::Last(LastArgs { sessions, .. })) = last_dash.command else {
        bail!("expected Last");
    };
    assert_eq!(sessions, vec!["-"]);

    let info_dash = Cli::try_parse_from(["acpmux", "info", "-", "--fields", "status"])?;
    let Some(Command::Info(InfoArgs { sessions, fields })) = info_dash.command else {
        bail!("expected Info");
    };
    assert_eq!(sessions, vec!["-"]);
    assert_eq!(fields.as_deref(), Some("status"));
    Ok(())
}
