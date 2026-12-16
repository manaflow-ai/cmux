//! The busy gate on macOS, which has no /proc/stat: CPU busy % from `top` and the kernel's free-memory
//! level. Never a load average. Linux reads /proc/stat in `mirror::busy`.

/// Free memory % below which background git waits: the RAM is the short resource.
pub(crate) const BUSY_FREE_MEMORY_PCT: u32 = 10;

/// Whether RAM is the short resource (false when unread).
pub(crate) fn short_of_memory(free_pct: Option<u32>) -> bool {
    free_pct.is_some_and(|f| f < BUSY_FREE_MEMORY_PCT)
}

/// One macOS reading: CPU busy % (there is no iowait to read) and free memory %.
type MacReading = (f64, Option<u32>);
type MacBusyState = Option<(std::time::Instant, bool)>;

/// The macOS busy verdict (no /proc/stat there): CPU busy % from `top`, or short of RAM. A call
/// inside `crate::mirror::BUSY_WINDOW` reuses the last verdict, so `top` is not run on every fill.
fn mac_busy_step(
    last: &mut MacBusyState,
    at: std::time::Instant,
    read: &mut dyn FnMut() -> Option<MacReading>,
) -> bool {
    if let Some((then, verdict)) = *last
        && at.duration_since(then) < crate::mirror::BUSY_WINDOW
    {
        return verdict;
    }
    let Some((cpu, free)) = read() else {
        return false;
    };
    let verdict = crate::mirror::is_busy(cpu, 0.0) || short_of_memory(free);
    *last = Some((at, verdict));
    verdict
}

/// The macOS verdict now (false when `top` cannot be read).
pub(crate) fn busy() -> bool {
    use std::sync::Mutex;
    static LAST: Mutex<MacBusyState> = Mutex::new(None);
    let mut last = LAST.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
    mac_busy_step(&mut last, std::time::Instant::now(), &mut || {
        crate::cpu::mac_cpu_pct().map(|c| (c, crate::cpu::free_memory_pct()))
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The Mac has no /proc/stat: its gate reads `top`'s CPU % and the kernel's free-memory level.
    #[test]
    fn a_mac_is_busy_on_cpu_or_on_ram_and_not_when_both_are_fine() {
        use std::time::{Duration, Instant};
        let verdict = |cpu: f64, free: Option<u32>| {
            let mut last: MacBusyState = None;
            mac_busy_step(&mut last, Instant::now(), &mut || Some((cpu, free)))
        };
        assert!(verdict(95.0, Some(60)), "CPU pinned");
        assert!(verdict(20.0, Some(5)), "RAM short");
        assert!(!verdict(20.0, Some(60)), "both fine");
        assert!(!verdict(20.0, None), "RAM unread is not busy");
        assert!(short_of_memory(Some(9)) && !short_of_memory(Some(10)));
        // An unreadable CPU is never busy, and a call inside the window reuses the verdict.
        let mut last: MacBusyState = None;
        assert!(!mac_busy_step(&mut last, Instant::now(), &mut || None));
        let t0 = Instant::now();
        assert!(mac_busy_step(&mut last, t0, &mut || Some((99.0, None))));
        assert!(mac_busy_step(&mut last, t0 + Duration::from_millis(500), &mut || Some((
            1.0, None
        ))));
        assert!(!mac_busy_step(&mut last, t0 + Duration::from_secs(3), &mut || Some((1.0, None))));
    }
}
