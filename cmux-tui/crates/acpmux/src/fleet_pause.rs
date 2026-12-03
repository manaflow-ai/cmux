//! The fleet pause as a host list: which hosts take no placed work now. The pause is the fleet
//! tools' `machines/fleet-pause.json` (leo-workspace `tools/fleet_pause.py`, `host_paused`), which
//! a host already has beside its fleet registry (the registry's folder, or `FLEET_PAUSE` when
//! set). While `paused` is true, before its `deadline`, and `hosts` (globs on a host's first
//! label) lists the hosts still running, every other host is refused as a place to put a chat:
//! a wake or a rebalance moved chats onto a paused Cloud host that then errored them (a session
//! pinned to one host moved to a paused one because that host was past its cap, 2026-12-03).
//! A pause with no `hosts` list, no valid deadline or an unreadable file refuses no host, as the
//! Python reading does.

use serde_json::Value;
use std::path::PathBuf;

/// Names the file to read instead of the one beside the registry.
pub const PATH_ENV: &str = "FLEET_PAUSE";
const FILE: &str = "fleet-pause.json";

fn path() -> Option<PathBuf> {
    if let Some(p) = std::env::var_os(PATH_ENV).filter(|p| !p.is_empty()) {
        return Some(p.into());
    }
    let (registry, _) = crate::hub::admission::registry_source();
    registry.parent().filter(|d| !d.as_os_str().is_empty()).map(|d| d.join(FILE))
}

/// The pause in `cfg` at `now_ms`: the globs of the hosts still running, when it is in force.
pub(crate) fn running_hosts(cfg: &Value, now_ms: i64) -> Option<Vec<String>> {
    if cfg.get("paused").and_then(Value::as_bool) != Some(true) {
        return None;
    }
    let deadline = chrono::DateTime::parse_from_rfc3339(cfg.get("deadline")?.as_str()?).ok()?;
    if deadline.timestamp_millis() <= now_ms {
        return None;
    }
    let hosts: Vec<String> = cfg
        .get("hosts")?
        .as_array()?
        .iter()
        .filter_map(|h| h.as_str().map(|h| h.trim().to_ascii_lowercase()))
        .collect();
    (!hosts.is_empty()).then_some(hosts)
}

/// Whether `name` matches the glob `pat` (`*` any run of characters).
fn glob(pat: &str, name: &str) -> bool {
    match pat.split_once('*') {
        None => pat == name,
        Some((head, rest)) => {
            let Some(tail) = name.strip_prefix(head) else { return false };
            (0..=tail.len()).filter(|i| tail.is_char_boundary(*i)).any(|i| glob(rest, &tail[i..]))
        }
    }
}

/// Whether the pause `cfg` refuses `host` at `now_ms`: in force, and `host` matches none of the
/// hosts it still runs.
pub(crate) fn refuses_in(cfg: &Value, host: &str, now_ms: i64) -> bool {
    let Some(running) = running_hosts(cfg, now_ms) else { return false };
    let name = host.trim().to_ascii_lowercase();
    let name = name.split('.').next().unwrap_or_default();
    !name.is_empty() && !running.iter().any(|g| glob(g, name))
}

/// Whether the fleet pause on this host refuses `host` now.
pub fn refuses(host: &str) -> bool {
    let Some(path) = path() else { return false };
    let Ok(text) = std::fs::read_to_string(path) else { return false };
    let Ok(cfg) = serde_json::from_str::<Value>(&text) else { return false };
    refuses_in(&cfg, host, crate::store::now_ms() as i64)
}

#[cfg(all(test, acpmux_tests_hub))]
mod tests {
    use super::*;
    use serde_json::json;

    fn cfg(paused: bool, deadline: &str) -> Value {
        json!({"paused": paused, "deadline": deadline,
               "hosts": ["cosmic-gray", "air-blue", "cmux34"]})
    }
    const NOW: i64 = 1_796_000_000_000; // 2026-11-30
    const LATER: &str = "2026-12-05T04:54:50+00:00";

    #[test]
    fn a_pause_refuses_every_host_it_does_not_run() {
        let c = cfg(true, LATER);
        assert!(refuses_in(&c, "scw-1", NOW));
        assert!(refuses_in(&c, "Huge-Blue.local", NOW));
        assert!(!refuses_in(&c, "cmux34", NOW));
        assert!(!refuses_in(&c, "cmux34.tail1234.ts.net", NOW));
    }

    #[test]
    fn no_pause_a_lapsed_one_or_no_host_list_refuses_nothing() {
        assert!(!refuses_in(&cfg(false, LATER), "scw-1", NOW));
        assert!(!refuses_in(&cfg(true, "2026-11-01T00:00:00+00:00"), "scw-1", NOW));
        assert!(!refuses_in(&json!({"paused": true, "deadline": LATER}), "scw-1", NOW));
        assert!(!refuses_in(&json!({"paused": true, "hosts": ["a"]}), "scw-1", NOW));
    }

    #[test]
    fn host_globs_match_as_the_python_reading_does() {
        let c = json!({"paused": true, "deadline": LATER, "hosts": ["cmux*", "*-blue"]});
        assert!(!refuses_in(&c, "cmux16", NOW));
        assert!(!refuses_in(&c, "air-blue", NOW));
        assert!(refuses_in(&c, "scw-1", NOW));
    }
}
