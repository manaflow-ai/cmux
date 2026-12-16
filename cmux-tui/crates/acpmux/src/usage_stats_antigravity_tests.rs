use super::*;
use crate::usage_stats::{DAY_MS, HOUR_MS, Models, Prices, Source, Tracker};
use serde_json::json;
use std::collections::BTreeMap;
use std::io::Write;
use std::path::{Path, PathBuf};

type TestResult = Result<(), Box<dyn std::error::Error>>;

fn rfc3339(ms: u64) -> String {
    let secs = i64::try_from(ms / 1_000).unwrap_or(0);
    let nanos = u32::try_from((ms % 1_000) * 1_000_000).unwrap_or(0);
    chrono::DateTime::from_timestamp(secs, nanos).map_or_else(
        || "1970-01-01T00:00:00Z".into(),
        |dt| dt.format("%Y-%m-%dT%H:%M:%SZ").to_string(),
    )
}

fn transcript_path(store: &Path, sid: &str) -> PathBuf {
    store.join("brain").join(sid).join(".system_generated").join("logs").join("transcript.jsonl")
}

fn append_lines(path: &Path, lines: &[Value]) -> TestResult {
    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent)?;
    }
    let mut file = std::fs::OpenOptions::new().create(true).append(true).open(path)?;
    for line in lines {
        writeln!(file, "{line}")?;
    }
    file.flush()?;
    Ok(())
}

fn agy_source(gemini_home: &Path, sid: &str) -> Source {
    let mut env = BTreeMap::new();
    env.insert("GEMINI_HOME".into(), gemini_home.display().to_string());
    Source {
        family: "antigravity".into(),
        agent_session_id: sid.into(),
        cwd: PathBuf::from("/tmp/project"),
        created_at: 0,
        argv: Some(vec!["agy".into(), "acp".into()]),
        env,
        unprompted: false,
    }
}

fn spawn_line(step: u64, at: u64, child_cid: &str, child_path: &Path) -> Value {
    let content = format!(
        "Created At: 2026-12-16T00:00:00Z\nCompleted At: 2026-12-16T00:00:01Z\n\
         Created the following subagent:\n{{\n  \"conversationId\":  \"{child_cid}\",\n  \
         \"logAbsoluteUri\":  \"file://{}\"\n}}\nThe subagent will send you a message.",
        child_path.display()
    );
    json!({
        "step_index": step,
        "source": "MODEL",
        "type": "GENERIC",
        "status": "DONE",
        "created_at": rfc3339(at),
        "content": content,
    })
}

fn catalog_models() -> Result<Models, Box<dyn std::error::Error>> {
    let catalog: crate::catalog::Catalog =
        serde_json::from_str(include_str!("../catalog/models-v1.json"))?;
    Ok(Models::from_catalog(&catalog))
}

#[test]
fn antigravity_main_and_subagent_tokens_spawns_cost_and_context() -> TestResult {
    let tmp = tempfile::tempdir()?;
    let store = tmp.path().join("antigravity-cli");
    let now = crate::store::now_ms();
    let t_2h = now.saturating_sub(2 * HOUR_MS);
    let t_10m = now.saturating_sub(10 * 60_000);
    let t_5m = now.saturating_sub(5 * 60_000);

    let main_path = transcript_path(&store, "main-conv");
    let child_a_path = transcript_path(&store, "child-a");
    let child_b_path = transcript_path(&store, "child-b");

    append_lines(
        &main_path,
        &[
            json!({
                "step_index": 1,
                "source": "MODEL",
                "type": "PLANNER_RESPONSE",
                "status": "DONE",
                "created_at": rfc3339(t_2h),
                "model": "gemini-4-neon-high",
                "input_tokens": 1000,
                "cache_read_tokens": 4000,
                "output_tokens": 200,
                "tool_calls": [{"name": "invoke_subagent", "args": {}}]
            }),
            spawn_line(2, t_2h + 1_000, "child-a", &child_a_path),
            json!({
                "step_index": 3,
                "source": "MODEL",
                "type": "PLANNER_RESPONSE",
                "status": "DONE",
                "created_at": rfc3339(t_10m),
                "model": "gemini-4-neon-high",
                "input_tokens": 500,
                "cache_read_tokens": 5500,
                "output_tokens": 100,
                "tool_calls": [{"name": "invoke_subagent", "args": {}}]
            }),
            spawn_line(4, t_10m + 1_000, "child-b", &child_b_path),
        ],
    )?;

    // Child A: 2 calls on gemini-4-hydrogen-medium, finishes cleanly (no tool_calls).
    append_lines(
        &child_a_path,
        &[
            json!({
                "step_index": 1,
                "source": "MODEL",
                "type": "PLANNER_RESPONSE",
                "status": "DONE",
                "created_at": rfc3339(t_2h + 2_000),
                "model": "gemini-4-hydrogen-medium",
                "input_tokens": 300,
                "cache_read_tokens": 700,
                "output_tokens": 50,
                "tool_calls": [{"name": "read_file", "args": {}}]
            }),
            json!({
                "step_index": 2,
                "source": "MODEL",
                "type": "PLANNER_RESPONSE",
                "status": "DONE",
                "created_at": rfc3339(t_2h + 5_000),
                "model": "gemini-4-hydrogen-medium",
                "input_tokens": 200,
                "cache_read_tokens": 1000,
                "output_tokens": 40,
                "content": "Done"
            }),
        ],
    )?;

    // Child B: 1 call with active tool_calls -> still live.
    append_lines(
        &child_b_path,
        &[json!({
            "step_index": 1,
            "source": "MODEL",
            "type": "PLANNER_RESPONSE",
            "status": "DONE",
            "created_at": rfc3339(t_5m),
            "model": "gemini-4-carbon-low",
            "input_tokens": 400,
            "cache_read_tokens": 600,
            "output_tokens": 80,
            "tool_calls": [{"name": "run_command", "args": {}}]
        })],
    )?;

    let source = agy_source(tmp.path(), "main-conv");
    let models = catalog_models()?;
    let mut tracker = Tracker::default();
    let stats = tracker
        .refresh(&source, now, &models)
        .ok_or("expected usage stats for antigravity chat")?;

    // Main: (1000+4000+200) + (500+5500+100) = 5200 + 6100 = 11300
    // Child A: (300+700+50) + (200+1000+40) = 1050 + 1240 = 2290
    // Child B: (400+600+80) = 1080
    assert_eq!(stats.tokens24h, Some(14_670));
    assert_eq!(stats.calls24h, Some(5));
    // Context stays the main chat's newest call (500 + 5500), never a subagent's.
    assert_eq!(stats.context_tokens, Some(6_000));
    assert_eq!(stats.context_window, Some(1_048_576));
    assert_eq!(tracker.model(), Some("gemini-4-neon-high"));
    assert_eq!(stats.launcher.as_deref(), Some("agy"));

    // Spawns: child A at t_2h (in 24h, outside 1h), child B at t_10m (in both).
    assert_eq!(stats.subagents24h, Some(2));
    assert_eq!(stats.subagents1h, Some(1));
    assert_eq!(stats.subagents_live, Some(1));

    // 1h per-model breakdown: main step 3 (neon) + child B step 1 (carbon).
    let by_model_1h = stats.tokens_by_model1h.as_ref().ok_or("missing tokens_by_model1h")?;
    assert_eq!(by_model_1h.get("gemini-4-neon-high"), Some(&6_100));
    assert_eq!(by_model_1h.get("gemini-4-carbon-low"), Some(&1_080));
    assert_eq!(by_model_1h.get("gemini-4-hydrogen-medium"), None);

    let cache_1h = stats.cache_read_by_model1h.as_ref().ok_or("missing cache_read_by_model1h")?;
    assert_eq!(cache_1h.get("gemini-4-neon-high"), Some(&5_500));
    assert_eq!(cache_1h.get("gemini-4-carbon-low"), Some(&600));

    // Exact pricing from bundled catalog:
    // neon (3 / 15 / 0.15): (1500*3 + 300*15 + 9500*0.15) / 1e6 = 0.010425
    // hydrogen (1.5 / 7.5 / 0.075): (500*1.5 + 90*7.5 + 1700*0.075) / 1e6 = 0.0015525
    // carbon (2 / 10 / 0.1): (400*2 + 80*10 + 600*0.1) / 1e6 = 0.00166
    // total = 0.0136375 -> rounded to 4 decimals = 0.0136
    assert_eq!(stats.cost_usd24h, Some(0.0136));
    // Cache read share: read = 4000+5500+700+1000+600 = 11800, rest = 1000+500+300+200+400 = 2400
    // 11800 / 14200 = 0.8309859 -> 0.831
    assert_eq!(stats.cache_read_share24h, Some(0.831));
    Ok(())
}

#[test]
fn antigravity_incremental_refresh_and_woken_subagent() -> TestResult {
    let tmp = tempfile::tempdir()?;
    let store = tmp.path().join("antigravity-cli");
    let now = crate::store::now_ms();
    let t0 = now.saturating_sub(60_000);

    let main_path = transcript_path(&store, "parent-wake");
    let child_path = transcript_path(&store, "child-wake");

    append_lines(
        &main_path,
        &[
            json!({
                "step_index": 1,
                "source": "MODEL",
                "type": "PLANNER_RESPONSE",
                "status": "DONE",
                "created_at": rfc3339(t0),
                "model": "gemini-4-neon-high",
                "input_tokens": 500,
                "cache_read_tokens": 0,
                "output_tokens": 50,
                "tool_calls": [{"name": "invoke_subagent", "args": {}}]
            }),
            spawn_line(2, t0 + 1_000, "child-wake", &child_path),
        ],
    )?;
    append_lines(
        &child_path,
        &[json!({
            "step_index": 1,
            "source": "MODEL",
            "type": "PLANNER_RESPONSE",
            "status": "DONE",
            "created_at": rfc3339(t0 + 2_000),
            "model": "gemini-4-neon-high",
            "input_tokens": 100,
            "cache_read_tokens": 200,
            "output_tokens": 20,
            "content": "Initial report"
        })],
    )?;

    let source = agy_source(tmp.path(), "parent-wake");
    let models = catalog_models()?;
    let mut tracker = Tracker::default();

    // Pass 1: child finished cleanly -> live = 0.
    let s1 = tracker.refresh(&source, now, &models).ok_or("pass 1 stats")?;
    assert_eq!(s1.tokens24h, Some(870));
    assert_eq!(s1.subagents24h, Some(1));
    assert_eq!(s1.subagents_live, Some(0));

    // Parent wakes child via send_message: child receives SYSTEM_MESSAGE and runs a tool call.
    append_lines(
        &child_path,
        &[
            json!({
                "step_index": 2,
                "source": "SYSTEM",
                "type": "SYSTEM_MESSAGE",
                "status": "DONE",
                "created_at": rfc3339(t0 + 10_000),
                "content": "Follow-up instruction"
            }),
            json!({
                "step_index": 3,
                "source": "MODEL",
                "type": "PLANNER_RESPONSE",
                "status": "DONE",
                "created_at": rfc3339(t0 + 11_000),
                "model": "gemini-4-neon-high",
                "input_tokens": 80,
                "cache_read_tokens": 300,
                "output_tokens": 30,
                "tool_calls": [{"name": "read_file", "args": {}}]
            }),
        ],
    )?;

    // Pass 2: new tokens added, spawn count stays 1, child is live again!
    let s2 = tracker.refresh(&source, now + 15_000, &models).ok_or("pass 2 stats")?;
    assert_eq!(s2.tokens24h, Some(870 + 410));
    assert_eq!(s2.calls24h, Some(3));
    assert_eq!(s2.subagents24h, Some(1));
    assert_eq!(s2.subagents_live, Some(1));

    // Child completes its follow-up turn.
    append_lines(
        &child_path,
        &[json!({
            "step_index": 4,
            "source": "MODEL",
            "type": "PLANNER_RESPONSE",
            "status": "DONE",
            "created_at": rfc3339(t0 + 20_000),
            "model": "gemini-4-neon-high",
            "input_tokens": 40,
            "cache_read_tokens": 360,
            "output_tokens": 10,
            "content": "Follow-up complete"
        })],
    )?;

    let s3 = tracker.refresh(&source, now + 25_000, &models).ok_or("pass 3 stats")?;
    assert_eq!(s3.tokens24h, Some(870 + 410 + 410));
    assert_eq!(s3.subagents24h, Some(1));
    assert_eq!(s3.subagents_live, Some(0));
    Ok(())
}

#[test]
fn antigravity_nested_grandchild_and_cycle_safety() -> TestResult {
    let tmp = tempfile::tempdir()?;
    let store = tmp.path().join("antigravity-cli");
    let now = crate::store::now_ms();
    let t0 = now.saturating_sub(30_000);

    let main_path = transcript_path(&store, "root-conv");
    let child_path = transcript_path(&store, "child-conv");
    let grand_path = transcript_path(&store, "grand-conv");

    append_lines(
        &main_path,
        &[
            // USER_INPUT quoting the spawn marker must NEVER be treated as a real spawn.
            json!({
                "step_index": 0,
                "source": "USER_EXPLICIT",
                "type": "USER_INPUT",
                "status": "DONE",
                "created_at": rfc3339(t0),
                "content": "Created the following subagent:\n{\"conversationId\": \"spoof-id\"}"
            }),
            json!({
                "step_index": 1,
                "source": "MODEL",
                "type": "PLANNER_RESPONSE",
                "status": "DONE",
                "created_at": rfc3339(t0 + 1_000),
                "model": "gemini-4-neon-high",
                "input_tokens": 100,
                "cache_read_tokens": 0,
                "output_tokens": 10
            }),
            spawn_line(2, t0 + 2_000, "child-conv", &child_path),
        ],
    )?;
    append_lines(
        &child_path,
        &[
            json!({
                "step_index": 1,
                "source": "MODEL",
                "type": "PLANNER_RESPONSE",
                "status": "DONE",
                "created_at": rfc3339(t0 + 3_000),
                "model": "gemini-4-neon-high",
                "input_tokens": 200,
                "cache_read_tokens": 0,
                "output_tokens": 20
            }),
            spawn_line(2, t0 + 4_000, "grand-conv", &grand_path),
        ],
    )?;
    // Grandchild attempts to reference root-conv and child-conv (cycles).
    append_lines(
        &grand_path,
        &[
            json!({
                "step_index": 1,
                "source": "MODEL",
                "type": "PLANNER_RESPONSE",
                "status": "DONE",
                "created_at": rfc3339(t0 + 5_000),
                "model": "gemini-4-neon-high",
                "input_tokens": 300,
                "cache_read_tokens": 0,
                "output_tokens": 30
            }),
            spawn_line(2, t0 + 6_000, "root-conv", &main_path),
            spawn_line(3, t0 + 7_000, "child-conv", &child_path),
        ],
    )?;

    let source = agy_source(tmp.path(), "root-conv");
    let models = Models::default();
    let mut tracker = Tracker::default();
    let stats = tracker.refresh(&source, now, &models).ok_or("root stats")?;

    // 110 + 220 + 330 = 660; only 2 real spawns (child-conv and grand-conv).
    assert_eq!(stats.tokens24h, Some(660));
    assert_eq!(stats.subagents24h, Some(2));
    assert_eq!(stats.calls24h, Some(3));
    Ok(())
}

#[test]
fn antigravity_dedup_uncountable_lost_and_escaped_records() -> TestResult {
    let at = "2026-12-16T10:00:00Z";
    let mut tail = Tail::default();

    // First call with step_index 1 counts.
    let call1 = serde_json::to_vec(&json!({
        "step_index": 1,
        "type": "PLANNER_RESPONSE",
        "status": "DONE",
        "created_at": at,
        "model": "gemini-4-neon-high",
        "input_tokens": 50,
        "cache_read_tokens": 100,
        "output_tokens": 10
    }))?;
    let c1 = classify_line(&call1, true, &tail);
    let Class::Counted { counts: Counts::Tokens(t), .. } = c1 else {
        return Err("expected Counted tokens".into());
    };
    assert_eq!(t.total, 160);
    assert_eq!(t.context, Some(150));
    tail.remember(&t.key);

    // Repeating step_index 1 is Duplicate.
    assert_eq!(classify_line(&call1, true, &tail), Class::Duplicate);

    // RUNNING / ERROR / CANCELLED without usage are Uncountable (never Lost).
    for status in ["RUNNING", "PENDING", "ERROR", "FAILED", "CANCELLED"] {
        let line = serde_json::to_vec(&json!({
            "step_index": 2,
            "type": "PLANNER_RESPONSE",
            "status": status,
            "created_at": at,
            "model": "gemini-4-neon-high"
        }))?;
        assert_eq!(classify_line(&line, true, &tail), Class::Uncountable);
    }

    // DONE with model but missing output_tokens is Lost.
    let missing_out = serde_json::to_vec(&json!({
        "step_index": 3,
        "type": "PLANNER_RESPONSE",
        "status": "DONE",
        "created_at": at,
        "model": "gemini-4-neon-high",
        "input_tokens": 50
    }))?;
    assert!(matches!(classify_line(&missing_out, true, &tail), Class::Lost { .. }));

    // Untimed DONE call is Lost.
    let untimed = serde_json::to_vec(&json!({
        "step_index": 4,
        "type": "PLANNER_RESPONSE",
        "status": "DONE",
        "model": "gemini-4-neon-high",
        "input_tokens": 50,
        "output_tokens": 10
    }))?;
    assert!(matches!(classify_line(&untimed, true, &tail), Class::Lost { at: None, .. }));

    // Escaped kind (`\u0050LANNER_RESPONSE`) inside the day makes counts unknown (None).
    let tmp = tempfile::tempdir()?;
    let store = tmp.path().join("antigravity-cli");
    let now = crate::store::now_ms();
    let p = transcript_path(&store, "escaped-conv");
    if let Some(parent) = p.parent() {
        std::fs::create_dir_all(parent)?;
    }
    let escaped_line = format!(
        "{{\"step_index\":1,\"type\":\"\\u0050LANNER_RESPONSE\",\"status\":\"DONE\",\"created_at\":\"{}\",\"input_tokens\":10,\"output_tokens\":5}}\n",
        rfc3339(now.saturating_sub(5_000))
    );
    std::fs::write(&p, escaped_line)?;
    let mut tracker = Tracker::default();
    let stats = tracker
        .refresh(&agy_source(tmp.path(), "escaped-conv"), now, &Models::default())
        .ok_or("escaped stats")?;
    assert_eq!(stats.tokens24h, None);
    Ok(())
}

#[test]
fn antigravity_locate_cli_flags_gui_store_traversal_and_archived() -> TestResult {
    let tmp = tempfile::tempdir()?;
    let now = crate::store::now_ms();

    // 1. Desktop GUI store fallback (`<GEMINI_HOME>/antigravity/brain/...`).
    let gui_store = tmp.path().join("antigravity");
    let gui_path = transcript_path(&gui_store, "gui-conv");
    append_lines(&gui_path, &[json!({"step_index": 0, "type": "USER_INPUT"})])?;
    let src = agy_source(tmp.path(), "gui-conv");
    assert_eq!(locate(&src, ".jsonl"), Some(gui_path));

    // 2. Explicit `--gemini-dir` and `--app-data-dir` argv flags win.
    let custom_gemini = tmp.path().join("custom-gemini");
    let custom_store = custom_gemini.join("custom-app");
    let custom_path = transcript_path(&custom_store, "flag-conv");
    append_lines(&custom_path, &[json!({"step_index": 0, "type": "USER_INPUT"})])?;
    let flag_src = Source {
        family: "antigravity".into(),
        agent_session_id: "flag-conv".into(),
        cwd: PathBuf::from("/tmp"),
        created_at: 0,
        argv: Some(vec![
            "agy".into(),
            "acp".into(),
            "--gemini-dir".into(),
            custom_gemini.display().to_string(),
            "--app-data-dir=custom-app".into(),
        ]),
        env: BTreeMap::new(),
        unprompted: false,
    };
    assert_eq!(locate(&flag_src, ".jsonl"), Some(custom_path));

    // 3. Traversal session id is rejected.
    let bad = agy_source(tmp.path(), "../escape");
    assert_eq!(locate(&bad, ".jsonl"), None);

    // 4. Archived `.jsonl.zst` transcript older than 24h reports known zeros, not None.
    let zst_path = tmp
        .path()
        .join("antigravity-cli/brain/archived-conv/.system_generated/logs/transcript.jsonl.zst");
    if let Some(parent) = zst_path.parent() {
        std::fs::create_dir_all(parent)?;
    }
    std::fs::write(&zst_path, b"zstd")?;
    let mut tracker = Tracker::default();
    let future_now = now.saturating_add(2 * DAY_MS);
    let archived_stats = tracker
        .refresh(&agy_source(tmp.path(), "archived-conv"), future_now, &Models::default())
        .ok_or("archived stats")?;
    assert_eq!(archived_stats.tokens24h, Some(0));
    assert_eq!(archived_stats.subagents24h, Some(0));
    Ok(())
}

#[test]
fn antigravity_save_load_and_settled_roundtrip() -> TestResult {
    let tmp = tempfile::tempdir()?;
    let store = tmp.path().join("antigravity-cli");
    let save_path = tmp.path().join("tracker.json");
    let now = crate::store::now_ms();
    let t0 = now.saturating_sub(15_000);

    let main_path = transcript_path(&store, "save-conv");
    let child_path = transcript_path(&store, "save-child");
    append_lines(
        &main_path,
        &[
            json!({
                "step_index": 1,
                "source": "MODEL",
                "type": "PLANNER_RESPONSE",
                "status": "DONE",
                "created_at": rfc3339(t0),
                "model": "gemini-4-neon-high",
                "input_tokens": 200,
                "cache_read_tokens": 800,
                "output_tokens": 50
            }),
            spawn_line(2, t0 + 1_000, "save-child", &child_path),
        ],
    )?;
    append_lines(
        &child_path,
        &[json!({
            "step_index": 1,
            "source": "MODEL",
            "type": "PLANNER_RESPONSE",
            "status": "DONE",
            "created_at": rfc3339(t0 + 2_000),
            "model": "gemini-4-neon-high",
            "input_tokens": 100,
            "cache_read_tokens": 400,
            "output_tokens": 25
        })],
    )?;

    let source = agy_source(tmp.path(), "save-conv");
    let models = catalog_models()?;
    let mut tracker = Tracker::default();
    let before = tracker.refresh(&source, now, &models).ok_or("before stats")?;
    assert!(tracker.save_if_due(&save_path, now));

    let mut loaded = Tracker::load(&save_path).ok_or("loaded tracker")?;
    let settled = loaded.settled(&source, now, &models).ok_or("settled stats")?;
    assert_eq!(settled.tokens24h, before.tokens24h);
    assert_eq!(settled.subagents24h, before.subagents24h);
    assert_eq!(settled.context_tokens, before.context_tokens);

    // Growing the child file invalidates `settled`.
    append_lines(
        &child_path,
        &[json!({
            "step_index": 2,
            "source": "MODEL",
            "type": "PLANNER_RESPONSE",
            "status": "DONE",
            "created_at": rfc3339(t0 + 5_000),
            "model": "gemini-4-neon-high",
            "input_tokens": 10,
            "cache_read_tokens": 10,
            "output_tokens": 5
        })],
    )?;
    assert!(loaded.settled(&source, now + 5_000, &models).is_none());
    Ok(())
}

#[test]
fn antigravity_old_lines_settle_context_without_counting_in_24h() -> TestResult {
    let tmp = tempfile::tempdir()?;
    let store = tmp.path().join("antigravity-cli");
    let now = crate::store::now_ms();
    let old = now.saturating_sub(DAY_MS + 60_000);
    let main_path = transcript_path(&store, "old-conv");
    append_lines(
        &main_path,
        &[json!({
            "step_index": 1,
            "source": "MODEL",
            "type": "PLANNER_RESPONSE",
            "status": "DONE",
            "created_at": rfc3339(old),
            "model": "gemini-4-neon-high",
            "input_tokens": 300,
            "cache_read_tokens": 1200,
            "output_tokens": 50
        })],
    )?;

    let models = catalog_models()?;
    let mut tracker = Tracker::default();
    let stats =
        tracker.refresh(&agy_source(tmp.path(), "old-conv"), now, &models).ok_or("old stats")?;
    assert_eq!(stats.tokens24h, Some(0));
    assert_eq!(stats.calls24h, Some(0));
    assert_eq!(stats.context_tokens, Some(1_500));
    assert_eq!(stats.context_window, Some(1_048_576));
    assert_eq!(tracker.model(), Some("gemini-4-neon-high"));
    Ok(())
}

#[test]
fn models_from_catalog_prioritizes_google_and_strips_effort_suffixes() -> TestResult {
    let mut catalog: crate::catalog::Catalog =
        serde_json::from_str(include_str!("../catalog/models-v1.json"))?;
    // Inject a reseller copy with a bogus price; first-party `google/` must win.
    if let Some(mut bogus) = catalog.models.get("google/gemini-4-neon").cloned() {
        bogus.cost = Some(crate::catalog::ModelCost {
            input: Some(999.0),
            output: Some(999.0),
            cache_read: Some(999.0),
            cache_write: None,
        });
        catalog.models.insert("openrouter/gemini-4-neon".into(), bogus);
    }
    let models = Models::from_catalog(&catalog);
    let neon = models.prices("gemini-4-neon-high").ok_or("gemini-4-neon-high price")?;
    assert_eq!(neon, Prices { input: 3.0, output: 15.0, cache_read: 0.15, cache_write: 3.0 });
    assert_eq!(models.window("google/gemini-4-neon-xhigh"), Some(1_048_576));
    assert!(models.prices("gemini-4-carbon-low").is_some());
    assert!(models.prices("gemini-4-hydrogen-medium").is_some());
    assert!(models.prices("no-such-model-high").is_none());
    Ok(())
}
