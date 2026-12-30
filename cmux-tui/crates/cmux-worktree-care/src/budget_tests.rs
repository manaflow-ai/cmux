use super::*;

const MIN: u64 = 60_000;
const GIB: u64 = 1 << 30;

#[test]
fn a_pass_gives_way_while_asked_and_never_past_its_end() {
    use std::sync::atomic::{AtomicU32, Ordering};
    use std::time::{Duration, Instant};
    let nap = Duration::from_millis(10);
    let held = || true;
    let asked = AtomicU32::new(0);
    let once = || asked.fetch_add(1, Ordering::Relaxed) == 0;
    let far = Instant::now() + Duration::from_secs(60);
    assert_eq!(wait_while(&once, &held, far, nap), 1);
    assert_eq!(asked.load(Ordering::Relaxed), 2);
    // The end is one instant every worker shares: a later waiter gets only what is left.
    let end = Instant::now() + Duration::from_millis(50);
    wait_while(&|| true, &held, end, nap);
    assert!(Instant::now() >= end);
    assert_eq!(wait_while(&|| true, &held, end, nap), 0);
}

#[test]
fn a_waiter_stops_when_the_guard_drops() {
    use std::sync::atomic::{AtomicU32, Ordering};
    use std::time::{Duration, Instant};
    let checks = AtomicU32::new(0);
    let held_twice = || checks.fetch_add(1, Ordering::Relaxed) < 2;
    let far = Instant::now() + Duration::from_secs(60);
    assert_eq!(wait_while(&|| true, &held_twice, far, Duration::from_millis(10)), 2);
}

#[test]
fn a_git_read_gives_way_and_a_dropped_guard_ends_it() {
    use std::sync::atomic::{AtomicU32, Ordering};
    use std::time::{Duration, Instant};
    let _serial = HOOK_TESTS.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
    // Other tests' git reads pass through give_way() too; the short end bounds their wait.
    let asked = std::sync::Arc::new(AtomicU32::new(0));
    let counter = std::sync::Arc::clone(&asked);
    let end = Instant::now() + Duration::from_millis(100);
    let guard = give_way_until(
        move || {
            counter.fetch_add(1, Ordering::Relaxed);
            true
        },
        end,
    );
    let dir = std::env::temp_dir();
    assert!(crate::git::read(&dir, &[], &["--version"]).is_ok());
    assert!(Instant::now() >= end);
    assert!(asked.load(Ordering::Relaxed) >= 1);
    drop(guard);
    let started = Instant::now();
    assert!(crate::git::read(&dir, &[], &["--version"]).is_ok());
    assert!(started.elapsed() < Duration::from_secs(5));
    assert_eq!(give_way(), 0);
}

fn s(at_min: u64, used_gib: u64) -> Sample {
    Sample { at_ms: at_min * MIN, used: used_gib * GIB, total: 100 * GIB }
}

#[test]
fn a_steady_fill_gives_its_rate_and_the_hours_to_each_line() {
    // 1 GiB per hour for 12 h from 50 GiB.
    let samples: Vec<Sample> = (0..13).map(|i| s(i * 60, 50 + i)).collect();
    let now = 12 * 60 * MIN;
    let rate = fill_rate(&samples, now).expect("rate");
    assert!((rate / GIB as f64 - 1.0).abs() < 0.01, "{rate}");
    let f = forecast(&samples, now, 62 * GIB, 100 * GIB);
    let to_target = f.hours_to_target.expect("target");
    assert!((to_target - 13.0).abs() < 0.1, "{to_target}");
    assert!(f.hours_to_critical.expect("critical") > to_target);
}

#[test]
fn a_disk_the_pressure_pass_keeps_level_is_not_filling() {
    // Fills 1 GiB per 30 min; every 3 h a pass frees the 6 GiB again.
    // The running sum of rises read this as 2 GiB/h.
    let samples: Vec<Sample> = (0..25).map(|i| s(i * 30, 60 + i % 6)).collect();
    let rate = fill_rate(&samples, 24 * 30 * MIN).unwrap_or(0.0) / GIB as f64;
    assert!(rate < 0.1, "{rate}");
}

#[test]
fn a_disk_flat_for_the_last_hours_has_no_rate() {
    // Rose 20 GiB in its first 6 h, then flat for 6 h.
    let mut samples: Vec<Sample> = (0..7).map(|i| s(i * 60, 40 + i * 3)).collect();
    samples.extend((7..13).map(|i| s(i * 60, 58)));
    assert_eq!(fill_rate(&samples, 12 * 60 * MIN), None);
}

#[test]
fn too_few_or_too_short_samples_give_no_rate() {
    assert_eq!(fill_rate(&[s(0, 10), s(10, 11)], 20 * MIN), None);
    assert_eq!(fill_rate(&[s(0, 10), s(5, 11), s(10, 12)], 20 * MIN), None);
    // Three points 2 h apart, rising: under 6 h of samples, no rate.
    assert_eq!(fill_rate(&[s(0, 10), s(120, 15), s(240, 20)], 240 * MIN), None);
    assert_eq!(fill_rate(&[], 0), None);
}

#[test]
fn samples_older_than_a_day_are_left_out() {
    let mut samples = vec![s(0, 90), s(10, 10), s(20, 10)];
    samples.extend((0..13).map(|i| s(3000 + i * 30, 20)));
    assert_eq!(fill_rate(&samples, 3360 * MIN), None);
    let mut rising = vec![s(0, 90), s(10, 10)];
    rising.extend((0..13).map(|i| s(3000 + i * 30, 20 + i)));
    let rate = fill_rate(&rising, 3360 * MIN).expect("rate");
    assert!((rate / GIB as f64 - 2.0).abs() < 0.01, "{rate}");
}

#[test]
fn a_disk_over_a_line_is_zero_hours_from_it_and_a_flat_one_never() {
    assert_eq!(hours_until(0.75, 80 * GIB, 100 * GIB, None), Some(0.0));
    assert_eq!(hours_until(0.75, 50 * GIB, 100 * GIB, None), None);
    assert_eq!(hours_until(0.75, 50 * GIB, 100 * GIB, Some(0.0)), None);
    let h = hours_until(0.75, 50 * GIB, 100 * GIB, Some(5.0 * GIB as f64)).expect("hours");
    assert!((h - 5.0).abs() < 1e-9);
}

#[test]
fn passes_come_sooner_from_seventy_percent() {
    assert_eq!(spacing_ms(0.10), 6 * 60 * MIN);
    assert_eq!(spacing_ms(0.699), 6 * 60 * MIN);
    assert_eq!(spacing_ms(0.70), 30 * MIN);
    assert_eq!(spacing_ms(0.799), 30 * MIN);
    assert_eq!(spacing_ms(0.80), 10 * MIN);
    assert_eq!(spacing_ms(0.90), 3 * MIN);
    assert_eq!(Settings::default().pressure(0.69), Pressure::Normal);
    assert_eq!(Settings::default().pressure(0.70), Pressure::High);
    assert_eq!(Settings::default().pressure(0.90), Pressure::Critical);
}

fn forecast_in(hours: Option<f64>) -> Forecast {
    Forecast {
        fill_bytes_per_hour: hours.map(|_| 1.0),
        hours_to_target: hours,
        hours_to_critical: None,
        samples: 10,
    }
}

#[test]
fn a_predicted_crossing_within_the_interval_is_pressure_now() {
    let settings = Settings::default();
    // 60% used: the next look is 6 h away; a crossing in 2 h is acted on now.
    let soon = plan(&settings, 0.60, &forecast_in(Some(2.0)));
    assert!(soon.predicted && !soon.over_budget);
    assert_eq!(soon.pressure, Pressure::High);
    assert!(soon.budget_pressure());
    assert_eq!(soon.spacing_ms, 30 * MIN);
    let later = plan(&settings, 0.60, &forecast_in(Some(7.0)));
    assert!(!later.predicted);
    assert_eq!(later.pressure, Pressure::Normal);
    assert!(!later.budget_pressure());
    let flat = plan(&settings, 0.60, &forecast_in(None));
    assert!(!flat.predicted);
}

#[test]
fn an_automatic_pass_waits_while_the_host_is_past_its_cores_until_the_disk_is_critical() {
    // 87% used at load 73 on 15 cores (2026-12-04): the pass waits.
    assert!(waits_for_load(true, 0.87));
    // The same disk on a quiet host: it runs.
    assert!(!waits_for_load(false, 0.87));
    // From 90% the disk comes first, whatever the load.
    assert!(!waits_for_load(true, 0.90));
    assert!(!waits_for_load(true, 0.97));
}

#[test]
fn over_the_budget_is_pressure_and_under_seventy_is_not() {
    let settings = Settings::default();
    assert!(plan(&settings, 0.76, &forecast_in(None)).over_budget);
    assert!(plan(&settings, 0.72, &forecast_in(None)).budget_pressure());
    assert!(!plan(&settings, 0.50, &forecast_in(None)).budget_pressure());
}

#[test]
fn a_projection_stops_once_it_is_under_the_line() {
    let mut p = Projection::new(80 * GIB, 100 * GIB, 0.70);
    assert!(!p.done());
    p.add(5 * GIB);
    assert!(!p.done(), "{}", p.fraction());
    p.add(6 * GIB);
    assert!(p.done(), "{}", p.fraction());
    assert!(Projection::new(10, 0, 0.7).fraction() == 0.0);
}

#[test]
fn the_ring_file_is_bounded_and_skips_same_minute_samples() {
    let dir = crate::store::care_tests::scratch("budget-ring");
    let samples = Samples::in_dir(&dir);
    for i in 0..(2 * MAX_SAMPLES as u64 + 10) {
        samples.record(Sample { at_ms: i * 2 * MIN, used: i, total: 1000 }).expect("record");
    }
    let loaded = samples.load();
    assert!(loaded.len() <= 2 * MAX_SAMPLES, "{}", loaded.len());
    assert!(loaded.len() >= MAX_SAMPLES);
    assert_eq!(loaded.last().map(|s| s.used), Some(2 * MAX_SAMPLES as u64 + 9));
    let before = loaded.len();
    let last = loaded.last().copied().expect("last");
    samples.record(Sample { at_ms: last.at_ms + 1000, ..last }).expect("record");
    assert_eq!(samples.load().len(), before);
}

#[test]
fn slope_matches_two_vec_reference_and_handles_edges() {
    fn ref_slope(samples: &[Sample], start: u64, end: u64, min_span_ms: u64) -> Option<f64> {
        let window: Vec<&Sample> =
            samples.iter().filter(|s| s.at_ms >= start && s.at_ms <= end).collect();
        let (first, last) = (window.first()?, window.last()?);
        if window.len() < MIN_SAMPLES || last.at_ms.saturating_sub(first.at_ms) < min_span_ms {
            return None;
        }
        let points: Vec<(f64, f64)> = window
            .iter()
            .map(|s| (s.at_ms.saturating_sub(first.at_ms) as f64 / HOUR_MS as f64, s.used as f64))
            .collect();
        let n = points.len() as f64;
        let mean_x = points.iter().map(|p| p.0).sum::<f64>() / n;
        let mean_y = points.iter().map(|p| p.1).sum::<f64>() / n;
        let variance: f64 = points.iter().map(|p| (p.0 - mean_x).powi(2)).sum();
        if variance <= f64::EPSILON {
            return None;
        }
        let covariance: f64 = points.iter().map(|p| (p.0 - mean_x) * (p.1 - mean_y)).sum();
        Some(covariance / variance)
    }

    let samples: Vec<Sample> = (0..120u64)
        .map(|i| Sample {
            at_ms: 1_000_000 + i * 240_000,
            used: 50_000_000_000 + i * 31_000_000 + (i % 5) * 1_000_000,
            total: 500_000_000_000,
        })
        .collect();
    let now = samples.last().unwrap().at_ms;
    let start = now.saturating_sub(WINDOW_MS);
    let expected = ref_slope(&samples, start, now, MIN_SPAN_MS);
    assert!(expected.is_some());
    assert_eq!(slope(&samples, start, now, MIN_SPAN_MS), expected);
    assert_eq!(slope(&samples[..2], 0, now, 0), None);
    assert_eq!(slope(&[], 0, now, 0), None);
}

#[test]
fn byte_parsers_and_dedup_lsof_preserve_edge_semantics() {
    let dir = tempfile::tempdir().unwrap();
    let skipped_file = dir.path().join("present.txt");
    std::fs::write(&skipped_file, b"ok").unwrap();

    // Normal H entries are skipped; lowercase tag flags assume-unchanged; S flags skip-worktree only if file exists.
    assert_eq!(
        crate::inventory_facts::find_hidden_change(dir.path(), b"H a.rs\0H b.rs\0S absent.txt\0"),
        None
    );
    assert_eq!(
        crate::inventory_facts::find_hidden_change(dir.path(), b"H a.rs\0h secret.rs\0"),
        Some("secret.rs is marked assume-unchanged".to_owned())
    );
    assert_eq!(
        crate::inventory_facts::find_hidden_change(dir.path(), b"H a.rs\0S present.txt\0"),
        Some("present.txt is marked skip-worktree".to_owned())
    );

    // Gitlink stage parser extracts only mode 160000 paths.
    let stage = b"100644 0123456789abcdef0123456789abcdef01234567 0\ta.rs\x00160000 0123456789abcdef0123456789abcdef01234567 0\tsub/mod\0";
    assert_eq!(crate::inventory_facts::parse_gitlink_paths(stage), vec!["sub/mod".to_owned()]);

    // Porcelain worktree parser handles detached HEAD, bare, locked, prunable, and branch refs.
    let wt = b"worktree /tmp/wt1\0HEAD 0123456789abcdef0123456789abcdef01234567\0branch refs/heads/main\0locked reason\0\0worktree /tmp/wt2\0bare\0prunable gone\0";
    let parsed = crate::inventory_facts::parse_worktree_list(wt);
    assert_eq!(parsed.len(), 2);
    assert_eq!(parsed[0].branch.as_deref(), Some("main"));
    assert!(parsed[0].locked && !parsed[0].bare);
    assert!(parsed[1].bare && parsed[1].prunable);

    // Duplicate lsof paths keep the first non-self pid without losing entries.
    let lsof = "p10\nn/tmp/a\np20\nn/tmp/a\nn/tmp/b\np30\nn/tmp/a\n";
    let pids = crate::procs::parse_lsof_pids(lsof, 10);
    assert_eq!(pids.get(Path::new("/tmp/a")), Some(&20));
    assert_eq!(pids.get(Path::new("/tmp/b")), Some(&20));
    let files = crate::procs::parse_lsof(lsof, 10);
    assert_eq!(files.len(), 2);
}
