//! Whether a `cmux` binary can serve MCP: the carrier every other agent tool server is folded
//! behind (`AgentTools::folded`).

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::{Mutex, OnceLock};
use std::time::{Duration, SystemTime};

/// How long `cmux help mcp` may take before the binary counts as one that cannot serve.
const SERVES_MCP_LIMIT: Duration = Duration::from_secs(5);
/// Cap on cached `(path, size, mtime)` binary probe results so long-lived daemons never grow
/// unbounded across binary upgrades or temporary test paths.
const MAX_SEEN_BINARIES: usize = 64;

type Key = (PathBuf, u64, Option<SystemTime>);

fn record_seen(map: &mut HashMap<Key, bool>, key: Key, serves: bool) {
    if !map.contains_key(&key) && map.len() >= MAX_SEEN_BINARIES {
        map.clear();
    }
    map.insert(key, serves);
}

/// Whether the `cmux` at `path` has `mcp serve` (`cmux help mcp` exits 0). The static
/// `cmux 0.1.0` from install-static.sh has none: listed as the `cmux` server it exits at once,
/// and every server [`super::AgentTools::folded`] put behind it goes with it (the chat shows
/// "cmux: CONNECTION_CLOSED" and has no sessions, sub-session or browser tools). Left out, the
/// other servers stay listed on their own. Asked once per file (path, size, modified time).
pub(super) fn serves_mcp(path: &Path) -> bool {
    static SEEN: OnceLock<Mutex<HashMap<Key, bool>>> = OnceLock::new();
    let Ok(meta) = std::fs::metadata(path) else { return false };
    let key = (path.to_owned(), meta.len(), meta.modified().ok());
    let seen = SEEN.get_or_init(Default::default);
    if let Some(&known) = seen.lock().unwrap_or_else(|e| e.into_inner()).get(&key) {
        return known;
    }
    let serves = probe_serves_mcp(path);
    if !serves {
        tracing::warn!(
            "agent tools: {} has no `mcp serve`; its other servers are listed on their own",
            path.display()
        );
    }
    record_seen(&mut seen.lock().unwrap_or_else(|e| e.into_inner()), key, serves);
    serves
}

fn probe_serves_mcp(path: &Path) -> bool {
    use cmux_process::{Command, Stdio};
    let Ok(mut child) = Command::new(path)
        .args(["help", "mcp"])
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
    else {
        return false;
    };
    // A child still running past the limit is ended when `child` drops.
    child.wait_timeout(SERVES_MCP_LIMIT).ok().flatten().is_some_and(|status| status.success())
}

#[cfg(all(test, acpmux_tests_rest))]
mod tests {
    use super::*;

    #[test]
    fn seen_binary_cache_stays_bounded_under_churn() {
        let mut map = HashMap::new();
        for i in 0..MAX_SEEN_BINARIES.saturating_mul(3) {
            let key = (PathBuf::from(format!("/tmp/cmux-{i}")), i as u64, None);
            record_seen(&mut map, key, (i & 1) == 0);
            assert!(map.len() <= MAX_SEEN_BINARIES);
        }
        // Updating an existing key at full capacity must not clear unrelated entries.
        let mut full = HashMap::new();
        for i in 0..MAX_SEEN_BINARIES {
            let key = (PathBuf::from(format!("/tmp/full-{i}")), i as u64, None);
            record_seen(&mut full, key, true);
        }
        assert_eq!(full.len(), MAX_SEEN_BINARIES);
        record_seen(&mut full, (PathBuf::from("/tmp/full-0"), 0, None), false);
        assert_eq!(full.len(), MAX_SEEN_BINARIES);
        assert_eq!(full.get(&(PathBuf::from("/tmp/full-0"), 0, None)), Some(&false));
    }
}
