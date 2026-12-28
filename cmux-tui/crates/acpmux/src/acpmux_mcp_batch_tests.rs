//! Unit tests for `acpmux_mcp_batch` (split out to keep `acpmux_mcp_batch.rs` under the line budget).

use super::*;
use crate::output::PromptId;

fn tool(name: &str, arguments: Value) -> Value {
    json!({"name": name, "arguments": arguments})
}

fn text(r: &Value) -> &str {
    r["content"][0]["text"].as_str().unwrap_or("")
}

#[test]
fn parse_targets_validates_and_deduplicates() {
    assert_eq!(parse_targets(&json!({"name": " lane-a "})), Ok(Targets::One("lane-a".into())));
    assert_eq!(
        parse_targets(&json!({"names": ["a", " b ", "a", "c"]})),
        Ok(Targets::Many(vec!["a".into(), "b".into(), "c".into()]))
    );
    assert!(parse_targets(&json!({})).is_err());
    assert!(parse_targets(&json!({"name": "a", "names": ["b"]})).is_err());
    assert!(parse_targets(&json!({"names": []})).is_err());
    assert!(parse_targets(&json!({"names": ["a", "  "]})).is_err());
    assert!(parse_targets(&json!({"names": [123]})).is_err());
    assert!(parse_targets(&json!({"names": "not-an-array"})).is_err());
    let too_many: Vec<String> = (0..=MAX_BATCH_NAMES).map(|i| format!("s-{i}")).collect();
    assert!(parse_targets(&json!({"names": too_many})).is_err());
}

#[test]
fn pack_batch_results_enforces_complete_serialized_mcp_result_budget() {
    let names = vec!["a".to_owned(), "b".to_owned(), "c".to_owned()];
    // Include quotes and newlines so JSON escaping inside `content[0].text` adds real overhead.
    let big = "\"line\"\n".repeat(16);
    let rows = vec![
        Some((json!({"name": "a", "replies": [big]}), format!("## a\n{big}"))),
        Some((json!({"name": "b", "replies": [big]}), format!("## b\n{big}"))),
        None, // simulates a dropped/aborted lookup task
    ];
    let budget = 600;
    let result = pack_batch_results(&names, rows, budget);
    let serialized_len = result.to_string().len();
    assert!(
        serialized_len <= budget,
        "complete MCP result {serialized_len} exceeded budget {budget}: {result}"
    );
    let structured = &result["structuredContent"];
    assert_eq!(structured["truncated"], json!(true));
    assert_eq!(structured["sessions"].as_array().unwrap().len(), 1);
    assert_eq!(structured["remainingNames"], json!(["b", "c"]));
    assert!(text(&result).contains("remaining names: b, c"), "{result}");

    // Without overflow, a None slot surfaces an explicit per-session error entry.
    let err_res = pack_batch_results(&["lost".to_owned()], vec![None], MAX_BATCH_BYTES);
    assert!(err_res.to_string().len() <= MAX_BATCH_BYTES);
    assert!(text(&err_res).contains("session lookup task did not finish"));
    assert_eq!(err_res["structuredContent"]["sessions"][0]["name"], "lost");
    assert!(err_res["structuredContent"]["sessions"][0]["error"].is_string());
}

#[test]
fn pack_batch_results_fits_oversized_first_info_last_and_long_names() {
    // Oversized first `info` entry (e.g. >64 KiB of slash-command descriptions) must not bypass cap.
    let giant_commands: Vec<Value> = (0..400)
        .map(|i| json!({"name": format!("cmd-{i}"), "description": "x".repeat(200)}))
        .collect();
    let huge_info = json!({
        "name": "lane-huge",
        "info": {
            "sessionId": "sid-1",
            "status": "running",
            "cwd": "/repo",
            "turn": {"turnId": "t-1"},
            "queued": 2,
            "queuePaused": true,
            "queue": [{"id": "q-1", "text": "run tests"}, {"id": "q-2", "text": "land"}],
            "pendingPermissions": 1,
            "availableCommands": giant_commands,
        }
    });
    let huge_section = format_entry_section("lane-huge", &huge_info);
    assert!(huge_info.to_string().len() > MAX_BATCH_BYTES);

    let names = vec!["lane-huge".to_owned(), "lane-next".to_owned()];
    let rows = vec![
        Some((huge_info, huge_section)),
        Some((
            json!({"name": "lane-next", "info": {"sessionId": "sid-2", "status": "idle"}}),
            "## lane-next\n{}".to_owned(),
        )),
    ];
    let res = pack_batch_results(&names, rows, MAX_BATCH_BYTES);
    assert!(
        res.to_string().len() <= MAX_BATCH_BYTES,
        "oversized first info exceeded cap: {}",
        res.to_string().len()
    );
    let structured = &res["structuredContent"];
    assert_eq!(structured["truncated"], json!(true));
    assert_eq!(structured["sessions"][0]["name"], "lane-huge");
    assert_eq!(structured["sessions"][0]["info"]["sessionId"], "sid-1");
    assert_eq!(structured["sessions"][0]["info"]["queued"], json!(2));
    assert_eq!(structured["sessions"][0]["info"]["queuePaused"], json!(true));
    assert_eq!(structured["sessions"][0]["info"]["turn"]["turnId"], "t-1");
    assert_eq!(structured["sessions"][0]["info"]["queue"].as_array().unwrap().len(), 2);
    assert_eq!(structured["sessions"][0]["info"]["pendingPermissions"], json!(1));
    assert_eq!(structured["sessions"][0]["infoTruncated"], json!(true));
    assert!(structured["sessions"][0]["info"].get("availableCommands").is_none());
    assert_eq!(structured["remainingNames"], json!(["lane-next"]));

    // Even when `queue` itself exceeds 64 KiB, scalar `queued`/`queuePaused` state survives.
    let huge_queue_info = json!({
        "name": "lane-bigq",
        "info": {
            "sessionId": "sid-bigq",
            "status": "running",
            "queued": 3,
            "queuePaused": false,
            "queue": [{"id": "q-1", "text": "z".repeat(MAX_BATCH_BYTES + 1024)}],
        }
    });
    let huge_q_sec = format_entry_section("lane-bigq", &huge_queue_info);
    let q_res = pack_batch_results(
        &["lane-bigq".to_owned()],
        vec![Some((huge_queue_info, huge_q_sec))],
        MAX_BATCH_BYTES,
    );
    assert!(
        q_res.to_string().len() <= MAX_BATCH_BYTES,
        "oversized queue info exceeded cap: {}",
        q_res.to_string().len()
    );
    let q_structured = &q_res["structuredContent"];
    assert_eq!(q_structured["sessions"][0]["info"]["queued"], json!(3));
    assert_eq!(q_structured["sessions"][0]["info"]["queuePaused"], json!(false));
    assert!(q_structured["sessions"][0]["info"].get("queue").is_none());
    assert_eq!(q_structured["sessions"][0]["infoTruncated"], json!(true));

    // Oversized first `last` entry (>64 KiB reply with quotes & newlines) fits complete MCP JSON.
    let giant_reply = "\"é\"\n".repeat(25_000);
    let huge_last = json!({"name": "lane-chatty", "sessionId": "sid-3", "replies": [giant_reply]});
    let huge_last_sec = format_entry_section("lane-chatty", &huge_last);
    let last_res = pack_batch_results(
        &["lane-chatty".to_owned(), "lane-2".to_owned()],
        vec![Some((huge_last, huge_last_sec)), None],
        MAX_BATCH_BYTES,
    );
    assert!(
        last_res.to_string().len() <= MAX_BATCH_BYTES,
        "oversized first last exceeded cap: {}",
        last_res.to_string().len()
    );
    assert_eq!(last_res["structuredContent"]["truncated"], json!(true));
    assert_eq!(last_res["structuredContent"]["sessions"][0]["repliesTruncated"], json!(true));
    assert_eq!(last_res["structuredContent"]["remainingNames"], json!(["lane-2"]));

    // Pathologically long session names in `remainingNames` still never exceed `max_bytes`.
    let long_names: Vec<String> = (0..20).map(|i| format!("s{i}-{}", "k".repeat(4_000))).collect();
    let long_rows: Vec<Option<(Value, String)>> = long_names
        .iter()
        .map(|n| Some((json!({"name": n, "replies": ["ok"]}), format!("## {n}\nok"))))
        .collect();
    let long_res = pack_batch_results(&long_names, long_rows, MAX_BATCH_BYTES);
    assert!(
        long_res.to_string().len() <= MAX_BATCH_BYTES,
        "long names batch exceeded cap: {}",
        long_res.to_string().len()
    );
    assert_eq!(long_res["structuredContent"]["truncated"], json!(true));
}

#[tokio::test]
async fn batch_last_and_info_preserve_order_and_isolate_errors() {
    let (_hub, client, _dir) = super::super::tests::daemon().await;
    let a = super::super::tests::session(&client, "batch-a").await;
    let b = super::super::tests::session(&client, "batch-b").await;
    let prompt = PromptId::new(None);
    crate::output::collect_reply(
        client.clone(),
        &a,
        "ping-a",
        crate::output::CollectOpts {
            deadline: None,
            timeout: Some(20),
            on_permission: crate::output::OnPermission::Fail,
            stall_secs: 30,
            retries: 0,
            steer: false,
        },
        &prompt,
    )
    .await
    .unwrap();

    // Batch `last`: one replied, one not yet replied, one missing, plus duplicate name.
    let r = super::super::call(
        &client,
        &tool("last", json!({"names": ["batch-a", "missing-lane", "batch-b", "batch-a"]})),
    )
    .await;
    assert_eq!(r["isError"], false, "{r}");
    assert!(r.to_string().len() <= MAX_BATCH_BYTES);
    let sessions = r["structuredContent"]["sessions"].as_array().unwrap();
    assert_eq!(sessions.len(), 3, "{r}");
    assert_eq!(sessions[0]["name"], "batch-a");
    assert_eq!(sessions[0]["sessionId"], a);
    assert_eq!(sessions[0]["replies"], json!(["echo: ping-a"]));
    assert_eq!(sessions[1]["name"], "missing-lane");
    assert!(sessions[1]["error"].as_str().is_some_and(|e| !e.is_empty()), "{r}");
    assert_eq!(sessions[2]["name"], "batch-b");
    assert_eq!(sessions[2]["sessionId"], b);
    assert_eq!(sessions[2]["replies"], json!([]));
    assert!(text(&r).contains("## batch-a\necho: ping-a"), "{r}");
    assert!(text(&r).contains("## missing-lane\nerror:"), "{r}");
    assert!(text(&r).contains("## batch-b\n(no replies yet)"), "{r}");

    // Batch `info`: two live sessions + one missing session.
    let r = super::super::call(
        &client,
        &tool("info", json!({"names": ["batch-b", "missing-lane", "batch-a"]})),
    )
    .await;
    assert_eq!(r["isError"], false, "{r}");
    assert!(r.to_string().len() <= MAX_BATCH_BYTES);
    let sessions = r["structuredContent"]["sessions"].as_array().unwrap();
    assert_eq!(sessions.len(), 3, "{r}");
    assert_eq!(sessions[0]["name"], "batch-b");
    assert_eq!(sessions[0]["info"]["sessionId"], b);
    assert_eq!(sessions[1]["name"], "missing-lane");
    assert!(sessions[1]["error"].as_str().is_some_and(|e| !e.is_empty()), "{r}");
    assert_eq!(sessions[2]["name"], "batch-a");
    assert_eq!(sessions[2]["info"]["sessionId"], a);

    // Passing both `name` and `names` is an explicit error.
    let err = super::super::call(
        &client,
        &tool("info", json!({"name": "batch-a", "names": ["batch-b"]})),
    )
    .await;
    assert_eq!(err["isError"], true, "{err}");
}

#[test]
fn ls_supports_comma_separated_status_and_cwd_query() {
    let all = json!({
        "sessions": [
            {"name": "lane-run", "status": "running", "cwd": "/work/cmux-ci", "updatedAt": 30},
            {"name": "lane-wait", "status": "waiting", "cwd": "/work/cmux", "updatedAt": 20},
            {"name": "lane-idle", "status": "ready", "cwd": "/work/cmux-infra", "updatedAt": 10},
            {"name": "lane-old", "status": "closed", "cwd": "/work/cmux-ci", "updatedAt": 40}
        ]
    });
    let rw = super::super::ls_result(&all, &json!({"status": "running, waiting"}));
    let names: Vec<&str> = rw["structuredContent"]["sessions"]
        .as_array()
        .unwrap()
        .iter()
        .filter_map(|s| s["name"].as_str())
        .collect();
    assert_eq!(names, vec!["lane-run", "lane-wait"], "{rw}");

    let by_cwd = super::super::ls_result(&all, &json!({"query": "cmux-infra"}));
    let cwd_names: Vec<&str> = by_cwd["structuredContent"]["sessions"]
        .as_array()
        .unwrap()
        .iter()
        .filter_map(|s| s["name"].as_str())
        .collect();
    assert_eq!(cwd_names, vec!["lane-idle"], "{by_cwd}");

    // Closed is still excluded unless explicitly named in `status`.
    let with_closed = super::super::ls_result(&all, &json!({"status": "closed,running"}));
    let closed_names: Vec<&str> = with_closed["structuredContent"]["sessions"]
        .as_array()
        .unwrap()
        .iter()
        .filter_map(|s| s["name"].as_str())
        .collect();
    assert_eq!(closed_names, vec!["lane-old", "lane-run"], "{with_closed}");
}

#[test]
fn pack_batch_results_fits_oversized_first_search_entry() {
    let huge_hits = json!({
        "name": "lane-noisy",
        "sessionId": "sid-noisy",
        "hits": [
            {"seq": 1, "role": "assistant", "snippet": "word ".repeat(20_000)},
            {"seq": 2, "role": "user", "snippet": "word ".repeat(20_000)},
        ]
    });
    let sec = format_entry_section("lane-noisy", &huge_hits);
    let res = pack_batch_results(
        &["lane-noisy".to_owned(), "lane-other".to_owned()],
        vec![Some((huge_hits, sec)), None],
        MAX_BATCH_BYTES,
    );
    assert!(res.to_string().len() <= MAX_BATCH_BYTES, "oversized search exceeded cap");
    assert_eq!(res["structuredContent"]["truncated"], json!(true));
    assert_eq!(res["structuredContent"]["sessions"][0]["hitsTruncated"], json!(true));
    assert_eq!(res["structuredContent"]["remainingNames"], json!(["lane-other"]));
}

#[tokio::test]
async fn batch_search_queries_multiple_sessions_and_isolates_errors() {
    let (_hub, client, _dir) = super::super::tests::daemon().await;
    let a = super::super::tests::session(&client, "search-a").await;
    let b = super::super::tests::session(&client, "search-b").await;
    let prompt = PromptId::new(None);
    crate::output::collect_reply(
        client.clone(),
        &a,
        "alpha-needle",
        crate::output::CollectOpts {
            deadline: None,
            timeout: Some(20),
            on_permission: crate::output::OnPermission::Fail,
            stall_secs: 30,
            retries: 0,
            steer: false,
        },
        &prompt,
    )
    .await
    .unwrap();

    let r = super::super::search_tool(
        &client,
        "",
        &json!({
            "query": "alpha-needle",
            "names": ["search-a", "missing-search", "search-b"],
            "role": "user"
        }),
    )
    .await;
    assert_eq!(r["isError"], false, "{r}");
    assert!(r.to_string().len() <= MAX_BATCH_BYTES);
    let sessions = r["structuredContent"]["sessions"].as_array().unwrap();
    assert_eq!(sessions.len(), 3, "{r}");
    assert_eq!(sessions[0]["name"], "search-a");
    assert_eq!(sessions[0]["sessionId"], a);
    assert_eq!(sessions[0]["hits"].as_array().unwrap().len(), 1, "{r}");
    assert_eq!(sessions[1]["name"], "missing-search");
    assert!(sessions[1]["error"].as_str().is_some_and(|e| !e.is_empty()), "{r}");
    assert_eq!(sessions[2]["name"], "search-b");
    assert_eq!(sessions[2]["sessionId"], b);
    assert_eq!(sessions[2]["hits"].as_array().unwrap().len(), 0, "{r}");

    // Empty or whitespace-only optional `name` continues to search the caller's own session.
    for blank in ["", "   "] {
        let own = super::super::search_tool(
            &client,
            &a,
            &json!({"query": "alpha-needle", "name": blank, "role": "user"}),
        )
        .await;
        assert_eq!(own["isError"], false, "{own}");
        assert_eq!(own["structuredContent"]["hits"].as_array().unwrap().len(), 1, "{own}");
    }

    // Passing both `name` and `names` returns an explicit error.
    let both = super::super::search_tool(
        &client,
        "",
        &json!({"query": "alpha-needle", "name": "search-a", "names": ["search-b"]}),
    )
    .await;
    assert_eq!(both["isError"], true, "{both}");
}
