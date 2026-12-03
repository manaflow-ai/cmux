//! An opt-in placement deny list: hosts that take no placed work now. Off unless a person turns it
//! on by naming a JSON file (`ACPMUX_PLACEMENT_DENY_FILE`); with no such setting nothing is
//! refused and no file is read. The file holds `{"paused": true, "deadline": "<RFC 3339>",
//! "hosts": ["glob", ...]}`: while `paused` is true, before `deadline`, `hosts` (globs on a
//! host's first label) lists the hosts that still take work, and every other host is refused as a
//! place to put a chat (a wake or a rebalance moved chats onto a host that then errored them). A
//! list with no `hosts`, no valid deadline or an unreadable file refuses no host.

use serde_json::Value;
use std::path::PathBuf;

/// Names the file to read. Unset or empty: the list is off.
pub const PATH_ENV: &str = "ACPMUX_PLACEMENT_DENY_FILE";

fn path() -> Option<PathBuf> {
    std::env::var_os(PATH_ENV).filter(|p| !p.is_empty()).map(Into::into)
}

/// The list in `cfg` at `now_ms`: the globs of the hosts still running, when it is in force.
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

/// Whether the list `cfg` refuses `host` at `now_ms`: in force, and `host` matches none of the
/// hosts it still runs.
pub(crate) fn refuses_in(cfg: &Value, host: &str, now_ms: i64) -> bool {
    let Some(running) = running_hosts(cfg, now_ms) else { return false };
    let name = host.trim().to_ascii_lowercase();
    let name = name.split('.').next().unwrap_or_default();
    !name.is_empty() && !running.iter().any(|g| glob(g, name))
}

/// Whether the deny list refuses `host` now.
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
               "hosts": ["alpha", "beta-blue", "gamma9"]})
    }
    const NOW: i64 = 1_796_000_000_000; // 2026-11-30
    const LATER: &str = "2026-12-05T04:54:50+00:00";

    #[test]
    fn a_pause_refuses_every_host_it_does_not_run() {
        let c = cfg(true, LATER);
        assert!(refuses_in(&c, "scw-1", NOW));
        assert!(refuses_in(&c, "Other-Blue.local", NOW));
        assert!(!refuses_in(&c, "gamma9", NOW));
        assert!(!refuses_in(&c, "gamma9.tail1234.ts.net", NOW));
    }

    #[test]
    fn no_pause_a_lapsed_one_or_no_host_list_refuses_nothing() {
        assert!(!refuses_in(&cfg(false, LATER), "scw-1", NOW));
        assert!(!refuses_in(&cfg(true, "2026-11-01T00:00:00+00:00"), "scw-1", NOW));
        assert!(!refuses_in(&json!({"paused": true, "deadline": LATER}), "scw-1", NOW));
        assert!(!refuses_in(&json!({"paused": true, "hosts": ["a"]}), "scw-1", NOW));
    }

    #[test]
    fn host_globs_match_as_written() {
        let c = json!({"paused": true, "deadline": LATER, "hosts": ["gam*", "*-blue"]});
        assert!(!refuses_in(&c, "gamma16", NOW));
        assert!(!refuses_in(&c, "beta-blue", NOW));
        assert!(refuses_in(&c, "scw-1", NOW));
    }
}
