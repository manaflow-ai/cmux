use super::*;

fn words(line: &str) -> Vec<String> {
    line.split_whitespace().map(str::to_owned).collect()
}

#[test]
fn parse_takes_the_sockets_surface_and_kind_and_nothing_else() {
    let args =
        parse(&words("--from-socket /a --surface 7 --to-socket /b --vm-kind owner")).unwrap();
    assert_eq!((args.surface, args.vm_kind.as_deref()), (7, Some("owner")));
    assert!(parse(&words("--from-socket /a --surface 7")).is_none());
    assert!(parse(&words("--from-socket /a --surface 7 --to-socket /b --cwd /x")).is_none());
}

#[test]
fn a_refusal_line_carries_the_machines_code_words_and_side() {
    let refused = Refused {
        code: "agent_transfer.refused".into(),
        error: "acpmux refused the request: transfer.harness: no such harness".into(),
        side: "target",
    };
    let (line, status) = line(Err(refused), Some("codex"), 12);
    assert_eq!(status, 1);
    assert_eq!(line["error_code"], "agent_transfer.refused");
    assert_eq!(line["side"], "target");
    assert_eq!(line["total_ms"], 12);
}

#[test]
fn an_older_daemon_reads_as_unasked() {
    let older = CallError::Refused {
        code: "agent_transfer.bad_request".into(),
        message: "bad request".into(),
        details: Value::Null,
    };
    assert!(predates(&older));
    let (line, status) = line(Ok(Said::Unasked), None, 1);
    assert_eq!((status, &line["unasked"]), (0, &json!(true)));
    assert!(line.get("agent").is_none());
}

/// A chat started from the CLI has no harness on its tab: the app picks the move's login by the
/// agent this line names, so a Codex chat never carries a Claude login (2026-12-05).
#[test]
fn the_line_names_the_chats_agent_whatever_the_machine_said() {
    let info = json!({"harness": "codex", "family": "codex"});
    assert_eq!(agent(&info).as_deref(), Some("codex"));
    let claude = json!({"harness": "claude-code", "family": ""});
    assert_eq!(agent(&claude).as_deref(), Some("claude-code"));
    assert_eq!(agent(&json!({})), None);
    let (takes, _) = line(Ok(Said::Takes { lacking: vec![] }), Some("codex"), 3);
    assert_eq!(takes["agent"], "codex");
    let (unasked, _) = line(Ok(Said::Unasked), Some("codex"), 3);
    assert_eq!(unasked["agent"], "codex");
}
