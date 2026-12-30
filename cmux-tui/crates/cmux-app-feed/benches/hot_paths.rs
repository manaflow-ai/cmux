//! Release hot-path benchmark for `cmux-app-feed`:
//! - `text::scrub` (clean batch of 256 commands/outputs, and mixed-secret batch of 128)
//! - `text::scrub_prefix` (64 x 24 KiB terminal outputs)
//! - `text::visible` + `text::cut` + `text::count` + `text::prefix` (256 mixed ASCII/Unicode/bidi)
//! - `json::canonical` + `prompt::digest` (256 nested permission requests)
//! - `bridge::post_body` + `bridge::posted` (128 end-to-end permission/question posts)
//! - `proof::shown_sha256` + `proof::keys` + `proof::context_of_token` (256 proof/token ops)
//! - `AppFeed::call` (`app_feed_prompt` + `app_feed_desk_item` batch of 64 FFI calls)
//!
//! Prints deterministic 64-bit FNV-1a checksums alongside min/median/mean timings (7 rounds)
//! so BEFORE and AFTER runs prove bit-exact output equivalence under `opt-level = "z"`.

use std::hint::black_box;
use std::time::Instant;

use cmux_app_feed::AppFeed;
use cmux_app_feed::bridge::{Strings, post_body, posted};
use cmux_app_feed::json::canonical;
use cmux_app_feed::prompt::digest;
use cmux_app_feed::proof::{context_of_token, install_of_token, keys, shown_sha256};
use cmux_app_feed::text::{
    count, cut, prefix, same_ignoring_case, scrub, scrub_prefix, shell_quoted, visible,
};
use serde_json::{Map, Value, json};

const ROUNDS: usize = 7;
const FNV_OFFSET: u64 = 0xcbf2_9ce4_8422_2325;
const FNV_PRIME: u64 = 0x0000_0100_0000_01b3;

fn fnv_bytes(mut h: u64, bytes: &[u8]) -> u64 {
    for &b in bytes {
        h ^= u64::from(b);
        h = h.wrapping_mul(FNV_PRIME);
    }
    h
}

fn fnv_str(h: u64, s: &str) -> u64 {
    let h = fnv_bytes(h, &(s.len() as u64).to_le_bytes());
    fnv_bytes(h, s.as_bytes())
}

fn fnv_value(h: u64, v: &Value) -> u64 {
    fnv_str(h, &canonical(v))
}

fn run_bench<F>(name: &str, mut f: F)
where
    F: FnMut() -> u64,
{
    let warmup = black_box(f());
    let mut times_us = Vec::with_capacity(ROUNDS);
    let mut checksum = warmup;
    for _ in 0..ROUNDS {
        let start = Instant::now();
        let out = black_box(f());
        let elapsed_us = start.elapsed().as_secs_f64() * 1_000_000.0;
        assert_eq!(out, warmup, "{name}: checksum drifted across rounds");
        checksum = out;
        times_us.push(elapsed_us);
    }
    times_us.sort_by(|a, b| a.total_cmp(b));
    let min = times_us.first().copied().unwrap_or(0.0);
    let median = times_us.get(ROUNDS / 2).copied().unwrap_or(0.0);
    let mean = times_us.iter().sum::<f64>() / (ROUNDS as f64);
    println!(
        "{name:<36} min={min:>9.1}us  median={median:>9.1}us  mean={mean:>9.1}us  checksum={checksum:016x}"
    );
}

fn make_clean_texts(n: usize) -> Vec<String> {
    let templates = [
        "cargo test -p cmux-app-feed --all-targets -- --nocapture",
        "git diff --stat origin/feat-cmux-next...HEAD && git status -sb",
        "swift build --package-path Packages/macOS/CmuxNext --configuration release",
        "rg -n \"FeedApproveProofCheck\" Packages/macOS/CmuxNext/Sources/CmuxNextApp/Feed",
        "python3 scripts/ci/check_huge_files.py check --base origin/feat-cmux-next",
        "Running 48 unit tests across workspace crates... all 48 passed in 0.42s (0 skipped, 0 failed).",
        "Compiling cmux-layout-reducer v0.1.0 (/workspace/cmux-tui/crates/cmux-layout-reducer)\nFinished `dev` profile [unoptimized + debuginfo] target(s) in 3.14s",
        "https://github.com/manaflow-ai/cmux/pull/89351/files#diff-a1b2c3d4e5f60708",
    ];
    (0..n)
        .map(|i| {
            let base = templates[i % templates.len()];
            format!(
                "[step-{i:03}] {base} --iteration={i} --path=/Users/dev/project/src/module_{i}.rs"
            )
        })
        .collect()
}

fn make_mixed_secret_texts(n: usize) -> Vec<String> {
    let samples = [
        "curl -H \"Authorization: Bearer eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJzdWIiOiJ1c2VyXzEyMyJ9.SflKxwRJSMeKKF2QT4fwpMeJf36POk6yJV_adQssw5c\" https://api.example.com/v1/items",
        "export GITHUB_TOKEN=ghp_1234567890abcdefghijklmnop && gh pr list",
        "git clone https://alice:s3cr3tpass@github.com/org/private-repo.git /tmp/repo",
        "AWS_ACCESS_KEY_ID=AKIAIOSFODNN7EXAMPLE aws s3 ls s3://bucket/prefix",
        "OPENAI_API_KEY=sk-proj-abcdefghijklmnopqrstuvwxyz0123456789 python3 run.py",
        "normal command: cargo clippy -p cmux-app-feed --all-targets -- -D warnings",
        "config: api_key=\"AIzaSyDaGmWKa4JsXZ-HjGw7ISLn_3namBGewQe\" && npm_token=npm_1234567890abcdefghijklmnopqrstuv",
        concat!(
            "-----BEGIN ",
            "RSA PRIVATE KEY-----\nMIIEowIBAAKCAQEAtestkeydata1234567890\n-----END ",
            "RSA PRIVATE KEY-----\ndone"
        ),
    ];
    (0..n).map(|i| format!("job={i:03} {}", samples[i % samples.len()])).collect()
}

fn make_long_outputs(n: usize) -> Vec<String> {
    let chunk = "2026-12-26T00:00:00Z INFO runner: compiling target module with opt-level=z and checking parity results ok\n";
    let base_clean: String = chunk.repeat(240);
    let mut base_secret = base_clean.clone();
    base_secret.insert_str(4096, "Authorization: Bearer supersecret_token_9876543210\n");
    (0..n)
        .map(|i| {
            if i % 4 == 0 {
                format!("run={i} {base_secret}")
            } else {
                format!("run={i} {base_clean}")
            }
        })
        .collect()
}

fn make_text_samples(n: usize) -> Vec<String> {
    let base = [
        "Run cargo test across cmux-app-feed and verify parity with Foundation serialization rules",
        "Allow \u{202E}reversed\u{200B} command\u{FEFF} with zero-width\u{2060} markers and café naïve résumé",
        "Line one\r\nLine two\r\nLine three with trailing spaces   \t  ",
        "A longer plain ASCII agent tool description repeated several times so cut(text, 200) exercises the truncation boundary cleanly across many characters in a realistic prompt banner and summary line without non-ASCII scalars at all",
        "日本語のテキストと絵文字👨‍👩‍👧‍👦が混ざった長いプロンプト説明文でグラフェム境界の切り詰めと不可視文字\u{200D}\u{200B}処理を検証するテストケース",
    ];
    (0..n)
        .map(|i| {
            let s = base[i % base.len()];
            format!("{s} #{i:03} {s}")
        })
        .collect()
}

fn make_permission_requests(n: usize) -> Vec<Value> {
    let options = json!([
        {"optionId": "allow_1", "kind": "allow_once", "name": "Allow once"},
        {"optionId": "always_1", "kind": "allow_always", "name": "Always allow"},
        {"optionId": "reject_1", "kind": "reject_once", "name": "Deny"},
    ]);
    (0..n)
        .map(|i| {
            let mut raw_input = Map::new();
            if i % 3 == 0 {
                raw_input.insert(
                    "command".into(),
                    json!([
                        "git",
                        "commit",
                        "-m",
                        format!("fix(feed): update item #{i} with quotes and path/to/file")
                    ]),
                );
            } else if i % 3 == 1 {
                raw_input.insert(
                    "command".into(),
                    json!(format!(
                        "cargo test -p cmux-app-feed --test parity -- --exact case_{i} && echo \"done\\nnext\""
                    )),
                );
            } else {
                raw_input.insert(
                    "command".into(),
                    json!(format!(
                        "curl -H Authorization: Bearer tok_{i}_abcdefgh https://api.example.com/v1/{i}"
                    )),
                );
            }
            raw_input.insert("cwd".into(), json!(format!("/Users/dev/cmux/worktrees/lane-{i}")));
            raw_input.insert("timeout_ms".into(), json!(30000.0));
            raw_input.insert("path".into(), json!(format!("crates/cmux-app-feed/src/file_{i}.rs")));
            raw_input.insert(
                "description".into(),
                json!(format!("Verify module #{i} with \"quoted\" text & /slashes/")),
            );
            raw_input.insert("dry_run".into(), json!(false));
            raw_input.insert("retries".into(), json!(3));
            raw_input.insert("tags".into(), json!(["rust", "perf", format!("wave-{i}")]));
            raw_input.insert("env".into(), json!({"SECRET_KEY": "hidden"}));

            json!({
                "sessionId": format!("sess-{i:04}"),
                "options": options,
                "toolCall": {
                    "toolCallId": format!("call-{i:04}"),
                    "title": format!("Run verification step #{i} on cmux-app-feed"),
                    "kind": if i % 5 == 0 { "edit" } else { "execute" },
                    "rawInput": Value::Object(raw_input),
                }
            })
        })
        .collect()
}

fn make_keys_payload(n: usize) -> Value {
    let entries: Vec<Value> = (0..n)
        .map(|i| {
            let x = format!("AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA{:04}", i % 1000);
            let y = format!("BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB{:04}", i % 1000);
            json!({
                "install": format!("inst_phone_{i:04}"),
                "platform": "ios",
                "attested": true,
                "usable_from": 1_700_000_000_000.0,
                "revoked_at": Value::Null,
                "install_active": true,
                "jwk": {"kty": "EC", "crv": "P-256", "x": x, "y": y},
            })
        })
        .collect();
    json!({"keys": entries})
}

fn make_jwt_tokens(n: usize) -> Vec<String> {
    let header = "eyJhbGciOiJFUzI1NiIsInR5cCI6IkpXVCJ9";
    let payload = "eyJpc3MiOiJodHRwczovL2NtdXgtYXBpL3Byb2QiLCJzdWIiOiJ1c3JfMDEiLCJpbnN0IjoiaW5zdF9tYWNfMDEifQ";
    let sig = "dGVzdF9zaWduYXR1cmVfYnl0ZXNfMDEyMzQ1Njc4OQ";
    (0..n).map(|_| format!("{header}.{payload}.{sig}")).collect()
}

fn main() {
    let clean_texts = make_clean_texts(256);
    let secret_texts = make_mixed_secret_texts(128);
    let long_outputs = make_long_outputs(64);
    let text_samples = make_text_samples(256);
    let requests = make_permission_requests(256);
    let post_requests = &requests[..128];
    let strings = Strings::default();
    let keys_payload = make_keys_payload(64);
    let tokens = make_jwt_tokens(256);
    let sample_actions: Vec<Value> = post_requests
        .iter()
        .enumerate()
        .map(|(i, req)| {
            let body = post_body(
                &format!("sess-{i:04}"),
                &format!("perm-{i:04}"),
                req,
                "inst_mac_01",
                &strings,
            );
            body["params"]["prompt"]["action"].clone()
        })
        .collect();

    run_bench("text_scrub_clean_256", || {
        let mut h = FNV_OFFSET;
        for s in &clean_texts {
            let out = scrub(s);
            h = fnv_str(h, &out);
        }
        h
    });

    run_bench("text_scrub_mixed_secrets_128", || {
        let mut h = FNV_OFFSET;
        for s in &secret_texts {
            let out = scrub(s);
            h = fnv_str(h, &out);
        }
        h
    });

    run_bench("text_scrub_prefix_64x24k", || {
        let mut h = FNV_OFFSET;
        for s in &long_outputs {
            let out = scrub_prefix(s);
            h = fnv_str(h, &out);
        }
        h
    });

    run_bench("text_visible_cut_count_256", || {
        let mut h = FNV_OFFSET;
        for s in &text_samples {
            let vis = visible(s);
            let c = count(&vis);
            let p = prefix(&vis, 120);
            let k = cut(&vis, 200);
            let q = shell_quoted(&p);
            let eq = same_ignoring_case(&p, &k);
            h = fnv_bytes(h, &(c as u64).to_le_bytes());
            h = fnv_str(h, &p);
            h = fnv_str(h, &k);
            h = fnv_str(h, &q);
            h = fnv_bytes(h, &[u8::from(eq)]);
        }
        h
    });

    run_bench("json_canonical_and_digest_256", || {
        let mut h = FNV_OFFSET;
        for req in &requests {
            let can = canonical(req);
            let dig = digest(req);
            h = fnv_str(h, &can);
            h = fnv_str(h, &dig);
        }
        h
    });

    run_bench("bridge_post_and_posted_128", || {
        let mut h = FNV_OFFSET;
        for (i, req) in post_requests.iter().enumerate() {
            let session = format!("sess-{i:04}");
            let perm = format!("perm-{i:04}");
            let body = post_body(&session, &perm, req, "inst_mac_01", &strings);
            let rec = posted(&session, &perm, req, &body);
            h = fnv_value(h, &body);
            h = fnv_str(h, &rec.digest);
            h = fnv_str(h, &rec.shown);
            h = fnv_bytes(h, &[u8::from(rec.truncated), u8::from(rec.notice)]);
        }
        h
    });

    run_bench("proof_shown_keys_tokens_256", || {
        let mut h = FNV_OFFSET;
        let parsed_keys = keys(&keys_payload);
        for (k, v) in &parsed_keys {
            h = fnv_str(h, k);
            h = fnv_str(h, &v.public_key);
        }
        for action in &sample_actions {
            let s = shown_sha256(action);
            h = fnv_str(h, &s);
        }
        for tok in &tokens {
            if let Some(ctx) = context_of_token(tok) {
                h = fnv_str(h, &ctx.environment);
                h = fnv_str(h, &ctx.user);
                h = fnv_str(h, &ctx.mac_install);
            }
            if let Some(inst) = install_of_token(tok) {
                h = fnv_str(h, &inst);
            }
        }
        h
    });

    run_bench("ops_app_feed_ffi_64", || {
        let mut feed = AppFeed::new();
        let mut h = FNV_OFFSET;
        for (i, req) in post_requests.iter().take(64).enumerate() {
            let prompt_res =
                feed.call("app_feed_prompt", json!({"request": req})).expect("app_feed_prompt");
            let desk_res = feed
                .call(
                    "app_feed_desk_item",
                    json!({
                        "prompt": {
                            "permission": format!("perm-{i:04}"),
                            "session": format!("sess-{i:04}"),
                            "session_name": "worker",
                            "request": req,
                        },
                        "tab_id": "tab-1",
                        "status": "pending",
                    }),
                )
                .expect("app_feed_desk_item");
            h = fnv_value(h, &prompt_res);
            h = fnv_value(h, &desk_res);
        }
        h
    });
}
