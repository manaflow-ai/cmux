//! `app_control` strings of the CLI catalog (English and Japanese).

mod japanese;
pub(super) use japanese::JAPANESE;

/// `cmux app|action|settings|window|events` and action verbs: the scopes the
/// cmux app owns (cli/app.rs).
#[derive(Debug, PartialEq, Eq)]
pub(crate) struct AppControlMessages {
    pub action_describe_usage: &'static str,
    pub action_run_usage: &'static str,
    pub action_batch_stdin: &'static str,
    pub action_batch_line: &'static str,
    pub action_batch_empty: &'static str,
    pub action_batch_not_object: &'static str,
    pub agent_open_usage: &'static str,
    pub agent_open_tab_usage: &'static str,
    pub settings_usage: &'static str,
    pub settings_confirm_hint: &'static str,
    pub settings_declined: &'static str,
    pub settings_waiting: &'static str,
    pub settings_unknown_section: &'static str,
    pub events_after_invalid: &'static str,
    pub scope_usage: &'static str,
    pub not_a_verb: &'static str,
    pub handles_unstable: &'static str,
    pub unexpected_argument: &'static str,
    pub missing_value: &'static str,
    pub arg_shape: &'static str,
    pub unknown_action_argument: &'static str,
    pub extra_values: &'static str,
    pub flag_bool: &'static str,
    pub no_app: &'static str,
    pub unreachable: &'static str,
    pub needs_app: &'static str,
    pub explicit_unreachable: &'static str,
    pub wrong_kind: &'static str,
    pub explicit_no_app: &'static str,
    pub nightly_fallback: &'static str,
    pub timeout: &'static str,
    pub timeout_next: &'static str,
    pub waiting_progress: &'static str,
    pub agents_waiting_progress: &'static str,
    /// A request past its read window while the app still answers: it is busy, not gone (#32724).
    pub app_busy_waiting: &'static str,
    /// `cmux remote-host share on|access` past its wait: the dialog in cmux stays open and still counts.
    pub remote_confirm_still_open: &'static str,
    /// `cmux remote-host status` in a cmux build without cmux Remote: not "sharing off", only no cmux Remote.
    pub remote_not_bundled: &'static str,
    pub closed: &'static str,
    pub invalid_response: &'static str,
    pub root_scopes: &'static str,
    pub acp_open_usage: &'static str,
    pub chats_open_usage: &'static str,
    pub browser_page_usage: &'static str,
    pub screenshot_write_failed: &'static str,
    pub screenshot_masked: &'static str,
    pub keybinding_usage: &'static str,
    pub search_text_usage: &'static str,
    pub history_clear_range_usage: &'static str,
    pub history_text_bytes: &'static str,
    pub app_call_usage: &'static str,
    pub apps_place_usage: &'static str,
    pub app_call_bad_json: &'static str,
    pub app_call_debug_only: &'static str,
    pub skew_classic: &'static str,
    pub skew_other: &'static str,
    pub skew_use_cli: &'static str,
    /// `cmux machine list` without the app's Cloud machines (cli/cloud_machines.rs).
    pub cloud_machines_unlisted: &'static str,
    /// The app answered `cloud.machines` without a `machines` list.
    pub cloud_machines_malformed: &'static str,
    /// Help for storing Cloud secrets on this Mac (cli/cloud_secret.rs).
    pub cloud_secret_help: &'static str,
    /// Preview CLI help and actionable validation errors (cli/cloud_preview.rs).
    pub cloud_preview_help: &'static str,
    pub cloud_preview_audience: &'static str,
    pub cloud_preview_port: &'static str,
    pub cloud_preview_target: &'static str,
    pub cloud_preview_machine_option: &'static str,
    pub cloud_preview_agent_unavailable: &'static str,
    pub cloud_preview_unfinished: &'static str,
    pub cloud_preview_missing_result: &'static str,
    pub cloud_preview_failed: &'static str,
    pub cloud_preview_wrong_machine: &'static str,
    pub cloud_preview_bad_inventory: &'static str,
    pub cloud_preview_start_server: &'static str,
    pub cloud_preview_invalid_url: &'static str,
    /// Help for a team's shared agent keys (cli/cloud_team_keys.rs).
    pub cloud_team_keys_help: &'static str,
    /// `cmux version` (cli/app/version.rs): the text report's labels.
    pub version: VersionLabels,
    /// `cmux nightly list|install` (cli/app/nightly.rs).
    pub nightly: NightlyMessages,
    /// `cmux app try <PR|branch|sha>|undo|status` (cli/app/try_cmd.rs).
    pub app_try: TryMessages,
    /// `cmux app share` and `cmux app try <share link>` (cli/app/try_cmd/share.rs).
    pub app_share: ShareMessages,
    /// `cmux live start|stop|status` (cli/app/live.rs).
    pub live: LiveMessages,
    /// `cmux app chat perf` (cli/app/chat_perf.rs).
    pub chat_perf: ChatPerfMessages,
    /// `cmux app chat drive` (cli/app/chat_drive.rs).
    pub chat_drive: ChatDriveMessages,
    /// `cmux app chat memory` (cli/app/chat_memory.rs).
    pub chat_memory: ChatMemoryMessages,
    /// `cmux app launch-times` (cli/app/launch_times.rs).
    pub launch_times: LaunchTimesMessages,
    /// `cmux window record` and `cmux pane record` (cli/app/record.rs).
    pub record: RecordMessages,
    /// `cmux app health` (cli/app/health.rs).
    pub health: HealthMessages,
    /// `cmux app perf doctor` (cli/app/perf_doctor.rs).
    pub perf_doctor: PerfDoctorMessages,
    /// `cmux app perf compare|ab|sim` and the doctor's `--probe`/`--gpu` lines (cli/app/perf.rs).
    pub perf: PerfMessages,
}

/// `cmux app perf compare|ab|sim`: compare doctor reports, A/B a hot-applied patch, and load. Metric keys, units, source
/// names and JSON keys stay English; `{name}` placeholders are filled by cli/app/perf.rs.
#[derive(Debug, PartialEq, Eq)]
pub(crate) struct PerfMessages {
    /// Usage text.
    pub usage: &'static str,
    /// A bad `--seconds`: `{max}`.
    pub seconds: &'static str,
    /// A bad `--events`.
    pub events: &'static str,
    /// `--scale` out of range.
    pub scale: &'static str,
    /// No such sim profile: `{name}`.
    pub unknown_profile: &'static str,
    /// A file could not be read: `{path}`, `{error}`.
    pub unreadable: &'static str,
    /// Not a `cmux app perf doctor` report: `{path}`.
    pub not_a_report: &'static str,
    /// A sim shape file that does not parse: `{path}`.
    pub bad_shape: &'static str,
    /// A report could not be written: `{path}`, `{error}`.
    pub write_failed: &'static str,
    /// Where the report went: `{path}`.
    pub wrote: &'static str,
    /// The profile table's first line: `{label}`, `{seconds}`, `{bundle}`, `{version}`, `{pid}`.
    pub profile_header: &'static str,
    pub status_ok: &'static str,
    pub status_over: &'static str,
    pub unmeasured_header: &'static str,
    pub debug_only: &'static str,
    pub src_probe: &'static str,
    pub src_no_chat: &'static str,
    pub src_chat_snapshot_failed: &'static str,
    pub src_chat_failed: &'static str,
    pub src_missing: &'static str,
    pub src_action: &'static str,
    pub src_needs_probe: &'static str,
    pub src_composer: &'static str,
    pub src_host: &'static str,
    pub src_hang_files: &'static str,
    pub note_release: &'static str,
    /// `--probe-samples` out of range.
    pub probe_samples: &'static str,
    /// The probe rounds ran past the window: `{rounds}`, `{elapsed}`, `{seconds}`.
    pub note_probe_extended: &'static str,
    /// `--probe` found no sim terminal to type into.
    pub note_no_sim_terminal: &'static str,
    /// Compare verdict.
    pub verdict_fixed: &'static str,
    /// Compare verdict.
    pub verdict_broke: &'static str,
    /// Compare verdict.
    pub verdict_within: &'static str,
    /// Compare verdict.
    pub verdict_over: &'static str,
    /// Compare verdict.
    pub verdict_better: &'static str,
    /// Compare verdict.
    pub verdict_worse: &'static str,
    /// Compare verdict.
    pub verdict_same: &'static str,
    /// Compare verdict.
    pub verdict_unmeasured: &'static str,
    /// Compare verdict: a side's p95 came from too few samples.
    pub verdict_low_n: &'static str,
    /// The low-n verdict with its counts: `{before}`, `{after}`.
    pub verdict_low_n_detail: &'static str,
    /// `{before}`, `{after}`.
    pub compare_header: &'static str,
    /// `{fixed}`, `{broke}`, `{better}`, `{worse}`, `{over}`.
    pub compare_summary: &'static str,
    /// `cmux app perf doctor --probe`: the interactions line's head: `{rounds}`, `{budget}`.
    pub doctor_interactions: &'static str,
    /// `cmux app perf doctor --gpu`: `{avg}`, `{peak}`, `{samples}`.
    pub doctor_gpu: &'static str,
    /// `cmux app perf sim` without a named socket.
    pub sim_needs_socket: &'static str,
    /// `{profile}`, `{from}`, `{seconds}`, `{events}`.
    pub sim_start: &'static str,
    /// The PTY cap: `{max}`, `{used}`, `{headroom}`, `{cap}`, `{wanted}`, `{terminals}`.
    pub sim_pty_cap: &'static str,
    /// The build ended: `{build_s}`, `{terminals}`, `{seconds}`.
    pub sim_built: &'static str,
    /// The build hit its deadline: `{build_s}`, `{terminals}`, `{seconds}`.
    pub sim_built_cut: &'static str,
    /// No checkout with hot-apply.py.
    pub ab_no_repo: &'static str,
    /// Over ssh on macOS.
    pub ab_ssh: &'static str,
    /// `{label}`, `{seconds}`.
    pub ab_profiling: &'static str,
    /// `{error}`.
    pub ab_plan_failed: &'static str,
    /// A part that needs a build: `{kind}`, `{why}`.
    pub ab_left: &'static str,
    /// Nothing of the patch goes in live.
    pub ab_nothing_live: &'static str,
    /// `{sha}`, `{parts}`.
    pub ab_applying: &'static str,
    /// hot-apply failed.
    pub ab_apply_failed: &'static str,
    /// The plan leaves part of the patch out: `{sha}`, `{parts}`, `{files}`.
    pub ab_partial: &'static str,
    /// `--unsigned-daemon` breaks Cloud until rollback.
    pub ab_unsigned: &'static str,
    /// `--unsigned-daemon` without `--rollback`.
    pub ab_unsigned_rollback: &'static str,
}

/// `cmux app perf doctor`: where the app's frames, CPU and memory go over one window. The JSON keys
/// and counter names stay English (they are the probes' keys); `{name}` placeholders are filled by
/// cli/app/perf_doctor.rs.
#[derive(Debug, PartialEq, Eq)]
pub(crate) struct PerfDoctorMessages {
    pub usage: &'static str,
    pub title: &'static str,
    pub frames: &'static str,
    pub input: &'static str,
    pub stalls: &'static str,
    pub layout: &'static str,
    pub top_callers: &'static str,
    pub processes: &'static str,
    pub unavailable: &'static str,
    pub gone: &'static str,
    /// The probes were on before the run, so it left them on.
    pub left_on: &'static str,
    /// `{path}`.
    pub logged: &'static str,
    /// `{path}`, `{error}`.
    pub log_failed: &'static str,
    /// `--record`: the signposted passes' shares of the window.
    pub passes: &'static str,
    /// `--record`: main-thread stalls of 100 ms or more, with stacks.
    pub recorded_stalls: &'static str,
}

/// `cmux window record` / `cmux pane record`: a clip of the app's own window or pane, from its own
/// screenshots. The JSON keys stay English; `{name}` placeholders are filled by cli/app/record.rs.
#[derive(Debug, PartialEq, Eq)]
pub(crate) struct RecordMessages {
    /// `{noun}`: window or pane.
    pub usage: &'static str,
    pub seconds: &'static str,
    pub fps: &'static str,
    /// `{max}`: the most frames one recording takes.
    pub too_many_frames: &'static str,
    /// `{path}`, `{error}`.
    pub cannot_write: &'static str,
    /// Every frame failed; `{error}` is the app's first refusal.
    pub no_frames: &'static str,
    /// `{frames}`, `{fps}`, `{asked}`, `{seconds}`, `{path}`.
    pub recorded: &'static str,
    /// `{areas}`: what the grey areas are.
    pub masked: &'static str,
    /// `{dropped}`: ticks skipped because every capture was still running; `{failed}`: captures the app refused.
    pub skipped: &'static str,
    /// `{dir}`: no ffmpeg, so the frames and their times are the result.
    pub no_ffmpeg: &'static str,
    /// `{error}`, `{dir}`: ffmpeg ran and failed; the frames are kept.
    pub encode_failed: &'static str,
}

/// `cmux app health`: the post-update checks. The JSON keys, check names and reason codes stay
/// English (they are what the app and the bisect helper read).
#[derive(Debug, PartialEq, Eq)]
pub(crate) struct HealthMessages {
    pub usage: &'static str,
    /// The first line's label, before the app's version and commit.
    pub app: &'static str,
    pub pass: &'static str,
    pub fail: &'static str,
    pub healthy: &'static str,
    pub unhealthy: &'static str,
}

/// `cmux app launch-times`: the app's recorded launches. The JSON keys and the table's column
/// names stay English (they are the record's keys); `{name}` placeholders are filled by
/// cli/app/launch_times.rs.
#[derive(Debug, PartialEq, Eq)]
pub(crate) struct LaunchTimesMessages {
    pub usage: &'static str,
    /// No cmux app around this CLI and no `CMUX_BUNDLE_ID`.
    pub no_app: &'static str,
    /// The file is not there yet: `{path}`.
    pub empty: &'static str,
    /// The file could not be read: `{path}`, `{error}`.
    pub unreadable: &'static str,
}

/// `cmux app chat memory`: each chat page's memory. The JSON keys stay English; `{name}`
/// placeholders are filled by cli/app/chat_memory.rs.
#[derive(Debug, PartialEq, Eq)]
pub(crate) struct ChatMemoryMessages {
    pub usage: &'static str,
    pub metric: &'static str,
    pub app: &'static str,
    pub daemon: &'static str,
    pub empty: &'static str,
    pub empty_none: &'static str,
    pub no_chats: &'static str,
    pub chat: &'static str,
    pub chat_shared: &'static str,
    pub chat_no_page: &'static str,
    pub summary: &'static str,
}

/// `cmux app chat perf`: a chat page's frames and record-to-paint times over a window. The JSON
/// keys stay English; `{name}` placeholders are filled by cli/app/chat_perf.rs.
#[derive(Debug, PartialEq, Eq)]
pub(crate) struct ChatPerfMessages {
    pub usage: &'static str,
    pub seconds: &'static str,
    pub header: &'static str,
    pub page_hidden: &'static str,
    pub no_frames: &'static str,
    pub frames: &'static str,
    pub long_tasks: &'static str,
    pub long_tasks_unsupported: &'static str,
    pub script: &'static str,
    pub layout_shift: &'static str,
    /// Layout shifts the page sampled per frame (WebKit has no layout-shift entries): `{count}`, `{frames}`, `{max}` px.
    pub layout_shift_sampled: &'static str,
    /// One sampled shift row: `{what}` moved `{count}` times, at most `{max}` px.
    pub layout_shift_row: &'static str,
    /// React commits and renders in the window: `{commits}`, `{renders}`, `{mounts}`.
    pub renders: &'static str,
    /// One component's re-renders: `{component}`, `{rerenders}`, `{mounts}`.
    pub render_row: &'static str,
    /// The page did not count renders (a build from before they were added).
    pub renders_unsupported: &'static str,
    pub records: &'static str,
    pub record: &'static str,
    pub no_records: &'static str,
    pub unpainted: &'static str,
    pub owners: &'static str,
    pub owner: &'static str,
    pub owner_animation: &'static str,
    pub owners_none: &'static str,
    pub owners_unsupported: &'static str,
    /// `--page-source`: how the chat pages made since launch got their page (`{spare}`, `{kept}`, `{cold}`).
    pub page_source: &'static str,
    /// `--page-source`: opens whose spare was not used (`{empty}`, `{unready}`, `{refused}`).
    pub page_source_spare: &'static str,
    /// `--page-source`: cold builds by reason (`{reasons}`, `reason count, ...`).
    pub page_source_cold_why: &'static str,
    /// `--page-source`: the spare's refusals by reason (`{reasons}`).
    pub page_source_refused_why: &'static str,
    /// `--page-source`: the pages the app holds now and has let go (`{chat}`, `{frozen}`, `{new_tab}`, `{released}`).
    pub page_source_pages: &'static str,
    /// `--page-source` against an app that answered without the counts.
    pub page_source_unsupported: &'static str,
}

/// `cmux app chat drive`: a held hover, wheel ticks and typing in one chat page, and what it drew
/// on each frame. The JSON keys stay English; `{name}` placeholders are filled by
/// cli/app/chat_drive.rs.
#[derive(Debug, PartialEq, Eq)]
pub(crate) struct ChatDriveMessages {
    pub usage: &'static str,
    pub seconds: &'static str,
    pub nth: &'static str,
    pub one_target: &'static str,
    pub wheel: &'static str,
    pub delta: &'static str,
    pub tick_ms: &'static str,
    pub wheel_needs_hover: &'static str,
    pub hold_ms: &'static str,
    pub text: &'static str,
    pub text_keys: &'static str,
    pub nothing: &'static str,
    pub header: &'static str,
    pub hover_held: &'static str,
    pub hover_missed: &'static str,
    pub wheel_sent: &'static str,
    pub wheel_scrolled: &'static str,
    pub wheel_waits: &'static str,
    pub unmeasured: &'static str,
    pub frames: &'static str,
    pub composer: &'static str,
    pub flips: &'static str,
    pub hover_frames: &'static str,
    pub typed: &'static str,
    pub typed_cut: &'static str,
    pub engine_counters: &'static str,
    pub engine_counters_unavailable: &'static str,
}

/// `cmux live start|stop|status`: run a checkout's web UI dev server and point the running app at it.
#[derive(Debug, PartialEq, Eq)]
pub(crate) struct LiveMessages {
    pub usage: &'static str,
    pub no_checkout: &'static str,
    pub started: &'static str,
    pub cannot_run: &'static str,
    pub rust_not_watching: &'static str,
    pub rust_no_checkout: &'static str,
    pub no_swift_checkout: &'static str,
    pub cannot_run_swift: &'static str,
    pub chromium_not_watching: &'static str,
    pub chromium_no_checkout: &'static str,
    /// `start` refused: the checkout's web ABI is not a target app's. `{tree_abi}`, `{app}`, `{app_abi}`.
    pub abi_mismatch: &'static str,
    /// `auto`: no session daemon answered. `{error}`.
    pub auto_no_daemon: &'static str,
    /// `auto`: the daemon refused `live-auto`. `{error}`.
    pub auto_refused: &'static str,
    /// `auto`: one watched checkout. `{worktree}`, `{layers}`, `{saves}`, `{p50}`, `{p95}`.
    pub auto_watching: &'static str,
    /// `auto status|stop`: nothing watched.
    pub auto_not_watching: &'static str,
    /// `auto stop`: one checkout no longer watched. `{worktree}`.
    pub auto_stopped: &'static str,
}

/// `cmux app try`: run another commit's cmux in this app, live or as a whole build. `{name}`
/// placeholders are filled by cli/app/try_cmd.rs.
#[derive(Debug, PartialEq, Eq)]
pub(crate) struct TryMessages {
    pub usage: &'static str,
    pub no_state: &'static str,
    pub no_app: &'static str,
    pub not_found: &'static str,
    pub rate_limited: &'static str,
    pub resolve_failed: &'static str,
    pub plan_live: &'static str,
    pub plan_live_daemon: &'static str,
    pub left_out_unproven: &'static str,
    pub left_out_past_floor: &'static str,
    pub left_out_no_daemon_from: &'static str,
    pub plan_full: &'static str,
    pub plan_full_nearest: &'static str,
    /// The live plan took a later commit's live build that contains the one asked for.
    pub plan_live_nearest: &'static str,
    pub have: &'static str,
    pub plan_none: &'static str,
    pub never_builds: &'static str,
    /// The app-build path (cli/app/try_cmd/app_build.rs): a PR's or branch's Release app, in place.
    pub plan_app: &'static str,
    pub why_no_app_build: &'static str,
    pub why_app_build_refused: &'static str,
    pub app_swapping: &'static str,
    pub undo_app: &'static str,
    pub undo_app_updated: &'static str,
    pub dry_run: &'static str,
    pub why_no_live: &'static str,
    pub why_live_refused: &'static str,
    pub why_no_app_commit: &'static str,
    pub why_not_live_from: &'static str,
    pub why_native_unproven: &'static str,
    pub why_no_feed: &'static str,
    pub why_not_in_feed: &'static str,
    pub why_none_contains: &'static str,
    pub why_contains_unknown: &'static str,
    pub why_no_compare: &'static str,
    pub applied: &'static str,
    pub applied_daemon: &'static str,
    pub already: &'static str,
    pub failed: &'static str,
    pub undone: &'static str,
    pub undo_plan: &'static str,
    pub undo_full: &'static str,
    pub nothing_to_undo: &'static str,
    pub no_receipt: &'static str,
    pub status_line: &'static str,
    /// The Screen Sharing helper a live try carries (cli/app/try_cmd/helper.rs).
    pub helper_plan: &'static str,
    pub helper_plan_none: &'static str,
    pub helper_swapped: &'static str,
    pub helper_untouched: &'static str,
    pub status_daemon_only: &'static str,
    // `cmux app try .` (cli/app/try_cmd/copy.rs): the working tree in a clone of the NIGHTLY.
    pub copy_no_checkout: &'static str,
    pub copy_no_app: &'static str,
    pub copy_cannot_run: &'static str,
    pub copy_running: &'static str,
    pub copy_layer_web_live: &'static str,
    pub copy_layer_web: &'static str,
    pub copy_layer_rust: &'static str,
    pub copy_no_layers: &'static str,
    pub copy_failed: &'static str,
    pub copy_needs_build: &'static str,
    pub copy_swift: &'static str,
    pub copy_dev_build: &'static str,
    pub copy_extracted: &'static str,
    pub copy_nothing_to_extract: &'static str,
    pub copy_stopped: &'static str,
    pub copy_stop_failed: &'static str,
    pub copy_elsewhere: &'static str,
    pub copy_push_uncommitted: &'static str,
    pub copy_push_no_upstream: &'static str,
    pub copy_push_ahead: &'static str,
    // `cmux app try N` for a PR with no build: the PR's head in a clone of the NIGHTLY.
    pub pull_copy: &'static str,
    pub copy_pull_no_checkout: &'static str,
    pub copy_elsewhere_pull: &'static str,
    pub copy_golden: &'static str,
    pub copy_golden_none: &'static str,
}

/// `cmux app share`: the build you run as one `cmux app try` line, and the share-link form of `cmux app
/// try`. `{name}` placeholders are filled by cli/app/try_cmd/share.rs.
#[derive(Debug, PartialEq, Eq)]
pub(crate) struct ShareMessages {
    pub usage: &'static str,
    pub not_mac: &'static str,
    pub no_app: &'static str,
    pub many_dev: &'static str,
    pub no_store: &'static str,
    pub store_not_https: &'static str,
    pub secret_in_bundle: &'static str,
    pub why_asked: &'static str,
    pub why_no_commit: &'static str,
    pub why_dirty: &'static str,
    pub why_unmerged: &'static str,
    pub why_unknown: &'static str,
    pub sha_note: &'static str,
    pub sha_backend: &'static str,
    pub plan_bundle: &'static str,
    pub uploading: &'static str,
    pub bundle_note: &'static str,
    pub send_this: &'static str,
    pub habit: &'static str,
    pub link_gone: &'static str,
    pub link_failed: &'static str,
    pub plan_open: &'static str,
    pub bad_signature: &'static str,
    pub backend_set: &'static str,
    pub backend_failed: &'static str,
    pub backend_ignored: &'static str,
    pub open_failed: &'static str,
    pub signed_team: &'static str,
    pub signed_adhoc: &'static str,
    pub opened: &'static str,
}

/// `cmux nightly list|install|whats-in|which`: go back (or forward) to another recent nightly build.
#[derive(Debug, PartialEq, Eq)]
pub(crate) struct NightlyMessages {
    pub usage: &'static str,
    pub no_builds: &'static str,
    pub cannot_switch: &'static str,
    pub unknown_build: &'static str,
    pub no_previous: &'static str,
    pub no_next: &'static str,
    pub installed_already: &'static str,
    pub pulled: &'static str,
    pub installing: &'static str,
    pub here: &'static str,
    pub kept: &'static str,
    pub pulled_tag: &'static str,
    pub whats_in_since: &'static str,
    pub whats_in_first: &'static str,
    pub whats_in_empty: &'static str,
    pub other_area: &'static str,
    pub which_shipped: &'static str,
    pub which_not_shipped: &'static str,
    pub feed_unreadable: &'static str,
    pub no_notes: &'static str,
    pub direct_needs_kept: &'static str,
    pub direct_no_app: &'static str,
    pub direct_nothing_kept: &'static str,
    pub direct_not_kept: &'static str,
    pub direct_signature: &'static str,
    pub direct_predates: &'static str,
    pub direct_store_too_new: &'static str,
    pub direct_unknown_store: &'static str,
    pub direct_stores_unknown: &'static str,
    pub direct_sparkle_waits: &'static str,
    pub direct_swap_failed: &'static str,
    pub direct_unreachable: &'static str,
    pub direct_no_answer: &'static str,
    pub direct_swapping: &'static str,
    pub direct_still_running: &'static str,
    pub direct_replaced: &'static str,
    pub direct_open_failed: &'static str,
    pub direct_done: &'static str,
}

/// The labels of `cmux version`'s text report; the JSON keys stay English.
#[derive(Debug, PartialEq, Eq)]
pub(crate) struct VersionLabels {
    pub cli: &'static str,
    pub app: &'static str,
    pub no_app: &'static str,
    pub bundle: &'static str,
    pub socket: &'static str,
    pub cli_matches_app: &'static str,
    pub yes: &'static str,
    pub no: &'static str,
    pub updates: &'static str,
    pub last_check: &'static str,
}

pub(super) const ENGLISH: AppControlMessages = AppControlMessages {
    action_describe_usage: "usage: cmux action describe <action id or CLI name>",
    action_run_usage: "usage: cmux action run <action id or CLI name> [--target ID] [--<argument> VALUE]... [--wait]\n       cmux action run - [--no-wait] [--no-atomic] < ops\n         (stdin: a JSON array, or one JSON object per line, of action.run params:\n         {\"action\": ID, \"target\": ID, \"args\": {...}}; they run in order as ONE transaction:\n         every op is checked before any runs, and the app applies them in one frame.\n         At most 64 ops per transaction; --no-atomic applies more as consecutive transactions)",
    action_batch_stdin: "action run -: cannot read stdin: {error}",
    action_batch_line: "action run -: op {line} of stdin is not a JSON object of action.run params ({error}); nothing ran",
    action_batch_empty: "action run -: stdin has no op; nothing ran",
    action_batch_not_object: "not an object",
    agent_open_usage: "usage: cmux agent open <session id> [--name NAME] [--key UUID] [--cwd DIR] [--host HOST] [--group GROUP] [--placement top] [--focus]",
    agent_open_tab_usage: "usage: cmux agent open-tab <session id> [--target PANE_OR_TAB] [--host HOST] [--focus]",
    settings_usage: "usage: cmux settings get [PATH] | explain KEY [--project DIR] | set PATH VALUE [--yes] | reset PATH [--yes] | unset PATH [--yes] | edit EDITS_JSON | history | undo | restore REVISION | reset --group GROUP | list [--section SECTION] [--keys] | schema | validate [FILE]\n(`cmux config` is the same command)\nlist reads the session daemon (--socket or --session), without the app. --keys, schema and validate work offline. Keyed get, explain, set/reset/unset, history, undo, restore and reset --group use the session daemon: explain KEY shows each layer's value (MDM, team, project, your file, defaults), which one won and the last change to it, or the nearest keys for a misspelled one; history lists the last changes by anyone (Settings, CLI, agents, hand edits), undo takes back the newest one, restore REVISION returns to the setup just before that change, reset --group resets a section (appearance) or group (appearance.sidebar). get without PATH and writes with --yes use the app socket.",
    settings_confirm_hint: "add --yes to ask for approval in cmux",
    settings_declined: "declined in cmux",
    settings_waiting: "Waiting for approval in cmux (Ctrl-C cancels this command; answer the sheet in cmux)",
    settings_unknown_section: "no settings section {section}; the sections are {sections}",
    events_after_invalid: "--after needs an event sequence number, not \"{value}\"",
    scope_usage: "usage: cmux {scope} <action>; `cmux action list --noun {scope}` lists the actions",
    not_a_verb: "`cmux {name}` is not a CLI verb; run it with: cmux action run {id}",
    handles_unstable: "account handles change after restart: Keychain unavailable",
    unexpected_argument: "unexpected argument \"{value}\"; run the command with --help for its options",
    missing_value: "{flag} needs a value",
    arg_shape: "--arg needs NAME=VALUE, not \"{value}\"",
    unknown_action_argument: "{flag} is not an argument of `{action}`; {usage}",
    extra_values: "`{action}` takes {count} value(s) without a flag; \"{value}\" is one too many; {usage}",
    flag_bool: "{flag} takes true or false, not \"{value}\"",
    no_app: "no cmux app found: run this inside a cmux terminal, use the cmux bundled in the app, or pass --app-socket PATH",
    unreachable: "the cmux app is not running at {path} ({error})",
    needs_app: "this command needs the cmux app, and no cmux app is running at {path}. Open cmux or pass --app-socket PATH; workspace, pane, surface and terminal commands work without the app.",
    explicit_unreachable: "nothing is listening at {path} ({error}), the socket that {flag} names; cmux tried no other socket",
    wrong_kind: "{path} is not a cmux app control socket (it did not answer as the cmux app); app commands need the app's socket: pass --app-socket PATH. cmux tried no other socket",
    explicit_no_app: "this command needs the cmux app, and no cmux app owns the session that {flag} names; pass --app-socket PATH. cmux tried no other socket",
    nightly_fallback: "cmux: no cmux app around this CLI or in its environment; using the one cmux NIGHTLY that answers, at {path} (--app-socket PATH picks another)",
    timeout: "the cmux app did not answer within {seconds} s",
    timeout_next: "the cmux app at {path} did not answer {what} within {seconds} s. Run `{next}` to check that cmux is running and responsive, or reopen cmux.",
    waiting_progress: "waiting for the cmux app to run {what} ({elapsed} s of {total} s)",
    agents_waiting_progress: "waiting for {what} ({elapsed} s of {total} s)",
    app_busy_waiting: "the cmux app is busy; still waiting for {what} ({elapsed} s)",
    remote_confirm_still_open: "no answer yet in cmux: the dialog stays open there, and Allow still makes the change. `cmux remote-host status` shows whether it did.",
    remote_not_bundled: "cmux Remote is not part of this cmux build (DEV builds embed it; Release and NIGHTLY do not), so the state and config above do not mean Screen Sharing is off. Screen Sharing uses the cmux app here: Share This Mac and Stop Sharing in cmux, or `cmux remote-host share on|off` and `cmux remote-host stop`, which go to the app.",
    closed: "the cmux app closed the connection without an answer",
    invalid_response: "the cmux app sent an answer this cmux cannot read",
    acp_open_usage: "usage: cmux acp open SESSION [--pane PANE]",
    chats_open_usage: "usage: cmux chats open HARNESS:SESSION_ID [--cwd DIR]; `cmux chats list` shows the keys",
    browser_page_usage: "usage: cmux browser <tab_…|page|right> navigate URL | back | forward | reload | state | eval SCRIPT | snapshot [--selector S] [--max-depth N] [--interactive] | click|focus|text|value SELECTOR | fill|type SELECTOR TEXT | tabs [--all] | new-tab [URL] | select | close [--no-wait] | wait [SELECTOR] [--text T|--url-contains U|--load-state interactive|complete|--function JS] [--timeout-ms N] | screenshot [--out PATH|-] [--selector S|--full-page] | press KEY [--selector S] | hover|check|uncheck|scroll-into-view SELECTOR | select SELECTOR VALUE | scroll [SELECTOR] [--dx N] [--dy N] | cookies [get|set NAME VALUE|clear] [--name N] [--value V] [--url U] [--domain D] [--path P] [--expires UNIX] [--secure] [--http-only] | storage [local|session] [get [KEY]|set KEY VALUE|clear] | drag SELECTOR TARGET | upload SELECTOR FILE… [--timeout-ms N] (clicks SELECTOR and answers the file chooser it opens) | download list [--limit N] | download [wait] [--id ID] [--path P] [--timeout-ms N] (the next download from this tab ends; page: any tab; --path copies the file there) | passkey [SELECTOR] [--reason TEXT] [--wait [--timeout-ms N]] (ask the person for a passkey: their click on the banner brings the tab forward, then SELECTOR, or with none the page's own passkey button, is clicked; --wait waits for that click, default 5 min, exit 0 once the ceremony started) | passkey-status REQUEST | mirror [--pane P] [--off] (show the tab in a second pane too, default right of the Home chat: the same live page; --off takes it out) ; page is the browser in the caller's own workspace (never another workspace's; the focused tab only outside cmux); any input verb takes --agent NAME (default $CMUX_AGENT_NAME, Claude or Codex): the name on its cursor; right is the browser right of the caller's own chat, in its own workspace (the agent's own tab there, opened in a split there when needed; a Chief's is right of the Home chat; only reads run on the person's shown tab unless --take, given only when the person handed it over; `right release` gives it back); tab_…@phone (or tab_…@DEVICE) runs navigate, back, forward, reload, state, eval, text or screenshot on that tab as the linked iPhone shows it in its own web view",
    screenshot_masked: "masked for privacy (grey areas are covers, not blank panes): {areas}",
    screenshot_write_failed: "could not write the screenshot to {path} ({error})",
    app_call_usage: "usage: cmux [--app-socket PATH] app call METHOD [JSON_OBJECT] (debug builds only)",
    apps_place_usage: "usage: cmux apps place <app>#<section> [--region top|middle|bottom] [--json]\n\nPlace an installed app’s sidebar section. Without --region, use its manifest’s default region.",
    app_call_bad_json: "app call: the params must be one JSON object, for example '{\"window\":\"win_1\"}'",
    app_call_debug_only: "app call works only with a DEV or tagged debug build's socket; this app is {bundle}",
    skew_classic: "this cmux-next CLI ({cli}) sent {method}, but the app at {socket} is the classic cmux app{version}, which does not speak cmux-next methods. Run this in a cmux-next terminal, or use the classic app's own CLI.",
    skew_other: "this CLI ({cli}) sent {method}, but {app}{version} at {socket} does not support it. Use the CLI that ships with {app}, or quit {app} and open the app this CLI ships with.",
    skew_use_cli: "Its CLI: {path}",
    cloud_machines_unlisted: "note: Cloud machines are not listed: {reason}",
    cloud_machines_malformed: "the cmux app's cloud.machines reply has no machines list",
    cloud_secret_help: "Store secrets in this Mac's Keychain. set reads a value from a hidden prompt\nor stdin, never a command argument. ls lists names and scopes, never values.\nUse --repo OWNER/NAME with set or rm for a repository-scoped secret.",
    cloud_preview_help: "usage: cmux cloud preview ls [--target machine:ID]\n       cmux cloud preview url --port N [--bootstrap|--open] [--target machine:ID]\n       cmux cloud preview share --port N --link|--team|--user ID [--target machine:ID]\nInside a Cloud machine, omit --target to use its own identity. On the Mac, name a machine with --target. URL and list commands print plain addresses without private owner tokens, including --json. For a private browser sign-in URL use url --bootstrap; --open is an alias that prints it without opening a browser. Share with share --link when requested.",
    cloud_preview_audience: "share takes exactly one of --link, --team or --user ID",
    cloud_preview_port: "--port must be an integer from 1 to 65535",
    cloud_preview_target: "--target must name machine:ID",
    cloud_preview_machine_option: "Use --target machine:ID for previews on the Mac, or omit it inside the Cloud machine.",
    cloud_preview_agent_unavailable: "On the Mac, pass --target machine:ID. Inside Cloud, this machine has no Cloud agent to ask: update this machine.",
    cloud_preview_unfinished: "The preview action did not finish. Check the machine's connection.",
    cloud_preview_missing_result: "The app returned no preview result.",
    cloud_preview_failed: "The preview request failed.",
    cloud_preview_wrong_machine: "The preview service returned a different machine from the one selected.",
    cloud_preview_bad_inventory: "The preview service returned an invalid inventory.",
    cloud_preview_start_server: "Start the server on that port, then run the preview command again.",
    cloud_preview_invalid_url: "The preview result has no valid HTTPS URL.",
    cloud_team_keys_help: "A team's shared key for an agent (claude or codex). Owners and admins set,\nreplace or remove it; it overrides each member's own key on the team's Cloud\nmachines. set reads the key from a hidden prompt, stdin or --secret-file, never a\ncommand argument. status shows whether a key is set, never the key.",
    record: RecordMessages {
        usage: "usage: cmux {noun} record [--target <id>] [--seconds <1-60>] [--fps <1-60>] [--out <file.mp4|folder>]\n  Records the app's own {noun} as it shows, with no Screen Recording permission: the frames are the\n  app's own `cmux {noun} screenshot` (browser pages, chats and Home masked in grey, as for every\n  script). Default 5 seconds at 30 fps, at most 1800 frames. --out FILE.mp4 (or .mov, .m4v) encodes\n  with ffmpeg when it is installed; a folder, or no ffmpeg, keeps the PNG frames and frames.json\n  (each frame's time in ms). With no --out it writes to the temporary folder. --json prints the report.",
        seconds: "--seconds must be a whole number from 1 to 60",
        fps: "--fps must be a whole number from 1 to 60",
        too_many_frames: "--seconds times --fps must be at most {max} frames",
        cannot_write: "cannot write {path}: {error}",
        no_frames: "recorded no frame: {error}",
        recorded: "Recorded {frames} frames in {seconds} s ({fps} fps of {asked} asked): {path}",
        masked: "Masked in grey (pixels scripts never get): {areas}",
        skipped: "{dropped} frames skipped while captures were still running, {failed} refused by the app",
        no_ffmpeg: "ffmpeg is not installed, so no movie: the PNG frames, frames.json (their times) and frames.ffconcat are in {dir}. On a Mac with ffmpeg, this makes the movie:",
        encode_failed: "ffmpeg failed ({error}); the PNG frames and frames.json are kept in {dir}",
    },
    health: HealthMessages {
        usage: "usage: cmux app health [--since-ms <unix ms>] [--open-chat] [--json]\nChecks the app at the socket the way a person would notice it broken: the app answers, the model picker\nlists models, a chat can start (the default harness runs its session handshake, no model call), the app\nrelay refused no chat page frame since --since-ms (default: 10 minutes ago; --open-chat first opens a new\nchat, without changing focus, so its page handshakes through the relay, then closes it), and a\nthrowaway terminal echoes a nonce (then closes). Each check has a deadline and a reason code. Exit 0 when\nall pass, 1 when one fails, 3 when no app answers. Changes no saved state.",
        app: "App",
        pass: "ok",
        fail: "FAIL",
        healthy: "healthy",
        unhealthy: "unhealthy: a check failed",
    },
    perf_doctor: PerfDoctorMessages {
        usage: "usage: cmux app perf doctor [--seconds <1-120> | --record <1-120>s] [--top <1-50>] [--log | --log-file <path>] [--probe [--probe-samples <1-500>]] [--gpu] [--json]\nWhere the running app's frames, CPU and memory go over --seconds (default 10): frame times and main-thread\nwork per frame, key-to-frame latency of keys typed meanwhile, main-thread stalls, layout work (layout passes,\npane snapshots, terminal grid reports, each per frame) with the call sites that ran it most (--top, default\n10), pane counts that flickered back, and CPU and memory of the app, its daemons and each chat page's\nprocess. Turns the app's perf probes on for the window and off after (left on if they were on). --record 60s\nmeasures a 60 s window and adds where the main thread went: each signposted pass (sidebar rows,\nmain-thread tasks per owner) with its share of the window, and each stall of 100 ms or more with its stack,\nnamed in the app (no dSYM step). --log appends the report as one JSON line to\n~/Library/Logs/cmux-next/perf-doctor.jsonl; --log-file to another file. Nothing is uploaded.\n--probe also drives tab, workspace, sidebar, palette and typing through the window and times each (p50, p95,\nagainst 16.7 ms); --gpu adds the host's GPU busy, sampled each second (macOS). cmux app perf compare|ab|sim:\nsee cmux app perf --help.",
        title: "perf doctor",
        frames: "frames",
        input: "input",
        stalls: "stalls",
        layout: "layout work",
        top_callers: "top callers",
        processes: "processes",
        unavailable: "unavailable:",
        gone: "gone",
        left_on: "the perf probes were on before this run; left on",
        logged: "logged to {path}",
        log_failed: "could not log to {path}: {error}",
        passes: "passes",
        recorded_stalls: "stalls over 100 ms",
    },
    launch_times: LaunchTimesMessages {
        usage: "usage: cmux app launch-times [--limit <n>] [--file <path>] [--phases]\nThe app's last launches (at most 50), oldest first: build, commit, pre-main ms (process start to main),\nmain ms (main to the first window frame), first window frame ms, Home's first page ms, Home's reveal ms,\nwhether Home showed by its page or its deadline, ms to the window taking keys (Home's message field), ms to\nthe first shell output, whether the launch had no saved snapshot to show, whether the updater pre-warmed the\nbuild, and whether it was the build's first launch. --phases adds a line under each launch with its phases\n(ms since process start, in order, each with its step from the one before). Read from\n~/Library/Application Support/<bundle id>/launch-times.jsonl; the app need not run.",
        no_app: "no cmux app around this CLI: run the CLI bundled in the app, or set CMUX_BUNDLE_ID",
        empty: "no launches recorded yet in {path}",
        unreadable: "cannot read {path}: {error}",
    },
    perf: PerfMessages {
        usage: "usage: cmux app perf profile [--seconds N] [--out FILE.json] [--label L] [--probe [--probe-samples N]]\n       cmux app perf compare BEFORE.json AFTER.json\n       cmux app perf ab --patch SHA [--rollback] [--seconds N] [--probe] [--probe-samples N] [--out-dir DIR] [--repo DIR] [--parts web,rust,ffi] [--unsigned-daemon] [--allow-partial]\n       cmux app perf sim [--profile baseline|unreasonable] [--scale N] [--seconds N] [--build-seconds N] [--events N] [--shape FILE.json]\n  compare  two `cmux app perf doctor --json` reports (or --log files: their last report) side by side, with\n           the change and a verdict per row against a 120 Hz frame (8.33 ms)\n  ab       runs the doctor, hot-applies SHA (scripts/cmux-next/hot-apply.py), runs it again and compares;\n           --rollback undoes it\n  sim      drives load on the app behind --app-socket or --socket (required) and closes what it made on exit\nSee docs/cmux-next/perf-loop.md.",
        seconds: "--seconds takes a whole number from 1 to {max}",
        events: "--events takes a whole number from 1 to 1000000",
        scale: "--scale takes a whole number from 1 to 100",
        unknown_profile: "no sim profile named {name}: use baseline, unreasonable, a file in $CMUX_PERF_SIM_DIR (~/.local/share/cmux-perf-sim/), or --shape FILE",
        unreadable: "cannot read {path}: {error}",
        not_a_report: "{path} is not a cmux app perf doctor report",
        bad_shape: "{path} is not a sim shape (see docs/cmux-next/perf-loop.md)",
        write_failed: "cannot write {path}: {error}",
        wrote: "wrote {path}",
        profile_header: "cmux app perf profile: {label}, {seconds} s, {bundle} {version}, pid {pid}",
        status_ok: "ok",
        status_over: "OVER",
        unmeasured_header: "unmeasured sources",
        debug_only: "debug-only source",
        src_probe: "main-thread probe",
        src_no_chat: "no visible chat page",
        src_chat_snapshot_failed: "could not snapshot visible chat pages",
        src_chat_failed: "visible chat pages did not return a profile",
        src_missing: "agent.chat.perf is unavailable",
        src_action: "actions driven through the app",
        src_needs_probe: "use --probe to measure actions",
        src_composer: "composer typing is not measured",
        src_host: "host sampler",
        src_hang_files: "app hang files",
        note_release: "this is a Release build; debug-only probes are unavailable",
        probe_samples: "--probe-samples takes a whole number from 1 to 500",
        note_probe_extended: "--probe took {rounds} rounds and ran {elapsed} s, past the {seconds} s asked, to get its samples",
        note_no_sim_terminal: "--probe typed into no terminal: run `cmux app perf sim` on this socket to give it terminals of its own",
        verdict_fixed: "FIXED",
        verdict_broke: "BROKE",
        verdict_within: "within",
        verdict_over: "over",
        verdict_better: "better",
        verdict_worse: "worse",
        verdict_same: "same",
        verdict_unmeasured: "unmeasured",
        verdict_low_n: "low-n",
        verdict_low_n_detail: "low-n (n {before} -> {after}), no verdict",
        compare_header: "cmux app perf compare: {before} -> {after}",
        compare_summary: "{fixed} fixed, {broke} broke, {better} better, {worse} worse, {over} over budget after",
        doctor_interactions: "interactions ({rounds} rounds, budget {budget} ms)",
        doctor_gpu: "GPU (host-wide): {avg}% average, {peak}% peak over {samples} samples",
        sim_needs_socket: "cmux app perf sim needs the app named: pass --app-socket PATH (or --socket PATH); it never picks an app for you",
        sim_start: "cmux app perf sim: profile {profile} ({from}), {seconds} s, {events} lines a burst; Ctrl-C stops and cleans up",
        sim_pty_cap: "cmux app perf sim: {max} PTYs on this host, {used} in use, {headroom} kept free: at most {cap} terminals (the shape asks for {wanted}, building {terminals})",
        sim_built: "cmux app perf sim: built in {build_s} s ({terminals} terminals); running {seconds} s from now",
        sim_built_cut: "cmux app perf sim: build cut short at {build_s} s (--build-seconds) with {terminals} terminals; running {seconds} s from now",
        ab_no_repo: "no cmux checkout here with scripts/cmux-next/hot-apply.py: run from one or pass --repo DIR",
        ab_ssh: "Over ssh: hot-apply cannot restart sessions (--restart-sessions) from here; the daemon swap and web bundle still go in.",
        ab_profiling: "measuring {label} for {seconds} s",
        ab_plan_failed: "hot-apply.py plan failed: {error}",
        ab_left: "needs a build, not in this A/B: {kind}: {why}",
        ab_nothing_live: "Nothing of this patch can go into the running app; build it and measure that build instead. No after report was taken.",
        ab_applying: "applying {sha} ({parts})",
        ab_apply_failed: "hot-apply.py apply failed; no after report was taken (see steps in the JSON)",
        ab_partial: "hot-apply.py plan puts only {parts} of {sha} into the running app and leaves this out, so the A/B would measure part of the patch:\n{files}\nBuild it and profile that build, or pass --allow-partial to A/B the live part alone.",
        ab_unsigned: "--unsigned-daemon: this app is Team-signed and the published daemon is ad hoc, so the app verifies no connection to it: Cloud machines, Cloud starts and every user-origin call fail until `scripts/cmux-next/hot-apply.py rollback`.",
        ab_unsigned_rollback: "Pass --rollback to put the signed daemon back when the A/B is done.",
    },
    version: VersionLabels {
        cli: "CLI",
        app: "App",
        no_app: "no app answered",
        bundle: "Bundle",
        socket: "Socket",
        cli_matches_app: "CLI is the app's",
        yes: "yes",
        no: "no, the app's CLI is",
        updates: "Updates",
        last_check: "Last check",
    },
    nightly: NightlyMessages {
        usage: "usage: cmux app versions [--limit N] | use previous|next|latest|<build>\n       cmux nightly list [--limit N] | install previous|next|latest|<build>   (the same commands)\n  versions, list  the recent nightly builds, newest first (* marks the one this Mac runs)\n  use, install    installs that build, older or newer, the way Settings > Updates' Switch does: it downloads\n                  and checks it (a kept build swaps at once), restarts cmux into it with every session, and\n                  keeps the build it leaves, so `use next` comes forward again after `use previous`\n  previous  the newest build below this one;  next  the oldest build above it;  latest  the newest build\n       cmux nightly whats-in [BUILD] | which <PR>   (--json for either)\n  whats-in  the PRs that build carries, merged since the build before it, by area (default: the build this Mac runs)\n  which     the first nightly build that carries the PR (a number, #number or its URL)\n       cmux app use previous|<build> --direct   go back to a kept build with no app (when cmux is frozen; also by itself when cmux does not answer)",
        no_builds: "no nightly builds are listed (the feed could not be read)",
        cannot_switch: "this cmux follows no update feed, so it cannot install another build",
        unknown_build: "build {build} is not one of the recent nightly builds; `cmux nightly list` shows them",
        no_previous: "no earlier nightly build to install below {build}",
        no_next: "no newer nightly build to install above {build}",
        installed_already: "this Mac already runs build {build}",
        pulled: "build {build} was pulled from the feed ({reason}); pick another with `cmux nightly list`",
        installing: "Installing build {build} ({version}, {date}). cmux restarts into it and keeps every session; build {from} is no longer offered.",
        here: "this Mac",
        kept: "kept",
        pulled_tag: "pulled",
        whats_in_since: "NIGHTLY {build} ({version}), published {time}: {count} PRs since build {since}",
        whats_in_first: "NIGHTLY {build} ({version}), published {time}: {count} PRs",
        whats_in_empty: "no PRs are listed for this build",
        other_area: "Other",
        which_shipped: "PR #{pr} shipped in NIGHTLY {build} ({version}) at {time}",
        which_not_shipped: "PR #{pr} has not shipped in a NIGHTLY yet (the feed lists builds back to {oldest})",
        feed_unreadable: "cannot read the nightly release notes: {error}",
        no_notes: "the feed has no release notes for build {build}; `cmux nightly list` shows the recent builds",
        direct_needs_kept: "--direct goes back to a kept build only (previous or a build number): next and latest need the app to download them",
        direct_no_app: "this cmux CLI is not inside a cmux app, so it cannot put another build in place itself",
        direct_nothing_kept: "no earlier build is kept on this Mac, so going back without the app has nothing to put in place (the app's Go back downloads one once it answers)",
        direct_not_kept: "build {build} is not kept on this Mac; without the app only kept builds can go in place",
        direct_signature: "the kept build {kept} is not signed by the same team as this cmux, so it stays out",
        direct_predates: "the kept build {kept} predates rollback (it cannot say which stores it reads), so it stays out",
        direct_store_too_new: "the kept build {kept} cannot read the {store} store this cmux has written, so going back would lose it",
        direct_unknown_store: "the kept build {kept} does not know the {store} store this cmux holds, so going back would lose it",
        direct_stores_unknown: "could not read which stores this cmux holds (the daemon's `__store-schemas --stored` gave no answer), so nothing was swapped",
        direct_sparkle_waits: "an update is staged and its installer waits for cmux to quit; quit cmux (Force Quit) so it installs, then go back",
        direct_swap_failed: "the kept build could not be put in place ({error}); nothing changed",
        direct_unreachable: "cmux does not answer ({error}); going back with the kept build directly",
        direct_no_answer: "cmux did not answer in time ({error}): its main thread looks hung; going back with the kept build directly (--direct skips the wait)",
        direct_swapping: "putting kept build {build} ({version}) in place of {from}, then restarting cmux; sessions stay with the agent daemon",
        direct_still_running: "cmux did not quit; it opens the kept build at its next launch",
        direct_replaced: "build {build} was put in place, but the app there now reads {found}: something replaced it (a staged update?)",
        direct_open_failed: "the kept build is in place but could not be opened; open {app}",
        direct_done: "cmux is back on build {build} (from {from}); `cmux app use next` comes forward again",
    },
    app_try: TryMessages {
        usage: "usage: cmux app try . [--from APP] [--dry-run]    your working tree in a copy of your NIGHTLY (no dev build)\n       cmux app try . --extract                   keep the code that went in (a branch and a patch)\n       cmux app try . --stop                      quit the copy and delete it\n       cmux app try <PR|branch|sha> [--dry-run] [--app PATH] | channel [--dry-run] | undo [--dry-run] | status\n       cmux app try ours/<branch> [--dry-run]      our own branch's published Release app, beside your cmux\n       cmux app try <PR|branch|sha> --beside      its Release app as a second copy with its own bundle id and data, beside\n                                                  your cmux (the default for a branch; --in-place opts a branch out)\n       cmux app try <share link> [--dry-run]       a build someone shared with `cmux app share`, beside your cmux\n  .       copy your nightly and swap your code in: a fresh clone of APP (default /Applications/cmux NIGHTLY.app)\n          runs beside your cmux, which is not touched, with this checkout's web UI (a dev server: saves show\n          live) and daemon Rust put in. `.` is the checkout around this folder; dir:PATH, ./PATH or /PATH name\n          another. It prints the copy's socket (`cmux --app-socket SOCKET ...` drives it). Swift needs a build,\n          and it says which; dev builds stay available. --dry-run prints the plan only\n  try     runs that commit's cmux in this app the cheapest way there is: live when CI published a live\n          build this app can take (bin/cmux and its companions swapped in, the daemon handed over in\n          seconds, every terminal kept), else the commit's nightly build (or the nearest one that contains\n          it) the way `cmux nightly install` installs it, else the Release app CI published for it (in place of
          this app with its identity: every session, setting and update stays; undo puts this app back). It never builds here. A PR or branch resolves to its head through GitHub's public API.\n          A PR with none of these (an open PR) goes into a copy of your NIGHTLY instead, as `.` does: the side\n          instance pr-N, its head fetched with git, run from the cmux checkout around this folder (or\n          $CMUX_APP_TRY_REPO). `N --from APP` goes straight to the copy; `N --extract` and `N --stop` as for `.`\n  channel follows the signed nightly-live pointer once; it is opt-in and advances only to a newer publication\n  undo    puts back what the last try replaced\n  status  the last try's receipt: what it did, by which path, and how long each phase took\n  --dry-run  prints the plan and changes nothing",
        no_state: "no home folder to keep the try's files in (HOME is not set)",
        no_app: "no cmux app found: run this with the cmux bundled in the app, or pass --app PATH",
        not_found: "{target} is not a PR, branch or commit of manaflow-ai/cmux",
        rate_limited: "GitHub's API refused this unauthenticated read (its rate limit is 60 an hour): pass the full 40-character commit, which needs no lookup (or the target works once the hour's limit resets)",
        resolve_failed: "could not look up {target}: {error}",
        plan_live: "Live: {commit} swaps bin/cmux and {count} files into {app} (at {app_commit}) and hands its daemon over; every terminal stays.",
        plan_live_daemon: "Live, daemon only: {commit}'s bin/cmux and {count} files go into {app} (at {app_commit}) and its daemon is handed over; every terminal stays. The app is not at {commit}: Swift left out: {left_out}.",
        left_out_unproven: "app content outside bin/ is not signed unchanged since {app_commit} (no native_from), so the app keeps its own",
        left_out_past_floor: "the Swift, resources and web merged after {app_commit} up to {commit} (the whole-app floor is {floor}) wait for a new app",
        left_out_no_daemon_from: "this live file predates daemon_from, so compatibility comes from live_from",
        plan_full: "Full app: installs build {build} of {commit} the way `cmux nightly install` does; cmux restarts with every session (build {from} now).",
        plan_live_nearest: "{commit} has no live build of its own (CI builds one commit per window), so this takes {built}'s, the nearest later one that contains it.",
        plan_full_nearest: "Full app: {commit} has no nightly build of its own, so this installs build {build} (at {built}), the nearest nightly that contains it, the way `cmux nightly install` does; cmux restarts with every session (build {from} now).",
        have: "This app's build {build} (at {built}) already contains {commit}; nothing to install.",
        plan_none: "No build of {commit} this app can take:",
        never_builds: "`cmux app try` never builds here: CI publishes a commit's builds once it lands on feat-cmux-next, and a PR's or branch's Release app when the reload-build workflow runs on it with release and publish.",
        plan_app: "Whole app in place: {commit}'s Release build (CI run {run}) replaces {app} (at {app_commit}) under this app's identity, so its sessions, settings and updates stay; cmux restarts with every session. It is sealed on this Mac, so it may start signed out (`cmux login` in it); `cmux app try undo` puts this app back.",
        why_no_app_build: "CI published no Release app of {commit} (cmux-tui/<sha>/mac-app.json; the reload-build workflow with release and publish makes one)",
        why_app_build_refused: "its published Release app was refused: {error}",
        app_swapping: "{commit} is downloaded, checked and sealed ({seconds} s). cmux now quits with every session, the build goes in place of {app} and opens; if it does not stay up 30 s this app comes back. `cmux app try status` says which; `cmux app try undo` puts this app back.",
        undo_app: "Undo: cmux quits with every session and the app kept at {original} goes back in place of {app}.",
        undo_app_updated: "{app} no longer runs the try of {commit}: an update replaced it, so nothing goes back (the kept original is deleted).",
        dry_run: "(dry run: nothing changed)",
        why_no_live: "{commit} has no live build (cmux-tui/<sha>/mac-live.json; a PR head gets one from gh workflow run cmux-tui-tree-request.yml -R manaflow-ai/cmux --ref feat-cmux-next -f pr=NUMBER)",
        why_live_refused: "its live build was refused: {error}",
        why_no_app_commit: "this app has no CMUXCommit (a DEV build), so no live build is known to fit it",
        why_not_live_from: "this app's commit {app_commit} cannot take it live (it is not in the build's daemon_from)",
        why_native_unproven: "the signed manifest does not prove unchanged native app content; a full app build is required",
        why_no_feed: "the nightly feed could not be read: {error}",
        why_not_in_feed: "the nightly feed has no build of {commit}",
        why_none_contains: "no nightly build contains {commit} yet (the newest is build {build}, at {built})",
        why_contains_unknown: "could not tell which nightly build contains {commit}: {error}",
        why_no_compare: "GitHub cannot compare it with the nightly feed's newest build",
        applied: "{commit} is live in {app} ({seconds} s). `cmux app try undo` puts back what ran before.",
        applied_daemon: "{commit}'s daemon is live in {app} ({seconds} s); daemon only, Swift left out: {left_out}. `cmux app try undo` puts back what ran before.",
        already: "{app} already runs {commit}'s files; nothing changed",
        failed: "the try of {commit} failed: {error}",
        undone: "{app} runs what it ran before {commit} again ({seconds} s).",
        undo_plan: "Undo: puts back {count} files in {app} and hands its daemon over.",
        undo_full: "Undo: installs build {build} again, the way `cmux nightly install` does.",
        nothing_to_undo: "nothing to undo: no `cmux app try` ran here, or the last one is already undone",
        no_receipt: "no `cmux app try` has run here",
        status_line: "{action} {commit} ({path}) in {app}: {phases}",
        helper_plan: "The Screen Sharing helper ({bundle_id}) is replaced too, once its signature meets the installed helper's requirement.",
        helper_plan_none: "The build carries no Screen Sharing helper: the app's stays as it is.",
        helper_swapped: "Swapped the Screen Sharing helper: {bundle} (its signature meets the installed helper's requirement)",
        helper_untouched: "The Screen Sharing helper is left as it is: {why}",
        status_daemon_only: "; daemon only, Swift left out: {left_out}",
        copy_no_checkout: "no cmux checkout there: run `cmux app try .` inside a clone of manaflow-ai/cmux, or name one (dir:PATH); it needs scripts/cmux-next/hot-verify.py",
        copy_no_app: "no app at {app} to copy: install cmux NIGHTLY, or pass --from APP",
        copy_cannot_run: "could not run the checkout's hot-verify.py: {error}",
        copy_running: "Your code runs in a copy of {from}, beside your cmux (not touched).\n  in:      {layers} ({seconds} s)\n  copy:    {copy}\n  drive:   cmux --app-socket {socket} <command>\n  keep:    cmux app try {tree} --extract   (a branch and a patch of what went in)\n  stop:    cmux app try {tree} --stop      (quits the copy and deletes it)\n  again:   cmux app try {tree}             (a fresh copy with your newest code)",
        copy_layer_web_live: "web UI (a dev server: saves under webviews/ show live)",
        copy_layer_web: "web UI",
        copy_layer_rust: "daemon Rust",
        copy_no_layers: "nothing in the app changes: the copy runs the nightly as it is",
        copy_failed: "the copy did not start with your code: {error}",
        copy_needs_build: "{tree} needs a build: a copy of the NIGHTLY cannot take this change live, and no copy was made.",
        copy_swift: "Swift goes in live only into a live code build (Swift inside function bodies: `cmux live start --swift` in a tagged DEV build, docs/cmux-next/live-code.md); a NIGHTLY is not one.",
        copy_dev_build: "A dev build is still there for this: commit and push, then `cmux-ci build cmux --ref {head} --tag {side} --workspace {side} --backend-mode local` builds it on the fleet (never on this Mac).",
        copy_extracted: "Kept what went in: branch {branch} ({count} files) and the patch {patch}. Your working tree is as it was; `cmux app try {tree} --stop` deletes the copy.",
        copy_nothing_to_extract: "nothing to extract: no copy of this checkout is running (`cmux app try {tree}` makes one)",
        copy_stopped: "The copy {side} is stopped and deleted.",
        copy_stop_failed: "the copy did not stop cleanly: its log above says why",
        copy_elsewhere: "No cmux app to copy on this host: `cmux app try .` copies the NIGHTLY on a Mac. From here, push the branch, open its PR, and `cmux-ci hot-verify N --look` puts it into a copy of the NIGHTLY on a fleet Mac. The plan of your tree:",
        copy_push_uncommitted: "Your tree has uncommitted changes: commit and push them first, the fleet sees only pushed commits.",
        copy_push_no_upstream: "Your branch has no upstream: push it first, the fleet sees only pushed commits.",
        copy_push_ahead: "Your branch has commits that are not pushed: push them first, the fleet sees only pushed commits.",
        pull_copy: "No build of #{pr} ({commit}) yet, so it goes into a copy of your NIGHTLY instead (your cmux is not touched):",
        copy_pull_no_checkout: "#{pr} has no build yet, and a copy of your NIGHTLY with it needs a cmux checkout: run `cmux app try {pr}` inside a clone of manaflow-ai/cmux, or set CMUX_APP_TRY_REPO to one (it needs scripts/cmux-next/hot-verify.py)",
        copy_elsewhere_pull: "No cmux app to copy on this host: `cmux app try {pr}` copies the NIGHTLY on a Mac. From here, `cmux-ci hot-verify {pr} --look` puts #{pr} into a copy of the NIGHTLY on a fleet Mac.",
        copy_golden: "Golden copy: {why}.",
        copy_golden_none: "No newer published build takes it either ({count} tried).",
    },
    app_share: ShareMessages {
        usage: "usage: cmux app share [--app APP] [--bundle] [--store URL] [--dry-run]\n  Shares the cmux build you run as one line to send: `cmux app try <sha>` when the build is a clean\n  commit on feat-cmux-next (nothing is uploaded), else the build itself, zipped to the team build cache,\n  as `cmux app try <link>`. The other Mac opens it beside its own cmux with your Cloud backend; each\n  person signs in with their own account (no login or token is sent).\n  --app      the build to share (default: the one cmux DEV build running, else the app behind the socket)\n  --bundle   send the build itself even when its SHA would do\n  --store    the build cache (default: $CMUX_APP_SHARE_STORE, else ~/.config/cmux-next/app-share.json, which HQ writes)\n  --dry-run  says what it would send and uploads nothing\n  The line goes to stdout alone: `cmux app share | pbcopy` copies it.",
        not_mac: "sharing and opening a shared build need macOS",
        no_app: "no cmux build found to share: pass --app APP",
        many_dev: "more than one cmux DEV build is running; name the one to share:\n{apps}",
        no_store: "no build cache to share to: pass --store URL, set CMUX_APP_SHARE_STORE, or write {\"store\": \"https://...\"} to ~/.config/cmux-next/app-share.json (HQ writes it). A SHA needs none: commit, push and merge, then send `cmux app try <sha>`.",
        store_not_https: "the build cache {store} is not an https URL",
        secret_in_bundle: "not shared: the build's Info.plist sets {key}, which looks like a secret, and a shared build must carry none",
        why_asked: "--bundle",
        why_no_commit: "it names no commit",
        why_dirty: "it was built with local changes",
        why_unmerged: "its commit is not on feat-cmux-next",
        why_unknown: "GitHub could not say whether its commit is on feat-cmux-next",
        sha_note: "{name} runs {commit}, a clean commit on feat-cmux-next: nothing to upload.",
        sha_backend: "It uses the Cloud backend {backend}: `cmux cloud env set {backend}` on the other Mac, or `cmux app share --bundle` to send the build with it.",
        plan_bundle: "Would zip {name} ({why}) and upload it to {store}.",
        uploading: "Uploading {name} ({why}) to the team build cache...",
        bundle_note: "Shared {name} ({size} MB; sent as a build because {why}).",
        send_this: "Send this line:",
        habit: "Next time, a SHA is the faster share: push and merge, and `cmux app try <sha>` needs no upload. Never AirDrop a zipped .app: Gatekeeper blocks ad hoc builds, and your sign-in stays in your keychain.",
        link_gone: "the shared build {tag} is not in the build cache any more: ask for a new `cmux app share`",
        link_failed: "could not open the shared build: {error}",
        plan_open: "Would download the shared build {tag}, check it and open it from {dest}, beside your cmux.",
        bad_signature: "not opened: the shared build's signature does not check out ({error})",
        backend_set: "Cloud backend: {backend}, as the sender's build used. Sign in with your own account.",
        backend_failed: "the Cloud backend could not be set: {error}",
        backend_ignored: "the sender used the Cloud backend {backend}; this build is not a DEV build, so pick it in Settings > Accounts",
        open_failed: "could not open it: {error}",
        signed_team: "signed by team {team}",
        signed_adhoc: "signed ad hoc; it runs because cmux downloaded it, not a browser or AirDrop",
        opened: "Opened {name} ({commit}, {signed}) beside your cmux, which is not touched.\n  app:     {app}\n  remove:  quit it and move that folder to the Trash",
    },
    live: LiveMessages {
        usage: "usage: cmux live start [--worktree PATH] [--port N] | stop [--worktree PATH] | status [--worktree PATH]\n       cmux live start --rust [--worktree PATH] [--build-host HOST] [--session NAME | --socket PATH] | stop --rust | status --rust\n       cmux live start --chromium --build-host HOST --src SRC [--out OUT] [--target T] [--app APP] [--gpu] | stop --chromium | status --chromium\n       cmux live start --swift [--fresh] [--worktree PATH] [--tag TAG] | stop --swift [--discard] [--worktree PATH] [--tag TAG]\n       cmux live auto [start | stop | status] [--worktree PATH]\n  cmux Live: edit cmux while it runs. With no flag it is the web UI (the React pages and chat under\n  webviews/); --rust is the daemon, --chromium the browser engine, --swift the app's Swift.\n  start   runs the checkout's web UI dev server and points the running cmux at it: a saved edit under\n          webviews/ shows in every open page and chat at once, with no build and no relaunch\n  stop    stops it; cmux goes back to the web UI it shipped with\n  status  what cmux loads its web UI from and why, the last Rust swap, and whether Swift live mode is on\n  --rust  the daemon instead: each saved .rs under cmux-tui/ is built (on HOST over ssh, or here) and\n          swapped into the running daemon, keeping every terminal and agent session\n  --chromium  the browser engine: each saved file under .cmux-dev/chromium/ lands at the same path in\n          SRC on HOST, builds incrementally, and only the app's renderer processes restart on the\n          build, so open Chromium pages reload while the app and every session stay up\n  --swift live mode for the app's Swift, in a tagged DEV build: start restarts it into the live code build\n          of its commit (built once, cached) with every session kept, turns Labs > Live Code on, patches your\n          edits in and every save after. When the tag's last live code build can take everything since as\n          patches, start reuses it with no build (--fresh: build HEAD); stop restarts into the optimized build of your edited checkout\n          (--discard: the build from before). The live code build is slower and bigger. Guide: docs/cmux-next/live-code.md\n  auto    the router over all of them: the running cmux watches the checkout and sends each save to the\n          layer that swaps it (web, daemon, acpmux, Swift) or reports that it needs a build, as a\n          swap.done event on subscribe, with no prompt and no focus change\n  PATH is a cmux checkout (default: the one around this folder). Turn it off for good in\n  Settings > General > cmux Live, or `cmux settings set updates.liveWebReload false`. Guide: docs/cmux-next/hot-reload.md",
        no_checkout: "no cmux checkout here: run this inside a clone of manaflow-ai/cmux, or pass --worktree PATH (it needs scripts/cmux-next/web-overlay.sh)",
        started: "cmux now loads its web UI from this checkout. Save a file under webviews/ and watch it change; `cmux live stop` goes back.",
        cannot_run: "could not run the checkout's web-overlay.sh: {error}",
        rust_not_watching: "Rust live: not watching (`cmux live start --rust` in a cmux checkout starts it)",
        rust_no_checkout: "no cmux checkout here: run this inside a clone of manaflow-ai/cmux, or pass --worktree PATH (it needs scripts/cmux-next/rust-live.py)",
        no_swift_checkout: "no cmux checkout here: run this inside the clone the tagged build was built from, or pass --worktree PATH (it needs scripts/live-code/live-mode.py)",
        cannot_run_swift: "could not run the checkout's live-mode.py: {error}",
        chromium_not_watching: "Chromium live: not watching (`cmux live start --chromium` in a cmux checkout starts it)",
        chromium_no_checkout: "no cmux checkout here: run this inside a clone of manaflow-ai/cmux, or pass --worktree PATH (it needs scripts/cmux-next/chromium-live.py)",
        // retry-prompt-ok: says what the app would do with this web UI, not a prompt
        abi_mismatch: "nothing started or written: this checkout's web UI needs web ABI {tree_abi}, {app} has web ABI {app_abi} (it would refuse it and reload every page); try it in a side copy instead: `cmux app try .`, or use a checkout at web ABI {app_abi}",
        auto_no_daemon: "cmux live auto needs the running cmux (its session daemon owns the router): {error}",
        auto_refused: "cmux live auto: {error}",
        auto_watching: "live auto: {worktree} (live: {layers}), {saves} saves, trigger p50 {p50} ms, p95 {p95} ms",
        auto_not_watching: "live auto: not watching (`cmux live auto` in a cmux checkout starts it)",
        auto_stopped: "live auto: stopped watching {worktree}",
    },
    chat_memory: ChatMemoryMessages {
        usage: "usage: cmux app chat memory [--empty-tab <tab>] [--empty-bytes <n>]\n  Reads, now, the memory of each open chat's web content process, the app's and the daemons' own,\n  and each chat's ratio against an empty chat's page. Chats that share one web content process are\n  grouped by it and counted once. The empty chat is --empty-bytes, else the chat in --empty-tab, else\n  a New Tab page that has its process to itself. --json prints the report.",
        metric: "Memory: {metric}",
        app: "App (pid {pid}): {size}",
        daemon: "Daemon (pid {pid}): {size}",
        empty: "Empty chat page: {size}",
        empty_none: "Empty chat page: none ({reason}); ratios are not computed. Open a new chat and name it with --empty-tab, or pass --empty-bytes.",
        no_chats: "No open chat has a page.",
        chat: "Chat {tab} (pid {pid}): {size}, {ratio} an empty chat",
        chat_shared: "Chat {tab} (pid {pid}, shared with {others} more): {size}, {ratio} an empty chat (the process, counted once)",
        chat_no_page: "Chat {tab}: no web content process (not loaded, ended, or not WebKit)",
        summary: "Web content: {processes} processes ({shared} shared), {total} in all; ratio to an empty chat: median {median}, max {max}",
    },
    chat_perf: ChatPerfMessages {
        usage: "usage: cmux app chat perf --tab <tab> [--seconds <1-60>]\n       cmux app chat perf --page-source\n  Measures the chat in <tab> as it runs, without focusing or showing it: frames, long tasks, layout\n  shift, and how long each record the chat receives takes to reach a painted frame, by kind. Default\n  5 seconds. A hidden or covered chat draws no frames, and the result says so. --json prints the report.\n  --page-source reads, without a tab and without measuring, how each chat page made since launch got\n  its page: the warm spare, a kept page, or a cold build and why. Read-only; an unloaded chat is fine.",
        seconds: "--seconds must be a whole number from 1 to 60",
        header: "Chat {tab}: {seconds} s, page {visibility}",
        page_hidden: "Measured nothing: the chat's page was hidden for most of the window. Show the chat, then run this again.",
        no_frames: "Measured nothing: the chat's page drew no frames (its window is covered, minimized or on another Space). Uncover it, then run this again.",
        frames: "Frames: {count}; interval p50 {p50} ms, p95 {p95} ms, p99 {p99} ms, max {max} ms; {over33} over 33 ms, {over50} over 50 ms",
        long_tasks: "Long tasks ({source}): {count}, longest {longest} ms, blocking {blocking} ms",
        long_tasks_unsupported: "Long tasks: this page does not report them",
        script: "  {total} ms in {count}: {invoker} {source}",
        layout_shift: "Layout shift: {sum} over {count} shifts",
        layout_shift_sampled: "Layout shift (sampled): {count} moves of 8 px or more with no input, in {frames} frames, largest {max} px",
        layout_shift_row: "  {what}: {count}, largest {max} px",
        renders: "Renders: {commits} commits, {renders} component renders ({mounts} mounts); most re-rendered:",
        render_row: "  {component}: {rerenders} re-renders, {mounts} mounts",
        renders_unsupported: "Renders: this chat page does not count them (a build from before they were added)",
        records: "Records, arrival to first painted frame:",
        record: "  {kind}: {count}, p50 {p50} ms, p95 {p95} ms, max {max} ms (applying it: max {apply} ms)",
        no_records: "  no records arrived for this chat",
        unpainted: "  {count} arrived with no painted frame before the window ended",
        owners: "Frame owners: page code asked for another frame in {page} of {count} frames (the frame count above is this measurement's own loop)",
        owner: "  {kind} {per_s}/s ({count}): {file} {at}",
        owner_animation: "  animation {name} on {target}: {count} running, {iterations} iterations",
        owners_none: "  no page code asked for frames, short timers or animations",
        owners_unsupported: "Frame owners: this chat page does not report them (a build from before they were added)",
        page_source: "Chat pages made since launch: {spare} took the warm spare, {kept} reused a kept page, {cold} built cold",
        page_source_spare: "  Spare not used: {empty} none parked, {unready} not ready, {refused} refused",
        page_source_cold_why: "  Built cold because: {reasons}",
        page_source_refused_why: "  Spare refused because: {reasons}",
        page_source_pages: "Pages now: {chat} chat pages built ({frozen} asleep), {new_tab} New Tab pages; {released} chat pages let go while hidden since launch",
        page_source_unsupported: "This cmux does not count how chat pages were made (a build from before the count was added)",
    },
    chat_drive: ChatDriveMessages {
        usage: "usage: cmux app chat drive --tab <tab> [--hover <test-id> | --hover-sent-image <n> | --hover-tool-screenshot <n>]\n         [--wheel <ticks> [--delta <px>] [--tick-ms <ms>]] [--hold-ms <ms>] [--type <text> [--over-draft]]\n         [--allow-busy] [--seconds <1-30>]\n  Rests a pointer on one element of the chat in <tab> and holds it there, wheels the transcript under it\n  (--delta px per tick, default 100, negative scrolls up) and types into the composer, then reports each\n  frame: composer renders and DOM mutations, focus, :focus-within and page-inactive flips, hover and\n  hover card state, frame times. The system pointer never moves and the window is never focused or\n  shown. Refuses a chat with a turn running unless --allow-busy, and typing into a draft unless\n  --over-draft; typed text stays in the draft. At most --seconds (default 10). --json prints the report.",
        seconds: "--seconds must be a whole number from 1 to 30",
        nth: "--hover-sent-image and --hover-tool-screenshot take a position from 1 to 10000",
        one_target: "name one element to hover: --hover, --hover-sent-image or --hover-tool-screenshot",
        wheel: "--wheel must be a whole number of ticks from 1 to 200; --delta and --tick-ms go with it",
        delta: "--delta must be a whole number of pixels from -2000 to 2000, not 0",
        tick_ms: "--tick-ms must be a whole number from 8 to 200",
        wheel_needs_hover: "--wheel scrolls under the held pointer: name the element to hover too",
        hold_ms: "--hold-ms must be a whole number from 0 to 10000",
        text: "--type takes 1 to 500 characters, at most 2000 UTF-16 units",
        text_keys: "--type takes plain keys: no control characters, tabs or line breaks, and no ! first (in an empty draft it starts a shell command)",
        nothing: "nothing to drive: name an element to hover or text to type (`cmux app chat perf` measures a chat left alone)",
        header: "Chat {tab} ({engine})",
        hover_held: "Hover: held at {x}, {y} (CSS px); the system pointer did not move",
        hover_missed: "Hover: not held ({reason})",
        wheel_sent: "Wheel: {sent} of {ticks} ticks of {delta} px sent; the page saw {seen} wheel events, {trusted} trusted",
        wheel_scrolled: "Wheel: the transcript moved {scrolled} px of the {expected} px sent",
        wheel_waits: "Tick waits (p50/p95/max ms): presentation {presentation} ({presentation_bound} at its bound), mouse events {pending} ({pending_bound} at its bound), pause {pause}; {overran} of {ticks} ticks took longer than {tick_ms} ms",
        unmeasured: "Measured nothing: {reason}. A covered, hidden or screen-locked chat draws no frames; uncover it, then run this again.",
        frames: "Frames: {count}; p50 {p50} ms, p95 {p95} ms, max {max} ms; {over33} over 33 ms",
        composer: "Composer: {renders} renders, {mutations} DOM mutation batches ({nodes} records)",
        flips: "Flips: focus {focus}, :focus-within {within}, page inactive {inactive}",
        hover_frames: "Hovered in {hovered} of {frames} frames; hover card open in {card}",
        typed: "Typed {count} characters; they stay in the draft",
        typed_cut: "Typed {count} of {asked} characters, then stopped ({why}); what was typed stays in the draft",
        engine_counters: "Engine: {counters}",
        engine_counters_unavailable: "Engine layout and style counts: not available ({reason})",
    },
    search_text_usage: "usage: cmux {scope} search <text> [OPTIONS]; `cmux {scope} --help` lists the options",
    history_clear_range_usage: "usage: cmux history clear-range --range hour|today|week|month|all [--kind <kind,...>] [--profile <profile>]",
    history_text_bytes: "{what} must contain 1 to 1024 UTF-8 bytes",
    keybinding_usage: "usage: cmux keybinding list [--query TEXT] [--command ID] [--source default|app|user] | resolve KEYS [--window ID] | context [--window ID]",
    root_scopes: "APP SCOPES (the cmux app)\n  app           ping, identify, capabilities, call (debug builds), and app actions (`cmux app new-window`)\n  window        List the app's windows\n  action        List, describe, and run registered actions\n  settings      Read, change, list and validate cmux-next.json settings (also `cmux config`)\n  events        Stream app events as JSON lines\n  history       List, search and edit history, also with the app closed (list, search <text>, remove, restore)\n  bookmark      List and search browser bookmarks (list, search <text>)\n  keybinding    Read key bindings (list, resolve <keys>, context)\n  nightly       Go back to an earlier nightly build (list, install previous|<build>)\n  live          Edit cmux's web UI while it runs, from a checkout (start, stop, status)\n  <noun> <verb> Any action by its CLI name (`cmux action list`)\n  --app-socket <path>  Connect to an exact app control socket\n",
};
