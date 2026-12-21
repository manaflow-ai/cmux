//! Guard against per-commit build-stamp cache busting in core shared Rust
//! library crates.
//!
//! `cmux-build-identity` and `acpmux-build-id` rerun their build scripts on
//! every commit (or whenever `CMUX_TUI_BUILD_COMMIT` / `CMUX_GIT_SHORT_SHA`
//! changes). Any core library crate that depends on them (in `[dependencies]`
//! or `[dev-dependencies]`) or reads a per-commit stamp env var with
//! `option_env!` / `env!` forces Cargo and sccache/kache to recompile that
//! library and everything above it on every single commit.
//!
//! Only leaf binary packages (`cmux-tui`, `acpmux-standalone`, `cmux-relay`,
//! `cmux-browser-host`) and the two stamp crates themselves may bake per-commit
//! stamps at compile time; libraries accept them at runtime via `OnceLock` or
//! parameters.

use std::fs;
use std::path::{Path, PathBuf};

const PER_COMMIT_ENV_VARS: &[&str] = &[
    "CMUX_TUI_BUILD_COMMIT",
    "CMUX_MUX_BUILD_COMMIT",
    "CMUX_TUI_GHOSTTY_COMMIT",
    "CMUX_BUILD_SHA",
    "CMUX_TUI_DISTRIBUTION_VERSION",
    "CMUX_TUI_NPM_BOOTSTRAP_VERSION",
    "CMUX_GIT_SHORT_SHA",
    "ACPMUX_BUILD",
    "ACPMUX_COMMIT_TIME",
    "CMUX_TUI_BUILD_IDENTITY",
    "CMUX_TUI_BUILD_TIME",
];

/// Leaf binary packages allowed to depend directly on the per-commit stamp crates.
const STAMP_DEP_LEAF_CRATES: &[&str] = &["cmux-tui", "acpmux-standalone"];

fn collect_rs_files(dir: &Path, out: &mut Vec<PathBuf>) {
    let Ok(entries) = fs::read_dir(dir) else {
        return;
    };
    for entry in entries {
        let path = entry.unwrap().path();
        let name = path.file_name().unwrap().to_string_lossy();
        if path.is_dir() {
            if name != "target" && name != "vendor" && !name.starts_with('.') {
                collect_rs_files(&path, out);
            }
        } else if name.ends_with(".rs") {
            out.push(path);
        }
    }
}

fn find_stamp_env_reads(source: &str) -> Vec<String> {
    let mut hits = Vec::new();
    for (idx, line) in source.lines().enumerate() {
        let code = match line.find("//") {
            Some(at) if !line[..at].ends_with(':') => &line[..at],
            _ => line,
        };
        if !code.contains("option_env!(") && !code.contains("env!(") {
            continue;
        }
        for var in PER_COMMIT_ENV_VARS {
            let quoted = format!("\"{var}\"");
            if code.contains(&quoted) {
                hits.push(format!("line {}: {var}", idx + 1));
            }
        }
    }
    hits
}

fn manifest_stamp_dep_violations(crate_name: &str, manifest: &str) -> Vec<String> {
    if STAMP_DEP_LEAF_CRATES.contains(&crate_name) {
        return Vec::new();
    }
    let mut violations = Vec::new();
    let mut section = String::new();
    for (idx, raw) in manifest.lines().enumerate() {
        let line = raw.split('#').next().unwrap_or("").trim();
        if line.is_empty() {
            continue;
        }
        if line.starts_with('[') && line.ends_with(']') {
            section = line.to_owned();
            continue;
        }
        let mentions_stamp_crate =
            line.starts_with("cmux-build-identity") || line.starts_with("acpmux-build-id");
        if mentions_stamp_crate {
            // Optional dep behind opt-in features (`acpmux` `build-id`,
            // `cmux-tui-lib` dev-only `hotpatch`) is allowed only in
            // `[dependencies]` with `optional = true`, never in
            // `[dev-dependencies]` or unconditional dependencies.
            let allowed_optional = matches!(crate_name, "acpmux" | "cmux-tui-lib")
                && section.ends_with("dependencies]")
                && !section.contains("dev-dependencies")
                && line.contains("optional = true");
            if !allowed_optional {
                violations
                    .push(format!("{crate_name}/Cargo.toml line {} ({section}): {line}", idx + 1));
            }
        }
        // `windows-thin-exe` builds `cmux_tui.dll` and must stay decoupled from
        // `cmux-build-identity` (the thin exe installs build info at runtime).
        if crate_name == "cmux-tui-lib"
            && section == "[features]"
            && line.starts_with("windows-thin-exe")
            && line.contains("cmux-build-identity")
        {
            violations.push(format!(
                "{crate_name}/Cargo.toml line {} ({section}): windows-thin-exe must not enable cmux-build-identity",
                idx + 1
            ));
        }
    }
    violations
}

#[test]
fn core_library_crates_do_not_depend_on_per_commit_stamp_crates() {
    let crates_dir = Path::new(env!("CARGO_MANIFEST_DIR")).join("..").canonicalize().unwrap();
    let mut violations = Vec::new();
    for entry in fs::read_dir(&crates_dir).unwrap() {
        let path = entry.unwrap().path();
        if !path.is_dir() {
            continue;
        }
        let manifest_path = path.join("Cargo.toml");
        if !manifest_path.is_file() {
            continue;
        }
        let crate_name = path.file_name().unwrap().to_string_lossy().into_owned();
        let manifest = fs::read_to_string(&manifest_path).unwrap();
        violations.extend(manifest_stamp_dep_violations(&crate_name, &manifest));
    }
    assert!(
        violations.is_empty(),
        "core library crates must not depend on per-commit stamp crates:\n{}",
        violations.join("\n")
    );
}

#[test]
fn library_sources_do_not_read_per_commit_stamp_env_vars() {
    let crates_dir = Path::new(env!("CARGO_MANIFEST_DIR")).join("..").canonicalize().unwrap();
    let mut violations = Vec::new();
    for entry in fs::read_dir(&crates_dir).unwrap() {
        let crate_dir = entry.unwrap().path();
        if !crate_dir.is_dir() {
            continue;
        }
        let crate_name = crate_dir.file_name().unwrap().to_string_lossy().into_owned();
        if matches!(crate_name.as_str(), "cmux-build-identity" | "acpmux-build-id") {
            continue;
        }
        let mut files = Vec::new();
        collect_rs_files(&crate_dir.join("src"), &mut files);
        for file in files {
            let rel = file.strip_prefix(&crate_dir).unwrap().to_string_lossy().replace('\\', "/");
            // Leaf binary entry points (`src/bin/*.rs` and binary-only `cmux-relay/src/main.rs`)
            // are the intended place to read per-commit `option_env!` stamps.
            if rel.starts_with("src/bin/") || (crate_name == "cmux-relay" && rel == "src/main.rs") {
                continue;
            }
            let source = fs::read_to_string(&file).unwrap();
            if crate_name == "cmux-tui" && rel == "src/build_identity.rs" {
                // Only `#[cfg(feature = "hotpatch")]` (dev-only single-binary mode)
                // may read per-commit stamps inside `build_identity.rs`; unit tests
                // and `windows-thin-exe` must never be gated into `compiled_in_stamps`.
                assert!(
                    !source.contains(r#"any(test, feature = "hotpatch""#)
                        && !source.contains(r#"feature = "windows-thin-exe""#),
                    "cmux-tui/src/build_identity.rs must restrict compiled-in stamps to #[cfg(feature = \"hotpatch\")] only"
                );
                continue;
            }
            for hit in find_stamp_env_reads(&source) {
                violations.push(format!("{crate_name}/{rel}: {hit}"));
            }
        }
    }
    assert!(
        violations.is_empty(),
        "library sources must not bake per-commit stamp env vars at compile time:\n{}",
        violations.join("\n")
    );
}

#[test]
fn lint_catches_synthetic_violations() {
    let bad_manifest = r#"
[dev-dependencies]
cmux-build-identity.workspace = true
"#;
    assert_eq!(manifest_stamp_dep_violations("cmux-remote", bad_manifest).len(), 1);
    assert_eq!(manifest_stamp_dep_violations("cmux-tui-lib", bad_manifest).len(), 1);
    assert!(manifest_stamp_dep_violations("cmux-tui", bad_manifest).is_empty());

    let bad_source = r#"const SHA: Option<&str> = option_env!("CMUX_TUI_BUILD_COMMIT");"#;
    assert_eq!(find_stamp_env_reads(bad_source), ["line 1: CMUX_TUI_BUILD_COMMIT"]);
    assert!(find_stamp_env_reads(r#"// option_env!("CMUX_TUI_BUILD_COMMIT")"#).is_empty());
}
