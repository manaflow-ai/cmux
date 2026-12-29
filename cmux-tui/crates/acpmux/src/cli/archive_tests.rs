use super::*;

#[test]
fn each_session_says_what_changed() {
    let rows = vec![
        row("c-1", &json!({"name": "docs", "tags": {"archived": "1700"}, "changed": true}), true),
        row("c-2", &json!({"name": "", "tags": {"archived": "9"}, "changed": false}), true),
        row("c-3", &json!({"name": "api", "tags": {}, "changed": true}), false),
        row("c-4", &json!({"name": "web", "tags": {}, "changed": false}), false),
        row("c-5", &json!({"name": "old daemon", "tags": {}}), false),
    ];
    assert_eq!(rows[0]["archivedAt"], 1700);
    assert_eq!(rows[2]["archivedAt"], Value::Null);
    assert_eq!(rows[4]["changed"], Value::Null);
    assert_eq!(
        render(&rows),
        "archived docs\nc-2 was already archived\nunarchived api\nweb was not archived\n\
             unarchived old daemon\n"
    );
}

#[test]
fn parses_archive_and_unarchive_stdin_dash() -> anyhow::Result<()> {
    use crate::cli::command::{Cli, Command};
    use clap::Parser;

    let parsed = Cli::try_parse_from(["acpmux", "archive", "-"])?;
    let Some(Command::Archive { sessions }) = parsed.command else {
        anyhow::bail!("expected Archive");
    };
    assert_eq!(sessions, vec!["-"]);
    let expanded = crate::cli::run::batch_read::expand_session_targets_with(
        &sessions,
        "sid-1\nhost-a/sid-2\nsid-1\n".as_bytes(),
    )?;
    assert_eq!(expanded, vec!["sid-1", "host-a/sid-2"]);

    let parsed = Cli::try_parse_from(["acpmux", "unarchive", "-"])?;
    let Some(Command::Unarchive { sessions }) = parsed.command else {
        anyhow::bail!("expected Unarchive");
    };
    assert_eq!(sessions, vec!["-"]);
    Ok(())
}
