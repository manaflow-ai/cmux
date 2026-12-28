use super::*;
use crate::cli::command::{Cli, Command};
use clap::Parser;

#[test]
fn bare_history_keeps_turn_summary_mode() -> Result<()> {
    let cli = Cli::try_parse_from(["acpmux", "history", "chat-1"])?;
    let Some(Command::History(args)) = cli.command else {
        bail!("expected History command");
    };
    assert_eq!(args.sessions, vec!["chat-1"]);
    assert_eq!(args.limit, None);
    assert!(!args.wants_packed_read());
    Ok(())
}

#[test]
fn session_history_accepts_packed_batch_flags() -> Result<()> {
    let cli = Cli::try_parse_from([
        "acpmux",
        "session",
        "history",
        "chat-1",
        "--from-seq",
        "10",
        "--to-seq",
        "50",
        "--kind",
        "user_message,turn_end",
        "--contains",
        "greptile",
        "-n",
        "25",
        "--fresh",
    ])?;
    let Some(Command::Session(crate::cli::command_session::SessionCmd::History(args))) =
        cli.command
    else {
        bail!("expected Session(History) command");
    };
    assert!(args.wants_packed_read());
    let req = build_request("sid-1", &args)?;
    assert_eq!(
        req,
        json!({
            "sessionId": "sid-1",
            "fromSeq": 10,
            "toSeq": 50,
            "kinds": ["user_message", "turn_end"],
            "contains": "greptile",
            "limit": 25,
            "fresh": true,
        })
    );
    Ok(())
}

#[test]
fn around_seq_seqs_outline_and_single_record_requests() -> Result<()> {
    let around = HistoryArgs {
        sessions: vec!["s".into()],
        around_seq: Some(100),
        window: Some(5),
        ..Default::default()
    };
    assert_eq!(
        build_request("s", &around)?,
        json!({"sessionId": "s", "aroundSeq": 100, "window": 5})
    );

    let seqs =
        HistoryArgs { sessions: vec!["s".into()], seqs: vec![10, 12, 15], ..Default::default() };
    assert_eq!(build_request("s", &seqs)?, json!({"sessionId": "s", "seqs": [10, 12, 15]}));

    let outline = HistoryArgs {
        sessions: vec!["s".into()],
        outline: true,
        before: Some(40),
        compacted: true,
        ..Default::default()
    };
    assert_eq!(
        build_request("s", &outline)?,
        json!({"sessionId": "s", "before": 40, "compacted": true})
    );

    let single = HistoryArgs {
        sessions: vec!["s".into()],
        seq: Some(42),
        offset: Some(1024),
        ..Default::default()
    };
    assert_eq!(build_request("s", &single)?, json!({"sessionId": "s", "seq": 42, "offset": 1024}));
    Ok(())
}

#[test]
fn rejects_invalid_flag_combinations() {
    let cases = [
        HistoryArgs { range: Some("s@1-2".into()), seq: Some(1), ..Default::default() },
        HistoryArgs { range: Some("s@1-2".into()), from_seq: Some(1), ..Default::default() },
        HistoryArgs { seq: Some(7), kinds: vec!["user_message".into()], ..Default::default() },
        HistoryArgs { outline: true, from_seq: Some(1), ..Default::default() },
        HistoryArgs { offset: Some(10), ..Default::default() },
        HistoryArgs { around_seq: Some(10), from_seq: Some(1), ..Default::default() },
        HistoryArgs { seqs: vec![1], to_seq: Some(5), ..Default::default() },
        HistoryArgs { window: Some(5), ..Default::default() },
        HistoryArgs { from_seq: Some(20), to_seq: Some(10), ..Default::default() },
        HistoryArgs { seq: Some(0), ..Default::default() },
        HistoryArgs { seqs: vec![0, 2], ..Default::default() },
        HistoryArgs { from_seq: Some(1), limit: Some(0), ..Default::default() },
        HistoryArgs { from_seq: Some(1), limit: Some(201), ..Default::default() },
        HistoryArgs { kinds: vec!["  ".into()], ..Default::default() },
    ];
    for bad in cases {
        assert!(build_request("s", &bad).is_err(), "expected error for {bad:?}");
    }
}

#[test]
fn formats_cli_continuation_hints_with_shell_safe_quoting() {
    let args = HistoryArgs { sessions: vec!["chat-1".into()], ..Default::default() };
    let paged = format_text(
        &args,
        &json!({
            "text": "rec 1",
            "nextParams": {
                "fromSeq": 42,
                "toSeq": 90,
                "kinds": ["user_message"],
                "contains": "$HOME `id` two words\nline2",
                "limit": 20
            }
        }),
    );
    assert!(
        paged.contains(
            "acpmux history chat-1 --from-seq 42 --to-seq 90 --kind user_message --contains '$HOME `id` two words\nline2' --limit 20"
        ),
        "{paged}"
    );

    let spaced = HistoryArgs {
        sessions: vec!["my chat '1'".into()],
        contains: Some("$VAR".into()),
        limit: Some(15),
        ..Default::default()
    };
    let simple = format_text(&spaced, &json!({"text": "rec 1", "nextFromSeq": 55}));
    assert!(
        simple.contains(
            "acpmux history 'my chat '\\''1'\\''' --from-seq 55 --contains '$VAR' --limit 15"
        ),
        "{simple}"
    );

    let chunked = format_text(
        &args,
        &json!({"text": "part1", "seq": 7, "bytes": 90000, "nextOffset": 65536}),
    );
    assert!(chunked.contains("acpmux history chat-1 --seq 7 --offset 65536"), "{chunked}");
}

#[test]
fn formats_outline_continuation_preserving_compacted_and_limit() {
    let args = HistoryArgs {
        sessions: vec!["my chat".into()],
        outline: true,
        compacted: true,
        limit: Some(30),
        ..Default::default()
    };
    let answer = json!({
        "mode": "outline",
        "turns": [{"range": "s@120-140", "at": 1, "records": 5, "ask": "hello"}],
        "totalTurns": 50,
        "olderTurns": 20,
        "text": "# 1 of 50 turns\ns@120-140\t1\t5\thello\n# 20 older turns: ask again with before=120\n"
    });
    let rendered = format_text(&args, &answer);
    assert!(
        rendered.contains("acpmux history 'my chat' --outline --before 120 --compacted --limit 30"),
        "{rendered}"
    );
}

#[test]
fn outline_last_page_does_not_suggest_continuation_when_prompt_mentions_before() {
    let args = HistoryArgs { sessions: vec!["chat-1".into()], outline: true, ..Default::default() };
    let answer = json!({
        "mode": "outline",
        "turns": [{"range": "s@1-20", "at": 1, "records": 3, "ask": "check before=120"}],
        "totalTurns": 1,
        "olderTurns": 0,
        "text": "# 1 of 1 turns\ns@1-20\t1\t3\tcheck before=120\n"
    });
    let rendered = format_text(&args, &answer);
    assert!(!rendered.contains("older turns remain"), "{rendered}");
    assert!(!rendered.contains("--before 120"), "{rendered}");
}

#[test]
fn parses_multi_session_and_stdin_history_and_validates_batch_flags() -> Result<()> {
    let multi =
        Cli::try_parse_from(["acpmux", "history", "s1", "host-a/s2", "--outline", "-n", "10"])?;
    let Some(Command::History(args)) = multi.command else {
        bail!("expected History");
    };
    assert_eq!(args.sessions, vec!["s1", "host-a/s2"]);
    assert!(args.outline);
    validate_batch_history_flags(2, &args)?;

    let dash = Cli::try_parse_from([
        "acpmux",
        "session",
        "history",
        "-",
        "--kind",
        "user_message",
        "--contains",
        "greptile",
    ])?;
    let Some(Command::Session(crate::cli::command_session::SessionCmd::History(dargs))) =
        dash.command
    else {
        bail!("expected Session(History)");
    };
    assert_eq!(dargs.sessions, vec!["-"]);
    validate_batch_history_flags(3, &dargs)?;

    for bad in [
        HistoryArgs { range: Some("s@1-2".into()), ..Default::default() },
        HistoryArgs { seq: Some(5), offset: Some(100), ..Default::default() },
        HistoryArgs { outline: true, before: Some(20), ..Default::default() },
        HistoryArgs { from_seq: Some(20), to_seq: Some(10), ..Default::default() },
    ] {
        assert!(validate_batch_history_flags(2, &bad).is_err(), "expected error for {bad:?}");
    }
    Ok(())
}

#[test]
fn formats_history_batch_items_and_turn_summaries() {
    let ok = history_batch_item("s1", Ok(("sid-1".into(), json!({"turns": []}))));
    assert_eq!(ok["session"], json!("s1"));
    assert_eq!(ok["ok"], json!(true));
    assert_eq!(ok["sessionId"], json!("sid-1"));
    assert_eq!(ok["history"], json!({"turns": []}));

    let err = history_batch_item("bad", Err("not found".into()));
    assert_eq!(err["ok"], json!(false));
    assert_eq!(err["error"], json!("not found"));

    assert_eq!(format_turn_summary_text(&json!({"turns": []})), "no turns yet");
    let rendered = format_turn_summary_text(&json!({
        "turns": [{
            "seq": 3,
            "status": "done",
            "wallMs": 1500,
            "toAgentMs": 100,
            "queuedMs": 200,
            "queuedOn": "busy",
            "firstModelMs": 400,
            "toolCalls": 2,
            "tokens": 900,
            "prompt": "check greptile",
        }]
    }));
    assert!(rendered.contains("SEQ"), "{rendered}");
    assert!(rendered.contains("1.5s"), "{rendered}");
    assert!(rendered.contains("0.2s b"), "{rendered}");
    assert!(rendered.contains("check greptile"), "{rendered}");
}

#[test]
fn format_turn_summary_text_preserves_stale_peer_warning() {
    let rendered = format_turn_summary_text(&json!({
        "stale": true,
        "peer": "host-a",
        "turns": [{
            "seq": 1,
            "status": "done",
            "wallMs": 500,
            "prompt": "cached turn",
        }]
    }));
    assert!(
        rendered.contains("peer host-a did not answer: turns from this machine's copy of the chat"),
        "{rendered}"
    );
    assert!(rendered.contains("cached turn"), "{rendered}");
}

#[cfg(unix)]
#[tokio::test]
async fn batch_run_preserves_order_isolates_failures_and_errors_nonzero() -> Result<()> {
    use crate::rpc::{Message, RpcError};
    use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};

    let dir = tempfile::tempdir()?;
    let socket = dir.path().join("history-batch.sock");
    let listener = tokio::net::UnixListener::bind(&socket)?;
    let server = tokio::spawn(async move {
        let Ok((stream, _)) = listener.accept().await else {
            return;
        };
        let (rd, mut wr) = stream.into_split();
        let mut lines = BufReader::new(rd).lines();
        while let Ok(Some(line)) = lines.next_line().await {
            let Ok(Message::Request { id, method, params }) = Message::parse(&line) else {
                continue;
            };
            let params = params.unwrap_or_default();
            let reply = match method.as_str() {
                method::MUX_INFO => {
                    let key = params.get("sessionId").and_then(Value::as_str).unwrap_or("");
                    if key == "ok-chat" {
                        Message::ok(id, json!({"sessionId": "sid-ok", "name": "ok-chat"}))
                    } else {
                        Message::err(id, RpcError::not_found(key))
                    }
                }
                method::MUX_HISTORY => Message::ok(
                    id,
                    json!({
                        "turns": [{
                            "seq": 1,
                            "status": "done",
                            "wallMs": 1200,
                            "prompt": "hello from fake daemon",
                        }]
                    }),
                ),
                _ => Message::ok(id, json!({})),
            };
            if wr.write_all(reply.to_line().as_bytes()).await.is_err() {
                break;
            }
        }
    });

    let client = Arc::new(Client::connect(&socket).await?);
    let args = HistoryArgs {
        sessions: vec!["missing-chat".into(), "ok-chat".into()],
        ..Default::default()
    };

    let (rows, failed) = run_batch_rows(Arc::clone(&client), args.sessions.clone(), &args).await?;
    assert_eq!(failed, 1);
    let envelope = batch_json_envelope(rows, failed);
    assert_eq!(envelope["ok"], json!(false));
    assert_eq!(envelope["failedCount"], json!(1));
    let Some(results) = envelope.get("results").and_then(Value::as_array) else {
        bail!("expected results array");
    };
    assert_eq!(results.len(), 2);
    assert_eq!(results[0]["session"], json!("missing-chat"));
    assert_eq!(results[0]["ok"], json!(false));
    assert!(
        results[0].get("error").and_then(Value::as_str).is_some_and(|e| !e.is_empty()),
        "{:?}",
        results[0]
    );
    assert_eq!(results[1]["session"], json!("ok-chat"));
    assert_eq!(results[1]["ok"], json!(true));
    assert_eq!(results[1]["sessionId"], json!("sid-ok"));
    assert_eq!(results[1]["history"]["turns"][0]["prompt"], json!("hello from fake daemon"));

    // Text-mode `run` must also fail (nonzero exit) when any session fails in a batch.
    let err = run(Arc::clone(&client), args, false).await;
    assert!(err.is_err(), "expected nonzero error on partial batch failure");

    drop(client);
    let _ = server.await;
    Ok(())
}
