//! One stderr line per take-over phase, with the wall clock in ms, so a
//! slow take-over shows which phase it was (`handoff_gap_path4`'s JSON
//! reads them): `cmux-tui: takeover-phase NAME UNIX_MS`.

/// Print that `phase` was reached now.
pub(in crate::server) fn mark(phase: &str) {
    let ms = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_or(0, |since| since.as_millis());
    eprintln!("cmux-tui: takeover-phase {phase} {ms}");
}
