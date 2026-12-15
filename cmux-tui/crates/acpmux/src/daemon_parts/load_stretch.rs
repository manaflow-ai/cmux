//! How far a busy host stretches a stall bound (`daemon/hung_holder.rs` re-exports these).
//! In base so a census below the daemon reads it (RFD 0280).

/// How far a stall bound stretches on a busy host: 1 up to the overload line, then to
/// [`MAX_STRETCH`] at 100% CPU busy (`gauges::cpu_stretch`); an unread CPU does not stretch it.
pub(crate) fn cpu_stretch(cpu_busy_pct: Option<f64>) -> f64 {
    crate::gauges::cpu_stretch(cpu_busy_pct, MAX_STRETCH)
}

/// The most a stall bound stretches: 15 s serving becomes 2 min, still well under the 29-minute
/// silent holder this module exists for.
pub(crate) const MAX_STRETCH: f64 = 8.0;

/// [`cpu_stretch`] on this host now: the meter's cached CPU, no process spawned.
pub(crate) fn current_stretch() -> f64 {
    cpu_stretch(crate::gauges::host_cpu_busy_pct())
}
