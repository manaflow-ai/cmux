//! How busy this host's CPU is, as a percent (user + system; iowait is the disk's, counted apart).
//! Never a load average: it counts every task waiting on a disk or a lock as demand, so it cannot
//! say whether the CPU or the disk is short.

/// One /proc/stat `cpu` line: user, nice, system, idle, iowait, irq, softirq, steal.
pub type Ticks = [u64; 8];

/// CPU busy % and iowait % between two readings, or None when no tick passed.
pub fn split(a: &Ticks, b: &Ticks) -> Option<(f64, f64)> {
    let mut d: Ticks = [0; 8];
    for (slot, (x, y)) in d.iter_mut().zip(a.iter().zip(b)) {
        *slot = y.saturating_sub(*x);
    }
    let [user, nice, system, idle, iowait, irq, softirq, steal] = d;
    let total = [user, nice, system, idle, iowait, irq, softirq, steal]
        .iter()
        .fold(0u64, |s, v| s.saturating_add(*v));
    if total == 0 {
        return None;
    }
    let busy = [user, nice, system, irq, softirq].iter().fold(0u64, |s, v| s.saturating_add(*v));
    Some((busy as f64 * 100.0 / total as f64, iowait as f64 * 100.0 / total as f64))
}

/// The aggregate `cpu` line of a /proc/stat text.
pub fn parse_cpu_line(stat: &str) -> Option<Ticks> {
    let line = stat.lines().find(|l| l.starts_with("cpu "))?;
    let mut t = [0u64; 8];
    let mut it = line.split_whitespace().skip(1);
    for slot in &mut t {
        *slot = it.next()?.parse().ok()?;
    }
    Some(t)
}

/// The Linux reading now (None elsewhere).
pub fn ticks() -> Option<Ticks> {
    std::fs::read_to_string("/proc/stat").ok().and_then(|s| parse_cpu_line(&s))
}

/// CPU busy % from macOS `top -l 2 -n 0` output: 100 minus the idle of its last `CPU usage` line
/// (the second sample covers the interval; the first is since boot).
pub fn parse_top_cpu(out: &str) -> Option<f64> {
    let line = out.lines().rev().find(|l| l.contains("CPU usage:"))?;
    let idle = line.split(',').find(|p| p.contains("idle"))?;
    let pct: f64 = idle
        .split('%')
        .next()?
        .rsplit(|c: char| !(c.is_ascii_digit() || c == '.'))
        .next()?
        .parse()
        .ok()?;
    Some(100.0 - pct)
}

/// The percent of memory free from a /proc/meminfo text (MemAvailable over MemTotal).
pub fn parse_meminfo_free_pct(text: &str) -> Option<u32> {
    let kb = |key: &str| -> Option<u64> {
        text.lines().find(|l| l.starts_with(key))?.split_whitespace().nth(1)?.parse().ok()
    };
    let total = kb("MemTotal:")?;
    let avail = kb("MemAvailable:")?;
    u32::try_from(avail.min(total).saturating_mul(100).checked_div(total)?).ok()
}

/// The percent of memory free now: Linux /proc/meminfo, macOS `sysctl -n kern.memorystatus_level`.
pub fn free_memory_pct() -> Option<u32> {
    if cfg!(target_os = "macos") {
        let out = std::process::Command::new("/usr/sbin/sysctl")
            .args(["-n", "kern.memorystatus_level"])
            .stdin(std::process::Stdio::null())
            .output()
            .ok()?;
        return String::from_utf8_lossy(&out.stdout).trim().parse().ok();
    }
    std::fs::read_to_string("/proc/meminfo").ok().and_then(|s| parse_meminfo_free_pct(&s))
}

/// macOS CPU busy % now: `top -l 2 -n 0 -s 1` (its second sample covers the last second).
pub fn mac_cpu_pct() -> Option<f64> {
    let out = std::process::Command::new("/usr/bin/top")
        .args(["-l", "2", "-n", "0", "-s", "1"])
        .stdin(std::process::Stdio::null())
        .output()
        .ok()?;
    out.status.success().then(|| parse_top_cpu(&String::from_utf8_lossy(&out.stdout))).flatten()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn meminfo_gives_free_percent() {
        let t = "MemTotal:       1000 kB\nMemFree: 10 kB\nMemAvailable:    250 kB\n";
        assert_eq!(parse_meminfo_free_pct(t), Some(25));
        assert_eq!(parse_meminfo_free_pct("MemTotal: 0 kB\nMemAvailable: 0 kB\n"), None);
        assert_eq!(parse_meminfo_free_pct("nothing"), None);
    }

    #[test]
    fn iowait_is_counted_apart_from_cpu() {
        let a = parse_cpu_line("cpu  100 0 100 800 0 0 0 0\ncpu0 1 1 1 1 1 1 1 1\n").unwrap();
        let b = parse_cpu_line("cpu  150 0 150 800 100 0 0 0\n").unwrap();
        // 100 busy ticks and 100 iowait ticks out of 200: CPU 50, iowait 50, and the iowait ticks
        // are not in the busy count.
        let (cpu, io) = split(&a, &b).unwrap();
        assert!((cpu - 50.0).abs() < 1e-9 && (io - 50.0).abs() < 1e-9, "{cpu} {io}");
        let c = parse_cpu_line("cpu  100 0 100 800 300 0 0 0\n").unwrap();
        let (cpu, io) = split(&a, &c).unwrap();
        assert!(cpu.abs() < 1e-9 && (io - 100.0).abs() < 1e-9, "{cpu} {io}");
        assert_eq!(split(&a, &a), None);
    }

    #[test]
    fn top_output_gives_cpu_busy() {
        let out = "Processes: 1\nCPU usage: 40.0% user, 10.0% sys, 50.0% idle\n\nProcesses: 2\nCPU usage: 30.1% user, 9.9% sys, 60.0% idle \n";
        assert!((parse_top_cpu(out).unwrap() - 40.0).abs() < 1e-9);
        assert_eq!(parse_top_cpu("nothing"), None);
    }
}
