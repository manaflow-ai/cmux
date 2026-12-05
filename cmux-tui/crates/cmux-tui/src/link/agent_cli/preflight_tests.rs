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
fn a_chat_the_config_keeps_here_is_refused_before_anything_moves() {
    let config = json!({
        "moveStaysLocal": ["local-router", "local-router-pipe", "Private gateway", " "],
        "harnesses": {
            "claude-stdio": {"argv": ["/home/me/.local/bin/local-router", "claude"]},
            "codex": {"argv": ["codex"]},
        },
    });
    let stays = StaysLocal::parse(&config).unwrap();
    assert_eq!(stays.entries.len(), 3, "a blank entry matches nothing");
    let kept = [
        json!({"harness": "local-router"}),
        json!({"harness": "local-router-pipe"}),
        json!({"harness": "claude-stdio"}),
        json!({"harness": "claude", "route": "Private gateway (gateway:8443)"}),
        json!({"harness": "claude", "authSource": "Private gateway pool"}),
    ];
    for info in &kept {
        assert!(stays.keeps(info), "{info} stays");
    }
    let moves = [
        json!({"harness": "claude", "route": "Direct (Anthropic)", "authSource": "Claude.ai login"}),
        json!({"harness": "codex"}),
        json!({}),
    ];
    for info in &moves {
        assert!(!stays.keeps(info), "{info} moves");
    }
    for info in kept.iter().chain(&moves) {
        assert!(!StaysLocal::default().keeps(info), "no config keeps {info} here");
    }
    assert!(!StaysLocal::parse(&Value::Null).unwrap().keeps(&kept[0]));
    let missing = StaysLocal::read(Path::new("/nonexistent/acpmux/config.json"));
    assert_eq!(missing, Ok(StaysLocal::default()), "no config file: every chat may move");

    let refused =
        Refused { code: "move.stays_local".into(), error: STAYS_LOCAL.into(), side: "source" };
    let (line, status) = line(Err(refused), 3);
    assert_eq!(status, 1);
    assert_eq!(line["error"], "This chat's setup keeps it on this Mac.");
    assert_eq!(line["error_code"], "move.stays_local");
    assert_eq!(line["side"], "source");
}

#[test]
fn a_config_that_cannot_be_read_keeps_the_chat_here() {
    let dir = std::env::temp_dir().join(format!("preflight-stays-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    let broken = dir.join("config.json");
    std::fs::write(&broken, "{ not json").unwrap();
    assert!(StaysLocal::read(&broken).is_err(), "unparsable: fails closed");
    std::fs::write(&broken, r#"{"moveStaysLocal": "local-router"}"#).unwrap();
    assert!(StaysLocal::read(&broken).is_err(), "not a list: fails closed");
    std::fs::write(&broken, r#"{"moveStaysLocal": ["local-router"]}"#).unwrap();
    assert!(StaysLocal::read(&broken).unwrap().keeps(&json!({"harness": "local-router"})));
    let _ = std::fs::remove_dir_all(&dir);

    let refused =
        Refused { code: "move.config_unread".into(), error: CONFIG_UNREAD.into(), side: "source" };
    let (line, status) = line(Err(refused), 2);
    assert_eq!(status, 1);
    assert_eq!(line["error_code"], "move.config_unread");
}
