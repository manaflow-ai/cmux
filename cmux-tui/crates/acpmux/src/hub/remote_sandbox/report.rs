//! What the sandbox canary printed: its one report line, and the keeper's word that it planned
//! again (`remote_sandbox.rs` `canary`).

pub(super) type CanaryFields = [Option<i32>; 9];

/// Field/report scans end at the finite captured output; duplicate keys refuse.
pub(super) fn parse_canary_report(text: &str) -> Result<CanaryFields, String> {
    let mut reports = text.lines().filter_map(|line| line.strip_prefix("acpmux-canary "));
    let line = reports.next().ok_or("canary did not report a result")?;
    if reports.next().is_some() {
        return Err("canary reported more than one result".into());
    }
    let mut values = std::collections::BTreeMap::new();
    for word in line.split_whitespace() {
        let (key, value) = word.split_once('=').ok_or("malformed canary field")?;
        if values.insert(key, value).is_some() {
            return Err("canary repeated a field".into());
        }
    }
    Ok([
        "outside",
        "loopback",
        "tmp",
        "unix",
        "git",
        "claude",
        "rename_git",
        "rename_claude",
        "cwd",
    ]
    .map(|key| values.get(key).and_then(|value| value.parse().ok())))
}

/// The `alias=` field of the single report line: 0 only when the probe held.
pub(super) fn parse_canary_alias(text: &str) -> Option<i32> {
    let line = text.lines().find_map(|line| line.strip_prefix("acpmux-canary "))?;
    line.split_whitespace().find_map(|w| w.strip_prefix("alias=")).and_then(|v| v.parse().ok())
}

/// The keeper planned again because a file of the HOME was replaced under it: logs which kind of
/// place, a fixed word, never its name. Reads the finite captured output once.
#[cfg(target_os = "linux")]
pub(super) fn log_replaced(stderr: &[u8]) {
    for line in String::from_utf8_lossy(stderr).lines() {
        if let Some((_, kind)) = line.split_once(crate::linux_sandbox::keeper::REPLACED) {
            tracing::warn!(kind, "remote sandbox: a pinned source was replaced, planned again");
        }
    }
}

/// Whether the keeper gave up because files of the HOME kept changing.
#[cfg(target_os = "linux")]
pub(super) fn kept_changing(stderr: &[u8]) -> bool {
    String::from_utf8_lossy(stderr)
        .lines()
        .any(|line| line.ends_with(crate::linux_sandbox::keeper::KEPT_CHANGING))
}
