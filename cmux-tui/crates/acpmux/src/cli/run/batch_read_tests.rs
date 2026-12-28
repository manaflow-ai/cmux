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
