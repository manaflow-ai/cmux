//! Windows flushes a file only through a handle open for writing: `File::open(p)?.sync_all()`
//! answers ERROR_ACCESS_DENIED there (every `acpmux host join` on Windows failed on it, run
//! 46296793738), and a folder cannot be opened that way at all. Code that builds on Windows
//! syncs a path through `home_fs::sync_file`. This lint reads acpmux's own sources: a line that
//! syncs a `File::open` must sit in Unix-only code (a `cfg(unix)` within the ten lines above it)
//! or be on [`UNIX_ONLY`], with why.

use std::path::{Path, PathBuf};

/// Files whose `File::open(..).sync_all()` is Unix-only by their module, relative to `src/`.
const UNIX_ONLY: &[(&str, &str)] = &[("home_fs.rs", "sync_file's own Unix branch")];

fn sources(root: &Path) -> Vec<(String, String)> {
    let mut out = Vec::new();
    let mut dirs = vec![PathBuf::from(root)];
    while let Some(dir) = dirs.pop() {
        for entry in std::fs::read_dir(&dir).expect("read src").flatten() {
            let path = entry.path();
            if path.is_dir() {
                dirs.push(path);
            } else if path.extension().is_some_and(|e| e == "rs") {
                let rel = path.strip_prefix(root).unwrap().to_string_lossy().replace('\\', "/");
                out.push((rel, std::fs::read_to_string(&path).unwrap_or_default()));
            }
        }
    }
    out
}

/// `file:line` of each read-only-open sync outside Unix-only code and test files.
fn strays(files: &[(String, String)]) -> Vec<String> {
    let mut out = Vec::new();
    for (path, text) in files {
        if path.ends_with("tests.rs") || UNIX_ONLY.iter().any(|(ok, _)| ok == path) {
            continue;
        }
        let lines: Vec<&str> = text.lines().collect();
        for (i, line) in lines.iter().enumerate() {
            let code = line.trim_start();
            if code.starts_with("//")
                || !(code.contains("File::open(") && code.contains(".sync_all()"))
            {
                continue;
            }
            let above = &lines[i.saturating_sub(10)..i];
            if !above.iter().any(|l| l.contains("cfg(unix)") || l.contains("cfg(not(windows))")) {
                out.push(format!("{path}:{}", i + 1));
            }
        }
    }
    out
}

/// The detector: nothing that builds on Windows flushes through a read-only open.
#[test]
fn no_windows_code_syncs_through_a_read_only_open() {
    let tree = sources(&Path::new(env!("CARGO_MANIFEST_DIR")).join("src"));
    assert!(tree.len() > 100, "read acpmux's sources ({} files)", tree.len());
    let stray = strays(&tree);
    assert!(
        stray.is_empty(),
        "these lines flush through `File::open(..)`, which Windows refuses (access denied): \
         {stray:?}. Use crate::home_fs::sync_file(path), or gate the line with cfg(unix)."
    );
}

/// The lint catches a planted one, and passes a gated one.
#[test]
fn a_planted_read_only_sync_is_refused() {
    let planted = vec![
        (
            "new.rs".to_owned(),
            "fn f(p: &Path) {\n    std::fs::File::open(p)?.sync_all()?;\n}\n".to_owned(),
        ),
        (
            "gated.rs".to_owned(),
            "#[cfg(unix)]\nfn f(p: &Path) {\n    std::fs::File::open(p)?.sync_all()?;\n}\n"
                .to_owned(),
        ),
    ];
    assert_eq!(strays(&planted), vec!["new.rs:2".to_owned()]);
}
