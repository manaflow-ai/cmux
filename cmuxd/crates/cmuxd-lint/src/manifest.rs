use crate::AuditReport;
use std::fs;
use std::path::Path;

pub(crate) fn audit_crate_manifest(
    crate_name: &str,
    manifest_path: &Path,
    report: &mut AuditReport,
) {
    let Ok(toml) = fs::read_to_string(manifest_path) else {
        report
            .violations
            .push(format!("cannot read {}", manifest_path.display()));
        return;
    };

    let deps = extract_dependency_entries(&toml);

    // 1. Zero ghostty-vt / ghostty-vt-sys outside cmuxd-term.
    if crate_name != "cmuxd-term" {
        for (dep, _) in &deps {
            if dep == "ghostty-vt" || dep == "ghostty-vt-sys" {
                report.violations.push(format!(
                    "{crate_name}: forbidden dependency `{dep}` (only allowed in cmuxd-term)"
                ));
            }
        }
    }

    // 2. Zero clap anywhere in cmuxd v2 workspace (schema-driven CLI).
    for (dep, _) in &deps {
        if dep == "clap" || dep.starts_with("clap_") {
            report.violations.push(format!(
                "{crate_name}: forbidden dependency `{dep}` (clap derive bloat banned in cmuxd v2)"
            ));
        }
    }

    // 3. Zero tokio in pure deterministic core crates.
    if matches!(crate_name, "cmuxd-proto" | "cmuxd-kernel") {
        for (dep, _) in &deps {
            if dep == "tokio" || dep.starts_with("tokio-") {
                report.violations.push(format!(
                    "{crate_name}: pure crate must not depend on `{dep}`"
                ));
            }
        }
    }

    // 4. Zero syn / proc-macro derive bloat in cmuxd-proto.
    if crate_name == "cmuxd-proto" {
        for (dep, rhs) in &deps {
            if dep == "syn" || dep == "serde_derive" || dep == "proc-macro2" || dep == "quote" {
                report.violations.push(format!(
                    "{crate_name}: forbidden proc-macro dependency `{dep}` in cmuxd-proto"
                ));
            }
            if dep == "serde" && rhs.contains("derive") {
                report.violations.push(format!(
                    "{crate_name}: `serde` derive feature forbidden in cmuxd-proto (zero syn bloat)"
                ));
            }
        }
    }

    // 5. Zero build-id crates in core library crates.
    if matches!(
        crate_name,
        "cmuxd-proto" | "cmuxd-rpc" | "cmuxd-kernel" | "cmuxd-term" | "cmuxd-agent" | "cmuxd-net"
    ) {
        for (dep, _) in &deps {
            if dep.contains("build-id") || dep.contains("build-identity") {
                report.violations.push(format!(
                    "{crate_name}: core crate must not depend on build-id crate `{dep}`"
                ));
            }
        }
    }
}

fn extract_dependency_entries(toml: &str) -> Vec<(String, String)> {
    let mut deps = Vec::new();
    let mut in_deps = false;
    for raw in toml.lines() {
        let line = raw.split('#').next().unwrap_or("").trim();
        if line.is_empty() {
            continue;
        }
        if line.starts_with('[') && line.ends_with(']') {
            let section = &line[1..line.len() - 1];
            in_deps = section == "dependencies"
                || section == "build-dependencies"
                || section.ends_with(".dependencies")
                || section.ends_with(".build-dependencies");
            continue;
        }
        if in_deps && let Some((lhs, rhs)) = line.split_once('=') {
            let name = lhs.trim().trim_matches('"').trim_matches('\'');
            let base = name.split('.').next().unwrap_or(name);
            if !base.is_empty() {
                deps.push((base.to_string(), rhs.trim().to_string()));
            }
        }
    }
    deps
}
