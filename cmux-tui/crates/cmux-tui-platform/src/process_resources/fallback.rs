//! Fallback process-resource sampler for platforms without process-tree reads.

/// Reads only `pid` already (no process scan here).
pub(super) fn sample_process(pid: u32) -> Option<ProcessSample> {
    Sampler::new().sample(pid)
}

pub(super) fn parent_process(_pid: u32) -> Option<u32> {
    None
}

use std::sync::OnceLock;
use std::time::Instant;

use super::ProcessSample;

pub(super) fn monotonic_now_ns() -> u64 {
    static EPOCH: OnceLock<Instant> = OnceLock::new();
    let elapsed = EPOCH.get_or_init(Instant::now).elapsed().as_nanos();
    u64::try_from(elapsed).unwrap_or(u64::MAX)
}

/// Process trees are not read on this platform: every terminal reports
/// no processes and no host.
pub(super) struct Sampler;

impl Sampler {
    pub(super) fn new() -> Self {
        Self
    }

    pub(super) fn children(&self, _pid: u32) -> Vec<u32> {
        Vec::new()
    }

    pub(super) fn parent(&self, _pid: u32) -> Option<u32> {
        None
    }

    pub(super) fn sample(&self, _pid: u32) -> Option<ProcessSample> {
        None
    }

    pub(super) fn runs_own_executable(&self, _pid: u32) -> bool {
        false
    }
}
