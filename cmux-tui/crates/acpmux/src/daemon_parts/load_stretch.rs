//! How far a loaded host stretches a stall bound (`daemon/hung_holder.rs` re-exports these). In
//! base so a census below the daemon reads it (RFD 0280).

use std::sync::OnceLock;

/// How far a stall bound stretches on a loaded host: the runnable threads per core (1-minute load
/// over cores), from 1 (at or under one per core, or an unreadable load) up to [`MAX_STRETCH`].
pub(crate) fn load_stretch(load: Option<f64>, cores: usize) -> f64 {
    let Some(load) = load.filter(|l| l.is_finite()) else { return 1.0 };
    (load / cores.max(1) as f64).clamp(1.0, MAX_STRETCH)
}

/// The most a stall bound stretches: 15 s serving becomes 2 min, still well under the 29-minute
/// silent holder this module exists for.
pub(crate) const MAX_STRETCH: f64 = 8.0;

/// [`load_stretch`] on this host now: one `getloadavg`, no process spawned.
pub(crate) fn current_stretch() -> f64 {
    load_stretch(host_load(), host_cores())
}

/// This host's 1-minute load average (`getloadavg`, one sysctl), or None when unreadable.
pub(crate) fn host_load() -> Option<f64> {
    #[cfg(unix)]
    {
        let mut load = [0f64; 1];
        // SAFETY: `load` holds the one sample asked for.
        (unsafe { libc::getloadavg(load.as_mut_ptr(), 1) } == 1).then_some(load[0])
    }
    #[cfg(not(unix))]
    {
        None
    }
}

/// This host's cores, read once.
pub(crate) fn host_cores() -> usize {
    static CORES: OnceLock<usize> = OnceLock::new();
    *CORES
        .get_or_init(|| std::thread::available_parallelism().map_or(1, std::num::NonZeroUsize::get))
}
