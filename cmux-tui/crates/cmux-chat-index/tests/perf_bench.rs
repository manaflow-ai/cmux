//! Wave 21B performance benchmarks for `cmux-chat-index`.
//!
//! Run on the CI fleet with:
//! `cargo test -p cmux-chat-index --release --test it perf_bench::bench_wave21b_all -- --ignored --nocapture`

use std::collections::HashMap;
use std::fs;
use std::io::{BufWriter, Write};
use std::path::Path;
use std::time::Instant;

use cmux_chat_index::{
    AdapterConfig, AdapterKind, ChatEntry, ChatIndex, ChatRoot, RootSource, parse_rfc3339_ms,
    read_file, scan_root, title_line, transcript, without_client_context,
};

struct Fnv1a(u64);

impl Fnv1a {
    fn new() -> Self {
        Self(0xcbf2_9ce4_8422_2325)
    }

    fn bytes(&mut self, data: &[u8]) {
        for &b in data {
            self.0 = (self.0 ^ u64::from(b)).wrapping_mul(0x0100_0000_01b3);
        }
        self.0 = (self.0 ^ 0xff).wrapping_mul(0x0100_0000_01b3);
    }

    fn u64(&mut self, v: u64) {
        self.bytes(&v.to_le_bytes());
    }

    fn i64(&mut self, v: i64) {
        self.bytes(&v.to_le_bytes());
    }

    fn opt_str(&mut self, s: Option<&str>) {
        match s {
            Some(v) => {
                self.bytes(&[1]);
                self.bytes(v.as_bytes());
            }
            None => self.bytes(&[0]),
        }
    }

    fn opt_i64(&mut self, v: Option<i64>) {
        match v {
            Some(n) => {
                self.bytes(&[1]);
                self.i64(n);
            }
            None => self.bytes(&[0]),
        }
    }

    fn opt_u64(&mut self, v: Option<u64>) {
        match v {
            Some(n) => {
                self.bytes(&[1]);
                self.u64(n);
            }
            None => self.bytes(&[0]),
        }
    }

    fn entry(&mut self, e: &ChatEntry) {
        self.bytes(e.harness.id().as_bytes());
        self.bytes(e.session_id.as_bytes());
        self.opt_str(e.title.as_deref());
        self.opt_str(e.cwd.as_deref());
        self.opt_i64(e.created_ms);
        self.opt_u64(e.message_count);
        self.opt_str(e.originator.as_deref());
        self.bytes(&[u8::from(e.archived)]);
    }

    fn finish(self) -> u64 {
        self.0
    }
}

fn build_claude_corpus(dir: &Path, count: usize) {
    let assistant_pad =
        "The patch avoids redundant DOM parsing in the indexing pipeline. ".repeat(38);
    let tool_pad = "src/runtime/pipeline.rs:42: fn scan_window(buf: &[u8]) -> usize\n".repeat(40);
    for i in 0..count {
        let proj = dir.join(format!("-Users-dev-repo-{}", i % 16));
        fs::create_dir_all(&proj).expect("mkdir");
        let path = proj.join(format!("00000000-0000-4000-8000-{i:012}.jsonl"));
        let mut out = BufWriter::new(fs::File::create(&path).expect("create"));
        let ts = format!(
            "2026-10-{:02}T{:02}:{:02}:{:02}.{:03}Z",
            (i % 28) + 1,
            i % 24,
            i % 60,
            (i * 7) % 60,
            (i * 137) % 1000
        );
        // Line 1: meta or progress
        writeln!(
            out,
            r#"{{"type":"progress","cwd":"/Users/dev/repo-{}","sessionId":"00000000-0000-4000-8000-{i:012}","timestamp":"{ts}","data":{{"step":"init","detail":"{assistant_pad}"}}}}"#,
            i % 16
        ).expect("write");
        // Line 2: first typed user prompt
        writeln!(
            out,
            r#"{{"type":"user","isSidechain":false,"cwd":"/Users/dev/repo-{}","sessionId":"00000000-0000-4000-8000-{i:012}","timestamp":"{ts}","message":{{"role":"user","content":"Optimize chat index scan pass {i} without DOM allocations<cmux-workspace-context>ws={i}</cmux-workspace-context>"}}}}"#,
            i % 16
        ).expect("write");
        // Mix of smaller (~45 KiB) and larger (~200 KiB, spans head+middle+tail) sessions
        let rounds = if i % 4 == 0 { 28 } else { 7 };
        for r in 0..rounds {
            writeln!(
                out,
                r#"{{"type":"assistant","cwd":"/Users/dev/repo-{}","timestamp":"{ts}","message":{{"role":"assistant","content":[{{"type":"thinking","thinking":"{assistant_pad}"}},{{"type":"text","text":"Step {r}: {assistant_pad}"}}]}}}}"#,
                i % 16
            ).expect("write");
            writeln!(
                out,
                r#"{{"type":"user","cwd":"/Users/dev/repo-{}","timestamp":"{ts}","message":{{"role":"user","content":[{{"type":"tool_result","tool_use_id":"toolu_{r}","content":"{tool_pad}"}}]}}}}"#,
                i % 16
            ).expect("write");
            writeln!(
                out,
                r#"{{"type":"file-history-snapshot","messageId":"m-{r}","snapshot":{{"trackedFileBackups":{{"a.rs":{{"hash":"{:016x}"}}}}}}}}"#,
                i * 1000 + r
            ).expect("write");
        }
        if i % 7 == 0 {
            writeln!(out, r#"{{"type":"ai-title","aiTitle":"Indexed session {i} summary"}}"#)
                .expect("write");
        }
        if i % 11 == 0 {
            writeln!(out, r#"{{"type":"custom-title","customTitle":"Renamed chat {i} 🚀"}}"#)
                .expect("write");
        }
        if i % 13 == 0 {
            writeln!(
                out,
                r#"{{"type":"relocated","relocatedCwd":"/Users/dev/moved-repo-{}"}}"#,
                i % 8
            )
            .expect("write");
        }
        out.flush().expect("flush");
    }
}

fn build_claude_large_file(path: &Path, rows: usize) {
    let mut out = BufWriter::with_capacity(256 * 1024, fs::File::create(path).expect("create"));
    let body = "x".repeat(2048);
    writeln!(
        out,
        r#"{{"type":"user","isSidechain":false,"cwd":"/Users/dev/large","sessionId":"00000000-0000-4000-8000-999999999999","timestamp":"2026-10-15T12:34:56.789Z","message":{{"role":"user","content":"Large session prompt for streaming benchmark"}}}}"#
    ).expect("write");
    for r in 1..rows {
        if r % 50 == 0 {
            writeln!(
                out,
                r#"{{"type":"user","cwd":"/Users/dev/large","timestamp":"2026-10-15T12:35:00.000Z","message":{{"role":"user","content":[{{"type":"tool_result","content":"{body}"}}]}}}}"#
            ).expect("write");
        } else if r % 3 == 0 {
            writeln!(
                out,
                r#"{{"type":"progress","cwd":"/Users/dev/large","timestamp":"2026-10-15T12:35:00.000Z","data":{{"chunk":"{body}"}}}}"#
            ).expect("write");
        } else {
            writeln!(
                out,
                r#"{{"type":"assistant","cwd":"/Users/dev/large","timestamp":"2026-10-15T12:35:00.000Z","message":{{"role":"assistant","content":[{{"type":"text","text":"{body}"}}]}}}}"#
            ).expect("write");
        }
    }
    writeln!(
        out,
        r#"{{"type":"last-prompt","lastPrompt":"Final follow-up question in large chat"}}"#
    )
    .expect("write");
    out.flush().expect("flush");
}

fn build_codex_corpus(dir: &Path, count: usize) {
    let sessions = dir.join("sessions/2026/10/15");
    fs::create_dir_all(&sessions).expect("mkdir");
    let big_instructions =
        "You are a helpful coding assistant. Follow all workspace conventions. ".repeat(400);
    let assistant_body = "Applying zero-DOM field extraction to the rollout scanner. ".repeat(35);
    for i in 0..count {
        let path = sessions.join(format!(
            "rollout-2026-10-15T{:02}-{:02}-{:02}-00000000-0000-4000-8000-{i:012}.jsonl",
            i % 24,
            i % 60,
            (i * 3) % 60
        ));
        let mut out = BufWriter::new(fs::File::create(&path).expect("create"));
        writeln!(
            out,
            r#"{{"type":"session_meta","timestamp":"2026-10-15T10:00:00.123Z","payload":{{"id":"00000000-0000-4000-8000-{i:012}","cwd":"/Users/dev/codex-{}","originator":"Codex Desktop","timestamp":"2026-10-15T10:00:00.123Z","instructions":"{big_instructions}"}}}}"#,
            i % 10
        ).expect("write");
        if i % 2 == 0 {
            // Current Codex response_item with content_item_kinds
            for t in 0..12 {
                writeln!(
                    out,
                    r#"{{"type":"response_item","payload":{{"type":"message","role":"user","internal_chat_message_metadata_passthrough":{{"content_item_kinds":["user.text"]}},"content":[{{"type":"input_text","text":"Codex prompt {i} turn {t}"}}]}}}}"#
                ).expect("write");
                writeln!(
                    out,
                    r#"{{"type":"response_item","payload":{{"type":"message","role":"assistant","content":[{{"type":"output_text","text":"{assistant_body}"}}]}}}}"#
                ).expect("write");
                writeln!(
                    out,
                    r#"{{"type":"event_msg","payload":{{"type":"agent_reasoning","text":"{assistant_body}"}}}}"#
                ).expect("write");
            }
        } else {
            // Event-based user_message rollout
            for t in 0..12 {
                writeln!(
                    out,
                    r###"{{"type":"event_msg","payload":{{"type":"user_message","message":"## My request for Codex:\nFix rollout scan latency {i} turn {t}"}}}}"###
                ).expect("write");
                writeln!(
                    out,
                    r#"{{"type":"response_item","payload":{{"type":"message","role":"assistant","content":[{{"type":"output_text","text":"{assistant_body}"}}]}}}}"#
                ).expect("write");
            }
        }
        out.flush().expect("flush");
    }
}

fn build_transcript_files(dir: &Path) -> (std::path::PathBuf, std::path::PathBuf) {
    let copilot = dir.join("events.jsonl");
    {
        let mut out = BufWriter::new(fs::File::create(&copilot).expect("create"));
        let chunk =
            "Detailed analysis of performance bottlenecks and zero-copy streaming. ".repeat(14);
        writeln!(out, r#"{{"type":"session.start","timestamp":"2026-10-15T10:00:00.000Z","data":{{"sessionId":"cop-1"}}}}"#).expect("write");
        for turn in 0..320 {
            let ts = format!("2026-10-15T10:{:02}:{:02}.125Z", (turn / 60) % 60, turn % 60);
            writeln!(
                out,
                r#"{{"type":"user.message","timestamp":"{ts}","data":{{"content":"Investigate turn {turn} throughput and latency"}}}}"#
            ).expect("write");
            for seg in 0..6 {
                writeln!(
                    out,
                    r#"{{"type":"tool.execution_progress","timestamp":"{ts}","data":{{"output":"{chunk}"}}}}"#
                ).expect("write");
                writeln!(
                    out,
                    r#"{{"type":"assistant.message","timestamp":"{ts}","data":{{"content":"Segment {seg}: {chunk}"}}}}"#
                ).expect("write");
            }
        }
        out.flush().expect("flush");
    }

    let droid = dir.join("droid.jsonl");
    {
        let mut out = BufWriter::new(fs::File::create(&droid).expect("create"));
        let chunk = "Inspecting symbol table and streaming frame decoder in Rust. ".repeat(12);
        writeln!(out, r#"{{"type":"session_start","id":"droid-1","cwd":"/Users/dev/app"}}"#)
            .expect("write");
        for turn in 0..260 {
            let ts = format!("2026-10-15T11:{:02}:{:02}.500+02:00", (turn / 60) % 60, turn % 60);
            writeln!(
                out,
                r#"{{"type":"message","timestamp":"{ts}","message":{{"role":"user","content":[{{"type":"text","text":"Droid prompt {turn} for benchmark"}}]}}}}"#
            ).expect("write");
            for seg in 0..5 {
                writeln!(
                    out,
                    r#"{{"type":"message","timestamp":"{ts}","message":{{"role":"assistant","content":[{{"type":"text","text":"Reply {seg}: {chunk}"}}]}}}}"#
                ).expect("write");
            }
        }
        out.flush().expect("flush");
    }
    (copilot, droid)
}

#[test]
#[ignore = "benchmark"]
fn bench_wave21b_all() {
    let tmp = tempfile::tempdir().expect("tempdir");

    // 1. Claude Code cold scan (160 realistic JSONL sessions)
    let claude_dir = tmp.path().join("claude_projects");
    build_claude_corpus(&claude_dir, 160);
    let claude_cfg =
        AdapterConfig { kind: AdapterKind::ClaudeCode, root: claude_dir, max_files: 1000 };
    let empty_prior = HashMap::new();
    // Warmup
    let _ = scan_root(&claude_cfg, &empty_prior).expect("warmup claude");
    let mut claude_times = Vec::new();
    let mut claude_hash = 0u64;
    for _ in 0..5 {
        let t0 = Instant::now();
        let scan = scan_root(&claude_cfg, &empty_prior).expect("scan claude");
        claude_times.push(t0.elapsed().as_secs_f64() * 1000.0);
        let mut entries = scan.entries;
        entries.sort_by(|a, b| a.session_id.cmp(&b.session_id));
        let mut h = Fnv1a::new();
        for e in &entries {
            h.entry(e);
        }
        claude_hash = h.finish();
    }
    claude_times.sort_by(f64::total_cmp);

    // 2. Large Claude Code file read (8,000 rows ~18 MiB)
    let large_path = tmp.path().join("00000000-0000-4000-8000-999999999999.jsonl");
    build_claude_large_file(&large_path, 8_000);
    let _ = read_file(AdapterKind::ClaudeCode, &large_path, None).expect("warmup large");
    let mut large_times = Vec::new();
    let mut large_hash = 0u64;
    for _ in 0..5 {
        let t0 = Instant::now();
        let read = read_file(AdapterKind::ClaudeCode, &large_path, None).expect("read large");
        large_times.push(t0.elapsed().as_secs_f64() * 1000.0);
        let mut h = Fnv1a::new();
        if let Some(e) = &read.entry {
            h.entry(e);
        }
        h.u64(read.state.offset);
        large_hash = h.finish();
    }
    large_times.sort_by(f64::total_cmp);

    // 3. Codex cold scan (120 realistic rollouts with large instructions)
    let codex_dir = tmp.path().join("codex_home");
    build_codex_corpus(&codex_dir, 120);
    let codex_cfg = AdapterConfig { kind: AdapterKind::Codex, root: codex_dir, max_files: 1000 };
    let _ = scan_root(&codex_cfg, &empty_prior).expect("warmup codex");
    let mut codex_times = Vec::new();
    let mut codex_hash = 0u64;
    for _ in 0..5 {
        let t0 = Instant::now();
        let scan = scan_root(&codex_cfg, &empty_prior).expect("scan codex");
        codex_times.push(t0.elapsed().as_secs_f64() * 1000.0);
        let mut entries = scan.entries;
        entries.sort_by(|a, b| a.session_id.cmp(&b.session_id));
        let mut h = Fnv1a::new();
        for e in &entries {
            h.entry(e);
        }
        codex_hash = h.finish();
    }
    codex_times.sort_by(f64::total_cmp);

    // 4. Transcript read_turns (Copilot CLI + Droid JSONL, >MAX_TURNS, multi-segment answers)
    let (copilot_path, droid_path) = build_transcript_files(tmp.path());
    let _ = transcript::read_turns(AdapterKind::CopilotCli, &copilot_path, "cop-1")
        .expect("warmup copilot");
    let _ =
        transcript::read_turns(AdapterKind::Droid, &droid_path, "droid-1").expect("warmup droid");
    let mut tr_times = Vec::new();
    let mut tr_hash = 0u64;
    for _ in 0..7 {
        let t0 = Instant::now();
        let t1 =
            transcript::read_turns(AdapterKind::CopilotCli, &copilot_path, "cop-1").expect("cop");
        let t2 = transcript::read_turns(AdapterKind::Droid, &droid_path, "droid-1").expect("droid");
        tr_times.push(t0.elapsed().as_secs_f64() * 1000.0);
        let mut h = Fnv1a::new();
        for t in t1.iter().chain(t2.iter()) {
            h.bytes(t.prompt.as_bytes());
            h.bytes(t.answer.as_bytes());
            h.opt_u64(t.prompt_at);
            h.opt_u64(t.answer_at);
        }
        tr_hash = h.finish();
    }
    tr_times.sort_by(f64::total_cmp);

    // 5. parse_rfc3339_ms batch (10,000 timestamps x 40 rounds = 400,000 parses)
    let timestamps: Vec<String> = (0..10_000)
        .map(|i| match i % 5 {
            0 => format!(
                "2026-{:02}-{:02}T{:02}:{:02}:{:02}.{:03}Z",
                (i % 12) + 1,
                (i % 28) + 1,
                i % 24,
                i % 60,
                (i * 7) % 60,
                i % 1000
            ),
            1 => format!(
                "2025-{:02}-{:02}T{:02}:{:02}:{:02}+05:30",
                (i % 12) + 1,
                (i % 28) + 1,
                i % 24,
                i % 60,
                (i * 11) % 60
            ),
            2 => format!(
                "2024-{:02}-{:02} {:02}:{:02}:{:02}.{:06}-07:00",
                (i % 12) + 1,
                (i % 28) + 1,
                i % 24,
                i % 60,
                (i * 13) % 60,
                i % 1_000_000
            ),
            3 => format!(
                "  2026-{:02}-{:02}t{:02}:{:02}:{:02}.{:01}z  ",
                (i % 12) + 1,
                (i % 28) + 1,
                i % 24,
                i % 60,
                i % 60,
                i % 10
            ),
            _ => format!("not-a-timestamp-{i}"),
        })
        .collect();
    let mut ts_times = Vec::new();
    let mut ts_hash = 0u64;
    for _ in 0..7 {
        let t0 = Instant::now();
        let mut acc = 0xcbf2_9ce4_8422_2325u64;
        for _ in 0..40 {
            for s in &timestamps {
                let v = match parse_rfc3339_ms(s) {
                    Some(ms) => (ms as u64) ^ 0x9e37_79b9_7f4a_7c15,
                    None => 0x517c_c1b7_2722_0a95,
                };
                acc = (acc ^ v).wrapping_mul(0x0100_0000_01b3);
            }
        }
        ts_times.push(t0.elapsed().as_secs_f64() * 1000.0);
        ts_hash = std::hint::black_box(acc);
    }
    ts_times.sort_by(f64::total_cmp);

    // 6. title_line + without_client_context batch (long lines, Unicode, context tags)
    let long_ascii = format!("Refactor hot scanning path {}", "abcd1234 ".repeat(600));
    let long_unicode = format!("优化聊天索引性能 {}", "日本語テスト🚀 ".repeat(300));
    let with_ctx = format!(
        "Short prompt title<cmux-workspace-context>{}</cmux-workspace-context>",
        "meta ".repeat(200)
    );
    let prompts: Vec<String> = (0..2_000)
        .map(|i| match i % 4 {
            0 => format!("{long_ascii} #{i}"),
            1 => format!("{long_unicode} #{i}"),
            2 => format!("{with_ctx} #{i}"),
            _ => format!("\n  \n  Normal concise prompt {i}\nSecond line with details\n"),
        })
        .collect();
    let mut text_times = Vec::new();
    let mut text_hash = 0u64;
    for _ in 0..7 {
        let t0 = Instant::now();
        let mut h = Fnv1a::new();
        for _ in 0..5 {
            for p in &prompts {
                let cleaned = without_client_context(p);
                h.u64(cleaned.len() as u64);
                let t = title_line(p);
                h.opt_str(t.as_deref());
            }
        }
        text_times.push(t0.elapsed().as_secs_f64() * 1000.0);
        text_hash = h.finish();
    }
    text_times.sort_by(f64::total_cmp);

    // 7. ChatIndex merge & load (2,000 chats from cache)
    let merge_dir = tmp.path().join("merge_projects");
    for i in 0..2_000 {
        let proj = merge_dir.join(format!("-Users-dev-ws-{}", i % 20));
        fs::create_dir_all(&proj).expect("mkdir");
        let p = proj.join(format!("00000000-0000-4000-8000-{i:012}.jsonl"));
        let line = format!(
            r#"{{"type":"user","isSidechain":false,"cwd":"/Users/dev/ws-{}","sessionId":"00000000-0000-4000-8000-{i:012}","timestamp":"2026-10-01T01:{:02}:{:02}.000Z","message":{{"role":"user","content":"Merge benchmark chat {i}"}}}}"#,
            i % 20,
            (i / 60) % 60,
            i % 60
        );
        fs::write(&p, format!("{line}\n")).expect("write");
    }
    let merge_root = ChatRoot {
        harness: AdapterKind::ClaudeCode,
        real_path: merge_dir.canonicalize().expect("canon"),
        path: merge_dir.clone(),
        source: RootSource::Default,
        aliases: Vec::new(),
        accounts: vec!["work".into()],
    };
    let mut init_idx = ChatIndex::new(vec![merge_root.clone()]);
    init_idx.rescan_all();
    let cache_path = tmp.path().join("merge_cache.json");
    init_idx.save(&cache_path).expect("save cache");

    let mut merge_times = Vec::new();
    let mut merge_hash = 0u64;
    for _ in 0..7 {
        let t0 = Instant::now();
        let idx = ChatIndex::load(&cache_path, vec![merge_root.clone()]);
        merge_times.push(t0.elapsed().as_secs_f64() * 1000.0);
        let mut entries: Vec<_> = idx.newest_first().map(|c| &c.entry).collect();
        entries.sort_by(|a, b| a.session_id.cmp(&b.session_id));
        let mut h = Fnv1a::new();
        for e in entries {
            h.entry(e);
        }
        merge_hash = h.finish();
    }
    merge_times.sort_by(f64::total_cmp);

    eprintln!("=== WAVE 21B BENCHMARK RESULTS (median ms, 64-bit FNV-1a) ===");
    eprintln!(
        "BENCH claude_cold_scan_160:   median={:.3}ms  min={:.3}ms  checksum={claude_hash:#018x}",
        claude_times[claude_times.len() / 2],
        claude_times[0]
    );
    eprintln!(
        "BENCH claude_large_18mb_read: median={:.3}ms  min={:.3}ms  checksum={large_hash:#018x}",
        large_times[large_times.len() / 2],
        large_times[0]
    );
    eprintln!(
        "BENCH codex_cold_scan_120:    median={:.3}ms  min={:.3}ms  checksum={codex_hash:#018x}",
        codex_times[codex_times.len() / 2],
        codex_times[0]
    );
    eprintln!(
        "BENCH transcript_read_turns:  median={:.3}ms  min={:.3}ms  checksum={tr_hash:#018x}",
        tr_times[tr_times.len() / 2],
        tr_times[0]
    );
    eprintln!(
        "BENCH parse_rfc3339_ms_400k:  median={:.3}ms  min={:.3}ms  checksum={ts_hash:#018x}",
        ts_times[ts_times.len() / 2],
        ts_times[0]
    );
    eprintln!(
        "BENCH title_line_ctx_10k:     median={:.3}ms  min={:.3}ms  checksum={text_hash:#018x}",
        text_times[text_times.len() / 2],
        text_times[0]
    );
    eprintln!(
        "BENCH chat_index_load_2000:   median={:.3}ms  min={:.3}ms  checksum={merge_hash:#018x}",
        merge_times[merge_times.len() / 2],
        merge_times[0]
    );
}
