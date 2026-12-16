//! The `cmux app perf` structs of the `app_control` catalog (split out of app_control.rs, over the
//! godfile budget).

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
