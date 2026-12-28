use cmux_app_manifest::capabilities::Capabilities;
use cmux_app_manifest::module_store::{GitSource, is_public_host};
use cmux_app_manifest::whats_new::{WhatsNewItem, person_line};
use cmux_app_manifest::{STRICT_PAGE_CSP, effective_csp, web_pages};
use serde_json::json;
use std::hint::black_box;
use std::time::{Duration, Instant};

fn baseline_effective_csp(app_csp: Option<&str>) -> String {
    fn allows(app: &[String], source: &str) -> bool {
        if app.iter().any(|s| s == "'none'") {
            return false;
        }
        app.iter().any(|s| {
            s == source || (s == "*" && !source.starts_with('\'') && !source.ends_with(':'))
        })
    }
    fn parse_csp(raw: &str) -> Vec<(String, Vec<String>)> {
        let mut out: Vec<(String, Vec<String>)> = Vec::new();
        let first = raw.split(',').next().unwrap_or_default();
        for directive in first.split(';') {
            let mut words = directive.split_ascii_whitespace();
            let Some(name) = words.next() else { continue };
            let name = name.to_ascii_lowercase();
            if out.iter().any(|(n, _)| *n == name) {
                continue;
            }
            let sources = words.map(|w| {
                let lower = w.to_ascii_lowercase();
                if lower.starts_with('\'') { lower } else { w.to_string() }
            });
            out.push((name, sources.collect()));
        }
        out
    }
    let app = app_csp.map(parse_csp).unwrap_or_default();
    let app_sources = |name: &str| -> Option<&Vec<String>> {
        app.iter()
            .find(|(n, _)| n == name)
            .or_else(|| app.iter().find(|(n, _)| n == "default-src"))
            .map(|(_, s)| s)
    };
    let mut directives: Vec<String> = STRICT_PAGE_CSP
        .iter()
        .map(|(name, strict)| {
            let kept: Vec<&str> = match app_sources(name) {
                None => strict.to_vec(),
                Some(app) => strict.iter().copied().filter(|s| allows(app, s)).collect(),
            };
            let kept = if kept.is_empty() || kept == ["'none'"] { vec!["'none'"] } else { kept };
            format!("{name} {}", kept.join(" "))
        })
        .collect();
    directives.extend(["base-uri", "form-action"].iter().map(|name| format!("{name} 'none'")));
    directives.join("; ")
}

fn baseline_is_public_host(host: &str) -> bool {
    const NON_PUBLIC_SUFFIXES: &[&str] = &[
        "localhost",
        "localdomain",
        "local",
        "internal",
        "intranet",
        "lan",
        "corp",
        "private",
        "home.arpa",
        "test",
        "invalid",
        "example",
    ];
    let lower = host.to_ascii_lowercase();
    if lower.is_empty() || lower.len() > 253 {
        return false;
    }
    if lower.contains(':') || lower.starts_with('[') {
        return false;
    }
    if !lower.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'.') {
        return false;
    }
    let labels: Vec<&str> = lower.split('.').collect();
    if labels.len() < 2 {
        return false;
    }
    for label in &labels {
        if label.is_empty() || label.len() > 63 || label.starts_with('-') || label.ends_with('-') {
            return false;
        }
    }
    if labels.last().is_some_and(|l| l.bytes().all(|b| b.is_ascii_digit())) {
        return false;
    }
    if NON_PUBLIC_SUFFIXES.iter().any(|s| lower == *s || lower.ends_with(&format!(".{s}"))) {
        return false;
    }
    true
}

fn baseline_person_line(subject: &str) -> Option<WhatsNewItem> {
    const INTERNAL_TYPES: [&str; 8] =
        ["build", "chore", "ci", "docs", "refactor", "style", "test", "tests"];
    const INTERNAL_AREAS: [&str; 8] =
        ["ci", "cmux-tui", "deps", "license", "lint", "machines", "rust", "tests"];
    const INTERNAL_TERMS: [&str; 23] = [
        " 404",
        " 502",
        " 503",
        "app server",
        "backend",
        "base red",
        "bench",
        "cargo",
        "carrier",
        "clippy",
        "clouddo",
        "cmux-platform",
        "cmux.wire",
        "codegen",
        "contract",
        "harness",
        "jsonschema",
        "polling",
        "rd viewer",
        "refusal code",
        "runtime",
        "stderr",
        "swift ",
    ];
    fn strip_tracker(title: &str) -> Option<&str> {
        let inside = title.strip_suffix(')')?;
        let open = inside.rfind(" (")?;
        let inner = inside.get(open + 2..)?;
        let head = inside.get(..open)?;
        let tag = !inner.is_empty()
            && inner.split_whitespace().all(|word| word.chars().any(|c| c.is_ascii_digit()));
        tag.then(|| head.trim_end())
    }
    let subject = subject.trim();
    let lower = subject.to_lowercase();
    if INTERNAL_TERMS.iter().any(|term| lower.contains(term)) {
        return None;
    }
    let inside = subject.strip_suffix(')')?;
    let open = inside.rfind(" (#")?;
    let pr = inside.get(open + 3..)?.parse::<u64>().ok()?;
    let mut title = inside.get(..open)?.trim_end();
    while let Some(rest) = strip_tracker(title) {
        title = rest;
    }
    for _ in 0..2 {
        let Some((head, rest)) = title.split_once(':') else { break };
        if rest.chars().next().is_some_and(|c| !c.is_whitespace()) {
            break;
        }
        let (head, rest) = (head.trim(), rest.trim_start());
        let (kind, scope) = match head.split_once('(') {
            Some((kind, scope)) if scope.ends_with(')') || scope.ends_with(")!") => (kind, true),
            _ => (head.trim_end_matches('!'), false),
        };
        if INTERNAL_TYPES.contains(&kind) {
            return None;
        }
        if scope && matches!(kind, "feat" | "fix" | "perf") {
            title = rest;
            continue;
        }
        let words: Vec<&str> = head.split_whitespace().collect();
        let plain = !head.contains([',', ';', '(', ')', '.', '`']);
        let Some(first) = words.first().filter(|_| words.len() <= 4 && plain) else {
            break;
        };
        let first = first.to_ascii_lowercase();
        if INTERNAL_AREAS.contains(&first.as_str()) || INTERNAL_TYPES.contains(&first.as_str()) {
            return None;
        }
        title = rest;
    }
    let title = title.trim();
    let mut chars = title.chars();
    let first = chars.next()?;
    Some(WhatsNewItem { title: first.to_uppercase().chain(chars).collect(), pr })
}

fn median(mut xs: Vec<Duration>) -> Duration {
    xs.sort();
    xs.get(xs.len() / 2).copied().unwrap_or(Duration::ZERO)
}

fn run_ab(
    name: &str,
    mut base: impl FnMut() -> u64,
    mut opt: impl FnMut() -> u64,
) -> Result<(), String> {
    let c_base = base();
    let c_opt = opt();
    if c_base != c_opt {
        return Err(format!("{name}: parity mismatch base={c_base} opt={c_opt}"));
    }
    let mut base_times = Vec::with_capacity(7);
    let mut opt_times = Vec::with_capacity(7);
    for round in 0..7 {
        if round % 2 == 0 {
            let t0 = Instant::now();
            let _ = black_box(base());
            base_times.push(t0.elapsed());
            let t1 = Instant::now();
            let _ = black_box(opt());
            opt_times.push(t1.elapsed());
        } else {
            let t1 = Instant::now();
            let _ = black_box(opt());
            opt_times.push(t1.elapsed());
            let t0 = Instant::now();
            let _ = black_box(base());
            base_times.push(t0.elapsed());
        }
    }
    let mb = median(base_times).as_secs_f64() * 1000.0;
    let mo = median(opt_times).as_secs_f64() * 1000.0;
    let speedup = mb / mo;
    let delta_pct = (mo - mb) / mb * 100.0;
    println!(
        "BENCH {name}: base={mb:.3}ms opt={mo:.3}ms speedup={speedup:.2}x delta={delta_pct:+.1}% parity=OK"
    );
    Ok(())
}

#[test]
fn wave57_ab_benchmarks() -> Result<(), String> {
    let csp_inputs: [Option<&str>; 4] = [
        None,
        Some("default-src 'self'; script-src 'self'; img-src 'self' data: https://cdn.example.com"),
        Some(
            "DEFAULT-SRC 'NONE'; SCRIPT-SRC 'Self' 'Unsafe-Inline'; STYLE-SRC 'self'; IMG-SRC data:",
        ),
        Some(
            "default-src 'self'; script-src 'none' 'self'; worker-src 'self', script-src 'unsafe-eval'",
        ),
    ];
    run_ab(
        "effective_csp_40k",
        || {
            let mut acc = 0u64;
            for _ in 0..10_000 {
                for input in &csp_inputs {
                    let s = baseline_effective_csp(black_box(*input));
                    acc = acc.wrapping_add(s.bytes().map(u64::from).sum::<u64>());
                }
            }
            acc
        },
        || {
            let mut acc = 0u64;
            for _ in 0..10_000 {
                for input in &csp_inputs {
                    let s = effective_csp(black_box(*input));
                    acc = acc.wrapping_add(s.bytes().map(u64::from).sum::<u64>());
                }
            }
            acc
        },
    )?;

    let hosts = [
        "github.com",
        "GitLab.COM",
        "codeberg.org",
        "api.example-org.io",
        "dev.internal",
        "box.local",
        "127.0.0.1",
        "localhost",
    ];
    run_ab(
        "is_public_host_160k",
        || {
            let mut acc = 0u64;
            for _ in 0..20_000 {
                for h in &hosts {
                    acc = acc.wrapping_add(u64::from(baseline_is_public_host(black_box(h))));
                }
            }
            acc
        },
        || {
            let mut acc = 0u64;
            for _ in 0..20_000 {
                for h in &hosts {
                    acc = acc.wrapping_add(u64::from(is_public_host(black_box(h))));
                }
            }
            acc
        },
    )?;

    let subjects = [
        "feat(cloud): show live preview link in sidebar (#12345)",
        "App Store: faster install progress indicator (F11) (#12346)",
        "chore(deps): bump tokio to 1.44 (#12347)",
        "fix(runtime): avoid 502 retry loop on carrier (#12348)",
        "WIP local commit without PR number",
        "Notes: preserve cursor position across tab switches (#12349)",
    ];
    run_ab(
        "whats_new_person_line_60k",
        || {
            let mut acc = 0u64;
            for _ in 0..10_000 {
                for s in &subjects {
                    if let Some(item) = baseline_person_line(black_box(s)) {
                        acc = acc.wrapping_add(item.pr).wrapping_add(item.title.len() as u64);
                    }
                }
            }
            acc
        },
        || {
            let mut acc = 0u64;
            for _ in 0..10_000 {
                for s in &subjects {
                    if let Some(item) = person_line(black_box(s)) {
                        acc = acc.wrapping_add(item.pr).wrapping_add(item.title.len() as u64);
                    }
                }
            }
            acc
        },
    )?;

    let caps = Capabilities::get();
    run_ab(
        "capabilities_risk_all_ops_2k",
        || {
            let mut acc = 0u64;
            for _ in 0..2_000 {
                for (_, op) in caps.ops() {
                    if let Some(info) = op
                        .scope
                        .examples()
                        .first()
                        .and_then(|s| cmux_app_manifest::capabilities::scope_info(black_box(s)))
                    {
                        acc = acc.wrapping_add(u64::from(info.server_only) + 1);
                    }
                }
            }
            acc
        },
        || {
            let mut acc = 0u64;
            for _ in 0..2_000 {
                for (_, op) in caps.ops() {
                    if let Some(info) = black_box(op).risk() {
                        acc = acc.wrapping_add(u64::from(info.server_only) + 1);
                    }
                }
            }
            acc
        },
    )?;

    // Smoke-check GitSource::parse + key + web_pages so everything compiles cleanly
    let src = GitSource::parse("https://GitHub.com/Manaflow-AI/Example-App.git")
        .map_err(|r| r.message)?;
    let _ = black_box(src.key());
    let manifest = json!({
        "id": "cmux/codemirror",
        "runtime": { "web": { "root": "web/dist" } },
        "implements": { "cmux.editor/1": { "web": "web/dist/index.html" } }
    });
    let _ = black_box(web_pages(&manifest));
    Ok(())
}
