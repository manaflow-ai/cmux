use super::*;

/// A failure of `codex`'s ACP probe after its pending retry (if any) ran, as the timer runs it.
fn fail(state: &mut ProbeState) -> AfterFailure {
    state.fire_pending("codex", ProbeKind::Acp);
    state.failed("codex", ProbeKind::Acp, "timed out")
}

fn retry(state: &mut ProbeState) -> usize {
    match fail(state) {
        AfterFailure::Retry { n, .. } => n,
        other => panic!("{other:?}"),
    }
}

#[test]
fn a_failure_is_retried_twice_then_stands_and_an_answer_ends_the_streak() {
    let mut state = ProbeState::default();
    assert!(!state.view("codex").2);
    assert_eq!(retry(&mut state), 0);
    assert!(state.view("codex").2, "unknown while a retry is pending, never unavailable");
    assert_eq!(retry(&mut state), 1);
    assert!(state.view("codex").2);
    assert_eq!(fail(&mut state), AfterFailure::Stands { changed: true });
    assert_eq!(state.view("codex"), (Some("timed out".into()), false, false));
    // A picker open's reprobe that fails again stands at once: no new retry loop.
    assert_eq!(fail(&mut state), AfterFailure::Stands { changed: false });
    assert!(state.answered("codex", None), "its reason went");
    assert_eq!(state.view("codex"), (None, false, false));
    assert_eq!(retry(&mut state), 0);
    assert!(state.answered("codex", None), "it was checking");
    assert!(!state.answered("codex", None), "nothing left to change");
}

/// Codex on 7cd93113: a model refresh that fails while a retry waits must not spend the
/// budget and show Unavailable with that retry still queued. It joins the waiting retry.
#[test]
fn a_refresh_failing_while_a_retry_waits_joins_it() {
    let mut state = ProbeState::default();
    let token = match state.failed("codex", ProbeKind::Acp, "timed out") {
        AfterFailure::Retry { n: 0, token, .. } => token,
        other => panic!("{other:?}"),
    };
    for _ in 0..5 {
        assert_eq!(
            state.failed("codex", ProbeKind::Acp, "spawn failed"),
            AfterFailure::Joined { changed: false }
        );
        assert_eq!(state.view("codex"), (None, false, true), "Checking, never Unavailable");
        assert_eq!(state.attempts("codex", ProbeKind::Acp), 1, "no try spent");
    }
    assert_eq!(state.base_errors()["codex"], "spawn failed", "recorded as the base does");
    assert!(state.fire("codex", ProbeKind::Acp, token), "the queued retry still runs");
    assert!(!state.fire("codex", ProbeKind::Acp, token), "once");
}

#[test]
fn cancelling_an_unscheduled_retry_ends_checking_without_losing_the_reason() {
    let mut state = ProbeState::default();
    let token = match state.failed("codex", ProbeKind::Acp, "timed out") {
        AfterFailure::Retry { token, .. } => token,
        other => panic!("{other:?}"),
    };
    assert_eq!(state.view("codex"), (None, false, true));
    assert!(state.cancel_retry("codex", ProbeKind::Acp, token));
    assert_eq!(state.view("codex"), (Some("timed out".into()), false, false));
    assert!(!state.fire("codex", ProbeKind::Acp, token));
}

/// Exhaustion invalidates the pending retry in the same step: a timer from before it does
/// nothing.
#[test]
fn no_retry_runs_after_exhaustion() {
    let mut state = ProbeState::default();
    let mut tokens = vec![];
    loop {
        match fail(&mut state) {
            AfterFailure::Retry { token, .. } => tokens.push(token),
            AfterFailure::Stands { .. } => break,
            other => panic!("{other:?}"),
        }
    }
    // The last retry ran and failed, then a refresh's failure (or this one) exhausted it.
    assert_eq!(tokens.len(), PROBE_RETRY_DELAYS.len());
    for token in tokens {
        assert!(!state.current("codex", ProbeKind::Acp, token));
        assert!(!state.fire("codex", ProbeKind::Acp, token), "no retry after exhaustion");
    }
    assert_eq!(state.view("codex"), (Some("timed out".into()), false, false));
}

/// A confirmed refusal stands through retries and their exhaustion; only an answer clears it.
#[test]
fn a_refusal_outlasts_failures_until_an_answer() {
    let mut state = ProbeState::default();
    assert!(state.refused("codex", "Authentication required"));
    // Not transient: no failure schedules a retry or reads as checking; the newest reason shows,
    // as the base publishes it.
    assert_eq!(fail(&mut state), AfterFailure::Stands { changed: true });
    for _ in 0..=PROBE_RETRY_DELAYS.len() + 1 {
        assert_eq!(fail(&mut state), AfterFailure::Stands { changed: false });
        assert_eq!(state.view("codex"), (Some("timed out".into()), true, false));
    }
    assert!(state.answered("codex", None));
    assert_eq!(state.view("codex"), (None, false, false));
}

/// A retry timer from an episode that an answer ended never runs in the next episode, and a
/// newer retry supersedes an older one.
#[test]
fn a_retry_from_an_ended_streak_is_stale() {
    let mut state = ProbeState::default();
    let token = |state: &mut ProbeState| match fail(state) {
        AfterFailure::Retry { token, .. } => token,
        other => panic!("{other:?}"),
    };
    let old = token(&mut state);
    assert!(state.current("codex", ProbeKind::Acp, old));
    state.answered("codex", None);
    assert!(!state.current("codex", ProbeKind::Acp, old), "the answer ended its streak");
    let new = token(&mut state);
    assert!(!state.fire("codex", ProbeKind::Acp, old), "the old timer spends no try");
    assert!(state.current("codex", ProbeKind::Acp, new));
    let newer = token(&mut state);
    assert!(
        !state.current("codex", ProbeKind::Acp, new)
            && state.current("codex", ProbeKind::Acp, newer)
    );
    assert!(!state.current("gemini", ProbeKind::Acp, newer), "each harness has its own");
}

/// Codex on bb17eb7c: after exhaustion, the 60 s re-probe on read (like every other entry
/// point) starts with ProbeStarted: Checking at once, and a fresh episode with the full budget.
#[test]
fn a_fresh_probe_after_exhaustion_reads_checking_with_the_full_budget() {
    let mut state = ProbeState::default();
    while !matches!(fail(&mut state), AfterFailure::Stands { .. }) {}
    assert_eq!(state.view("codex"), (Some("timed out".into()), false, false));
    assert!(
        state.started_with_generation("codex", ProbeKind::Acp, ProbeOrigin::Fresh).0,
        "announced"
    );
    assert_eq!(state.view("codex"), (None, false, true), "Checking until its result");
    assert_eq!(state.attempts("codex", ProbeKind::Acp), 0);
    let token = match state.failed("codex", ProbeKind::Acp, "timed out") {
        AfterFailure::Retry { n: 0, token, .. } => token,
        other => panic!("{other:?}"),
    };
    assert!(!state.ended("codex", ProbeKind::Acp), "its retry keeps it Checking");
    assert!(state.fire("codex", ProbeKind::Acp, token));
    assert!(!state.started_with_generation("codex", ProbeKind::Acp, ProbeOrigin::Retry(token)).0);
    assert_eq!(state.attempts("codex", ProbeKind::Acp), 1, "its own retry keeps the episode");
    assert!(matches!(
        state.failed("codex", ProbeKind::Acp, "timed out"),
        AfterFailure::Retry { n: 1, .. }
    ));
    state.ended("codex", ProbeKind::Acp);
    // The last retry runs, fails, and exhausts: Checking until that run ends.
    state.fire_pending("codex", ProbeKind::Acp);
    state.started_with_generation("codex", ProbeKind::Acp, ProbeOrigin::Fresh);
    assert!(
        matches!(
            state.failed("codex", ProbeKind::Acp, "timed out"),
            AfterFailure::Retry { n: 0, .. }
        ),
        "a fresh start, not the retry's own: a new episode"
    );
    assert!(!state.ended("codex", ProbeKind::Acp));
    // A confirmed refusal stays Unavailable through a fresh probe.
    state.refused("codex", "Authentication required");
    assert!(!state.started_with_generation("codex", ProbeKind::Acp, ProbeOrigin::Fresh).0);
    assert_eq!(state.view("codex"), (Some("Authentication required".into()), true, false));
}

#[test]
fn a_late_result_from_an_overlapping_probe_is_ignored() {
    let mut state = ProbeState::default();
    let (_, old) = state.started_with_generation("codex", ProbeKind::Acp, ProbeOrigin::Fresh);
    assert!(matches!(
        state.failed_for_generation("codex", ProbeKind::Acp, old, "timed out"),
        Some(AfterFailure::Retry { n: 0, .. })
    ));
    let (_, current) = state.started_with_generation("codex", ProbeKind::Acp, ProbeOrigin::Fresh);
    assert_ne!(old, current);
    assert!(!state.answered_for_generation("codex", ProbeKind::Acp, old));
    assert!(state.failed_for_generation("codex", ProbeKind::Acp, old, "spawn failed").is_none());
    assert_eq!(state.view("codex"), (None, false, true));
    assert!(state.answered_for_generation("codex", ProbeKind::Acp, current));
    assert_eq!(state.view("codex"), (None, false, false));
}

/// A failing run that exhausts its episode keeps Checking until it ends, then Unavailable.
#[test]
fn an_exhausting_run_reads_checking_until_it_ends() {
    let mut state = ProbeState::default();
    state.failed("codex", ProbeKind::Acp, "timed out");
    state.failed("codex", ProbeKind::Acp, "timed out");
    state.fire_pending("codex", ProbeKind::Acp);
    let token = state.episode("codex", ProbeKind::Acp).pending.unwrap();
    assert!(!state.started_with_generation("codex", ProbeKind::Acp, ProbeOrigin::Retry(token)).0);
    retry(&mut state);
    state.ended("codex", ProbeKind::Acp);
    let token = state.episode("codex", ProbeKind::Acp).pending.unwrap();
    assert!(state.fire("codex", ProbeKind::Acp, token));
    assert!(!state.started_with_generation("codex", ProbeKind::Acp, ProbeOrigin::Retry(token)).0);
    assert_eq!(
        state.failed("codex", ProbeKind::Acp, "timed out"),
        AfterFailure::Stands { changed: false }
    );
    assert_eq!(state.view("codex"), (None, false, true), "its run has not ended");
    assert!(state.ended("codex", ProbeKind::Acp), "open pickers re-read");
    assert_eq!(state.view("codex"), (Some("timed out".into()), false, false));
}

#[test]
fn harnesses_keep_their_own_streaks() {
    let mut state = ProbeState::default();
    state.failed("opencode", ProbeKind::Acp, "timed out");
    assert!(state.view("opencode").2);
    assert!(!state.view("gemini").2);
    assert!(matches!(
        state.failed("gemini", ProbeKind::Acp, "timed out"),
        AfterFailure::Retry { n: 0, .. }
    ));
}

/// The Nightly daemon's own words (2026-12-14 daemon.log): Kiro, Cursor, Grok and OpenRouter
/// answer a probe at once with a refusal only the person can clear. Retrying it read as
/// Checking… with no action ("kiro cli is always stuck on Checking"); it stands at once, as a
/// sign-in the picker offers, and a picker read still probes it again after
/// [`FAILED_REPROBE_AGE`], so a sign-in in the terminal shows within a minute.
#[test]
fn a_probe_refused_for_a_sign_in_stands_at_once_and_never_reads_checking() {
    for (harness, reason) in [
        (
            "kiro",
            "Authentication required. Not logged in. Set the KIRO_API_KEY environment variable \
             or run `kiro-cli login` first. Then reconnect to start the Kiro agent.",
        ),
        ("grok", "Authentication required (code -32000)"),
        ("cursor", "Authentication required. Please run 'agent login' (code -32000)"),
        ("openrouter", "Connect OpenRouter in Models"),
    ] {
        let mut state = ProbeState::default();
        let (_, generation) =
            state.started_with_generation(harness, ProbeKind::Acp, ProbeOrigin::Fresh);
        assert_eq!(
            state.failed_for_generation(harness, ProbeKind::Acp, generation, reason),
            Some(AfterFailure::Stands { changed: true }),
            "{harness}: no retry loop"
        );
        assert_eq!(
            state.view(harness),
            (Some(reason.into()), true, false),
            "{harness}: its reason shows while its run ends, never Checking"
        );
        state.ended(harness, ProbeKind::Acp);
        assert!(state.reprobe_soon().contains_key(harness), "{harness}: a read probes it again");
        // A picker open's re-probe runs: the sign-in still shows meanwhile.
        state.started_with_generation(harness, ProbeKind::Acp, ProbeOrigin::Fresh);
        assert_eq!(state.view(harness), (Some(reason.into()), true, false), "{harness}");
        // It answers once the person signed in.
        assert!(state.answered(harness, Some(ProbeKind::Acp)));
        assert_eq!(state.view(harness), (None, false, false));
    }
}

/// A signed-out harness whose next probe fails for another reason (a timeout) is transient
/// again: that one is retried as before.
#[test]
fn a_later_transient_failure_after_a_sign_in_refusal_is_retried() {
    let mut state = ProbeState::default();
    assert_eq!(
        state.failed("kiro", ProbeKind::Acp, "Authentication required"),
        AfterFailure::Stands { changed: true }
    );
    assert!(matches!(
        state.failed("kiro", ProbeKind::Acp, "the model probe timed out after 60 s"),
        AfterFailure::Retry { n: 0, .. }
    ));
    assert_eq!(state.view("kiro"), (None, false, true));
}

/// Missing executables (`pi`) and signed-out / deprecated harnesses (`unii`, `muse`, `gemini`,
/// `openrouter`) stand immediately without entering the 10 s / 30 s retry loop, and their age-based
/// background re-probe uses [`STANDING_REPROBE_BACKOFF`] (15 m -> 30 m) so signed-out/uninstalled
/// harnesses do not storm `_acpmux/models` every 1-2 minutes while auth-file, binary, and health
/// hooks still re-probe immediately on sign-in or install.
#[test]
fn missing_executable_and_signed_out_stand_and_use_standing_backoff() {
    for (harness, reason) in [
        ("pi", "Internal error: Could not start pi: executable not found"),
        ("unii", "UniiChat: this computer is not signed in to uniichat.com. Run `unii login`."),
        ("muse", "Authentication required: Muse Code is not signed in. Run `muse login`."),
        ("openrouter", "Connect OpenRouter in Models"),
        ("gemini", "This client is no longer supported for Gemini Code Assist for individuals."),
    ] {
        let mut state = ProbeState::default();
        for (idx, expected_age) in STANDING_REPROBE_BACKOFF.iter().copied().enumerate() {
            let (_, generation) =
                state.started_with_generation(harness, ProbeKind::Acp, ProbeOrigin::Fresh);
            assert!(state.is_running(harness, ProbeKind::Acp));
            assert!(state.is_active(harness, ProbeKind::Acp));
            assert_eq!(
                state.failed_for_generation(harness, ProbeKind::Acp, generation, reason),
                Some(AfterFailure::Stands { changed: idx == 0 }),
                "{harness} attempt {idx}: must stand immediately without 10 s / 30 s retry"
            );
            assert_eq!(
                state.view(harness),
                (Some(reason.into()), true, false),
                "{harness} attempt {idx}: never reads Checking"
            );
            state.ended(harness, ProbeKind::Acp);
            assert!(!state.is_running(harness, ProbeKind::Acp));
            assert!(!state.is_active(harness, ProbeKind::Acp));
            assert_eq!(
                state.reprobe_ages().get(harness).copied(),
                Some(expected_age),
                "{harness} attempt {idx}: backoff mismatch"
            );
        }
        // Further failures stay capped at the maximum standing backoff (30 m).
        let (_, generation) =
            state.started_with_generation(harness, ProbeKind::Acp, ProbeOrigin::Fresh);
        state.failed_for_generation(harness, ProbeKind::Acp, generation, reason);
        state.ended(harness, ProbeKind::Acp);
        assert_eq!(
            state.reprobe_ages().get(harness).copied(),
            STANDING_REPROBE_BACKOFF.last().copied(),
            "{harness}: stays capped"
        );
        // Once the harness answers (installed or signed in), its streak and backoff clear.
        assert!(state.answered(harness, Some(ProbeKind::Acp)));
        assert!(!state.reprobe_ages().contains_key(harness));
        // A future failure starts back at the first standing backoff step (15 m).
        let (_, generation) =
            state.started_with_generation(harness, ProbeKind::Acp, ProbeOrigin::Fresh);
        state.failed_for_generation(harness, ProbeKind::Acp, generation, reason);
        state.ended(harness, ProbeKind::Acp);
        assert_eq!(
            state.reprobe_ages().get(harness).copied(),
            STANDING_REPROBE_BACKOFF.first().copied(),
            "{harness}: streak reset after answer"
        );
    }
}

/// Exhausted transient failures still use [`FAILED_REPROBE_BACKOFF`] (1 m -> 2 m -> 10 m -> 30 m)
/// so a temporarily wedged or offline harness recovers quickly on the next picker read.
#[test]
fn exhausted_transient_failures_use_failed_reprobe_backoff() {
    let mut state = ProbeState::default();
    // First episode exhausts the 10 s / 30 s retries -> streak = 1 -> 1 m.
    for _ in 0..PROBE_RETRY_DELAYS.len() {
        assert!(matches!(fail(&mut state), AfterFailure::Retry { .. }));
    }
    assert_eq!(fail(&mut state), AfterFailure::Stands { changed: true });
    assert_eq!(state.reprobe_ages().get("codex").copied(), Some(FAILED_REPROBE_BACKOFF[0]));
    // Subsequent failing re-probes advance along FAILED_REPROBE_BACKOFF (2 m -> 10 m -> 30 m).
    for expected_age in &FAILED_REPROBE_BACKOFF[1..] {
        assert_eq!(fail(&mut state), AfterFailure::Stands { changed: false });
        assert_eq!(state.reprobe_ages().get("codex").copied(), Some(*expected_age));
    }
}
