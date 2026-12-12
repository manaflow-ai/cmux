use cmuxd_lint::{BudgetConfig, audit_workspace};
use std::path::PathBuf;

fn cmuxd_workspace_root() -> PathBuf {
    let manifest = PathBuf::from(env!("CARGO_MANIFEST_DIR"));
    manifest
        .parent()
        .and_then(|p| p.parent())
        .expect("cmuxd-lint lives under cmuxd/crates/cmuxd-lint")
        .to_path_buf()
}

#[test]
fn enforce_cmuxd_architecture_budgets() {
    let ws = cmuxd_workspace_root();
    let report = audit_workspace(&ws, &BudgetConfig::default());

    assert!(
        !report.crate_loc.is_empty(),
        "expected cmuxd/crates/* to be discovered"
    );
    assert!(
        report.violations.is_empty(),
        "cmuxd architecture budget violations:\n{}",
        report.violations.join("\n")
    );
}

#[test]
fn architecture_rfd_exists() {
    let ws = cmuxd_workspace_root();
    let repo_root = ws.parent().expect("repo root above cmuxd/");
    let rfd = repo_root.join("docs/rfd/cmuxd-v2-microkernel.md");
    let body = std::fs::read_to_string(&rfd)
        .unwrap_or_else(|e| panic!("missing RFD at {}: {e}", rfd.display()));
    assert!(body.contains("cmuxd"), "RFD should document cmuxd v2");
    assert!(
        body.contains("Windows"),
        "RFD should document Windows portability"
    );
    assert!(
        body.contains("Debian"),
        "RFD should document Linux/Debian portability"
    );
    assert!(
        body.contains("macOS"),
        "RFD should document macOS portability"
    );
    assert!(body.len() > 500, "RFD should be substantive");
}

#[test]
fn scanner_catches_synthetic_violations() {
    let tmp = std::env::temp_dir().join(format!("cmuxd_lint_test_{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&tmp);
    let bad_crate = tmp.join("crates/cmuxd-bad");
    std::fs::create_dir_all(bad_crate.join("src")).unwrap();

    // 1. Forbidden clap + ghostty-vt dependency
    std::fs::write(
        bad_crate.join("Cargo.toml"),
        "[package]\nname = \"cmuxd-bad\"\nversion = \"0.1.0\"\n\n[dependencies]\nclap = \"4\"\nghostty-vt-sys = \"0.1\"\n",
    )
    .unwrap();

    // 2. Oversized async fn + oversized #[serde(tag = ...)] enum + inline *_tests.rs + unwrap + #[cfg(test)]
    let mut big_rs = String::from("#[serde(tag = \"op\")]\npub enum Giant {\n");
    for n in 0..35 {
        big_rs.push_str(&format!("    V{n},\n"));
    }
    big_rs.push_str("}\n\npub fn panicky() { let _ = Some(1).unwrap(); }\n");
    big_rs.push_str("#[cfg(test)]\nmod bad_inline {}\n");
    big_rs.push_str("\npub async fn huge_dispatch() {\n");
    for n in 0..160 {
        big_rs.push_str(&format!("    let _x{n} = {n};\n"));
    }
    big_rs.push_str("}\n");
    std::fs::write(bad_crate.join("src/lib.rs"), big_rs).unwrap();
    std::fs::write(bad_crate.join("src/foo_tests.rs"), "pub fn bad() {}\n").unwrap();

    let report = audit_workspace(&tmp, &BudgetConfig::default());
    let _ = std::fs::remove_dir_all(&tmp);

    let joined = report.violations.join("\n");
    assert!(
        joined.contains("ghostty-vt-sys"),
        "missed ghostty dep: {joined}"
    );
    assert!(joined.contains("clap"), "missed clap dep: {joined}");
    assert!(
        joined.contains("foo_tests.rs"),
        "missed inline test file: {joined}"
    );
    assert!(
        joined.contains("Giant"),
        "missed giant tagged enum: {joined}"
    );
    assert!(
        joined.contains("huge_dispatch"),
        "missed huge async fn: {joined}"
    );
    assert!(
        joined.contains("unwrap"),
        "missed prod unwrap violation: {joined}"
    );
    assert!(
        joined.contains("#[cfg(test)]"),
        "missed inline #[cfg(test)] violation: {joined}"
    );
}
