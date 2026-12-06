//! The mock's knobs. It reads only these `CMUX_MOCK_CODEX_*` variables, never Codex's own folder,
//! its sign-in file, an API key or a keychain item: there is nothing to sign in to.
//!
//! - `CMUX_MOCK_CODEX_SPEED`: how much faster than the built-in pacing turns play (default 1.0;
//!   2.0 is twice as fast);
//! - `CMUX_MOCK_CODEX_SEED`: the seed every turn's content follows from (default 1);
//! - `CMUX_MOCK_CODEX_APPROVAL_TIMEOUT_S`: an unanswered approval ends its turn as interrupted
//!   after this many seconds (default: waits as Codex does);
//! - `CMUX_MOCK_CODEX_SCRATCH`: where edited files' before text and the `exec` log are written
//!   (default `$TMPDIR/cmux-mock-codex`).

use std::path::PathBuf;
use std::time::Duration;

/// The variables the mock reads, all of them (`tests/no_credentials.rs` checks the source reads
/// no other).
pub const VARS: [&str; 4] = [
    "CMUX_MOCK_CODEX_SPEED",
    "CMUX_MOCK_CODEX_SEED",
    "CMUX_MOCK_CODEX_APPROVAL_TIMEOUT_S",
    "CMUX_MOCK_CODEX_SCRATCH",
];

#[derive(Clone, Debug)]
pub struct Config {
    pub speed: f64,
    pub seed: u64,
    pub approval_timeout: Option<Duration>,
    pub scratch: PathBuf,
}

impl Default for Config {
    fn default() -> Self {
        Self {
            speed: 1.0,
            seed: 1,
            approval_timeout: None,
            scratch: std::env::temp_dir().join("cmux-mock-codex"),
        }
    }
}

impl Config {
    /// From a lookup (the environment in the binary, a map in tests).
    pub fn from_lookup(var: impl Fn(&str) -> Option<String>) -> Self {
        let d = Self::default();
        Self {
            speed: var(VARS[0])
                .and_then(|v| v.parse::<f64>().ok())
                .filter(|s| *s > 0.0 && s.is_finite())
                .unwrap_or(d.speed),
            seed: var(VARS[1]).and_then(|v| v.parse().ok()).unwrap_or(d.seed),
            approval_timeout: var(VARS[2])
                .and_then(|v| v.parse::<u64>().ok())
                .filter(|s| *s > 0)
                .map(Duration::from_secs),
            scratch: var(VARS[3]).filter(|v| !v.is_empty()).map(PathBuf::from).unwrap_or(d.scratch),
        }
    }

    pub fn from_env() -> Self {
        Self::from_lookup(|k| std::env::var(k).ok())
    }
}
