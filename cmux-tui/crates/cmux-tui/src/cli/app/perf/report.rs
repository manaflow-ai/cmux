//! A `cmux app perf doctor` report (schema `cmux.perf-doctor.v1`) read back as a flat list of
//! numbers for `compare` and `ab`: each with its unit, which way is better and, where one
//! exists, its budget against a 120 Hz frame. A section the doctor marked unavailable gives
//! no numbers; compare then shows the other side's as unmeasured.

use std::collections::BTreeMap;
use std::path::Path;

use serde::{Deserialize, Serialize};
use serde_json::Value;

/// The doctor's schema; the only one `compare` reads.
pub(super) const DOCTOR_SCHEMA: &str = "cmux.perf-doctor.v1";
/// One frame at 120 Hz.
pub(super) const FRAME_BUDGET_MS: f64 = 1000.0 / 120.0;
/// Input to the next frame at 60 Hz.
pub(super) const RESPONSE_BUDGET_MS: f64 = super::probe::RESPONSE_BUDGET_MS;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub(super) enum Better {
    Lower,
    Higher,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub(super) struct Metric {
    /// Stable key, compared across reports: the doctor's JSON path (`frames.p95_ms`).
    pub key: String,
    /// Table section: frames, input, stalls, layout, interactions, processes, host.
    pub group: String,
    pub label: String,
    pub unit: String,
    /// `None`: not measured.
    pub value: Option<f64>,
    pub better: Better,
    pub budget: Option<f64>,
    /// How many samples a percentile came from; under [`super::stats::LOW_N`] it is low-n.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub samples: Option<usize>,
}

impl Metric {
    pub fn new(key: &str, group: &str, label: &str, unit: &str) -> Self {
        Self {
            key: key.into(),
            group: group.into(),
            label: label.into(),
            unit: unit.into(),
            value: None,
            better: Better::Lower,
            budget: None,
            samples: None,
        }
    }

    /// The percentile came from this many samples.
    pub fn samples(mut self, samples: Option<usize>) -> Self {
        self.samples = samples;
        self
    }

    /// Too few samples for the percentile to say much (see [`super::stats::LOW_N`]).
    pub fn low_n(&self) -> bool {
        self.samples.is_some_and(super::stats::low_n)
    }

    pub fn value(mut self, value: Option<f64>) -> Self {
        self.value =
            value.filter(|value| value.is_finite()).map(|value| super::stats::round(value, 3));
        self
    }

    pub fn budget(mut self, budget: f64) -> Self {
        self.budget = Some(budget);
        self
    }

    pub fn higher_is_better(mut self) -> Self {
        self.better = Better::Higher;
        self
    }
}

pub(super) fn within(better: Better, budget: Option<f64>, value: Option<f64>) -> Option<bool> {
    let (budget, value) = (budget?, value?);
    Some(match better {
        Better::Lower => value <= budget,
        Better::Higher => value >= budget,
    })
}

/// One side of a comparison: the doctor report's numbers and where they came from.
#[derive(Debug, Clone, PartialEq)]
pub(super) struct Report {
    pub label: String,
    /// The doctor's `at_ms`.
    pub at_ms: Option<u64>,
    pub seconds: Option<u64>,
    pub metrics: Vec<Metric>,
}

impl Report {
    pub fn metric(&self, key: &str) -> Option<&Metric> {
        self.metrics.iter().find(|metric| metric.key == key)
    }

    /// `doctor`, a `cmux.perf-doctor.v1` report, as numbers.
    pub fn from_doctor(label: &str, doctor: &Value) -> Self {
        Self {
            label: label.to_owned(),
            at_ms: doctor["at_ms"].as_u64(),
            seconds: doctor["seconds"].as_u64(),
            metrics: metrics(doctor),
        }
    }
}

fn available(section: &Value) -> bool {
    section.is_object() && section["unavailable"] != true
}

const MB: f64 = 1024.0 * 1024.0;

/// The numbers of one doctor report, in the doctor's section order.
pub(super) fn metrics(doctor: &Value) -> Vec<Metric> {
    let mut out = Vec::new();
    let frames = &doctor["frames"];
    if available(frames) {
        let n = frames["frames"].as_u64().map(|n| n as usize);
        let m = |key: &str, label: &str| {
            Metric::new(&format!("frames.{key}"), "frames", label, "ms").value(frames[key].as_f64())
        };
        out.push(m("p50_ms", "frame interval p50").samples(n));
        out.push(m("p95_ms", "frame interval p95").samples(n).budget(FRAME_BUDGET_MS));
        out.push(m("p99_ms", "frame interval p99").samples(n));
        out.push(m("max_ms", "frame interval max"));
        out.push(
            Metric::new("frames.missed", "frames", "missed frames", "")
                .value(frames["missed"].as_f64()),
        );
        out.push(m("main_p95_ms", "main-thread work p95").samples(n).budget(FRAME_BUDGET_MS));
        out.push(
            Metric::new("frames.main_over_8_3_ms", "frames", "main-thread work over 8.3 ms", "")
                .value(frames["main_over_8_3_ms"].as_f64()),
        );
    }
    let input = &doctor["input"];
    if available(input) && input["keys"].as_u64().unwrap_or(0) > 0 {
        let n = input["keys"].as_u64().map(|n| n as usize);
        let m = |key: &str, label: &str| {
            Metric::new(&format!("input.{key}"), "input", label, "ms")
                .value(input[key].as_f64())
                .samples(n)
        };
        out.push(m("frame_p50_ms", "key to frame p50"));
        out.push(m("frame_p99_ms", "key to frame p99").budget(RESPONSE_BUDGET_MS));
        out.push(m("frame_max_ms", "key to frame max").samples(None));
    }
    let stalls = &doctor["stalls"];
    if available(stalls) {
        for (key, label, budget) in [
            ("count", "main-thread stalls", Some(0.0)),
            ("long_frames", "long frames", None),
            ("frames_over_8_3ms", "frames over 8.3 ms", None),
            ("main_wakes", "main-thread wakes", None),
        ] {
            let mut metric = Metric::new(&format!("stalls.{key}"), "stalls", label, "")
                .value(stalls[key].as_f64());
            if let Some(budget) = budget {
                metric = metric.budget(budget);
            }
            out.push(metric);
        }
    }
    let layout = &doctor["layout"];
    if available(layout) {
        for (key, counter) in layout["counters"].as_object().into_iter().flatten() {
            out.push(
                Metric::new(&format!("layout.{key}"), "layout", key, "")
                    .value(counter["count"].as_f64()),
            );
        }
        out.push(
            Metric::new("layout.pane_count_flips", "layout", "pane count flips (flicker)", "")
                .budget(0.0)
                .value(layout["pane_count_flips"].as_f64()),
        );
    }
    let interactions = &doctor["interactions"];
    if available(interactions) {
        for (element, row) in interactions["elements"].as_object().into_iter().flatten() {
            let n = row["count"].as_u64().map(|n| n as usize);
            let key = |field: &str| format!("interactions.{element}.{field}");
            out.push(
                Metric::new(&key("p50_ms"), "interactions", &format!("{element} p50"), "ms")
                    .value(row["p50_ms"].as_f64())
                    .samples(n),
            );
            out.push(
                Metric::new(&key("p95_ms"), "interactions", &format!("{element} p95"), "ms")
                    .budget(RESPONSE_BUDGET_MS)
                    .value(row["p95_ms"].as_f64())
                    .samples(n),
            );
            out.push(
                Metric::new(&key("failed"), "interactions", &format!("{element} failed"), "")
                    .budget(0.0)
                    .value(row["failed"].as_f64()),
            );
        }
    }
    let processes = &doctor["processes"];
    if available(processes) {
        out.push(
            Metric::new("processes.cpu_pct_total", "processes", "CPU, all rows", "%")
                .value(processes["cpu_pct_total"].as_f64()),
        );
        out.push(
            Metric::new("processes.memory_mb_total", "processes", "memory, all rows", "MB")
                .value(processes["memory_bytes_total"].as_f64().map(|b| b / MB)),
        );
        // Per role, summed: pids change between runs, roles do not.
        let mut roles: BTreeMap<String, [Option<f64>; 4]> = BTreeMap::new();
        for row in processes["rows"].as_array().into_iter().flatten() {
            let Some(role) = row["role"].as_str() else { continue };
            if row["gone"] == true {
                continue;
            }
            let sums = roles.entry(role.to_owned()).or_default();
            let values = [
                row["cpu_pct"].as_f64(),
                row["memory_bytes"].as_f64().map(|b| b / MB),
                row["wakeups_per_s"].as_f64(),
                row["disk_write_bytes_per_s"].as_f64().map(|b| b / MB),
            ];
            for (sum, value) in sums.iter_mut().zip(values) {
                if let Some(value) = value {
                    *sum = Some(sum.unwrap_or(0.0) + value);
                }
            }
        }
        for (role, [cpu, memory, wakeups, written]) in roles {
            let m = |field: &str, label: &str, unit: &str, value: Option<f64>| {
                Metric::new(
                    &format!("processes.{role}.{field}"),
                    "processes",
                    &format!("{role} {label}"),
                    unit,
                )
                .value(value)
            };
            out.push(m("cpu_pct", "CPU", "%", cpu));
            out.push(m("memory_mb", "memory", "MB", memory));
            out.push(m("wakeups_per_s", "wakeups", "/s", wakeups));
            out.push(m("disk_write_mb_per_s", "disk written", "MB/s", written));
        }
    }
    let host = &doctor["host"];
    if available(host) {
        out.push(
            Metric::new("host.gpu_avg_pct", "host", "GPU busy average (host)", "%")
                .value(host["gpu_avg_pct"].as_f64()),
        );
        out.push(
            Metric::new("host.gpu_peak_pct", "host", "GPU busy peak (host)", "%")
                .value(host["gpu_peak_pct"].as_f64()),
        );
    }
    out
}

/// The doctor report in `text`: the report itself (`cmux app perf doctor --json`), the CLI's
/// success envelope around it, or a `--log` file (its last report line).
pub(super) fn doctor_in(text: &str) -> Option<Value> {
    let is_doctor = |value: &Value| value["schema"] == DOCTOR_SCHEMA;
    let unwrap = |value: Value| -> Option<Value> {
        if is_doctor(&value) {
            return Some(value);
        }
        ["result", "data"].iter().find_map(|key| value.get(*key).filter(|v| is_doctor(v)).cloned())
    };
    if let Ok(value) = serde_json::from_str::<Value>(text) {
        return unwrap(value);
    }
    text.lines()
        .rev()
        .filter_map(|line| serde_json::from_str::<Value>(line.trim()).ok())
        .find_map(unwrap)
}

/// The doctor report at `path`, labelled with the file's name.
pub(super) fn load(path: &Path) -> Result<Report, Value> {
    let messages = &crate::localization::catalog().app_control.perf;
    let text = std::fs::read_to_string(path).map_err(|error| {
        super::local_error(
            "perf.unreadable",
            super::fill(
                messages.unreadable,
                &[("path", path.display().to_string()), ("error", error.to_string())],
            ),
        )
    })?;
    let doctor = doctor_in(&text).ok_or_else(|| {
        super::local_error(
            "perf.not_a_report",
            messages.not_a_report.replace("{path}", &path.display().to_string()),
        )
    })?;
    let label = path
        .file_stem()
        .map_or_else(|| path.display().to_string(), |stem| stem.to_string_lossy().into_owned());
    Ok(Report::from_doctor(&label, &doctor))
}

/// A number for the table: up to two decimals, no trailing zeros.
pub(super) fn show(value: Option<f64>) -> String {
    match value {
        None => "-".into(),
        Some(value) if value.fract() == 0.0 && value.abs() < 1e15 => format!("{value:.0}"),
        Some(value) => {
            let text = format!("{value:.2}");
            text.trim_end_matches('0').trim_end_matches('.').to_owned()
        }
    }
}
