//! `cmux app perf doctor --gpu`: the host's GPU busy over the window, sampled once a second.
//!
//! The doctor already reads each process's CPU, memory, wakeups and disk writes; the GPU is
//! the one thing it does not. GPU busy is host-wide (macOS `ioreg`'s IOAccelerator
//! "Device Utilization %"): no per-process GPU number exists without a tracer. Off macOS the
//! section says unavailable.

use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::thread::{Scope, ScopedJoinHandle};
use std::time::{Duration, Instant};

use serde_json::{Value, json};

/// `"Device Utilization %"=N` in `ioreg -r -d 1 -w 0 -c IOAccelerator`; the busiest GPU.
pub(in crate::cli::app) fn parse_gpu(text: &str) -> Option<f64> {
    const KEY: &str = "\"Device Utilization %\"=";
    text.match_indices(KEY)
        .filter_map(|(at, _)| {
            let rest = text.get(at + KEY.len()..)?;
            let end = rest.find(|c: char| !c.is_ascii_digit()).unwrap_or(rest.len());
            rest.get(..end)?.parse::<f64>().ok()
        })
        .reduce(f64::max)
}

fn gpu() -> Option<f64> {
    if !cfg!(target_os = "macos") {
        return None;
    }
    let output = cmux_process::Command::new("ioreg")
        .args(["-r", "-d", "1", "-w", "0", "-c", "IOAccelerator"])
        .output()
        .ok()?;
    parse_gpu(&String::from_utf8_lossy(&output.stdout))
}

/// Samples the GPU every second on its own thread until [`GpuSampler::finish`].
pub(in crate::cli::app) struct GpuSampler<'scope> {
    stop: Arc<AtomicBool>,
    thread: ScopedJoinHandle<'scope, Vec<f64>>,
}

impl<'scope> GpuSampler<'scope> {
    /// The thread belongs to `scope`, which joins it.
    pub fn start<'env>(scope: &'scope Scope<'scope, 'env>) -> Self {
        let stop = Arc::new(AtomicBool::new(false));
        let flag = Arc::clone(&stop);
        let thread = scope.spawn(move || {
            let start = Instant::now();
            let mut samples: Vec<f64> = gpu().into_iter().collect();
            let mut ticks: u64 = 1;
            while !flag.load(Ordering::Acquire) {
                while start.elapsed() < Duration::from_secs(ticks) && !flag.load(Ordering::Acquire)
                {
                    std::thread::sleep(Duration::from_millis(50));
                }
                ticks += 1;
                samples.extend(gpu());
            }
            samples
        });
        Self { stop, thread }
    }

    pub fn finish(self) -> Vec<f64> {
        self.stop.store(true, Ordering::Release);
        self.thread.join().unwrap_or_default()
    }
}

/// The report's `host` section from the GPU samples.
pub(in crate::cli::app) fn section(gpu: &[f64]) -> Value {
    if gpu.is_empty() {
        return json!({ "unavailable": true, "error": "no GPU utilization on this host (macOS ioreg only)" });
    }
    let avg = gpu.iter().sum::<f64>() / gpu.len() as f64;
    let peak = gpu.iter().copied().fold(0.0, f64::max);
    json!({
        "gpu_scope": "host",
        "gpu_samples": gpu.len(),
        "gpu_avg_pct": super::stats::round(avg, 1),
        "gpu_peak_pct": super::stats::round(peak, 1),
    })
}
