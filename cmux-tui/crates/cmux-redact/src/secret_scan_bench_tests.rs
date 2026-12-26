use std::hint::black_box;
use std::time::Instant;

use super::*;

fn fnv1a_update(mut h: u64, bytes: &[u8]) -> u64 {
    for &b in bytes {
        h ^= u64::from(b);
        h = h.wrapping_mul(0x0000_0100_0000_01b3);
    }
    h
}

fn fnv1a_found(mut h: u64, found: &[Found]) -> u64 {
    h = fnv1a_update(h, &(found.len() as u64).to_le_bytes());
    for f in found {
        h = fnv1a_update(h, f.rule.as_bytes());
        h = fnv1a_update(h, f.label.as_bytes());
        h = fnv1a_update(h, &(f.range.start as u64).to_le_bytes());
        h = fnv1a_update(h, &(f.range.end as u64).to_le_bytes());
    }
    h
}

fn body_str(n: usize) -> String {
    "aZ3kQ9mX7pL2vB8nR4tW6yC1dF5gH0jS".chars().cycle().take(n).collect()
}

fn median_ms(samples: &mut [f64]) -> (f64, f64, f64) {
    samples.sort_by(|a, b| a.total_cmp(b));
    let min = samples[0];
    let med = samples[samples.len() / 2];
    let max = samples[samples.len() - 1];
    (med, min, max)
}

#[test]
#[ignore = "benchmark"]
fn bench_hotpaths() {
    // Force lazy initialization before timing.
    let _ = find("warmup");
    let _ = sensitive_field_name("warmup");

    let runs = 7usize;

    // 1. Clean prose JSONL lines (~16 MB total across lines)
    let prose_line = format!(
        r#"{{"type":"assistant","message":{{"content":"{}"}}}}"#,
        "Reading src/server/machines/CloudCarrier.ts and running the targeted tests; the fork path keeps its own state. "
            .repeat(12)
    );
    let prose_iters = (16 * 1024 * 1024) / prose_line.len();
    let prose_bytes = prose_line.len() * prose_iters;
    let mut prose_samples = Vec::with_capacity(runs);
    let mut prose_hash = 0u64;
    for r in 0..=runs {
        let t0 = Instant::now();
        let mut h = 0xcbf2_9ce4_8422_2325u64;
        for _ in 0..prose_iters {
            let f = find(black_box(&prose_line));
            h = fnv1a_found(h, &f);
        }
        let ms = t0.elapsed().as_secs_f64() * 1e3;
        if r > 0 {
            prose_samples.push(ms);
        }
        prose_hash = h;
    }
    let (med, min, max) = median_ms(&mut prose_samples);
    eprintln!(
        "BENCH clean_prose_find: med={med:.2}ms min={min:.2}ms max={max:.2}ms ({:.1} MB/s) hash={prose_hash:016x}",
        prose_bytes as f64 / 1e6 / (med / 1e3)
    );

    // 2. Keyword-heavy clean code/logs/JSONL (~4 MB total, triggers many keywords, ZERO real secrets)
    let kw_lines: Vec<String> = vec![
        r#"{"type":"tool_result","content":"let max_tokens: usize = 100000; // check api key and token budget in https://docs.example.com/auth/oauth2/guide for tasks and tests."}"#.to_string(),
        r#"{"type":"assistant","message":{"content":"They asked to check disk usage, skip cache_key=774a92d8f81238a678ce294dd3228fe55aa2b7b2 and restore_key=e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855 in results."}}"#.to_string(),
        r#"{"type":"tool_use","input":{"path":"/Users/dev/project/src/auth/password_policy.rs","cmd":"rg -n \"secret|token|password|credential\" src/ && git show 550e8400-e29b-41d4-a716-446655440000"}}"#.to_string(),
        format!(
            r#"{{"type":"tool_result","content":"struct Login {{ user: String, password: String, api_key: Option<String> }} const token = process.env.API_TOKEN; data:image/png;base64,iVBORw0KGgo{}/{}="}}"#,
            body_str(48),
            body_str(48)
        ),
        r#"{"type":"assistant","message":{"content":"The api key is missing or expired; rotate the bearer token and check https://github.com/org/repo/pull/12345 and https://slack.com/api/chat.postMessage for errors."}}"#.to_string(),
        r#"{"type":"tool_result","content":"export GITHUB_TOKEN=$GITHUB_TOKEN && API_KEY=${{ secrets.API_KEY }} && password: <your password> && TOKEN=******** && let secret = compute_secret(input);"}}"#.to_string(),
    ];
    let kw_chunk_bytes: usize = kw_lines.iter().map(String::len).sum();
    let kw_iters = (4 * 1024 * 1024) / kw_chunk_bytes;
    let kw_bytes = kw_chunk_bytes * kw_iters;
    let mut kw_samples = Vec::with_capacity(runs);
    let mut kw_hash = 0u64;
    for r in 0..=runs {
        let t0 = Instant::now();
        let mut h = 0xcbf2_9ce4_8422_2325u64;
        for _ in 0..kw_iters {
            for line in &kw_lines {
                let f = find(black_box(line));
                h = fnv1a_found(h, &f);
            }
        }
        let ms = t0.elapsed().as_secs_f64() * 1e3;
        if r > 0 {
            kw_samples.push(ms);
        }
        kw_hash = h;
    }
    let (med, min, max) = median_ms(&mut kw_samples);
    eprintln!(
        "BENCH keyword_heavy_clean_find: med={med:.2}ms min={min:.2}ms max={max:.2}ms ({:.1} MB/s) hash={kw_hash:016x}",
        kw_bytes as f64 / 1e6 / (med / 1e3)
    );

    // 3. Secret-dense realistic transcript lines (~2 MB total via mask())
    let github = format!("gh{}_{}", "p", body_str(36));
    let anthropic = format!("sk-ant-api03-{}AA", body_str(93));
    let aws = format!("AKIA{}", "Q7ZJ4XK2MD5P3WRT");
    let stripe = format!("{}_live_{}", "sk", body_str(24));
    let slack = format!("xox{}-{}-{}-{}", "b", "1234567890", "1234567890", body_str(24));
    let jwt = format!("eyJ{}.eyJ{}.{}", body_str(20), body_str(30), body_str(43));
    let pem_body = body_str(64);
    let pem_begin = concat!("-----BEGIN ", "RSA PRIVATE KEY-----");
    let pem_end = concat!("-----END ", "RSA PRIVATE KEY-----");
    let pem = format!("{pem_begin}\\n{pem_body}\\n{pem_body}\\n{pem_end}");
    let high_ent = body_str(44);
    let secret_lines: Vec<String> = vec![
        format!(
            r#"{{"type":"user","content":"export GITHUB_TOKEN={github} and stripe {stripe}"}}"#
        ),
        format!(
            r#"{{"type":"tool_result","content":"ANTHROPIC key {anthropic} and {aws} and {slack}"}}"#
        ),
        format!(r#"{{"type":"tool_result","content":"{pem}"}}"#),
        format!(
            r#"{{"type":"assistant","content":"connect with postgres://app:hunter2Xk9Qz@db.internal:5432/main and jwt {jwt}"}}"#
        ),
        format!(
            r#"{{"type":"user","content":"Authorization: Bearer {high_ent} and DB_PASSWORD=\"s3cr3t-Value-77\" and random {high_ent}"}}"#
        ),
    ];
    let sec_chunk_bytes: usize = secret_lines.iter().map(String::len).sum();
    let sec_iters = (2 * 1024 * 1024) / sec_chunk_bytes;
    let sec_bytes = sec_chunk_bytes * sec_iters;
    let mut sec_samples = Vec::with_capacity(runs);
    let mut sec_hash = 0u64;
    for r in 0..=runs {
        let t0 = Instant::now();
        let mut h = 0xcbf2_9ce4_8422_2325u64;
        for _ in 0..sec_iters {
            for line in &secret_lines {
                let m = mask(black_box(line));
                h = fnv1a_update(h, m.as_bytes());
            }
        }
        let ms = t0.elapsed().as_secs_f64() * 1e3;
        if r > 0 {
            sec_samples.push(ms);
        }
        sec_hash = h;
    }
    let (med, min, max) = median_ms(&mut sec_samples);
    eprintln!(
        "BENCH secret_dense_mask: med={med:.2}ms min={min:.2}ms max={max:.2}ms ({:.1} MB/s) hash={sec_hash:016x}",
        sec_bytes as f64 / 1e6 / (med / 1e3)
    );

    // 4. Multiline labelled prompts (~2 MB total)
    let tok24 = body_str(24);
    let multiline_doc = format!(
        "Checking deployment config for service-a.\n\
         The api key is missing on staging, check max_tokens: 100000.\n\
         Client secret\n\n{tok24}\n\
         API key: {tok24}\n\
         password is {tok24}\n\
         Note: let secret = compute_secret(input); and token budget is 120000.\n\
         Some extra prose describing the architecture and modules in detail without any credentials at all.\n"
    ).repeat(4);
    let ml_iters = (2 * 1024 * 1024) / multiline_doc.len();
    let ml_bytes = multiline_doc.len() * ml_iters;
    let mut ml_samples = Vec::with_capacity(runs);
    let mut ml_hash = 0u64;
    for r in 0..=runs {
        let t0 = Instant::now();
        let mut h = 0xcbf2_9ce4_8422_2325u64;
        for _ in 0..ml_iters {
            let f = find(black_box(&multiline_doc));
            h = fnv1a_found(h, &f);
        }
        let ms = t0.elapsed().as_secs_f64() * 1e3;
        if r > 0 {
            ml_samples.push(ms);
        }
        ml_hash = h;
    }
    let (med, min, max) = median_ms(&mut ml_samples);
    eprintln!(
        "BENCH labelled_multiline_find: med={med:.2}ms min={min:.2}ms max={max:.2}ms ({:.1} MB/s) hash={ml_hash:016x}",
        ml_bytes as f64 / 1e6 / (med / 1e3)
    );

    // 5. sensitive_field_name (2,000,000 calls)
    let field_keys: &[&str] = &[
        "id",
        "type",
        "content",
        "message",
        "role",
        "timestamp",
        "model",
        "path",
        "command",
        "cwd",
        "stdout",
        "stderr",
        "exit_code",
        "line",
        "column",
        "status",
        "api_key",
        "API-KEY",
        "clientSecret",
        "accessToken",
        "db_password",
        "userPasswd",
        "credentials",
        "private_key",
        "access_key",
        "Authorization",
        "Set-Cookie",
        "x-auth-header",
        "myKeyName",
        "bypassFlag",
        "max_tokens",
        "session_id",
    ];
    let sf_rounds = 2_000_000 / field_keys.len();
    let sf_calls = sf_rounds * field_keys.len();
    let mut sf_samples = Vec::with_capacity(runs);
    let mut sf_hits = 0u64;
    for r in 0..=runs {
        let t0 = Instant::now();
        let mut hits = 0u64;
        for _ in 0..sf_rounds {
            for &k in field_keys {
                if sensitive_field_name(black_box(k)) {
                    hits += 1;
                }
            }
        }
        let ms = t0.elapsed().as_secs_f64() * 1e3;
        if r > 0 {
            sf_samples.push(ms);
        }
        sf_hits = hits;
    }
    let (med, min, max) = median_ms(&mut sf_samples);
    eprintln!(
        "BENCH sensitive_field_name: med={med:.2}ms min={min:.2}ms max={max:.2}ms ({:.2} ns/call) hits={sf_hits}",
        med * 1e6 / sf_calls as f64
    );

    // 6. Phase breakdown on clean_prose and keyword_heavy_clean
    let rules = &*RULES;
    let t0 = Instant::now();
    let mut acc = 0usize;
    for _ in 0..prose_iters {
        let p = rules.prefilter(black_box(prose_line.as_bytes()));
        acc += usize::from(p.has_label);
    }
    let pre_ms = t0.elapsed().as_secs_f64() * 1e3;

    let t1 = Instant::now();
    for _ in 0..prose_iters {
        scan_entropy_candidates(black_box(prose_line.as_bytes()), |r| {
            acc += r.len();
        });
    }
    let ent_ms = t1.elapsed().as_secs_f64() * 1e3;
    eprintln!(
        "BREAKDOWN clean_prose (16MB): prefilter={pre_ms:.2}ms ({:.1} MB/s), entropy_scan={ent_ms:.2}ms ({:.1} MB/s), acc={acc}",
        prose_bytes as f64 / 1e6 / (pre_ms / 1e3),
        prose_bytes as f64 / 1e6 / (ent_ms / 1e3),
    );
}
