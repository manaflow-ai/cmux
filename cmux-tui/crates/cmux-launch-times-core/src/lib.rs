//! The macOS app's launch-times record (CMUX-571): one JSON row per launch in
//! `~/Library/Application Support/<bundle id>/launch-times.jsonl`, which
//! `cmux app launch-times` reads. Every build writes it, release and NIGHTLY
//! included: the launch marks live only in the app's memory and
//! `debug.timings` answers only in a debug build, so a release launch was
//! unmeasurable after the fact.
//!
//! The app (CmuxNextControl's `LaunchTimesRecorder`) keeps the clock, the
//! threads and the once of the prior chat's rewrite; the rules are here: the
//! row built from the launch marks ([`Record::from_launch`]), the startup
//! stages ([`STAGES`], [`stage_spans`]), the prior chat's columns
//! ([`prior_chat_times`]) and the file's append rules ([`append`]). The
//! app asks through the C ABI's JSON ops (src/ffi.rs, src/ops.rs).
//!
//! The milliseconds are on the launch marks' clock: since the process started.

pub mod ffi;
pub mod ops;

use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};
use std::collections::{BTreeMap, HashMap};
use std::io::Write as _;
use std::path::Path;

/// The file's name in the app's folder of Application Support.
pub const FILE_NAME: &str = "launch-times.jsonl";
/// The launches the file keeps.
pub const CAPACITY: usize = 50;
/// Larger than [`CAPACITY`] records can be: a bigger file is not this one's and is not read.
pub const MAX_BYTES: u64 = 256 * 1024;
/// The binders a row keeps ([`Record::binders`]).
pub const BINDER_COUNT: usize = 16;

/// An agent chat (not a new tab's page) went on screen before the launch's pane region was ready: the
/// restored front tab is a chat (the app's `AgentPaneView.viewDidMoveToWindow`).
pub const FRONT_MARK: &str = "launch.front_chat_shown";
/// The marks the prior chat's columns need (CMUX-119). Leo, 2026-11-16: "when i restart/re-launch... im
/// expecting my prior workspace and the probable agent chat session that i had running. so THAT's the
/// importtnt one". They are the marks the quit-reopen harness reads (scripts/ci/quit_gamut_check.py):
/// `agent_pane.painted`, the chat's page drawn with its recent messages, and `agent_pane.transport_open`,
/// its stream connected; [`FRONT_MARK`] says the chat was the tab in front.
pub const PRIOR_CHAT_MARKS: [&str; 3] =
    [FRONT_MARK, "agent_pane.painted", "agent_pane.transport_open"];

/// The launch marks a row keeps under `phases`, in launch order (`cmux app launch-times --phases`).
/// Every launch mark a stage splits into is here, so a stage's regression names its step from the
/// file alone, outside a harness's marks pipe too (startup-tti, 2026-11-21).
pub const PHASE_MARKS: &[&str] = &[
    "premain.first_initializer",
    "main.setup_done",
    "main.warmup_started",
    "main.environment",
    "main.state_folder",
    "main.reads_started",
    "main.crash_handlers",
    "main.nsapp_made",
    "main.launch_shell_made",
    "main.delegate.fields",
    "main.control.fields",
    "main.delegate.first_frame_gate",
    "main.delegate.main_work",
    "main.delegate.control",
    "main.delegate_made",
    "main.nsapp",
    "main.run",
    "app.did_finish_launching_entry",
    "app.launch_snapshot_awaited",
    "app.cloud_env_awaited",
    "app.cloud_env_failed",
    "app.settings_awaited",
    "app.daemon_prestarted",
    "settings_read.started",
    "settings_read.file",
    "settings_read.managed_reader",
    "settings_read.source",
    "settings_read.managed",
    "settings_read.parsed",
    "settings_read.merged",
    "settings_read.themes",
    "settings_read.sidebar_look",
    "settings_read.snapshot",
    "settings_read.done",
    "cloud_env.start",
    "cloud_env.cli_exited",
    "cloud_env.awaited",
    "app.control_start",
    "control.first_frame_seen",
    "control.socket_bound",
    "control.errors_made",
    "control.release_methods",
    "control.publisher_started",
    "app.control_started",
    "app.control_methods_registered",
    "did_finish_launching_start",
    "dfl.settings_read",
    "dfl.theme",
    "dfl.services",
    "dfl.app_actions",
    "dfl.bind",
    "dfl.settings",
    "dfl.menu",
    "daemon.prepare_start",
    "daemon.binary_resolved",
    "daemon.spawned",
    "daemon.reused",
    "daemon.prepare_end",
    "daemon.socket_connected",
    "daemon_connected",
    "dfl.daemon_cloud_updater",
    "dfl.first_window_hooks",
    "dfl.home_history",
    "launch_snapshot_applied",
    "launch_snapshot_shown",
    "window.make_start",
    "window.sidebar_bridge_made",
    "window.profile_control_made",
    "window.sidebar_made",
    "window.root_made",
    "window.shell_made",
    "window.content_installed",
    "window.backdrop_applied",
    "window.init_done",
    "window.animation_set",
    "window.sidebar_restored",
    "window.handoff_installed",
    "window.configured",
    "window.workspace_shown",
    "window.present.sections_done",
    "window.present.background_done",
    "window.present.show_start",
    "window.ordered_front",
    "dfl.windows",
    "dfl.chromium_runtime",
    "dfl.web_auth",
    "dfl.opened_urls",
    "did_finish_launching_end",
    "window.restore_wait_start",
    "window.restore_wait_end",
    "frame.commit_start",
    "window.display_done",
    "window.flush_done",
    "frame.main_queue_drained_to_flush",
    "frame.turn_1",
    "frame.turn_2",
    "frame.turn_3",
    "frame.turn_4",
    "frame.turn_5",
    "frame.turn_6",
    "frame.turn_7",
    "frame.turn_8",
    "frame.turn_9",
    "frame.turn_10",
    "frame.turn_11",
    "frame.turn_12",
    "frame.turn_13",
    "frame.turn_14",
    "frame.turn_15",
    "frame.turn_16",
    "frame.turn_17",
    "frame.turn_18",
    "frame.turn_19",
    "frame.turn_20",
    "frame.turn_21",
    "frame.turn_22",
    "frame.turn_23",
    "frame.turn_24",
    "frame.turn_25",
    "frame.turn_26",
    "frame.turn_27",
    "frame.turn_28",
    "frame.turn_29",
    "frame.turn_30",
    "frame.turn_31",
    "frame.turn_32",
    "frame.loop_1",
    "frame.loop_2",
    "frame.loop_3",
    "frame.loop_4",
    "after_open.menu_start",
    "after_open.menu_done",
    "first_frame.open_start",
    "first_frame.open_done",
    "after_open.non_paint_services_start",
    "after_open.non_paint_services_done",
    "after_open.binding_checks_start",
    "after_open.binding_checks_done",
    "daemon_snapshot_loaded",
    "connecting_view_shown",
    "connecting_view_left",
    "workspace_content_shown",
    "sidebar_rows_shown",
    "first_window_flushed",
    "pages.deferred_until_frame",
    "agent_pane.launch_image_shown",
    "first_terminal_surface_created",
    "first_terminal_content",
    "first_terminal_content_applied",
    "first_terminal_frame",
    "cef.initialize_start",
    "chromium_page.make_start",
    "chromium_page.browser_created",
    "home.page_host_made",
    "pages.created",
    "cef.ready",
    "first_page.navigation_start",
    "first_page.dom_content_loaded",
    "first_page.first_contentful_paint",
    "agent_pane.view_created",
    "agent_pane.transport_open",
    "browser_pane.first_paint",
    "browser_pane.input_ready",
    "first_key_down",
    "terminal_input_accepted",
    "terminal_echo",
    "reveal.sidebar",
    "reveal.home",
];

/// The stages of a launch (startup-tti): (stage, its marks), in launch order; a stage is the
/// earliest of its marks this launch reached. Leo, 2026-11-21: "you can build instrumentation if you
/// havent already to properly measure each part of startup times." The launch harnesses compute the
/// same stages from the same marks (scripts/ci/launch_stages.py, scripts/measure/launch-ready.swift);
/// tests/test_launch_stages.py keeps the tables equal.
pub const STAGES: &[(&str, &[&str])] = &[
    // exec and dyld (every image mapped and bound, the system libraries' initializers) to the app's first initializer
    ("dyld", &["premain.first_initializer"]),
    ("premain", &["main_start"]), // exec, dyld, static initializers
    ("main_setup", &["main.setup_done"]), // malloc zone, signals, environment, SingleInstanceGuard
    ("did_finish_launching", &["did_finish_launching_start"]), // main to the app delegate
    ("daemon_connected", &["daemon_connected"]),
    ("first_window_shown", &["launch_snapshot_shown", "first_window_flushed", "dfl.windows"]),
    ("first_frame", &["first_window_frame_committed"]),
    ("webview_ready", &["cef.ready"]),
    // The first cmux page's own timeline (LaunchFirstPage): its navigation start, DOMContentLoaded, first contentful paint.
    ("first_page_navigation", &["first_page.navigation_start"]),
    ("first_page_dom_content_loaded", &["first_page.dom_content_loaded"]),
    ("first_page_contentful_paint", &["first_page.first_contentful_paint"]),
    (
        "first_chat_paint",
        &[
            "agent_pane.painted",
            "agent_pane.newtab_painted",
            "home.saved_page_shown",
            "home.first_page",
        ],
    ),
    // The front Chromium tab a person opened presented its first frame (CEFLaunchMarks, CmuxNextBrowser).
    ("first_browser_paint", &["browser_pane.first_paint"]),
    // A terminal echoed a typed key, a chat composer drew one, or Home's composer has the keyboard in the key window.
    ("first_interaction", &["terminal_echo", "agent_pane.input_echoed", "window_usable"]),
];

/// Launch marks: name to milliseconds since the process started.
pub type Marks = HashMap<String, f64>;

/// Stage name to ms from process start, for each of [`STAGES`] one of whose marks is in `marks`
/// (finite and not negative).
pub fn stage_spans(marks: &Marks) -> BTreeMap<String, f64> {
    let mut out = BTreeMap::new();
    for (stage, names) in STAGES {
        let first = names
            .iter()
            .filter_map(|name| marks.get(*name).copied())
            .filter(|ms| ms.is_finite() && *ms >= 0.0)
            .min_by(f64::total_cmp);
        if let Some(first) = first {
            out.insert((*stage).to_owned(), first);
        }
    }
    out
}

/// (the chat in front and drawn, the same chat live: drawn and its stream open); `None` unless
/// every one of [`PRIOR_CHAT_MARKS`] is in `marks`.
pub fn prior_chat_times(marks: &Marks) -> Option<(f64, f64)> {
    let front = *marks.get(FRONT_MARK)?;
    let painted = *marks.get("agent_pane.painted")?;
    let open = *marks.get("agent_pane.transport_open")?;
    let shown = front.max(painted);
    Some((shown, shown.max(open)))
}

/// Whether the launch's daemon was spawned (true) or reused (false): the earlier of its two marks;
/// `None` with neither.
pub fn daemon_spawned(marks: &Marks) -> Option<bool> {
    match (marks.get("daemon.spawned"), marks.get("daemon.reused")) {
        (Some(spawned), Some(reused)) => Some(spawned <= reused),
        (Some(_), None) => Some(true),
        (None, Some(_)) => Some(false),
        (None, None) => None,
    }
}

/// To a tenth of a millisecond, halves away from zero.
fn tenth(ms: f64) -> f64 {
    (ms * 10.0).round() / 10.0
}

/// One launch's times, as `cmux app launch-times` prints them. Its JSON names are the file's.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Record {
    /// When the process started (ISO 8601, UTC, whole seconds).
    pub started_at: String,
    /// `CFBundleShortVersionString`.
    pub version: String,
    /// `CFBundleVersion`.
    pub build: String,
    /// `CMUXCommit`; none in a build that has none.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub commit: Option<String>,
    /// Process start to `main` (`main_start`): exec, dyld, static initializers.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub pre_main_ms: Option<f64>,
    /// `main` to the first window frame committed.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub main_ms: Option<f64>,
    /// Process start to the first window frame committed (`first_window_frame_committed`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub first_window_frame_ms: Option<f64>,
    /// Process start to Home's first page on screen: its page in its dock, drawn from its saved state
    /// (`home.saved_page_shown`), else the Chief's first page (`home.first_page`, classic Home); none
    /// when Home showed by its deadline first.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub home_first_page_ms: Option<f64>,
    /// Process start to Home's reveal (`reveal.home`), including a reveal caused by the deadline: the
    /// app-owned launch-to-Home reading.
    #[serde(default, rename = "reveal_home_ms", skip_serializing_if = "Option::is_none")]
    pub home_reveal_ms: Option<f64>,
    /// What showed Home: `mark` (its first page came) or `deadline` (the reveal's deadline passed first).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub home_revealed_by: Option<String>,
    /// Process start to the window taking keys (`window_usable`): Home's message field has the keyboard
    /// in the key window. None when it had not by the time the record was written.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub window_usable_ms: Option<f64>,
    /// Process start to the first live output of a shell this launch (`first_shell_live`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub first_shell_live_ms: Option<f64>,
    /// The launch found no launch snapshot (`launch.no_snapshot`): a fresh install's launch. None in
    /// rows written before this field.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub no_snapshot: Option<bool>,
    /// Process start to the restored front tab's agent chat on screen, drawn with its recent messages
    /// (`agent_pane.painted`); none when the front tab is not a chat or it has not drawn yet.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub prior_chat_painted_ms: Option<f64>,
    /// Process start to that chat live too: drawn and its stream connected (`agent_pane.transport_open`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub prior_chat_live_ms: Option<f64>,
    /// The updater pre-warmed this build before this launch: the first launch of a build the running
    /// app ran once while the update waited.
    pub prewarmed: bool,
    /// Why `prewarmed` is what it is, from the updater's marker (`main`, `full`, `full_legacy`,
    /// `started_not_finished`, `skipped:<why>`, `other_build:<b>`, `no_record`). None in a row an
    /// older build wrote.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub prewarm_reason: Option<String>,
    /// The launch before this one (in the file) was another build or there was none: the first
    /// launch of this bundle's build, so likely the first exec of its files.
    pub first_launch_of_build: bool,
    /// Process start to each of [`PHASE_MARKS`] this launch reached, by mark name.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub phases: Option<BTreeMap<String, f64>>,
    /// Process start to each of [`STAGES`] this launch reached, by stage name.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub stages: Option<BTreeMap<String, f64>>,
    /// `cold`: the first launch of this build's files, not pre-warmed; `warm`: any other. Set by
    /// [`append`].
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub launch_kind: Option<String>,
    /// The workspaces the launch restored; none when the launch did not say.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub workspaces: Option<i64>,
    /// The launch started the daemon (`daemon.spawned`) or connected to one already running
    /// (`daemon.reused`), whichever came first; none when neither was marked.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub daemon_spawned: Option<bool>,
    /// The [`BINDER_COUNT`] slowest binders of the launch's `AppActions.bind`, each its main-thread
    /// milliseconds to a hundredth (startup-under-100ms: which binders the pre-frame cut defers).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub binders: Option<BTreeMap<String, f64>>,
}

/// What the app knows of a launch when it writes its row.
#[derive(Debug, Clone, Default, PartialEq, Deserialize)]
pub struct Launch {
    /// The launch marks so far.
    #[serde(default)]
    pub marks: Marks,
    /// When the process started, seconds since 1970.
    pub started_at: f64,
    #[serde(default)]
    pub version: String,
    #[serde(default)]
    pub build: String,
    #[serde(default)]
    pub commit: Option<String>,
    #[serde(default)]
    pub prewarmed: bool,
    #[serde(default)]
    pub prewarm_reason: Option<String>,
    /// The workspaces the launch restored; none on the prior chat's rewrite, which keeps the row's.
    #[serde(default)]
    pub workspaces: Option<i64>,
    /// Each binder's milliseconds.
    #[serde(default)]
    pub binders: HashMap<String, f64>,
}

impl Record {
    /// The row of `launch`. `first_launch_of_build` is true and `launch_kind` none until [`append`],
    /// which knows the launch before, sets them.
    pub fn from_launch(launch: &Launch) -> Self {
        let marks: Marks = launch
            .marks
            .iter()
            .filter(|(_, ms)| ms.is_finite())
            .map(|(k, v)| (k.clone(), *v))
            .collect();
        let mark = |name: &str| marks.get(name).copied();
        let phases: BTreeMap<String, f64> = PHASE_MARKS
            .iter()
            .filter_map(|name| mark(name).map(|ms| ((*name).to_owned(), tenth(ms))))
            .collect();
        let stages: BTreeMap<String, f64> =
            stage_spans(&marks).into_iter().map(|(stage, ms)| (stage, tenth(ms))).collect();
        let mut slowest: Vec<(&String, f64)> =
            launch.binders.iter().filter(|(_, ms)| ms.is_finite()).map(|(k, v)| (k, *v)).collect();
        slowest.sort_by(|a, b| b.1.total_cmp(&a.1).then_with(|| a.0.cmp(b.0)));
        let binders: BTreeMap<String, f64> = slowest
            .into_iter()
            .take(BINDER_COUNT)
            .map(|(name, ms)| (name.clone(), (ms * 100.0).round() / 100.0))
            .collect();
        let prior = prior_chat_times(&marks);
        Self {
            started_at: iso8601(launch.started_at),
            version: launch.version.clone(),
            build: launch.build.clone(),
            commit: launch.commit.clone(),
            pre_main_ms: mark("main_start").map(tenth),
            main_ms: mark("main_start")
                .zip(mark("first_window_frame_committed"))
                .map(|(main, frame)| tenth(frame - main)),
            first_window_frame_ms: mark("first_window_frame_committed").map(tenth),
            home_first_page_ms: mark("home.saved_page_shown")
                .or_else(|| mark("home.first_page"))
                .map(tenth),
            home_reveal_ms: mark("reveal.home").map(tenth),
            home_revealed_by: mark("reveal.home").map(|_| {
                if marks.contains_key("reveal.home.by_deadline") { "deadline" } else { "mark" }
                    .to_owned()
            }),
            window_usable_ms: mark("window_usable").map(tenth),
            first_shell_live_ms: mark("first_shell_live").map(tenth),
            no_snapshot: Some(marks.contains_key("launch.no_snapshot")),
            prior_chat_painted_ms: prior.map(|(painted, _)| tenth(painted)),
            prior_chat_live_ms: prior.map(|(_, live)| tenth(live)),
            prewarmed: launch.prewarmed,
            prewarm_reason: launch.prewarm_reason.clone(),
            first_launch_of_build: true,
            phases: (!phases.is_empty()).then_some(phases),
            stages: (!stages.is_empty()).then_some(stages),
            launch_kind: None,
            workspaces: launch.workspaces,
            daemon_spawned: daemon_spawned(&marks),
            binders: (!binders.is_empty()).then_some(binders),
        }
    }

    /// The row's line: its JSON with sorted keys, slashes unescaped, and a whole number of
    /// milliseconds written without a fraction (as the app's `JSONEncoder` wrote it).
    pub fn line(&self) -> String {
        let value = serde_json::to_value(self).unwrap_or(Value::Null);
        normalized(value).to_string()
    }

    /// The row a line holds; `None` for a line that is not one.
    pub fn parse(line: &str) -> Option<Self> {
        serde_json::from_str(line).ok()
    }
}

/// `value` with object keys sorted and integral floats as integers.
fn normalized(value: Value) -> Value {
    match value {
        Value::Object(map) => {
            let sorted: BTreeMap<String, Value> =
                map.into_iter().map(|(k, v)| (k, normalized(v))).collect();
            Value::Object(sorted.into_iter().collect::<Map<String, Value>>())
        }
        Value::Array(items) => Value::Array(items.into_iter().map(normalized).collect()),
        Value::Number(number) => match number.as_f64() {
            Some(float) if number.is_f64() && float.fract() == 0.0 && float.abs() < 9.0e15 =>
            {
                #[expect(clippy::cast_possible_truncation, reason = "integral and within i64")]
                Value::from(float as i64)
            }
            _ => Value::Number(number),
        },
        other => other,
    }
}

/// `seconds` since 1970 as ISO 8601 in UTC, whole seconds: `2027-01-15T08:00:00Z`.
pub fn iso8601(seconds: f64) -> String {
    #[expect(clippy::cast_possible_truncation, reason = "a process start date")]
    let whole = if seconds.is_finite() { seconds.floor() as i64 } else { 0 };
    let days = whole.div_euclid(86_400);
    let rest = whole.rem_euclid(86_400);
    let (year, month, day) = civil_from_days(days);
    format!(
        "{year:04}-{month:02}-{day:02}T{:02}:{:02}:{:02}Z",
        rest / 3600,
        rest % 3600 / 60,
        rest % 60
    )
}

/// (year, month, day) of `days` since 1970-01-01 (Howard Hinnant's `civil_from_days`).
fn civil_from_days(days: i64) -> (i64, i64, i64) {
    let z = days + 719_468;
    let era = z.div_euclid(146_097);
    let doe = z.rem_euclid(146_097);
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let day = doy - (153 * mp + 2) / 5 + 1;
    let month = if mp < 10 { mp + 3 } else { mp - 9 };
    (yoe + era * 400 + i64::from(month <= 2), month, day)
}

/// The file's lines, oldest first; none for a missing file or one past [`MAX_BYTES`].
pub fn lines(path: &Path) -> Vec<String> {
    match std::fs::metadata(path) {
        Ok(meta) if meta.len() <= MAX_BYTES => {}
        _ => return Vec::new(),
    }
    let Ok(bytes) = std::fs::read(path) else { return Vec::new() };
    if bytes.len() as u64 > MAX_BYTES {
        return Vec::new();
    }
    String::from_utf8_lossy(&bytes)
        .split('\n')
        .filter(|line| !line.is_empty())
        .map(str::to_owned)
        .collect()
}

/// The rows in the file, oldest first; lines that do not parse are skipped.
pub fn records(path: &Path) -> Vec<Record> {
    lines(path).iter().filter_map(|line| Record::parse(line)).collect()
}

/// Appends `record` to the file at `path`, keeping the last `capacity` lines (at least 1). Sets its
/// `first_launch_of_build` from the launch before and its `launch_kind`. With `rewriting_last`, a last
/// line of the same launch (start, build and commit) is replaced instead, keeping the prior chat's
/// columns and the workspaces it has and `record` lacks. Writes the file whole, atomically (a
/// temporary file renamed over it). Returns the line written.
pub fn append(
    path: &Path,
    record: Record,
    rewriting_last: bool,
    capacity: usize,
) -> std::io::Result<String> {
    let mut record = record;
    let mut earlier = lines(path);
    if rewriting_last
        && let Some(last) = earlier.last().and_then(|line| Record::parse(line))
        && last.started_at == record.started_at
        && last.build == record.build
        && last.commit == record.commit
    {
        earlier.pop();
        record.prior_chat_painted_ms = record.prior_chat_painted_ms.or(last.prior_chat_painted_ms);
        record.prior_chat_live_ms = record.prior_chat_live_ms.or(last.prior_chat_live_ms);
        record.workspaces = record.workspaces.or(last.workspaces);
    }
    if let Some(last) = earlier.last().and_then(|line| Record::parse(line)) {
        record.first_launch_of_build = last.version != record.version
            || last.build != record.build
            || last.commit != record.commit;
    }
    record.launch_kind = Some(
        if record.first_launch_of_build && !record.prewarmed { "cold" } else { "warm" }.to_owned(),
    );
    let line = record.line();
    let keep = capacity.max(1) - 1;
    let skip = earlier.len().saturating_sub(keep);
    let mut text = String::new();
    for kept in earlier.iter().skip(skip).chain(std::iter::once(&line)) {
        text.push_str(kept);
        text.push('\n');
    }
    write_atomically(path, text.as_bytes())?;
    Ok(line)
}

/// Writes `bytes` to `path` through a temporary file beside it, renamed over it; makes the folder.
fn write_atomically(path: &Path, bytes: &[u8]) -> std::io::Result<()> {
    let folder =
        path.parent().filter(|p| !p.as_os_str().is_empty()).unwrap_or_else(|| Path::new("."));
    std::fs::create_dir_all(folder)?;
    let name = path.file_name().and_then(|n| n.to_str()).unwrap_or(FILE_NAME);
    let temporary = folder.join(format!(".{name}.{}.tmp", std::process::id()));
    let written = (|| {
        let mut file = std::fs::File::create(&temporary)?;
        file.write_all(bytes)?;
        file.sync_all()?;
        std::fs::rename(&temporary, path)
    })();
    if written.is_err() {
        let _ = std::fs::remove_file(&temporary);
    }
    written
}
