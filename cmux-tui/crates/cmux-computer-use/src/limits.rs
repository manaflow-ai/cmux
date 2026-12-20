//! Shared numeric bounds referenced by both the tool catalog (`tools`) and the engine runtime.

use std::time::Duration;

/// Longest wait a caller may ask for on a window lease (`leases::MAX_WAIT`).
pub const LEASE_MAX_WAIT: Duration = Duration::from_secs(120);

/// Longest recording duration in seconds (`record::MAX_SECONDS`).
pub const RECORD_MAX_SECONDS: f64 = 1800.0;
/// Maximum frames per second for a recording (`record::MAX_FPS`).
pub const RECORD_MAX_FPS: u32 = 30;
/// Minimum long-edge pixel bound for a recording (`record::MIN_MAX_EDGE`).
pub const RECORD_MIN_MAX_EDGE: u32 = 320;
/// Maximum long-edge pixel bound for a recording (`record::MAX_MAX_EDGE`).
pub const RECORD_MAX_MAX_EDGE: u32 = 3840;

/// Maximum actions in one `batch` call (`engine::BATCH_MAX`).
pub const BATCH_MAX: usize = 20;
