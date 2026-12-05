//! `cmux app chat perf --tab <tab> [--seconds <1-60>]`: what one chat page draws while its
//! records come in, measured in the running app (Release and Nightly too) without focusing,
//! selecting or showing the tab. The app's `agent.chat.perf` runs the page's own capture
//! (webviews chatPerfCapture.ts) and returns its report; `--json` prints it, the default prints a
//! short summary. A hidden or covered chat draws no frames: the report says it measured nothing
//! (`measured: false`, `unmeasured_reason`), and so does the summary. The frame count is the
//! capture's own frame loop (the display's rate); `owners` names the page code that asked for
//! frames, frame-paced timers and animations meanwhile, by source file (webviews frameOwners.ts).
//!
//! `cmux app chat perf --recent [--last <1-500>]`: what the composer's real use cost, read from the
//! app's ring of marks (ComposerMarkLog.swift) with `agent.chat.perf {"recent": N}`: for each typed
//! send, the send action to the sent bubble's first drawn frame; for each file dropped, pasted or
//! picked, the drop to the frame drawing its chip and whether Send was enabled in that frame. The
//! page measures its own frames during real use, so no tab, no capture, no focus: nothing here
//! drives or shows the app. Counts, sizes and timings only (never text or file names). The p50 and
//! p95 per kind are computed here, over the marks that drew.
//!
//! `cmux app chat perf --page-source`: the app's count of how each chat page made since launch got
//! its page (AgentPageSourceCounts.swift: the warm spare, a kept page, or a cold build and why), read
//! with `agent.chat.perf {"page_source": true}`, and `pages`: the chat and New Tab pages built now,
//! how many are asleep, and how many were let go while hidden. No tab, no capture, so it answers at once and an
//! unloaded or asleep chat changes nothing; it never passes `reset`, so the read leaves the counts.

use std::fmt::Write as _;
use std::os::unix::net::UnixStream;
use std::time::Duration;

use serde_json::{Value, json};

use super::super::OutputMode;
use super::{AppCommand, GlobalArgs, Options, UsageError};
use crate::localization::AppControlMessages;

/// The app method (AgentChatPerfControl.swift registers it in every build).
pub(super) const METHOD: &str = "agent.chat.perf";
pub(super) const MAX_SECONDS: u64 = 60;
pub(super) const DEFAULT_SECONDS: u64 = 5;
/// `--recent`: marks printed by default, and the most the app keeps (ComposerMarkLog.capacity).
const DEFAULT_RECENT: u64 = 50;
const MAX_RECENT: u64 = 500;
/// The app answers within the capture plus 15 s; the CLI waits a little longer.
const MARGIN: Duration = Duration::from_secs(20);

/// `rest` starts with `chat`.
pub(super) fn parse(rest: &[String]) -> Result<AppCommand, UsageError> {
    let messages = &crate::localization::catalog().app_control.chat_perf;
    if rest.get(1).map(String::as_str) != Some("perf") {
        return Err(UsageError::new(messages.usage));
    }
    let options = Options::parse(
        rest.get(2..).unwrap_or_default(),
        &["tab", "seconds", "last"],
        &["page-source", "recent"],
    )?;
    if options.flag("recent") {
        // The marks are the app's, taken during real use: a tab, a window or the page-source read is a mistake.
        if options.flag("page-source")
            || options.value("tab").is_some()
            || options.value("seconds").is_some()
        {
            return Err(UsageError::new(messages.usage));
        }
        let last = match options.value("last") {
            None => DEFAULT_RECENT,
            Some(value) => value
                .parse::<u64>()
                .ok()
                .filter(|last| (1..=MAX_RECENT).contains(last))
                .ok_or_else(|| UsageError::new(messages.recent_last))?,
        };
        return Ok(AppCommand::ChatPerfRecent { params: json!({ "recent": last }) });
    }
    if options.value("last").is_some() {
        return Err(UsageError::new(messages.usage));
    }
    if options.flag("page-source") {
        // The counts are the app's, not a tab's, and nothing is sampled: a tab or a window is a mistake.
        if options.value("tab").is_some() || options.value("seconds").is_some() {
            return Err(UsageError::new(messages.usage));
        }
        return Ok(AppCommand::ChatPageSource { params: json!({ "page_source": true }) });
    }
    let Some(tab) = options.value("tab").filter(|tab| !tab.is_empty()) else {
        return Err(UsageError::new(messages.usage));
    };
    let seconds = match options.value("seconds") {
        None => DEFAULT_SECONDS,
        Some(value) => value
            .parse::<u64>()
            .ok()
            .filter(|seconds| (1..=MAX_SECONDS).contains(seconds))
            .ok_or_else(|| UsageError::new(messages.seconds))?,
    };
    Ok(AppCommand::ChatPerf { params: json!({ "tab": tab, "seconds": seconds }), seconds })
}

/// Calls `agent.chat.perf` and prints its report (`--json`) or the summary.
pub(super) fn run(
    global: &GlobalArgs,
    stream: &mut UnixStream,
    params: Value,
    seconds: u64,
) -> i32 {
    let timeout = Duration::from_secs(seconds) + MARGIN;
    match super::wait::request(global, stream, METHOD, &params, Some(timeout)) {
        Ok(Ok(report)) => match global.output {
            OutputMode::Human => {
                print!("{}", human(&report, &crate::localization::catalog().app_control));
                0
            }
            _ => super::super::wire::print_local_success(&report, global.output),
        },
        Ok(Err(mut error)) => {
            if super::error_code(&error) == Some("method_not_found") {
                super::skew::annotate(stream, METHOD, &mut error);
            }
            super::super::wire::print_local_error(&error, global.output, 1)
        }
        Err(error) => super::super::wire::print_local_error(&error, global.output, 3),
    }
}

/// The app answers the counts at once; the CLI keeps the control plane's usual short wait.
const PAGE_SOURCE_TIMEOUT: Duration = Duration::from_secs(10);

/// Calls `agent.chat.perf {"page_source": true}` and prints the counts (`--json`) or the summary.
pub(super) fn run_page_source(global: &GlobalArgs, stream: &mut UnixStream, params: Value) -> i32 {
    match super::wait::request(global, stream, METHOD, &params, Some(PAGE_SOURCE_TIMEOUT)) {
        Ok(Ok(report)) => match global.output {
            OutputMode::Human => {
                print!(
                    "{}",
                    page_source_human(&report, &crate::localization::catalog().app_control)
                );
                0
            }
            _ => super::super::wire::print_local_success(&report, global.output),
        },
        Ok(Err(mut error)) => {
            if super::error_code(&error) == Some("method_not_found") {
                super::skew::annotate(stream, METHOD, &mut error);
            }
            super::super::wire::print_local_error(&error, global.output, 1)
        }
        Err(error) => super::super::wire::print_local_error(&error, global.output, 3),
    }
}

/// Calls `agent.chat.perf {"recent": N}` and prints the marks with p50 and p95 per kind (`--json`: the
/// app's marks and the same summary).
pub(super) fn run_recent(global: &GlobalArgs, stream: &mut UnixStream, params: Value) -> i32 {
    match super::wait::request(global, stream, METHOD, &params, Some(PAGE_SOURCE_TIMEOUT)) {
        Ok(Ok(mut report)) => match global.output {
            OutputMode::Human => {
                print!(
                    "{}",
                    recent_human(&report, now_ms(), &crate::localization::catalog().app_control)
                );
                0
            }
            _ => {
                let summary = recent_summary(&report);
                if let Some(object) = report.as_object_mut() {
                    object.insert("summary".into(), summary);
                }
                super::super::wire::print_local_success(&report, global.output)
            }
        },
        Ok(Err(mut error)) => {
            if super::error_code(&error) == Some("method_not_found") {
                super::skew::annotate(stream, METHOD, &mut error);
            }
            super::super::wire::print_local_error(&error, global.output, 1)
        }
        Err(error) => super::super::wire::print_local_error(&error, global.output, 3),
    }
}

fn now_ms() -> f64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_or(0.0, |elapsed| elapsed.as_secs_f64() * 1_000.0)
}

/// Nearest-rank percentile of an ascending list (0 when empty).
fn percentile(sorted: &[f64], percent: f64) -> f64 {
    if sorted.is_empty() {
        return 0.0;
    }
    let rank = ((percent / 100.0) * sorted.len() as f64).ceil() as usize;
    sorted[rank.clamp(1, sorted.len()) - 1]
}

fn round1(value: f64) -> f64 {
    (value * 10.0).round() / 10.0
}

/// Per kind (`send`, `attach`): how many marks, how many never drew, p50, p95 and max of those that
/// drew, and for `attach` how many had Send enabled in the frame that drew the chip.
pub(super) fn recent_summary(report: &Value) -> Value {
    let marks = report["recent"].as_array().map_or(&[][..], Vec::as_slice);
    let mut out = serde_json::Map::new();
    for kind in ["send", "attach"] {
        let of_kind: Vec<&Value> = marks.iter().filter(|mark| mark["kind"] == kind).collect();
        let mut times: Vec<f64> = of_kind
            .iter()
            .filter(|mark| mark["drawn"].as_bool().unwrap_or(true))
            .filter_map(|mark| mark["ms"].as_f64())
            .collect();
        times.sort_by(f64::total_cmp);
        let enabled = of_kind
            .iter()
            .filter(|mark| mark["drawn"].as_bool().unwrap_or(true) && mark["send_enabled"] == true)
            .count();
        out.insert(
            kind.into(),
            json!({
                "count": of_kind.len(),
                "undrawn": of_kind.len() - times.len(),
                "p50_ms": round1(percentile(&times, 50.0)),
                "p95_ms": round1(percentile(&times, 95.0)),
                "max_ms": round1(times.last().copied().unwrap_or(0.0)),
                "send_enabled": enabled,
            }),
        );
    }
    Value::Object(out)
}

/// The summary `cmux app chat perf --recent` prints without `--json`: p50 and p95 per kind, then the
/// marks, oldest first. `now` is the epoch ms the marks' ages count from.
pub(super) fn recent_human(report: &Value, now: f64, catalog: &AppControlMessages) -> String {
    let messages = &catalog.chat_perf;
    let mut out = String::new();
    let Some(marks) = report["recent"].as_array() else {
        let _ = writeln!(out, "{}", messages.recent_unsupported);
        return out;
    };
    if marks.is_empty() {
        let _ = writeln!(out, "{}", messages.recent_none);
        return out;
    }
    let summary = recent_summary(report);
    let _ = writeln!(
        out,
        "{}",
        fill(
            messages.recent_header,
            &[("count", marks.len().to_string()), ("capacity", number(report, &["capacity"]))],
        )
    );
    for kind in ["send", "attach"] {
        let line = &summary[kind];
        if line["count"].as_u64() == Some(0) {
            continue;
        }
        let template = if kind == "send" {
            messages.recent_summary_send
        } else {
            messages.recent_summary_attach
        };
        let _ = writeln!(
            out,
            "{}",
            fill(
                template,
                &[
                    ("count", number(line, &["count"])),
                    ("undrawn", number(line, &["undrawn"])),
                    ("p50", number(line, &["p50_ms"])),
                    ("p95", number(line, &["p95_ms"])),
                    ("max", number(line, &["max_ms"])),
                    ("enabled", number(line, &["send_enabled"])),
                ],
            )
        );
    }
    for mark in marks {
        let template = if mark["kind"] == "send" {
            messages.recent_row_send
        } else {
            messages.recent_row_attach
        };
        let ago = mark["at_epoch_ms"].as_f64().map_or(0.0, |at| ((now - at) / 1_000.0).max(0.0));
        let yes_no =
            if mark["send_enabled"] == true { messages.recent_yes } else { messages.recent_no };
        let mut row = fill(
            template,
            &[
                ("ago", format!("{ago:.0}")),
                ("ms", number(mark, &["ms"])),
                ("count", number(mark, &["count"])),
                ("bytes", number(mark, &["bytes"])),
                ("via", number(mark, &["via"])),
                ("enabled", yes_no.to_owned()),
            ],
        );
        if mark["drawn"] == false {
            row.push_str(messages.recent_undrawn);
        }
        let _ = writeln!(out, "{row}");
    }
    out
}

/// `reason count, reason count` from a `{reason: count}` map, the largest first (then by name), or
/// None when it is empty.
fn reasons(map: &Value) -> Option<String> {
    let mut pairs: Vec<(&str, u64)> = map
        .as_object()?
        .iter()
        .map(|(reason, count)| (reason.as_str(), count.as_u64().unwrap_or(0)))
        .collect();
    if pairs.is_empty() {
        return None;
    }
    pairs.sort_by(|a, b| b.1.cmp(&a.1).then(a.0.cmp(b.0)));
    Some(
        pairs
            .iter()
            .map(|(reason, count)| format!("{reason} {count}"))
            .collect::<Vec<_>>()
            .join(", "),
    )
}

/// The summary `cmux app chat perf --page-source` prints without `--json`. An app from before the
/// counts answers with a capture refusal or an object without `page_source`; that says so.
pub(super) fn page_source_human(report: &Value, catalog: &AppControlMessages) -> String {
    let messages = &catalog.chat_perf;
    let counts = &report["page_source"];
    let mut out = String::new();
    if !counts.is_object() {
        let _ = writeln!(out, "{}", messages.page_source_unsupported);
        return out;
    }
    let _ = writeln!(
        out,
        "{}",
        fill(
            messages.page_source,
            &[
                ("spare", number(counts, &["spare_adopted"])),
                ("kept", number(counts, &["kept"])),
                ("cold", number(counts, &["cold"])),
            ],
        )
    );
    let _ = writeln!(
        out,
        "{}",
        fill(
            messages.page_source_spare,
            &[
                ("empty", number(counts, &["spare_empty"])),
                ("unready", number(counts, &["spare_unready"])),
                ("refused", number(counts, &["spare_refused"])),
            ],
        )
    );
    if let Some(list) = reasons(&counts["cold_why"]) {
        let _ = writeln!(out, "{}", fill(messages.page_source_cold_why, &[("reasons", list)]));
    }
    if let Some(list) = reasons(&counts["refused_why"]) {
        let _ = writeln!(out, "{}", fill(messages.page_source_refused_why, &[("reasons", list)]));
    }
    // The pages held now and let go (an app from before them answers the counts alone).
    let pages = &report["pages"];
    if pages.is_object() {
        let _ = writeln!(
            out,
            "{}",
            fill(
                messages.page_source_pages,
                &[
                    ("chat", number(pages, &["chat"])),
                    ("frozen", number(pages, &["frozen"])),
                    ("new_tab", number(pages, &["new_tab"])),
                    ("released", number(pages, &["released"])),
                ],
            )
        );
    }
    out
}

fn number(value: &Value, path: &[&str]) -> String {
    let mut at = value;
    for key in path {
        at = &at[*key];
    }
    match at {
        Value::Number(number) => number.to_string(),
        Value::String(text) => text.clone(),
        _ => "0".into(),
    }
}

fn fill(template: &str, pairs: &[(&str, String)]) -> String {
    pairs.iter().fold(template.to_owned(), |text, (name, value)| {
        text.replace(&format!("{{{name}}}"), value)
    })
}

/// The summary `cmux app chat perf` prints without `--json`.
pub(super) fn human(report: &Value, catalog: &AppControlMessages) -> String {
    let messages = &catalog.chat_perf;
    let mut out = String::new();
    let _ = writeln!(
        out,
        "{}",
        fill(
            messages.header,
            &[
                ("tab", number(report, &["tab"])),
                ("seconds", number(report, &["seconds"])),
                ("visibility", number(report, &["visibility", "end"])),
            ],
        )
    );
    match report["unmeasured_reason"].as_str() {
        Some("page_hidden") => {
            let _ = writeln!(out, "{}", messages.page_hidden);
            return out;
        }
        Some(_) => {
            let _ = writeln!(out, "{}", messages.no_frames);
            return out;
        }
        None => {}
    }
    let frames = &report["frames"];
    let _ = writeln!(
        out,
        "{}",
        fill(
            messages.frames,
            &[
                ("count", number(frames, &["count"])),
                ("p50", number(frames, &["interval_p50_ms"])),
                ("p95", number(frames, &["interval_p95_ms"])),
                ("p99", number(frames, &["interval_p99_ms"])),
                ("max", number(frames, &["interval_max_ms"])),
                ("over33", number(frames, &["over_33_ms"])),
                ("over50", number(frames, &["over_50_ms"])),
            ],
        )
    );
    owners(&mut out, report, catalog);
    let long = &report["long_tasks"];
    match long["source"].as_str() {
        Some(source) => {
            let _ = writeln!(
                out,
                "{}",
                fill(
                    messages.long_tasks,
                    &[
                        ("source", source.to_owned()),
                        ("count", number(long, &["count"])),
                        ("longest", number(long, &["longest_ms"])),
                        ("blocking", number(long, &["blocking_ms"])),
                    ],
                )
            );
            for script in long["top_scripts"].as_array().into_iter().flatten().take(3) {
                let _ = writeln!(
                    out,
                    "{}",
                    fill(
                        messages.script,
                        &[
                            ("total", number(script, &["total_ms"])),
                            ("count", number(script, &["count"])),
                            ("invoker", number(script, &["invoker"])),
                            ("source", number(script, &["source_url"])),
                        ],
                    )
                    .trim_end()
                );
            }
        }
        None => {
            let _ = writeln!(out, "{}", messages.long_tasks_unsupported);
        }
    }
    layout_shift(&mut out, report, catalog);
    renders(&mut out, report, catalog);
    let records = &report["records"];
    let _ = writeln!(out, "{}", messages.records);
    let mut any = false;
    for kind in ["tool_call", "tool_call_update", "agent_message_chunk", "other"] {
        let group = &records[kind];
        if group["count"].as_u64().unwrap_or(0) == 0 {
            continue;
        }
        any = true;
        let _ = writeln!(
            out,
            "{}",
            fill(
                messages.record,
                &[
                    ("kind", kind.to_owned()),
                    ("count", number(group, &["count"])),
                    ("p50", number(group, &["to_paint", "p50_ms"])),
                    ("p95", number(group, &["to_paint", "p95_ms"])),
                    ("max", number(group, &["to_paint", "max_ms"])),
                    ("apply", number(group, &["apply", "max_ms"])),
                ],
            )
        );
    }
    if !any {
        let _ = writeln!(out, "{}", messages.no_records);
    }
    if records["unpainted"].as_u64().unwrap_or(0) > 0 {
        let _ = writeln!(
            out,
            "{}",
            fill(messages.unpainted, &[("count", number(records, &["unpainted"]))])
        );
    }
    out
}

/// Layout shift: Chromium's score from its entries, or (WebKit) the page's per-frame sample with what moved.
fn layout_shift(out: &mut String, report: &Value, catalog: &AppControlMessages) {
    let messages = &catalog.chat_perf;
    let shift = &report["layout_shift"];
    if shift["source"].as_str() != Some("sampled") {
        let _ = writeln!(
            out,
            "{}",
            fill(
                messages.layout_shift,
                &[("sum", number(shift, &["sum"])), ("count", number(shift, &["count"]))],
            )
        );
        return;
    }
    let _ = writeln!(
        out,
        "{}",
        fill(
            messages.layout_shift_sampled,
            &[
                ("count", number(shift, &["count"])),
                ("frames", number(shift, &["frames"])),
                ("max", number(shift, &["max_px"])),
            ],
        )
    );
    for row in shift["top"].as_array().into_iter().flatten().take(RENDER_LINES) {
        let _ = writeln!(
            out,
            "{}",
            fill(
                messages.layout_shift_row,
                &[
                    ("what", number(row, &["what"])),
                    ("count", number(row, &["count"])),
                    ("max", number(row, &["max_px"])),
                ],
            )
        );
    }
}

/// The most components the summary prints; `--json` has the page's top 20.
const RENDER_LINES: usize = 10;

/// React's commits in the window and the most re-rendered components (webviews renderCounts.ts).
fn renders(out: &mut String, report: &Value, catalog: &AppControlMessages) {
    let messages = &catalog.chat_perf;
    let renders = &report["renders"];
    if !renders.is_object() {
        let _ = writeln!(out, "{}", messages.renders_unsupported);
        return;
    }
    let _ = writeln!(
        out,
        "{}",
        fill(
            messages.renders,
            &[
                ("commits", number(renders, &["commits"])),
                ("renders", number(renders, &["renders"])),
                ("mounts", number(renders, &["mounts"])),
            ],
        )
    );
    for row in renders["top"].as_array().into_iter().flatten().take(RENDER_LINES) {
        let all = row["renders"].as_u64().unwrap_or(0);
        let mounts = row["mounts"].as_u64().unwrap_or(0);
        let _ = writeln!(
            out,
            "{}",
            fill(
                messages.render_row,
                &[
                    ("component", number(row, &["component"])),
                    ("rerenders", all.saturating_sub(mounts).to_string()),
                    ("mounts", mounts.to_string()),
                ],
            )
        );
    }
}

/// The most call sites and animations the summary prints per kind; `--json` has the page's full list.
const OWNER_LINES: usize = 5;

/// The page's frame owners (webviews frameOwners.ts): which code asked for frames, frame-paced
/// timers and animations during the window, by source file and bundle position. The frame count
/// above is the capture's own loop, so this is what says whether the page itself is busy.
fn owners(out: &mut String, report: &Value, catalog: &AppControlMessages) {
    let messages = &catalog.chat_perf;
    let owners = &report["owners"];
    if !owners.is_object() {
        let _ = writeln!(out, "{}", messages.owners_unsupported);
        return;
    }
    let _ = writeln!(
        out,
        "{}",
        fill(
            messages.owners,
            &[
                ("page", number(owners, &["page_frames"])),
                ("count", number(report, &["frames", "count"])),
            ],
        )
    );
    let mut any = false;
    for (key, kind) in [("frames", "frame"), ("timers", ""), ("animate", "animate")] {
        for site in owners[key].as_array().into_iter().flatten().take(OWNER_LINES) {
            any = true;
            let raw = number(site, &["at"]);
            // A timer's `at` starts with its kind (`timeout`, `interval`).
            let (kind, at) = match (kind, raw.split_once(' ')) {
                ("", Some((timer, at))) => (timer.to_owned(), at.to_owned()),
                _ => (kind.to_owned(), raw),
            };
            let file = site["file"].as_str().unwrap_or("?").to_owned();
            let _ = writeln!(
                out,
                "{}",
                fill(
                    messages.owner,
                    &[
                        ("kind", kind),
                        ("per_s", number(site, &["per_s"])),
                        ("count", number(site, &["count"])),
                        ("file", file),
                        ("at", at),
                    ],
                )
            );
        }
    }
    for animation in owners["animations"].as_array().into_iter().flatten().take(OWNER_LINES) {
        any = true;
        let _ = writeln!(
            out,
            "{}",
            fill(
                messages.owner_animation,
                &[
                    ("name", number(animation, &["name"])),
                    ("target", number(animation, &["target"])),
                    ("count", number(animation, &["count"])),
                    ("iterations", number(animation, &["iterations"])),
                ],
            )
        );
    }
    if !any {
        let _ = writeln!(out, "{}", messages.owners_none);
    }
}

#[cfg(test)]
#[path = "chat_perf_tests.rs"]
mod tests;
