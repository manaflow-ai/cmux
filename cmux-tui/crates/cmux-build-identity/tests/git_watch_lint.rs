//! Detector: no cmux-tui build script watches a Git file whose bytes are not
//! the ref state. logs/ (reflogs) carry wall-clock times, so a fresh clone of
//! the same commit has different bytes and a restored target/ reran
//! acpmux-build-id and relinked acpmux (133 s instead of about 1 s); index is
//! rewritten by every `git status` stat refresh; FETCH_HEAD and ORIG_HEAD move
//! on fetches and resets that change no source. Watch HEAD, packed-refs and
//! the branch's loose ref (or its directory when the ref is packed) instead.

use std::fs;
use std::path::{Path, PathBuf};

/// A path a build script may not hand Git (`--git-path`) or Cargo.
fn is_volatile_git_path(literal: &str) -> bool {
    let literal = literal.trim_start_matches(".git/");
    literal.starts_with("logs/")
        || literal.contains("/logs/")
        || literal == "logs"
        || literal == "index"
        || literal.ends_with("/index")
        || literal.contains("FETCH_HEAD")
        || literal.contains("ORIG_HEAD")
}

/// The string literals of `source` outside `//` comments (a plain split on
/// quotes: enough for build scripts, which hold no raw strings with quotes).
fn string_literals(source: &str) -> Vec<String> {
    let mut literals = Vec::new();
    for line in source.lines() {
        let code = match line.find("//") {
            Some(at) if !line[..at].ends_with(':') => &line[..at],
            _ => line,
        };
        literals.extend(code.split('"').skip(1).step_by(2).map(str::to_owned));
    }
    literals
}

/// Whether the script reads Git's own directory (as opposed to running
/// `git checkout FETCH_HEAD` on a vendored checkout).
fn reads_git_dir(literals: &[String]) -> bool {
    literals.iter().any(|literal| {
        matches!(literal.as_str(), "--git-path" | "--git-dir" | "--git-common-dir")
            || literal.contains(".git/")
    })
}

fn violations(source: &str) -> Vec<String> {
    let literals = string_literals(source);
    if !reads_git_dir(&literals) {
        return Vec::new();
    }
    literals.into_iter().filter(|literal| is_volatile_git_path(literal)).collect()
}

fn build_scripts(dir: &Path, found: &mut Vec<PathBuf>) {
    for entry in fs::read_dir(dir).unwrap() {
        let path = entry.unwrap().path();
        let name = path.file_name().unwrap().to_string_lossy().into_owned();
        if path.is_dir() {
            if name != "target" && name != "vendor" && !name.starts_with('.') {
                build_scripts(&path, found);
            }
        } else if name == "build.rs"
            || name == "build_support.rs"
            || (name.ends_with(".rs") && dir.ends_with("build-support"))
        {
            found.push(path);
        }
    }
}

#[test]
fn no_build_script_watches_a_volatile_git_file() {
    let workspace = Path::new(env!("CARGO_MANIFEST_DIR")).join("../..").canonicalize().unwrap();
    let mut scripts = Vec::new();
    build_scripts(&workspace.join("crates"), &mut scripts);
    build_scripts(&workspace.join("build-support"), &mut scripts);
    for crate_name in ["acpmux-build-id", "cmux-build-identity"] {
        assert!(
            scripts.iter().any(|path| path.ends_with(format!("{crate_name}/build.rs"))),
            "the lint did not reach {crate_name}/build.rs: {scripts:?}"
        );
    }
    let mut found = Vec::new();
    for script in &scripts {
        for literal in violations(&fs::read_to_string(script).unwrap()) {
            found.push(format!("{}: \"{literal}\"", script.display()));
        }
    }
    assert!(
        found.is_empty(),
        "build scripts watch Git files whose bytes differ between clones of one commit \
         or change without a ref move (watch HEAD, packed-refs and the branch ref):\n{}",
        found.join("\n")
    );
}

#[test]
fn the_lint_flags_the_reflog_watch_it_replaced() {
    let before = r#"
    let mut git_paths = vec!["HEAD".to_owned(), "packed-refs".to_owned(), "logs/HEAD".to_owned()];
    git(&["rev-parse", "--path-format=absolute", "--git-path", path]);
    "#;
    assert_eq!(violations(before), ["logs/HEAD"]);
    assert_eq!(violations(r#"track_git_path(dir, "index"); git(&["--git-path", p]);"#), ["index"]);
    assert_eq!(
        violations(r#"let p = ".git/logs/refs/heads/main";"#),
        [".git/logs/refs/heads/main"]
    );
    // A vendored checkout's FETCH_HEAD is not a watch.
    assert!(violations(r#"git(&["checkout", "-q", "FETCH_HEAD"]);"#).is_empty());
    // Comments are not code.
    assert!(violations("// not \"logs/HEAD\"\ngit(&[\"--git-path\", \"HEAD\"]);").is_empty());
}

#[test]
fn build_identity_crates_stay_leaf_only() {
    let workspace = Path::new(env!("CARGO_MANIFEST_DIR")).join("../..").canonicalize().unwrap();
    // 1. Neither `cmux-remote`, `cmux-tui-core`, `acpmux`, `cmux-browser-host`, nor
    // `cmux-tui-lib` may depend unconditionally on `cmux-build-identity` or `acpmux-build-id`
    // (those build scripts rerun on every commit and would invalidate ~1.9M LOC of libraries).
    for (crate_name, dep) in [
        ("cmux-remote", "cmux-build-identity"),
        ("cmux-remote", "acpmux-build-id"),
        ("cmux-tui-core", "cmux-build-identity"),
        ("cmux-tui-core", "acpmux-build-id"),
        ("cmux-browser-host", "cmux-build-identity"),
        ("cmux-browser-host", "acpmux-build-id"),
        ("cmux-tui-lib", "cmux-build-identity"),
        ("cmux-tui-lib", "acpmux-build-id"),
        ("acpmux", "cmux-build-identity"),
        ("acpmux", "acpmux-build-id"),
    ] {
        let toml_path = workspace.join("crates").join(crate_name).join("Cargo.toml");
        let text = fs::read_to_string(&toml_path).unwrap();
        let mut in_deps = false;
        for line in text.lines() {
            let trimmed = line.trim();
            if trimmed.starts_with('[') {
                in_deps = trimmed == "[dependencies]"
                    || (trimmed.starts_with("[target.") && trimmed.ends_with(".dependencies]"));
                continue;
            }
            if !in_deps || trimmed.starts_with('#') {
                continue;
            }
            if trimmed.starts_with(dep)
                && trimmed[dep.len()..].trim_start().starts_with(['=', '.'])
                && !trimmed.contains("optional = true")
            {
                panic!(
                    "{} has unconditional dependency on `{dep}` (`{trimmed}`); keep build-id crates optional/leaf-only (CMUX-2511)",
                    toml_path.display()
                );
            }
        }
    }

    // 2. `cmux-tui-lib` default build and `cmux-browser-host` lib must never expand commit/version
    // env stamps outside `hotpatch`/`windows-thin-exe`/`test` fallbacks or standalone binaries.
    let browser_cli =
        fs::read_to_string(workspace.join("crates/cmux-browser-host/src/cli.rs")).unwrap();
    for env_var in ["CMUX_TUI_BUILD_COMMIT", "CMUX_BUILD_SHA", "CMUX_TUI_DISTRIBUTION_VERSION"] {
        assert!(
            !browser_cli.contains(&format!("option_env!(\"{env_var}\")")),
            "cmux-browser-host/src/cli.rs must not read option_env!({env_var:?}) directly (install from binary)"
        );
    }
    for rel in [
        "crates/cmux-tui/src/main.rs",
        "crates/cmux-tui/src/distribution.rs",
        "crates/cmux-tui/src/version_report.rs",
        "crates/cmux-tui/src/cli/mcp/exec_listing.rs",
    ] {
        let src = fs::read_to_string(workspace.join(rel)).unwrap();
        for env_var in
            ["CMUX_TUI_BUILD_COMMIT", "CMUX_TUI_GHOSTTY_COMMIT", "CMUX_TUI_DISTRIBUTION_VERSION"]
        {
            assert!(
                !src.contains(&format!("option_env!(\"{env_var}\")")),
                "{rel} must read {env_var} via build_identity::install_meta instead of option_env!"
            );
        }
    }
}
