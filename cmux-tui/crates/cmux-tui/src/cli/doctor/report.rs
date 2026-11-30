//! The `cmux doctor` report: what the app's own counters say, put in one place and ranked. Pure:
//! [`build`] takes what the app answered (each read may be missing) and returns the
//! `cmux.doctor/1` JSON; [`table`] renders it for a person; [`redact`] makes it shareable.
//!
//! Every number here comes from a counter the app keeps in every build, so no dSYM, `sample`
//! or bench is needed: the passes' share of the main thread from `perf.counters`, the worst stalls
//! with their symbol names from `app.hangs`, the visible chat's frame times from acpmux's frame
//! tally, and each process of the app from `ps`.

use serde_json::{Map, Value, json};

pub(crate) const SCHEMA: &str = "cmux.doctor/1";
/// Passes and stalls a report lists.
pub(crate) const TOP_PASSES: usize = 12;
pub(crate) const WORST_STALLS: usize = 5;
/// Frames each stall shows.
pub(crate) const STALL_FRAMES: usize = 6;

/// What `cmux doctor` read. `Err` holds why a read failed; a method the app does not have yet
/// (an older build) is `Err("missing")`, so the report says which section it could not fill.
#[derive(Debug, Default)]
pub(crate) struct Inputs {
    pub generated_at: String,
    pub identify: Option<Value>,
    /// `app.doctor`: build, counts, caches.
    pub doctor: Option<Result<Value, String>>,
    /// `app.hangs`.
    pub hangs: Option<Result<Value, String>>,
    /// `perf.counters`: the always-on ring of 10 s windows.
    pub perf: Option<Result<Value, String>>,
    /// acpmux `frames`: the visible chat's frame times.
    pub chat_frames: Option<Result<Value, String>>,
    /// `ps -axo pid=,ppid=,rss=,time=,pcpu=,comm=` output, and the app's pid.
    pub ps: Option<String>,
    pub app_pid: Option<u32>,
}

fn source(map: &mut Map<String, Value>, name: &str, read: &Option<Result<Value, String>>) {
    let state = match read {
        None => "skipped".to_owned(),
        Some(Ok(_)) => "ok".to_owned(),
        Some(Err(why)) if why == "missing" => "missing".to_owned(),
        Some(Err(why)) => format!("error: {why}"),
    };
    map.insert(name.to_owned(), Value::String(state));
}

fn ok(read: &Option<Result<Value, String>>) -> Option<&Value> {
    read.as_ref().and_then(|r| r.as_ref().ok())
}

fn num(value: &Value, key: &str) -> f64 {
    value.get(key).and_then(Value::as_f64).unwrap_or(0.0)
}

fn round1(value: f64) -> f64 {
    (value * 10.0).round() / 10.0
}

fn round3(value: f64) -> f64 {
    (value * 1000.0).round() / 1000.0
}

/// The report for `inputs`.
pub(crate) fn build(inputs: &Inputs) -> Value {
    let mut report = Map::new();
    report.insert("schema".into(), json!(SCHEMA));
    report.insert("generated_at".into(), json!(inputs.generated_at));
    report.insert("build".into(), build_info(inputs));
    let doctor = ok(&inputs.doctor);
    report.insert(
        "counts".into(),
        doctor.and_then(|d| d.get("counts")).cloned().unwrap_or_else(|| json!({})),
    );
    if let Some(uptime) = doctor.and_then(|d| d.get("uptime_s")) {
        report.insert("uptime_s".into(), uptime.clone());
    }
    let samples: Vec<&Value> = ok(&inputs.perf)
        .and_then(|p| p.get("samples"))
        .and_then(Value::as_array)
        .map(|s| s.iter().collect())
        .unwrap_or_default();
    report.insert("main_thread".into(), main_thread(&samples, ok(&inputs.hangs)));
    report.insert("passes".into(), Value::Array(passes(&samples)));
    report.insert("stalls".into(), stalls(ok(&inputs.hangs)));
    report.insert("frames".into(), Value::Array(frames(&samples, ok(&inputs.chat_frames))));
    report.insert("processes".into(), Value::Array(processes(inputs, &samples)));
    report.insert("caches".into(), Value::Array(caches(doctor)));
    let mut sources = Map::new();
    source(&mut sources, "app.doctor", &inputs.doctor);
    source(&mut sources, "app.hangs", &inputs.hangs);
    source(&mut sources, "perf.counters", &inputs.perf);
    source(&mut sources, "acpmux.frames", &inputs.chat_frames);
    sources.insert("ps".into(), json!(if inputs.ps.is_some() { "ok" } else { "skipped" }));
    report.insert("sources".into(), Value::Object(sources));
    Value::Object(report)
}

fn build_info(inputs: &Inputs) -> Value {
    let mut build = ok(&inputs.doctor)
        .and_then(|d| d.get("build"))
        .and_then(Value::as_object)
        .cloned()
        .unwrap_or_default();
    // An app without `app.doctor` still names itself in `system.identify`.
    if let Some(identify) = inputs.identify.as_ref() {
        for (from, to) in [
            ("version", "version"),
            ("build", "build"),
            ("commit", "commit"),
            ("git_commit", "commit"),
            ("channel", "channel"),
            ("bundle_id", "bundle_id"),
        ] {
            if !build.contains_key(to)
                && let Some(value) =
                    identify.get(from).or_else(|| identify.get("app").and_then(|a| a.get(from)))
                && !value.is_null()
            {
                build.insert(to.to_owned(), value.clone());
            }
        }
    }
    build.insert("cli_version".into(), json!(env!("CARGO_PKG_VERSION")));
    Value::Object(build)
}

/// The main thread over the windows `perf.counters` kept: its CPU against the wall (busy share).
fn main_thread(samples: &[&Value], hangs: Option<&Value>) -> Value {
    let wall: f64 = samples.iter().map(|s| num(s, "wall_ms")).sum();
    let cpu: f64 = samples.iter().map(|s| num(s, "main_cpu_ms")).sum();
    let mut out = Map::new();
    if wall > 0.0 {
        out.insert("window_s".into(), json!(round1(wall / 1000.0)));
        out.insert("cpu_ms".into(), json!(round1(cpu)));
        out.insert("busy_share".into(), json!(round3(cpu / wall)));
        out.insert(
            "wakes".into(),
            json!(samples.iter().map(|s| num(s, "main_wakes")).sum::<f64>() as u64),
        );
    } else if let Some(hangs) = hangs {
        // No ring yet (an older build): the watchdog's since-start share.
        if let Some(share) = hangs.get("main_thread_busy_share") {
            out.insert("busy_share".into(), share.clone());
        }
        if let Some(cpu) = hangs.get("main_thread_cpu_ms") {
            out.insert("cpu_ms".into(), cpu.clone());
        }
        if let Some(since) = hangs.get("since_start_ms").and_then(Value::as_f64) {
            out.insert("window_s".into(), json!(round1(since / 1000.0)));
        }
    }
    Value::Object(out)
}

/// Each catalog pass summed over the windows, by main-thread ms, with its share of the main
/// thread's CPU in those windows (so `stall.sidebar_rows` says what the sidebar rows cost).
fn passes(samples: &[&Value]) -> Vec<Value> {
    let main_cpu: f64 = samples.iter().map(|s| num(s, "main_cpu_ms")).sum();
    let mut by_name: std::collections::BTreeMap<String, (f64, f64, f64)> = Default::default();
    for sample in samples {
        let Some(passes) = sample.get("passes").and_then(Value::as_object) else { continue };
        for (name, pass) in passes {
            let entry = by_name.entry(name.clone()).or_default();
            entry.0 += num(pass, "count");
            entry.1 += num(pass, "total_ms");
            entry.2 = entry.2.max(num(pass, "max_ms"));
        }
    }
    let mut rows: Vec<(String, (f64, f64, f64))> = by_name.into_iter().collect();
    rows.sort_by(|a, b| b.1.1.total_cmp(&a.1.1).then_with(|| a.0.cmp(&b.0)));
    rows.into_iter()
        .take(TOP_PASSES)
        .map(|(name, (count, total, max))| {
            let mut row = json!({
                "name": name,
                "count": count as u64,
                "total_ms": round1(total),
                "max_ms": round1(max),
            });
            if main_cpu > 0.0 {
                row["share"] = json!(round3(total / main_cpu));
            }
            row
        })
        .collect()
}

fn stalls(hangs: Option<&Value>) -> Value {
    let Some(hangs) = hangs else { return json!({}) };
    let mut out = Map::new();
    for key in ["count", "over_100ms", "over_250ms", "max_ms", "total_ms", "main_thread_busy_share"]
    {
        if let Some(value) = hangs.get(key) {
            out.insert(key.to_owned(), value.clone());
        }
    }
    let mut records: Vec<&Value> = hangs
        .get("records")
        .and_then(Value::as_array)
        .map(|r| r.iter().collect())
        .unwrap_or_default();
    records.sort_by(|a, b| num(b, "duration_ms").total_cmp(&num(a, "duration_ms")));
    let worst: Vec<Value> = records
        .into_iter()
        .take(WORST_STALLS)
        .map(|record| {
            let frames: Vec<Value> = record
                .get("frames")
                .and_then(Value::as_array)
                .into_iter()
                .flatten()
                .take(STALL_FRAMES)
                .map(|frame| json!(frame_name(frame)))
                .collect();
            let mut row = json!({
                "duration_ms": round1(num(record, "duration_ms")),
                "cpu_ms": round1(num(record, "cpu_ms")),
                "frames": frames,
            });
            for key in ["verdict", "task_owner", "task_class"] {
                if let Some(value) = record.get(key) {
                    row[key] = value.clone();
                }
            }
            row
        })
        .collect();
    out.insert("worst".into(), Value::Array(worst));
    Value::Object(out)
}

/// A frame's symbol, or `image+0xOFFSET` where the build's names do not cover it.
fn frame_name(frame: &Value) -> String {
    if let Some(symbol) = frame.get("symbol").and_then(Value::as_str) {
        return symbol.to_owned();
    }
    let image = frame.get("image").and_then(Value::as_str).unwrap_or("?");
    match frame.get("image_offset").and_then(Value::as_f64) {
        Some(offset) => format!("{image}+{:#x}", offset as u64),
        None => image.to_owned(),
    }
}

fn frames(samples: &[&Value], chat: Option<&Value>) -> Vec<Value> {
    let mut out = Vec::new();
    if !samples.is_empty() {
        let wall: f64 = samples.iter().map(|s| num(s, "wall_ms")).sum();
        let longest = samples.iter().map(|s| num(s, "main_longest_gap_ms")).fold(0.0, f64::max);
        out.push(json!({
            "surface": "main thread",
            "window_s": round1(wall / 1000.0),
            "over_8_3ms": samples.iter().map(|s| num(s, "main_gaps_over_8_3ms")).sum::<f64>() as u64,
            "over_16_7ms": samples.iter().map(|s| num(s, "main_gaps_over_16_7ms")).sum::<f64>() as u64,
            "max_ms": round1(longest),
        }));
    }
    if let Some(chat) = chat.and_then(|c| c.get("visible_chat")) {
        let mut row = json!({"surface": "visible chat", "count": chat.get("frames").cloned().unwrap_or(json!(0))});
        for (from, to) in [
            ("window_s", "window_s"),
            ("p50_ms", "p50_ms"),
            ("p95_ms", "p95_ms"),
            ("p99_ms", "p99_ms"),
            ("over_budget", "over_16_7ms"),
            ("max_ms", "max_ms"),
        ] {
            if let Some(value) = chat.get(from) {
                row[to] = value.clone();
            }
        }
        out.push(row);
    }
    out
}

/// One `ps` row.
#[derive(Debug, Clone, PartialEq)]
pub(crate) struct PsRow {
    pub pid: u32,
    pub ppid: u32,
    pub rss_kb: u64,
    pub cpu_s: f64,
    pub cpu_percent: f64,
    pub name: String,
}

/// `ps -axo pid=,ppid=,rss=,time=,pcpu=,comm=` rows. `time` is `[[dd-]hh:]mm:ss[.cc]`; `comm` is
/// cut to its file name (a path names the person's folders).
pub(crate) fn parse_ps(text: &str) -> Vec<PsRow> {
    text.lines()
        .filter_map(|line| {
            let mut fields = line.split_whitespace();
            let pid = fields.next()?.parse().ok()?;
            let ppid = fields.next()?.parse().ok()?;
            let rss_kb = fields.next()?.parse().ok()?;
            let cpu_s = parse_cpu_time(fields.next()?)?;
            let cpu_percent = fields.next()?.parse().ok()?;
            let comm: Vec<&str> = fields.collect();
            let comm = comm.join(" ");
            let name = comm.rsplit('/').next().unwrap_or(&comm).to_owned();
            Some(PsRow { pid, ppid, rss_kb, cpu_s, cpu_percent, name })
        })
        .collect()
}

fn parse_cpu_time(text: &str) -> Option<f64> {
    let (days, rest) = match text.split_once('-') {
        Some((d, rest)) => (d.parse::<f64>().ok()?, rest),
        None => (0.0, text),
    };
    let mut total = 0.0;
    for part in rest.split(':') {
        total = total * 60.0 + part.parse::<f64>().ok()?;
    }
    Some(days * 86_400.0 + total)
}

/// The kind of one of the app's processes, from its name.
fn kind_of(name: &str, is_app: bool) -> &'static str {
    let lower = name.to_ascii_lowercase();
    if is_app {
        "app"
    } else if lower.contains("renderer") {
        "cef-renderer"
    } else if lower.contains("gpu") {
        "cef-gpu"
    } else if lower.contains("helper") {
        "cef-helper"
    } else if lower.contains("acpmux") {
        "acpmux"
    } else if lower.contains("cmux-tui") || lower.contains("daemon") {
        "daemon"
    } else {
        "child"
    }
}

/// The app and everything under it, by CPU then RAM. `perf.counters`' newest window adds wakeups
/// and the footprint (the RAM macOS charges, which `rss` undercounts) where it has the pid.
fn processes(inputs: &Inputs, samples: &[&Value]) -> Vec<Value> {
    let (Some(ps), Some(app)) = (inputs.ps.as_deref(), inputs.app_pid) else { return Vec::new() };
    let rows = parse_ps(ps);
    let mut keep = std::collections::BTreeSet::from([app]);
    // Descendants: repeat until no new child (the tree is shallow).
    loop {
        let before = keep.len();
        for row in &rows {
            if keep.contains(&row.ppid) {
                keep.insert(row.pid);
            }
        }
        if keep.len() == before {
            break;
        }
    }
    let newest = samples.last().and_then(|s| s.get("processes")).and_then(Value::as_array);
    let mut out: Vec<Value> = rows
        .iter()
        .filter(|row| keep.contains(&row.pid))
        .map(|row| {
            let mut value = json!({
                "pid": row.pid,
                "kind": kind_of(&row.name, row.pid == app),
                "name": row.name,
                "cpu_percent": round1(row.cpu_percent),
                "cpu_s": round1(row.cpu_s),
                "rss_mb": round1(row.rss_kb as f64 / 1024.0),
            });
            if let Some(counted) = newest.and_then(|list| {
                list.iter()
                    .find(|p| p.get("pid").and_then(Value::as_u64) == Some(u64::from(row.pid)))
            }) {
                for key in ["kind", "footprint_mb", "wakeups"] {
                    if let Some(v) = counted.get(key) {
                        value[key] = v.clone();
                    }
                }
            }
            value
        })
        .collect();
    out.sort_by(|a, b| {
        num(b, "cpu_percent")
            .total_cmp(&num(a, "cpu_percent"))
            .then_with(|| num(b, "rss_mb").total_cmp(&num(a, "rss_mb")))
    });
    out
}

fn caches(doctor: Option<&Value>) -> Vec<Value> {
    doctor
        .and_then(|d| d.get("caches"))
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .map(|cache| {
            let mut cache = cache.clone();
            let (hits, misses) = (num(&cache, "hits"), num(&cache, "misses"));
            if hits + misses > 0.0 {
                cache["hit_rate"] = json!(round3(hits / (hits + misses)));
            }
            cache
        })
        .collect()
}

/// A copy safe to attach to a bug report: only the keys a report has (numbers and code names),
/// any string that looks like a secret or a home path masked, and no pids' command lines.
pub(crate) fn redact(report: &Value) -> Value {
    let mut out = report.clone();
    scrub(&mut out);
    if let Some(object) = out.as_object_mut() {
        object.insert("redacted".into(), json!(true));
    }
    out
}

fn scrub(value: &mut Value) {
    match value {
        Value::String(text) => *text = scrub_text(text),
        Value::Array(items) => items.iter_mut().for_each(scrub),
        Value::Object(map) => map.values_mut().for_each(scrub),
        _ => {}
    }
}

const SECRET_PREFIXES: [&str; 8] =
    ["sk-", "ghp_", "gho_", "ghs_", "github_pat_", "xox", "AKIA", "eyJ"];

pub(crate) fn scrub_text(text: &str) -> String {
    let mut words: Vec<String> = Vec::new();
    for word in text.split(' ') {
        let secret = SECRET_PREFIXES.iter().any(|p| word.starts_with(p))
            || (word.len() >= 32
                && word.chars().all(|c| c.is_ascii_alphanumeric() || "-_=+/".contains(c)));
        let home = word.starts_with("/Users/") || word.starts_with("/home/");
        words.push(if secret {
            "[redacted]".to_owned()
        } else if home {
            // `/Users/NAME/rest` -> `~/rest`.
            let rest = word.splitn(4, '/').nth(3).unwrap_or("");
            format!("~/{rest}")
        } else {
            word.to_owned()
        });
    }
    words.join(" ")
}

fn pct(share: Option<f64>) -> String {
    share.map_or_else(|| "-".to_owned(), |s| format!("{:.1}%", s * 100.0))
}

/// The report as a person reads it.
pub(crate) fn table(report: &Value) -> String {
    let mut out = String::new();
    let build = &report["build"];
    let text = |v: &Value| {
        v.as_str()
            .map(str::to_owned)
            .unwrap_or_else(|| if v.is_null() { "?".into() } else { v.to_string() })
    };
    out.push_str(&format!(
        "cmux doctor  {}  build {} ({})  commit {}\n",
        report["generated_at"].as_str().unwrap_or(""),
        text(&build["version"]),
        text(&build["channel"]),
        text(&build["commit"]),
    ));
    if let Some(counts) = report["counts"].as_object().filter(|c| !c.is_empty()) {
        let parts: Vec<String> = counts.iter().map(|(k, v)| format!("{k} {v}")).collect();
        out.push_str(&format!("counts: {}\n", parts.join(", ")));
    }
    let main = &report["main_thread"];
    if main.get("busy_share").is_some() {
        out.push_str(&format!(
            "main thread: {} busy over {} s ({} ms CPU)\n",
            pct(main["busy_share"].as_f64()),
            main["window_s"],
            main["cpu_ms"],
        ));
    }
    let passes = report["passes"].as_array().cloned().unwrap_or_default();
    out.push_str("\nTop passes by main-thread ms\n");
    if passes.is_empty() {
        out.push_str("  (none counted: perf.counters not in this build, or no pass ran)\n");
    } else {
        out.push_str(&format!(
            "  {:<34} {:>7} {:>10} {:>9} {:>7}\n",
            "pass", "count", "total ms", "max ms", "share"
        ));
        for pass in &passes {
            out.push_str(&format!(
                "  {:<34} {:>7} {:>10.1} {:>9.1} {:>7}\n",
                text(&pass["name"]),
                pass["count"],
                num(pass, "total_ms"),
                num(pass, "max_ms"),
                pct(pass["share"].as_f64()),
            ));
        }
    }
    let stalls = &report["stalls"];
    out.push_str("\nStalls\n");
    if stalls.get("count").is_some() {
        out.push_str(&format!(
            "  {} stalls ({} over 100 ms, {} over 250 ms), longest {:.1} ms\n",
            stalls["count"],
            stalls["over_100ms"],
            stalls["over_250ms"],
            num(stalls, "max_ms"),
        ));
        for stall in stalls["worst"].as_array().into_iter().flatten() {
            let frames: Vec<String> =
                stall["frames"].as_array().into_iter().flatten().map(text).collect();
            out.push_str(&format!(
                "  {:>8.1} ms  {}  {}\n",
                num(stall, "duration_ms"),
                stall.get("verdict").map(text).unwrap_or_default(),
                stall.get("task_owner").map(text).unwrap_or_default(),
            ));
            for frame in frames {
                out.push_str(&format!("              {frame}\n"));
            }
        }
    } else {
        out.push_str("  (app.hangs unavailable)\n");
    }
    out.push_str("\nFrames by surface\n");
    for row in report["frames"].as_array().into_iter().flatten() {
        out.push_str(&format!("  {:<14}", text(&row["surface"])));
        for key in ["count", "p50_ms", "p95_ms", "over_8_3ms", "over_16_7ms", "max_ms"] {
            if let Some(value) = row.get(key) {
                out.push_str(&format!(" {key} {value}"));
            }
        }
        out.push('\n');
    }
    let processes = report["processes"].as_array().cloned().unwrap_or_default();
    out.push_str("\nProcesses (CPU, RAM)\n");
    if processes.is_empty() {
        out.push_str("  (not read)\n");
    }
    for p in processes.iter().take(15) {
        let ram = p
            .get("footprint_mb")
            .or_else(|| p.get("rss_mb"))
            .and_then(Value::as_f64)
            .unwrap_or(0.0);
        out.push_str(&format!(
            "  {:>7} {:<13} {:<30} {:>6.1}% cpu {:>9.1} s {:>8.1} MB\n",
            p["pid"],
            text(&p["kind"]),
            text(&p["name"]),
            num(p, "cpu_percent"),
            num(p, "cpu_s"),
            ram,
        ));
    }
    let caches = report["caches"].as_array().cloned().unwrap_or_default();
    if !caches.is_empty() {
        out.push_str("\nCaches\n");
        for cache in &caches {
            out.push_str(&format!(
                "  {:<30} hits {} misses {} hit rate {}\n",
                text(&cache["name"]),
                cache["hits"],
                cache["misses"],
                pct(cache["hit_rate"].as_f64()),
            ));
        }
    }
    let sources = report["sources"].as_object().cloned().unwrap_or_default();
    let missing: Vec<String> = sources
        .iter()
        .filter(|(_, v)| v.as_str() != Some("ok"))
        .map(|(k, v)| format!("{k}: {}", text(v)))
        .collect();
    if !missing.is_empty() {
        out.push_str(&format!("\nnot read: {}\n", missing.join("; ")));
    }
    out
}
