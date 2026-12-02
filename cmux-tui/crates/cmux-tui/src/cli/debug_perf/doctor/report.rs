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
    /// acpmux `_acpmux/status`: its `gauges.perfSlots` (lag-source slots, CPU by thread name).
    pub daemon: Option<Result<Value, String>>,
    /// `--window`: the measured window of `cmux app perf doctor` (app/perf_doctor.rs): frames,
    /// input latency, stalls, layout work and its top callers, CPU and RAM of every process under
    /// the app and its daemons. `None`: not asked for.
    pub window: Option<Result<Value, String>>,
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
    report.insert("processes".into(), Value::Array(processes(&samples)));
    let mut cache_rows = caches(doctor);
    cache_rows.extend(sidebar_reply_cache(&samples));
    report.insert("caches".into(), Value::Array(cache_rows));
    report.insert("daemon_transport".into(), daemon_transport(&samples, ok(&inputs.daemon)));
    let mut sources = Map::new();
    source(&mut sources, "app.doctor", &inputs.doctor);
    source(&mut sources, "app.hangs", &inputs.hangs);
    source(&mut sources, "perf.counters", &inputs.perf);
    source(&mut sources, "acpmux.frames", &inputs.chat_frames);
    source(&mut sources, "acpmux.status", &inputs.daemon);
    if inputs.window.is_some() {
        source(&mut sources, "perf_doctor.window", &inputs.window);
    }
    if let Some(window) = ok(&inputs.window) {
        report.insert("window".into(), window.clone());
    }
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
            "source": "main thread",
            "window_s": round1(wall / 1000.0),
            "over_8_3ms": samples.iter().map(|s| num(s, "main_gaps_over_8_3ms")).sum::<f64>() as u64,
            "over_16_7ms": samples.iter().map(|s| num(s, "main_gaps_over_16_7ms")).sum::<f64>() as u64,
            "max_ms": round1(longest),
        }));
    }
    if let Some(chat) = chat.and_then(|c| c.get("visible_chat")) {
        let mut row = json!({"source": "visible chat", "count": chat.get("frames").cloned().unwrap_or(json!(0))});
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

/// Each of the app's processes (the app, its Chromium helpers, the daemon, terminal hosts) in
/// `perf.counters`' newest window, by CPU then RAM: its CPU share of that window, wakeups and
/// footprint (the RAM macOS charges it). The app counts its own processes, so nothing is scanned.
fn processes(samples: &[&Value]) -> Vec<Value> {
    let Some(newest) = samples.last() else { return Vec::new() };
    let wall = num(newest, "wall_ms");
    let mut out: Vec<Value> = newest
        .get("processes")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .map(|process| {
            let mut row = json!({
                "pid": process.get("pid").cloned().unwrap_or(Value::Null),
                "kind": process.get("kind").cloned().unwrap_or(json!("?")),
                "name": process.get("name").cloned().unwrap_or(json!("?")),
                "cpu_ms": round1(num(process, "cpu_ms")),
                "wakeups": process.get("wakeups").cloned().unwrap_or(json!(0)),
                "footprint_mb": round1(num(process, "footprint_mb")),
            });
            if wall > 0.0 {
                row["cpu_percent"] = json!(round1(num(process, "cpu_ms") / wall * 100.0));
            }
            row
        })
        .collect();
    out.sort_by(|a, b| {
        num(b, "cpu_ms")
            .total_cmp(&num(a, "cpu_ms"))
            .then_with(|| num(b, "footprint_mb").total_cmp(&num(a, "footprint_mb")))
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

/// Daemon threads a report lists, by CPU.
pub(crate) const TOP_THREADS: usize = 8;

/// The lag-source slots (each one a lag lane chases, ids fixed by `PerfSlots.swift` and
/// `acpmux/src/perf_slots.rs`), so a lane's before and after reads off one report:
/// - `app_slots`: the app's side of the transport, summed over `perf.counters`' windows (a count or
///   a sum adds up; a max is the largest any window saw);
/// - `daemon_slots`: the app's acpmux since it started, as it counts them;
/// - `daemon_threads`: that daemon's CPU since start by thread name, largest first.
///
/// A slot absent from a build is absent here; an older app or daemon leaves the list empty and
/// says so under `sources`. Only `app.*` and `daemon.*` slot ids are kept: these are code names.
fn daemon_transport(samples: &[&Value], status: Option<&Value>) -> Value {
    let mut app: std::collections::BTreeMap<String, (String, String, f64)> = Default::default();
    for sample in samples {
        let Some(named) = sample.get("named").and_then(Value::as_object) else { continue };
        for (id, slot) in named {
            let kind = slot.get("kind").and_then(Value::as_str).unwrap_or("count");
            let unit = slot.get("unit").and_then(Value::as_str).unwrap_or("");
            let entry =
                app.entry(id.clone()).or_insert_with(|| (kind.to_owned(), unit.to_owned(), 0.0));
            let value = num(slot, "value");
            entry.2 = if kind == "max" { entry.2.max(value) } else { entry.2 + value };
        }
    }
    let app_slots: Vec<Value> = app
        .into_iter()
        .filter(|(id, _)| id.starts_with("app."))
        .map(|(id, (kind, unit, value))| {
            json!({"id": id, "unit": unit, "kind": kind, "value": value as u64})
        })
        .collect();
    let perf_slots = status.and_then(|s| s.get("gauges")).and_then(|g| g.get("perfSlots"));
    let daemon_slots: Vec<Value> = perf_slots
        .and_then(|p| p.get("slots"))
        .and_then(Value::as_object)
        .into_iter()
        .flatten()
        .filter(|(id, _)| id.starts_with("daemon."))
        .map(|(id, slot)| {
            json!({
                "id": id,
                "unit": slot.get("unit").cloned().unwrap_or(json!("")),
                "kind": slot.get("kind").cloned().unwrap_or(json!("count")),
                "value": num(slot, "value") as u64,
            })
        })
        .collect();
    let mut threads: Vec<Value> = perf_slots
        .and_then(|p| p.get("threads"))
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .map(|thread| {
            json!({
                "name": thread.get("name").cloned().unwrap_or(json!("?")),
                "cpu_ms": num(thread, "cpu_ms") as u64,
                "threads": thread.get("threads").cloned().unwrap_or(json!(1)),
            })
        })
        .collect();
    threads.sort_by(|a, b| num(b, "cpu_ms").total_cmp(&num(a, "cpu_ms")));
    threads.truncate(TOP_THREADS);
    json!({"app_slots": app_slots, "daemon_slots": daemon_slots, "daemon_threads": threads})
}

/// A slot's value with its unit, for the table.
fn slot_text(slot: &Value) -> String {
    let value = num(slot, "value");
    match slot.get("unit").and_then(Value::as_str).unwrap_or("") {
        "bytes" if value >= 1_048_576.0 => format!("{:.1} MB", value / 1_048_576.0),
        "bytes" if value >= 1024.0 => format!("{:.1} KB", value / 1024.0),
        "us" if value >= 1000.0 => format!("{:.1} ms", value / 1000.0),
        "" | "count" => format!("{value}"),
        unit => format!("{value} {unit}"),
    }
}

/// `SidebarLayout`'s reply cache from the app's slots (`app.sidebar_reply.*`): a reload answered by
/// the hash or the version is a hit, any other reload a miss.
fn sidebar_reply_cache(samples: &[&Value]) -> Option<Value> {
    let sum = |id: &str| -> f64 {
        samples
            .iter()
            .filter_map(|s| s.get("named").and_then(|n| n.get(id)))
            .map(|v| num(v, "value"))
            .sum()
    };
    let reloads = sum("app.sidebar_reply.reloads");
    if reloads <= 0.0 {
        return None;
    }
    let hits =
        (sum("app.sidebar_reply.hash_hits") + sum("app.sidebar_reply.version_hits")).min(reloads);
    Some(json!({
        "name": "sidebar.reply",
        "hits": hits as u64,
        "misses": (reloads - hits) as u64,
        "hit_rate": round3(hits / reloads),
    }))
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
    out.push_str("\nFrames by source\n");
    for row in report["frames"].as_array().into_iter().flatten() {
        out.push_str(&format!("  {:<14}", text(&row["source"])));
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
        out.push_str("  (none counted: perf.counters not in this build, or no window yet)\n");
    }
    for p in processes.iter().take(15) {
        out.push_str(&format!(
            "  {:>7} {:<13} {:<30} {:>6.1}% cpu {:>7} wakeups {:>8.1} MB\n",
            p["pid"],
            text(&p["kind"]),
            text(&p["name"]),
            num(p, "cpu_percent"),
            p["wakeups"],
            num(p, "footprint_mb"),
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
    let transport = &report["daemon_transport"];
    let lists = ["app_slots", "daemon_slots", "daemon_threads"]
        .map(|key| transport[key].as_array().cloned().unwrap_or_default());
    out.push_str("\nDaemon and transport\n");
    if lists.iter().all(Vec::is_empty) {
        out.push_str("  (no slots: this app or its daemon predates perf slots)\n");
    }
    for (title, slots) in [("app", &lists[0]), ("daemon", &lists[1])] {
        for slot in slots.iter() {
            out.push_str(&format!(
                "  {:<6} {:<40} {:>12}  ({})\n",
                title,
                text(&slot["id"]),
                slot_text(slot),
                text(&slot["kind"]),
            ));
        }
    }
    if !lists[2].is_empty() {
        let parts: Vec<String> = lists[2]
            .iter()
            .map(|t| format!("{} {} ms (x{})", text(&t["name"]), t["cpu_ms"], t["threads"]))
            .collect();
        out.push_str(&format!("  daemon CPU by thread since start: {}\n", parts.join(", ")));
    }
    if report.get("window").is_some_and(Value::is_object) {
        out.push_str("\nMeasured window (cmux app perf doctor)\n");
        out.push_str(&crate::cli::app::perf_doctor::human(&report["window"]));
    } else {
        out.push_str(
            "\nFor frames, input latency, layout callers and every process's CPU over a window: cmux doctor --window [SECONDS]\n",
        );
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
