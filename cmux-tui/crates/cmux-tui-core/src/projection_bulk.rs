//! A projection's background bulk copy as this daemon runs it: whether it is on, the thread it
//! runs on (at the mount, and again when the Mac dials back after its absence stopped the copy),
//! and the line logged when it ends.

/// How often a copy stopped by an away Mac looks whether the Mac answers again.
#[cfg_attr(not(target_os = "linux"), allow(dead_code))]
const BACK_EVERY: std::time::Duration = std::time::Duration::from_secs(2);

/// How long it keeps looking: past this only a new stream from the Mac resumes the copy.
#[cfg_attr(not(target_os = "linux"), allow(dead_code))]
const BACK_WATCH: std::time::Duration = std::time::Duration::from_secs(24 * 60 * 60);

/// Runs projection `named`'s background bulk copy on a thread of its own, at low priority, and
/// logs how it ended. Started at the mount, and again when the Mac dials back after the copy
/// stopped for its absence ([`cmux_projection::overlay::Overlay::bulk_resume_after_away`]). A
/// copy the Mac's absence stopped stays on its thread and goes on when `link` answers again: a
/// Mac that slept with its stream up dials nothing new.
#[cfg(target_os = "linux")]
pub(super) fn spawn_bulk_copy(
    copying: std::sync::Arc<cmux_projection::overlay::Overlay>,
    link: std::sync::Arc<cmux_projection::link::Link>,
    named: String,
) {
    let _ = std::thread::Builder::new().name("projection-bulk-copy".into()).spawn(move || {
        cmux_projection::overlay::bulk::lower_priority();
        loop {
            let started = std::time::Instant::now();
            let report = copying.bulk_copy(
                &cmux_projection::overlay::bulk::BulkOptions::default(),
                &std::sync::atomic::AtomicBool::new(false),
            );
            eprintln!(
                "cmux projection: bulk copy of {named}: {}",
                bulk_copy_line(&report, started.elapsed())
            );
            let back = report.away
                && back_within(BACK_WATCH, BACK_EVERY, &|| {
                    if std::sync::Arc::strong_count(&copying) == 1 {
                        return Some(false);
                    }
                    (link.attached() && !link.stalled()).then(|| copying.bulk_resume_after_away())
                });
            if !back {
                return;
            }
        }
    });
}

/// Waits up to `watch`, asking `back` every `every`, for a copy the Mac's absence stopped to have
/// its Mac again. `back` answers `None` while the Mac is away, and once it is not, whether this
/// copy is the one to go on: false when the projection is gone or a new stream resumed the copy.
#[cfg_attr(not(target_os = "linux"), allow(dead_code))]
pub(super) fn back_within(
    watch: std::time::Duration,
    every: std::time::Duration,
    back: &dyn Fn() -> Option<bool>,
) -> bool {
    let until = std::time::Instant::now() + watch;
    while std::time::Instant::now() < until {
        std::thread::sleep(every);
        if let Some(resume) = back() {
            return resume;
        }
    }
    false
}

/// Whether a projected start copies the rest of its tree behind the mount: on unless
/// `CMUX_PROJECTION_BULK_COPY` is `0`, `false` or `off`.
#[cfg_attr(not(target_os = "linux"), allow(dead_code))]
pub(super) fn bulk_copy_enabled(value: Option<&std::ffi::OsStr>) -> bool {
    !value.is_some_and(|value| {
        let value = value.to_string_lossy();
        ["0", "false", "off"].iter().any(|off| value.eq_ignore_ascii_case(off))
    })
}

/// The log line of a finished bulk copy: what it moved, how long it took, and why it ended.
#[cfg_attr(not(target_os = "linux"), allow(dead_code))]
pub(super) fn bulk_copy_line(
    report: &cmux_projection::overlay::bulk::BulkReport,
    took: std::time::Duration,
) -> String {
    let ended = if report.complete {
        "complete"
    } else if report.away {
        "stopped: the Mac went away"
    } else if report.capped {
        "stopped: the copy's share of the disk is full; the rest is read on demand"
    } else if report.full {
        "stopped: the rest does not fit the cache"
    } else {
        "stopped: no disk cache, or a fetch failed"
    };
    format!(
        "{ended}; {} files, {} bytes in {} requests, {} ms",
        report.files,
        report.bytes,
        report.requests,
        took.as_millis()
    )
}

#[cfg(test)]
mod tests {
    use super::back_within;
    use std::cell::Cell;
    use std::time::Duration;

    #[test]
    fn a_copy_stopped_by_an_away_mac_goes_on_when_the_mac_answers_again() {
        let asked = Cell::new(0);
        let back = back_within(Duration::from_secs(30), Duration::from_millis(1), &|| {
            asked.set(asked.get() + 1);
            (asked.get() == 3).then_some(true)
        });
        assert!(back);
        assert_eq!(asked.get(), 3);
    }

    #[test]
    fn a_copy_a_new_stream_resumed_or_whose_projection_is_gone_ends() {
        assert!(!back_within(Duration::from_secs(30), Duration::from_millis(1), &|| Some(false)));
    }

    #[test]
    fn the_watch_for_an_away_mac_ends() {
        assert!(!back_within(Duration::from_millis(20), Duration::from_millis(1), &|| None));
    }
}
