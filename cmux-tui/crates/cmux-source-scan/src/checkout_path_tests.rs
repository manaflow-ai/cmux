//! The checks' rows, then this checkout's own tree: no build.rs writes a path into generated
//! source and no crate reads CARGO_MANIFEST_DIR at compile time more often than
//! checkout_path_known.txt says.

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};

use super::*;
use crate::source::{rel_path, rust_files};

const KNOWN: &str = include_str!("checkout_path_known.txt");

#[test]
fn a_manifest_dir_read_is_found_in_any_macro_and_not_in_text() {
    let source = r#"
const A: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/x");
fn b() -> Option<&'static str> { option_env!("CARGO_MANIFEST_DIR") }
// env!("CARGO_MANIFEST_DIR") in a comment
/// env!("CARGO_MANIFEST_DIR") in a doc
fn c() -> String { std::env::var("CARGO_MANIFEST_DIR").unwrap() }
fn d() -> &'static str { env!("CARGO_PKG_NAME") }
"#;
    assert_eq!(manifest_dir_uses(source).unwrap(), vec![2, 3]);
}

#[test]
fn a_build_script_that_writes_a_path_is_named() {
    let source = r##"
/// Writes `include_str!("{name}")`: a doc, not a write.
fn main() {
    let _ = writeln!(out, "#[path = {path:?}]\nmod {name};");
    let _ = writeln!(out, "pub const A: &str = include_str!({:?});", p.display().to_string());
    let _ = writeln!(out, "pub const B: &[u8] = include_bytes!(\"{}\");", p.display());
    let _ = writeln!(out, "include!(concat!(env!(\"CARGO_MANIFEST_DIR\"), \"/x.rs\"));");
    let _ = writeln!(out, "pub const C: &str = {};", text_lit(&p));
    let _ = writeln!(out, "include!(concat!(env!(\"OUT_DIR\"), \"/gen.rs\"));");
    let _ = writeln!(out, "pub mod {name};");
    let _ = writeln!(out, "#[path = \"{name}.rs\"]\nmod {name};");
    let _ = writeln!(out, "static A: &str = include_str!(\"js/{file}\");");
    let _ = writeln!(out, "fn f() {{ include_str!(\"fixed.txt\") }}");
    println!("cargo:rerun-if-changed={}", p.display());
}
"##;
    assert_eq!(build_script_findings(source).unwrap(), vec![4, 5, 6, 7]);
}

#[test]
fn the_ratchet_fails_on_growth_and_on_a_stale_row() {
    let known = parse_known("crates/a 2 :: fixtures\n# note\n\ncrates/b 1 :: one\n").unwrap();
    let same = vec![("crates/a".to_string(), 2), ("crates/b".to_string(), 1)];
    assert!(ratchet(&same, &known).is_empty());
    let grown = vec![("crates/a".to_string(), 3), ("crates/b".to_string(), 1)];
    assert_eq!(ratchet(&grown, &known).len(), 1);
    let fresh =
        vec![("crates/a".to_string(), 2), ("crates/b".to_string(), 1), ("crates/c".to_string(), 1)];
    assert_eq!(ratchet(&fresh, &known).len(), 1);
    let fewer = vec![("crates/a".to_string(), 1), ("crates/b".to_string(), 1)];
    assert!(ratchet(&fewer, &known)[0].contains("stale"));
    assert!(parse_known("crates/a 2\n").is_err());
    assert!(parse_known("crates/a x :: why\n").is_err());
    assert!(parse_known("crates/a 2 ::  \n").is_err());
}

/// cmux-tui/, read at run time: this file must not hold the path it checks for.
fn tui_root() -> PathBuf {
    let dir = std::env::var("CARGO_MANIFEST_DIR").expect("cargo sets CARGO_MANIFEST_DIR for tests");
    Path::new(&dir).join("../..").canonicalize().expect("cmux-tui/")
}

/// The folder (from `root`) of the package that holds `file`: its nearest Cargo.toml.
fn package_of(root: &Path, file: &Path) -> String {
    let mut at = file.parent();
    while let Some(dir) = at {
        if dir.join("Cargo.toml").is_file() {
            return rel_path(root, dir);
        }
        if dir == root {
            break;
        }
        at = dir.parent();
    }
    rel_path(root, file.parent().unwrap_or(root))
}

#[test]
fn this_checkout_keeps_its_path_out_of_cache_keys() {
    let root = tui_root();
    let files = rust_files(&root).unwrap_or_else(|e| panic!("{e}"));
    assert!(files.len() > 100, "cmux-tui/ holds {} .rs files", files.len());
    let mut counts: BTreeMap<String, usize> = BTreeMap::new();
    let mut writers = Vec::new();
    let mut unlexed = Vec::new();
    for file in &files {
        let Ok(source) = std::fs::read_to_string(file) else {
            unlexed.push(format!("{}: unreadable", rel_path(&root, file)));
            continue;
        };
        if !source.contains("CARGO_MANIFEST_DIR")
            && !source.contains("include")
            && !source.contains("path")
        {
            continue;
        }
        match manifest_dir_uses(&source) {
            Ok(lines) if !lines.is_empty() => {
                *counts.entry(package_of(&root, file)).or_default() += lines.len();
            }
            Ok(_) => {}
            Err(e) => unlexed.push(format!("{}: {e}", rel_path(&root, file))),
        }
        if file.file_name().is_some_and(|n| n == "build.rs")
            && let Ok(lines) = build_script_findings(&source)
        {
            if !lines.is_empty() {
                let at: Vec<String> = lines.iter().map(usize::to_string).collect();
                writers.push(format!("{}:{}", rel_path(&root, file), at.join(",")));
                counts.insert(rel_path(&root, file), lines.len());
            }
        }
    }
    let known = parse_known(KNOWN).unwrap_or_else(|e| panic!("checkout_path_known.txt: {e}"));
    let found: Vec<(String, usize)> = counts.into_iter().collect();
    let table: Vec<String> = found.iter().map(|(k, n)| format!("{k} {n}")).collect();
    let drift = ratchet(&found, &known);
    assert!(
        drift.is_empty() && unlexed.is_empty(),
        "the checkout's path reaches a compile cache key, so a second worktree rebuilds the unit \
         (src/checkout_path.rs says why and how to fix each):\n\
         against checkout_path_known.txt ({}):\n  {}\n\
         build.rs lines writing a path into generated source ({}):\n  {}\n\
         files that do not lex ({}):\n  {}\n\
         found now, per package:\n  {}",
        drift.len(),
        drift.join("\n  "),
        writers.len(),
        writers.join("\n  "),
        unlexed.len(),
        unlexed.join("\n  "),
        table.join("\n  "),
    );
}
