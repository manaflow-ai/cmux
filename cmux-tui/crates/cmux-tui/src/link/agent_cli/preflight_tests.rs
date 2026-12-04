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
    let (line, status) = line(Err(refused), 12);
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
    let (line, status) = line(Ok(Said::Unasked), 1);
    assert_eq!((status, &line["unasked"]), (0, &json!(true)));
}

#[test]
fn an_sr2_chat_stays_on_this_mac() {
    // Move to Cloud on an sr2 chat is refused before anything moves: its internal
    // multi-account logins never go to a Cloud VM.
    let sr2 = [
        json!({"harness": "claude-sr2"}),
        json!({"harness": "claude-sr2-pipe"}),
        json!({"harness": "claude", "route": "SR2 gateway (gateway:8443)"}),
        json!({"harness": "claude", "authSource": "SR2 account pool (sr2 claude)"}),
    ];
    for info in &sr2 {
        assert!(uses_sr2(info), "{info} is an sr2 chat");
    }
    let customer = [
        json!({"harness": "claude", "route": "Direct (Anthropic)", "authSource": "Claude.ai login"}),
        json!({"harness": "codex"}),
        json!({}),
    ];
    for info in &customer {
        assert!(!uses_sr2(info), "{info} moves");
    }
    let refused = Refused { code: "move.sr2".into(), error: SR2_STAYS.into(), side: "source" };
    let (line, status) = line(Err(refused), 3);
    assert_eq!(status, 1);
    assert_eq!(line["error"], "This chat uses sr2 and stays on this Mac.");
    assert_eq!(line["error_code"], "move.sr2");
}
