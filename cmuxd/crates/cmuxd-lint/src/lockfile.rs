use crate::AuditReport;
use std::collections::BTreeMap;
use std::fs;
use std::path::Path;

/// Direct and core runtime crates that must never appear with duplicate major versions in `Cargo.lock`.
const GUARDED_RUNTIME_CRATES: &[&str] = &[
    "base64",
    "block-buffer",
    "bytes",
    "cpufeatures",
    "crypto-common",
    "digest",
    "libc",
    "serde",
    "serde_json",
    "sha2",
    "snow",
    "tokio",
];

pub(crate) fn audit_lockfile(lock_path: &Path, report: &mut AuditReport) {
    let Ok(txt) = fs::read_to_string(lock_path) else {
        return;
    };
    let mut versions: BTreeMap<String, Vec<String>> = BTreeMap::new();
    for block in txt.split("[[package]]").skip(1) {
        let mut name = None;
        let mut ver = None;
        for line in block.lines() {
            let trimmed = line.trim();
            if let Some(rest) = trimmed.strip_prefix("name = \"") {
                name = rest.strip_suffix('"').map(ToOwned::to_owned);
            } else if let Some(rest) = trimmed.strip_prefix("version = \"") {
                ver = rest.strip_suffix('"').map(ToOwned::to_owned);
            }
            if name.is_some() && ver.is_some() {
                break;
            }
        }
        if let (Some(n), Some(v)) = (name, ver) {
            versions.entry(n).or_default().push(v);
        }
    }

    for &guarded in GUARDED_RUNTIME_CRATES {
        if let Some(vers) = versions.get(guarded)
            && vers.len() > 1
        {
            report.violations.push(format!(
                "Cargo.lock: duplicate versions of runtime crate `{guarded}`: {vers:?}"
            ));
        }
    }
}
