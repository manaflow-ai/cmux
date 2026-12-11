//! The checkout's path kept out of the compile cache's keys.
//!
//! A unit whose inputs hold the checkout's absolute path is keyed per checkout, so a second
//! worktree of the same commit rebuilds it from scratch however warm the cache is: acpmux's lib
//! test binary rebuilt for about 540 s at every new path (cmux#78789). Two inputs did it:
//!
//! - `env!("CARGO_MANIFEST_DIR")` (or `option_env!`) in a crate's source. kache keeps that
//!   env-dep's absolute value in the key by design: rustc may bake it into the artifact. A test
//!   that needs the crate's folder reads `std::env::var("CARGO_MANIFEST_DIR")` at run time, which
//!   Cargo and nextest set for every test process. [`manifest_dir_uses`] counts the compile-time
//!   reads; checkout_path_known.txt holds each crate's count, and a count may only fall.
//! - a build script that writes an absolute path into generated source: `#[path = "{path}"]`,
//!   `include_str!("{path}")`, `include!({path:?})`. The generated file, and with it the crate's
//!   output and the key of every crate built on it, differs per checkout. [`build_script_findings`]
//!   names each string literal in a build.rs that writes such an include or `#[path]` whose
//!   whole path is one placeholder (the script's own path value; `"js/{file}"` is relative). Copy the
//!   file into OUT_DIR and name it relative to the generated file, write its text as a literal, or
//!   declare the module in a macro the crate's own source calls (a relative `#[path]` then
//!   resolves from that source). checkout_path_known.txt rows ending in `build.rs` hold the ones
//!   left, each with why; there may be no more.
//!
//! Both are read from tokens (`proc_macro2`'s lexer), so a comment or a doc string that quotes
//! them is not a use.

use std::str::FromStr;

use proc_macro2::{Delimiter, TokenStream, TokenTree};

use crate::source::line_of;

/// The 1-based lines of each `env!("CARGO_MANIFEST_DIR")` or `option_env!("CARGO_MANIFEST_DIR")`
/// in `source`, inside other macros' arguments too. Err when `source` does not lex.
pub fn manifest_dir_uses(source: &str) -> Result<Vec<usize>, String> {
    let tokens = TokenStream::from_str(source).map_err(|e| e.to_string())?;
    let mut out = Vec::new();
    walk_manifest_dir(tokens, &mut out);
    Ok(out)
}

fn walk_manifest_dir(tokens: TokenStream, out: &mut Vec<usize>) {
    let trees: Vec<TokenTree> = tokens.into_iter().collect();
    for (i, tree) in trees.iter().enumerate() {
        if let TokenTree::Ident(ident) = tree
            && (ident == "env" || ident == "option_env")
            && matches!(trees.get(i + 1), Some(TokenTree::Punct(p)) if p.as_char() == '!')
            && let Some(TokenTree::Group(args)) = trees.get(i + 2)
            && args.delimiter() == Delimiter::Parenthesis
            && let Some(TokenTree::Literal(name)) = args.stream().into_iter().next()
            && name.to_string() == "\"CARGO_MANIFEST_DIR\""
        {
            out.push(line_of(ident.span()));
        }
        if let TokenTree::Group(group) = tree {
            walk_manifest_dir(group.stream(), out);
        }
    }
}

/// The 1-based lines of each string literal in a build script's `source` that writes a path
/// into generated source: an `include!`, `include_str!` or `include_bytes!` whose argument, or a
/// `#[path = ...]` whose value, starts with a format placeholder (`{}`, `{path}`, `{:?}`), or
/// generated code that reads `env!("CARGO_MANIFEST_DIR")`. Err when `source` does not lex.
pub fn build_script_findings(source: &str) -> Result<Vec<usize>, String> {
    let tokens = TokenStream::from_str(source).map_err(|e| e.to_string())?;
    let mut out = Vec::new();
    walk_build_script(tokens, &mut out);
    Ok(out)
}

fn walk_build_script(tokens: TokenStream, out: &mut Vec<usize>) {
    for tree in tokens {
        match tree {
            // A doc comment (`#[doc = "..."]`) describes generated text; it writes none.
            TokenTree::Group(group) if is_doc(&group) => {}
            TokenTree::Group(group) => walk_build_script(group.stream(), out),
            TokenTree::Literal(lit) => {
                let Ok(text) = syn::parse_str::<syn::LitStr>(&lit.to_string()) else { continue };
                if writes_a_path(&text.value()) {
                    out.push(line_of(lit.span()));
                }
            }
            _ => {}
        }
    }
}

/// Whether `group` is a doc attribute's body: `doc = "..."`.
fn is_doc(group: &proc_macro2::Group) -> bool {
    matches!(group.stream().into_iter().next(), Some(TokenTree::Ident(ident)) if ident == "doc")
}

/// Whether generated text `text` names a path the build script put in: see
/// [`build_script_findings`].
pub fn writes_a_path(text: &str) -> bool {
    let compact: String = text.chars().filter(|c| !c.is_whitespace()).collect();
    // A placeholder that is the whole path (`include_str!({path:?})`, `#[path = "{}"]`): the
    // build script's own path value, which is absolute. `"js/{file}"` or `"{name}.rs"` holds
    // literal text around the placeholder: a relative path the script built.
    let whole_placeholder = |head: &str| {
        compact.match_indices(head).any(|(at, _)| {
            let rest = &compact[at + head.len()..];
            let quoted = rest.starts_with('"');
            let rest = rest.trim_start_matches('"');
            if !rest.starts_with('{') || rest.starts_with("{{") {
                return false;
            }
            let Some(close) = rest.find('}') else { return false };
            let after = &rest[close + 1..];
            if quoted {
                after.starts_with('"')
            } else {
                after.starts_with(')') || after.starts_with(']')
            }
        })
    };
    ["include!(", "include_str!(", "include_bytes!(", "#[path="]
        .iter()
        .any(|h| whole_placeholder(h))
        || compact.contains("env!(\"CARGO_MANIFEST_DIR\")")
}

/// One row of checkout_path_known.txt: a crate's folder (from cmux-tui/) and how many
/// compile-time manifest-dir reads its sources hold.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Known {
    pub krate: String,
    pub count: usize,
}

/// The rows of a known list: `FOLDER COUNT :: why`, `#` lines and blank lines skipped. Err names
/// a malformed row (no count, or no reason).
pub fn parse_known(text: &str) -> Result<Vec<Known>, String> {
    let mut out = Vec::new();
    for (n, line) in text.lines().enumerate() {
        let line = line.trim();
        if line.is_empty() || line.starts_with('#') {
            continue;
        }
        let (head, why) =
            line.split_once(" :: ").ok_or_else(|| format!("line {}: no ` :: why`", n + 1))?;
        if why.trim().is_empty() {
            return Err(format!("line {}: an empty reason", n + 1));
        }
        let (krate, count) =
            head.split_once(' ').ok_or_else(|| format!("line {}: FOLDER COUNT", n + 1))?;
        let count = count
            .trim()
            .parse::<usize>()
            .map_err(|e| format!("line {}: count {count:?}: {e}", n + 1))?;
        out.push(Known { krate: krate.to_string(), count });
    }
    Ok(out)
}

/// What differs between the counts found (`(folder, count)`, count > 0) and the known list: a
/// crate over its row or without one (growth), and a row over what was found (stale: lower it).
pub fn ratchet(found: &[(String, usize)], known: &[Known]) -> Vec<String> {
    let mut out = Vec::new();
    for (krate, count) in found {
        let allowed = known.iter().find(|k| &k.krate == krate).map_or(0, |k| k.count);
        if *count > allowed {
            out.push(if krate.ends_with("build.rs") {
                format!(
                    "{krate}: {count} literal(s) writing a path into generated source, {allowed} known: \
                     copy the file into OUT_DIR and name it relative, or declare the module in source"
                )
            } else {
                format!(
                    "{krate}: {count} compile-time CARGO_MANIFEST_DIR read(s), {allowed} known: \
                     read it at run time instead"
                )
            });
        }
    }
    for k in known {
        let count = found.iter().find(|(c, _)| c == &k.krate).map_or(0, |(_, n)| *n);
        if count < k.count {
            out.push(format!(
                "{} {} is stale: {count} found; lower its row in checkout_path_known.txt",
                k.krate, k.count
            ));
        }
    }
    out
}

#[cfg(test)]
#[path = "checkout_path_tests.rs"]
mod tests;
