#![cfg(acpmux_tests_rest)]

use proc_macro2::{Delimiter, Spacing, TokenStream, TokenTree};
use std::collections::{BTreeMap, HashMap, HashSet};
use std::path::{Path, PathBuf};

/// #41816 follow-up, the class: a test that waits for the code under test to reach a hold (an
/// `arrived`, `entered`, `copied` or `ready` signal, or the hold's own channel) waits with a
/// bound, `recv_timeout`, and panics naming what did not arrive. A bare blocking `recv` there
/// blocks forever when the code never reaches the hold (or keeps the sender alive), so a
/// regression becomes a hung run instead of a failure. Scans every test source of the crate:
/// the test-only files (`*tests.rs`, `*_bench.rs`, any `#[cfg(test)] mod name;`) and every
/// `#[cfg(test)] mod name { ... }` block, read as Rust tokens (#41842 review: never as text).
/// What it exempts, and why each ends, is `scan_test_waits`'s list. `ALLOWED` lists the other
/// unbounded waits, each with why it cannot hang.
#[test]
fn every_test_wait_on_a_hold_is_bounded() {
    /// `(file under src/, receiver, why it may block unbounded)`.
    const ALLOWED: &[(&str, &str, &str)] = &[
        (
            "agent_host/host/orphan_tests.rs",
            "held",
            "the harness waiter's park: it ends when the test drops `release`",
        ),
        (
            "server/ack_latency_bench.rs",
            "outgoing",
            "the page's reader drains the served connection's output: it ends when the \
             connection drops `output`, and no test waits on it",
        ),
    ];
    fn sources(dir: &Path, into: &mut Vec<PathBuf>) {
        let entries = std::fs::read_dir(dir).unwrap_or_else(|e| panic!("{}: {e}", dir.display()));
        for entry in entries.flatten() {
            let path = entry.path();
            if path.is_dir() {
                sources(&path, into);
            } else if path.extension().is_some_and(|ext| ext == "rs") {
                into.push(path);
            }
        }
    }
    let root = Path::new(crate::manifest_dir()).join("src");
    let mut paths = Vec::new();
    sources(&root, &mut paths);
    paths.sort();
    let mut files: Vec<(PathBuf, String)> = paths
        .iter()
        .map(|file| {
            let relative = file.strip_prefix(&root).unwrap_or(file).to_path_buf();
            (relative, std::fs::read_to_string(file).unwrap_or_default())
        })
        .collect();
    // A test module's `#[path]` may name a file outside `src/` (`tests/support/`): read it too.
    let CrateScan { checked, unread, unresolved, waits } = loop {
        let scan = scan_crate(&files);
        let more: BTreeMap<PathBuf, String> = scan
            .unresolved
            .iter()
            .flat_map(|(_, candidates)| candidates)
            .filter_map(|path| Some((path.clone(), std::fs::read_to_string(root.join(path)).ok()?)))
            .collect();
        if more.is_empty() {
            break scan;
        }
        files.extend(more);
    };
    let unresolved: Vec<String> = unresolved
        .iter()
        .map(|(file, candidates)| {
            let at: Vec<String> = candidates.iter().map(|p| p.display().to_string()).collect();
            format!("{file}: no file at {}", at.join(" or "))
        })
        .collect();
    assert!(
        unresolved.is_empty(),
        "a test module's `mod child;` resolves to no file:\n{}",
        unresolved.join("\n")
    );
    // Raw-string braces and extracted test modules are checked with fixtures in
    // `the_bounded_wait_scan_exempts_by_meaning_not_text_shape`, independent of source layout.
    let mut found = Vec::new();
    let mut allowed_seen = vec![false; ALLOWED.len()];
    for (path, wait) in waits {
        if let Some(i) = ALLOWED.iter().position(|(f, r, _)| *f == path && *r == wait.root) {
            allowed_seen[i] = true;
            continue;
        }
        found.push(format!("{path}:{}: `{}` has no bound", wait.line, wait.call));
    }
    assert!(checked >= 50, "the scan read {checked} test sources: it no longer sees them");
    assert!(
        unread.is_empty(),
        "a file declares a `#[cfg(test)] mod name {{` the scan read nothing of:\n{}",
        unread.join("\n")
    );
    for ((file, receiver, _), seen) in ALLOWED.iter().zip(allowed_seen) {
        assert!(seen, "ALLOWED lists `{receiver}` in {file}, which no longer waits there");
    }
    assert!(
        found.is_empty(),
        "a test waits on a hold with no bound; use `recv_timeout` and name what did not \
         arrive:\n{}",
        found.join("\n")
    );
}

fn ident(c: char) -> bool {
    c.is_ascii_alphanumeric() || c == '_'
}

/// Whether `text` writes a `#[cfg(test)] mod name {` header. Read as text on purpose, apart from
/// the scan, so it checks that the scan read every test module a file has.
fn declares_test_module(text: &str) -> bool {
    let attr = "#[cfg(test)]";
    text.match_indices(attr).any(|(at, _)| {
        let mut rest = text[at + attr.len()..].trim_start();
        // Other attributes may sit between it and the item.
        while rest.starts_with("#[") {
            rest = rest.split_once(']').map_or("", |(_, r)| r).trim_start();
        }
        let rest = rest.strip_prefix("pub(crate) ").or(rest.strip_prefix("pub ")).unwrap_or(rest);
        rest.strip_prefix("mod ").is_some_and(|module| {
            let head = module.find(|c: char| !ident(c)).unwrap_or(module.len());
            module[head..].trim_start().starts_with('{')
        })
    })
}

/// One blocking wait the bounded-wait scan judged unbounded.
#[derive(Debug)]
struct Wait {
    /// The call's line in the scanned text.
    line: usize,
    /// The receiver and the call (`self.gate.lock().unwrap().recv()`).
    call: String,
    /// The channel the receiver names: its last field or variable (`gate`).
    root: String,
}

/// What the scan read of one source: how many test ranges, and the waits in them.
struct TestScan {
    ranges: usize,
    waits: Vec<Wait>,
}

/// What the scan read of a crate's sources.
struct CrateScan {
    /// How many sources gave it test code.
    checked: usize,
    /// The files that declare a `#[cfg(test)] mod name {` it read nothing of.
    unread: Vec<String>,
    /// Each test module declared `mod child;` that no source is the file of: the file that
    /// declares it, and where its file may be.
    unresolved: Vec<(String, Vec<PathBuf>)>,
    /// Each unbounded wait, with its file.
    waits: Vec<(String, Wait)>,
}

/// The scan of a crate's sources, `(path under src/, text)`: which are test code, and the
/// unbounded waits in them. A pure function of the sources, so fixtures can feed it files. A
/// file is test code when its name says so (`*tests.rs`, `*_bench.rs`), when a module declared
/// `#[cfg(test)] mod name;` has its name, or when the module tree makes it one: a `mod child;`
/// that `#[cfg(test)]` declares, or that sits in test code (an inline `#[cfg(test)] mod tests
/// { mod child; }`, or a test file), resolved to its file as rustc does (`#[path]` too).
fn scan_crate(files: &[(PathBuf, String)]) -> CrateScan {
    let index: HashMap<&Path, usize> =
        files.iter().enumerate().map(|(i, (path, _))| (path.as_path(), i)).collect();
    let tokens: Vec<TokenStream> = files.iter().map(|(_, text)| lex(text)).collect();
    let mut drops: Vec<DropNames> = tokens.iter().map(DropNames::of).collect();
    let shadows = drops.iter().any(|d| d.items.contains("drop") || d.items.contains("mem"));
    for d in &mut drops {
        d.crate_shadows = shadows;
    }
    let modules_of = |i: usize, in_test: bool| {
        let (dir, base) = module_dirs(&files[i].0);
        let mut modules = Modules::default();
        modules_in(tokens[i].clone(), &dir, &base, in_test, &mut modules);
        modules
    };
    let named = |relative: &Path| {
        let stem = relative.file_stem().and_then(|s| s.to_str()).unwrap_or("");
        stem.ends_with("tests") || stem.ends_with("_bench")
    };
    let mut modules: Vec<Modules> =
        (0..files.len()).map(|i| modules_of(i, named(&files[i].0))).collect();
    // A `#[cfg(test)] mod name;` makes the one file the module tree puts there test code (the
    // walk below, through `files`), never every file of that name: stress/mod.rs's `mod outbox;`
    // once made server/outbox.rs and hub/outbox.rs whole test files, and their live `select!`
    // arms unbounded waits.
    let mut whole: Vec<bool> = files.iter().map(|(relative, _)| named(relative)).collect();
    let mut scan =
        CrateScan { checked: 0, unread: Vec::new(), unresolved: Vec::new(), waits: Vec::new() };
    // Each test file's own `mod child;` files are test files too, to any depth.
    let mut todo: Vec<usize> = (0..files.len()).collect();
    while let Some(i) = todo.pop() {
        if whole[i] && !named(&files[i].0) {
            modules[i] = modules_of(i, true);
        }
        for candidates in &modules[i].files {
            match candidates.iter().find_map(|path| index.get(path.as_path())) {
                Some(&child) if !whole[child] => {
                    whole[child] = true;
                    todo.push(child);
                }
                Some(_) => {}
                None => scan
                    .unresolved
                    .push((files[i].0.to_string_lossy().to_string(), candidates.clone())),
            }
        }
    }
    for (i, (relative, text)) in files.iter().enumerate() {
        let path = relative.to_string_lossy().to_string();
        let bodies = if whole[i] { vec![tokens[i].clone()] } else { modules[i].bodies.clone() };
        let file = waits_of(&bodies, &drops[i]);
        // The self-check: a file that writes a test module's header gives the scan its code.
        if !whole[i] && declares_test_module(text) && file.ranges == 0 {
            scan.unread.push(path.clone());
        }
        if file.ranges > 0 {
            scan.checked += 1;
        }
        scan.waits.extend(file.waits.into_iter().map(|wait| (path.clone(), wait)));
    }
    scan
}

/// Where a source's modules live: the folder its `mod child;` files sit in, and the folder its
/// top-level `#[path]` attributes are relative to.
fn module_dirs(relative: &Path) -> (PathBuf, PathBuf) {
    let parent = relative.parent().unwrap_or(Path::new("")).to_path_buf();
    let stem = relative.file_stem().and_then(|s| s.to_str()).unwrap_or("");
    let owns_folder = matches!(stem, "mod" | "lib" | "main") || parent == Path::new("bin");
    let dir = if owns_folder { parent.clone() } else { parent.join(stem) };
    (dir, parent)
}

/// What one source declares of the module tree.
#[derive(Default)]
struct Modules {
    /// Each `#[cfg(test)] mod name { ... }` body outside test code: the scan's ranges.
    bodies: Vec<TokenStream>,
    /// Each `mod child;` whose file is test code: where it may be, the first that exists.
    files: Vec<Vec<PathBuf>>,
}

/// The modules in `tokens`, at any depth. `dir` holds the `mod child;` files, `base` is what a
/// `#[path]` is relative to, and `in_test` says the tokens are test code already.
fn modules_in(tokens: TokenStream, dir: &Path, base: &Path, in_test: bool, out: &mut Modules) {
    let tts: Vec<TokenTree> = tokens.into_iter().collect();
    let mut i = 0;
    while i < tts.len() {
        // An item's outer attributes, then its visibility.
        let (mut j, mut test, mut path) = (i, false, None);
        while punct(tts.get(j), '#')
            && let Some(attr) = group(tts.get(j + 1), Delimiter::Bracket)
        {
            test |= is_cfg_test(attr);
            path = path.or_else(|| path_attr(attr));
            j += 2;
        }
        if word(tts.get(j), "pub") {
            j += 1;
            if group(tts.get(j), Delimiter::Parenthesis).is_some() {
                j += 1;
            }
        }
        if word(tts.get(j), "mod")
            && let Some(TokenTree::Ident(name)) = tts.get(j + 1)
        {
            let name = name.to_string();
            let test = in_test || test;
            if let Some(body) = group(tts.get(j + 2), Delimiter::Brace) {
                if test && !in_test {
                    out.bodies.push(body.stream());
                }
                let inner = path.as_ref().map_or_else(|| dir.join(&name), |p| base.join(p));
                modules_in(body.stream(), &inner, &inner, test, out);
                i = j + 3;
                continue;
            }
            if punct(tts.get(j + 2), ';') {
                if test {
                    out.files.push(match &path {
                        Some(p) => vec![normalize(&base.join(p))],
                        None => {
                            vec![dir.join(format!("{name}.rs")), dir.join(&name).join("mod.rs")]
                        }
                    });
                }
                i = j + 3;
                continue;
            }
        }
        if let TokenTree::Group(g) = &tts[i] {
            modules_in(g.stream(), dir, base, in_test, out);
        }
        i += 1;
    }
}

/// `path` with each `..` taken out against the folder before it; one that leaves `src/` keeps
/// its leading `..` (`#[path = "../../tests/support/held_turn.rs"]`).
fn normalize(path: &Path) -> PathBuf {
    let mut out = PathBuf::new();
    for part in path.components() {
        match part {
            std::path::Component::ParentDir
                if out
                    .components()
                    .next_back()
                    .is_some_and(|last| !matches!(last, std::path::Component::ParentDir)) =>
            {
                out.pop();
            }
            std::path::Component::CurDir => {}
            part => out.push(part),
        }
    }
    out
}

/// The file a `#[path = ...]` attribute names: its string literal's value as rustc reads it,
/// raw (`r"..."`, `r#"..."#`) or with escapes (#42023 review F2).
fn path_attr(attr: &proc_macro2::Group) -> Option<String> {
    let tts: Vec<TokenTree> = attr.stream().into_iter().collect();
    let [TokenTree::Ident(key), TokenTree::Punct(eq), TokenTree::Literal(lit)] = &tts[..] else {
        return None;
    };
    if key != "path" || eq.as_char() != '=' {
        return None;
    }
    match syn::Lit::new(lit.clone()) {
        syn::Lit::Str(path) => Some(path.value()),
        _ => None,
    }
}

fn is_cfg_test(attr: &proc_macro2::Group) -> bool {
    attr.stream().to_string().replace(' ', "") == "cfg(test)"
}

fn lex(text: &str) -> TokenStream {
    text.parse().unwrap_or_else(|e| panic!("the scan cannot lex a source: {e:?}"))
}

fn punct(tt: Option<&TokenTree>, c: char) -> bool {
    matches!(tt, Some(TokenTree::Punct(p)) if p.as_char() == c)
}

fn word(tt: Option<&TokenTree>, name: &str) -> bool {
    matches!(tt, Some(TokenTree::Ident(i)) if i == name)
}

fn group(tt: Option<&TokenTree>, delimiter: Delimiter) -> Option<&proc_macro2::Group> {
    match tt {
        Some(TokenTree::Group(g)) if g.delimiter() == delimiter => Some(g),
        _ => None,
    }
}

/// Whether a `::` starts at `k`.
fn path_sep(tts: &[TokenTree], k: usize) -> bool {
    matches!(tts.get(k), Some(TokenTree::Punct(p)) if p.as_char() == ':' && p.spacing() == Spacing::Joint)
        && punct(tts.get(k + 1), ':')
}

/// Whether the `>` at `k` ends a `->`.
fn arrow(tts: &[TokenTree], k: usize) -> bool {
    k > 0
        && matches!(&tts[k - 1], TokenTree::Punct(p) if p.as_char() == '-' && p.spacing() == Spacing::Joint)
}

/// The arguments of a call to `std::mem::drop` that starts at `k`, however the path is written:
/// `drop`, `mem::drop` (under `use std::mem;`), `std::mem::drop`, `core::mem::drop`, an alias,
/// with a leading `::` or a turbofish (`drop::<Sender<u8>>`) (#42023 review F1). The path is
/// resolved against what the source binds ([`DropNames`]), so a local `fn drop` or `mod mem`,
/// or another module's `drop`, is not it (#42081 review F1).
fn drop_call_at<'t>(
    tts: &'t [TokenTree],
    k: usize,
    drops: &DropNames,
) -> Option<&'t proc_macro2::Group> {
    let leading = path_sep(tts, k);
    let mut at = if leading { k + 2 } else { k };
    let mut segments = Vec::new();
    loop {
        let Some(TokenTree::Ident(name)) = tts.get(at) else { return None };
        segments.push(name.to_string());
        at += 1;
        if !path_sep(tts, at) || !matches!(tts.get(at + 2), Some(TokenTree::Ident(_))) {
            break;
        }
        at += 2;
    }
    if !drops.is_std_drop(leading, &segments) {
        return None;
    }
    // A turbofish: `::<` up to its matching `>`.
    if path_sep(tts, at) && punct(tts.get(at + 2), '<') {
        let mut depth = 0usize;
        at += 2;
        loop {
            match tts.get(at) {
                Some(TokenTree::Punct(p)) if p.as_char() == '<' => depth += 1,
                // `->` in a `Fn() -> T` closes nothing.
                Some(TokenTree::Punct(p)) if p.as_char() == '>' && !arrow(tts, at) => {
                    depth = depth.checked_sub(1)?;
                }
                Some(_) => {}
                None => return None,
            }
            at += 1;
            if depth == 0 {
                break;
            }
        }
    }
    group(tts.get(at), Delimiter::Parenthesis)
}

/// What one source binds the names of a drain's drop to, so a call counts only when it is
/// `std::mem::drop` or `core::mem::drop` (#42081 review F1): the prelude's `drop`, or an import
/// of either (`use std::mem;`, `use core::mem::drop;`, `use std::mem::drop as release;`). A free
/// `fn drop` or a `mod mem` the source declares shadows them, and so does a name it imports from
/// anywhere else. An import's `std` or `core` is the crate only when the path starts with `::` or
/// the source binds no `std` or `core` of its own (`use crate::fake as std;`, `mod std`: #42111
/// review F1). Read over the whole source rather than by scope, imports inside functions and
/// methods included (#42111 review F2), so a shadow anywhere in it counts against every drop
/// there: a drain it cannot place is flagged, never exempt. A definition or an import under a
/// `#[cfg(..)]` counts as a shadow too (#41970 review F1's class): the code this scans is test
/// code, and the gated one may be what that build runs.
#[derive(Default)]
struct DropNames {
    /// Each name a `use` binds, with each path it binds it to and whether that path starts
    /// with `::`.
    uses: HashMap<String, Vec<(bool, Vec<String>)>>,
    /// The free functions and the modules the source declares, at any depth: never an
    /// `impl`'s or a `trait`'s own methods (`impl Drop for Guard { fn drop(&mut self) {} }`),
    /// though what their bodies declare and import counts.
    items: HashSet<String>,
    /// The source imports a module whole (`use super::*`).
    globs: bool,
    /// Some source of the crate declares a free `fn drop` or a `mod mem`, which a glob may
    /// bring in over the prelude's.
    crate_shadows: bool,
}

impl DropNames {
    fn of(tokens: &TokenStream) -> Self {
        let mut names = Self::default();
        names.read(&tokens.clone().into_iter().collect::<Vec<_>>(), false);
        names
    }

    /// Reads `tts`; `methods` says they are an `impl`'s or a `trait`'s body, whose own `fn`s
    /// are methods and declare no name.
    fn read(&mut self, tts: &[TokenTree], methods: bool) {
        let mut k = 0;
        while k < tts.len() {
            if word(tts.get(k), "use") {
                let end = (k..tts.len()).find(|&e| punct(tts.get(e), ';')).unwrap_or(tts.len());
                let item: TokenStream = tts[k..(end + 1).min(tts.len())].iter().cloned().collect();
                if let Ok(item) = syn::parse2::<syn::ItemUse>(item) {
                    self.use_tree(item.leading_colon.is_some(), Vec::new(), &item.tree);
                }
                k = end + 1;
                continue;
            }
            if (word(tts.get(k), "mod") || (word(tts.get(k), "fn") && !methods))
                && let Some(TokenTree::Ident(name)) = tts.get(k + 1)
            {
                self.items.insert(name.to_string());
            }
            // An `impl` or a `trait` item: its body's own `fn`s are methods.
            if (word(tts.get(k), "impl") || word(tts.get(k), "trait"))
                && item_start(tts, k)
                && let Some(body) =
                    (k + 1..tts.len()).find(|&b| group(tts.get(b), Delimiter::Brace).is_some())
                && let Some(g) = group(tts.get(body), Delimiter::Brace)
            {
                self.read(&g.stream().into_iter().collect::<Vec<_>>(), true);
                k = body + 1;
                continue;
            }
            if let TokenTree::Group(g) = &tts[k] {
                self.read(&g.stream().into_iter().collect::<Vec<_>>(), false);
            }
            k += 1;
        }
    }

    fn use_tree(&mut self, leading: bool, mut prefix: Vec<String>, tree: &syn::UseTree) {
        match tree {
            syn::UseTree::Path(p) => {
                prefix.push(p.ident.to_string());
                self.use_tree(leading, prefix, &p.tree);
            }
            syn::UseTree::Name(n) => {
                if n.ident != "self" {
                    prefix.push(n.ident.to_string());
                }
                if let Some(name) = prefix.last().cloned() {
                    self.uses.entry(name).or_default().push((leading, prefix));
                }
            }
            syn::UseTree::Rename(r) => {
                if r.ident != "self" {
                    prefix.push(r.ident.to_string());
                }
                if r.rename != "_" {
                    self.uses.entry(r.rename.to_string()).or_default().push((leading, prefix));
                }
            }
            syn::UseTree::Glob(_) => self.globs = true,
            syn::UseTree::Group(g) => {
                for item in &g.items {
                    self.use_tree(leading, prefix.clone(), item);
                }
            }
        }
    }

    /// Whether the path `segments` (after a leading `::` when `leading`) names
    /// `std::mem::drop` or `core::mem::drop` here.
    fn is_std_drop(&self, leading: bool, segments: &[String]) -> bool {
        // A `std` or `core` root is the crate after a leading `::`, or when the source binds
        // no name of its own over it (`use std::{self, ..}` binds `std` to the crate itself).
        let rebound = |root: &str| {
            self.items.contains(root)
                || self.uses.get(root).is_some_and(|paths| paths.iter().any(|(_, p)| p != &[root]))
        };
        let root_is_crate = |leading: bool, root: &str| {
            matches!(root, "std" | "core") && (leading || !rebound(root))
        };
        let std_mem = |leading: bool, p: &[String]| {
            p.len() == 2 && root_is_crate(leading, &p[0]) && p[1] == "mem"
        };
        let std_drop = |leading: bool, p: &[String]| {
            p.len() == 3 && std_mem(leading, &p[..2]) && p[2] == "drop"
        };
        // What the source binds `name` to: `None` when it neither declares nor imports it.
        let bound = |name: &str, is: &dyn Fn(bool, &[String]) -> bool| -> Option<bool> {
            if self.items.contains(name) {
                return Some(false);
            }
            self.uses.get(name).map(|paths| paths.iter().all(|(l, p)| is(*l, p.as_slice())))
        };
        if leading {
            return std_drop(true, segments);
        }
        match segments {
            [_, _, _] => std_drop(false, segments),
            [module, last] => last == "drop" && bound(module.as_str(), &std_mem) == Some(true),
            [name] => bound(name.as_str(), &std_drop)
                .unwrap_or(name == "drop" && !(self.globs && self.crate_shadows)),
            _ => false,
        }
    }
}

/// Whether the keyword at `k` starts an item: the first token of a block, or after a `;`, a
/// block, an attribute or a qualifier (`pub`, `pub(crate)`, `unsafe`).
fn item_start(tts: &[TokenTree], k: usize) -> bool {
    let Some(prev) = k.checked_sub(1) else { return true };
    punct(tts.get(prev), ';')
        || group(tts.get(prev), Delimiter::Brace).is_some()
        || group(tts.get(prev), Delimiter::Bracket).is_some()
        || ["pub", "unsafe", "auto", "default"].iter().any(|w| word(tts.get(prev), w))
        || (group(tts.get(prev), Delimiter::Parenthesis).is_some()
            && word(prev.checked_sub(1).and_then(|p| tts.get(p)), "pub"))
}

/// The scan of one source, read as Rust tokens: strings, comments and macro bodies are what
/// the compiler sees them as. The test code is all of `text` for a test-only file, else each
/// `#[cfg(test)] mod name { ... }` body. A blocking `.recv()` or `.blocking_recv()` there is
/// exempt only for a reason it ends, from what the code does:
/// - a `.recv()` future that is `.await`ed, or is a whole argument of a timeout or join
///   (`timeout(d, rx.recv())`, `join!(a.recv(), b.recv())`); never a `.blocking_recv()`, which
///   blocks before any timeout sees it;
/// - a hold's park: the receiver itself (not an argument or another field on the way to it) is
///   named `release`, `release_rx`, `gate` or `go_rx`, and the test's sender drops on an unwind;
/// - a drain (`while let Some(n) = rx.recv()`) whose function makes the pair `let (tx, rx)`
///   and drops `tx` or closes `rx`, so the loop ends.
fn scan_test_waits(text: &str, whole: bool) -> TestScan {
    let tokens = lex(text);
    let drops = DropNames::of(&tokens);
    if whole {
        return waits_of(&[tokens], &drops);
    }
    let mut modules = Modules::default();
    modules_in(tokens, Path::new(""), Path::new(""), false, &mut modules);
    waits_of(&modules.bodies, &drops)
}

/// The unbounded waits in `bodies`, the test code of one source.
fn waits_of(bodies: &[TokenStream], drops: &DropNames) -> TestScan {
    let mut waits = Vec::new();
    for body in bodies {
        let tts: Vec<TokenTree> = body.clone().into_iter().collect();
        waits_in(&tts, None, false, &[], drops, &mut waits);
    }
    waits.sort_by_key(|wait| wait.line);
    TestScan { ranges: bodies.len(), waits }
}

/// The unbounded waits at one level of tokens and below. `callee` names the call or macro whose
/// arguments this level is (`timeout`, `assert_eq!`); `before` holds, for each enclosing level
/// of the innermost function, the tokens that run before this level is reached.
fn waits_in(
    tts: &[TokenTree],
    callee: Option<&str>,
    timeout_future: bool,
    before: &[&[TokenTree]],
    drops: &DropNames,
    out: &mut Vec<Wait>,
) {
    const BOUNDS: &[&str] = &["timeout", "timeout_at", "join", "try_join", "join!", "try_join!"];
    const PARKS: &[&str] = &["release", "release_rx", "gate", "go_rx"];
    for (j, tt) in tts.iter().enumerate() {
        let TokenTree::Group(g) = tt else { continue };
        let inner: Vec<TokenTree> = g.stream().into_iter().collect();
        let called =
            match (j.checked_sub(2).and_then(|k| tts.get(k)), j.checked_sub(1).map(|k| &tts[k])) {
                (Some(TokenTree::Ident(name)), Some(TokenTree::Punct(p))) if p.as_char() == '!' => {
                    Some(format!("{name}!"))
                }
                (_, Some(TokenTree::Ident(name))) => Some(name.to_string()),
                _ => None,
            };
        let fn_body = g.delimiter() == Delimiter::Brace && is_fn_body(tts, j);
        let mut path: Vec<&[TokenTree]> = if fn_body { Vec::new() } else { before.to_vec() };
        if !fn_body {
            path.push(&tts[..j]);
        }
        // Only an async block passed as the timeout's future inherits its deadline.
        // A synchronous block can block before timeout() is called, and a nested async
        // block or function can escape the outer future's lifetime.
        let async_at = j.checked_sub(1).filter(|&k| word(tts.get(k), "async")).or_else(|| {
            j.checked_sub(2).filter(|&k| word(tts.get(k), "async") && word(tts.get(k + 1), "move"))
        });
        let timed_async = g.delimiter() == Delimiter::Brace
            && callee.is_some_and(|c| matches!(c, "timeout" | "timeout_at"))
            && async_at.is_some_and(|at| at > 0 && punct(tts.get(at - 1), ','))
            && (j + 1 == tts.len() || (j + 2 == tts.len() && punct(tts.get(j + 1), ',')));
        // Stay conservative across calls and closures: their work may run elsewhere.
        let statement = tts[..j].rsplit(|tt| punct(Some(tt), ';')).next().unwrap_or(&[]);
        let nested_future = timed_async
            || (timeout_future
                && g.delimiter() == Delimiter::Brace
                && !fn_body
                && async_at.is_none()
                && !called.as_deref().is_some_and(|c| c.ends_with('!') && c != "select!")
                && !statement.iter().any(|tt| punct(Some(tt), '|')));
        waits_in(&inner, called.as_deref(), nested_future, &path, drops, out);
    }
    for i in 0..tts.len() {
        let (Some(TokenTree::Ident(wait)), Some(args)) =
            (tts.get(i + 1), group(tts.get(i + 2), Delimiter::Parenthesis))
        else {
            continue;
        };
        let blocking = wait == "blocking_recv";
        if !punct(tts.get(i), '.') || !args.stream().is_empty() || !(blocking || wait == "recv") {
            continue;
        }
        let head = chain_start(tts, i);
        let awaited = punct(tts.get(i + 3), '.') && word(tts.get(i + 4), "await");
        let whole_argument = (head == 0 || punct(tts.get(head - 1), ','))
            && (i + 3 == tts.len() || punct(tts.get(i + 3), ','));
        let bounded = callee.is_some_and(|c| BOUNDS.contains(&c)) && whole_argument;
        // select! requires a future before `=>`; a receive in its handler can still
        // block synchronously and must not be excused by the enclosing timeout.
        let selected = timeout_future
            && callee == Some("select!")
            && head > 0
            && punct(tts.get(head - 1), '=')
            && punct(tts.get(i + 3), '=')
            && punct(tts.get(i + 4), '>');
        if !blocking && (awaited || bounded || selected) {
            continue;
        }
        let root = root_name(&tts[head..i]);
        let drained = while_let_at(tts, head).is_some_and(|at| {
            let mut path = before.to_vec();
            path.push(&tts[..at]);
            ended_before(&path, &root, drops)
        });
        if PARKS.contains(&root.as_str()) || drained {
            continue;
        }
        let call: TokenStream = tts[head..i + 3].iter().cloned().collect();
        out.push(Wait {
            line: wait.span().start().line,
            call: call.to_string().replace(' ', ""),
            root,
        });
    }
}

/// Where the receiver chain before the `.` at `dot` starts (`rx`, `self.gate.lock().unwrap()`).
fn chain_start(tts: &[TokenTree], dot: usize) -> usize {
    let mut head = dot;
    while head > 0 {
        let next = &tts[head];
        let links = matches!(next, TokenTree::Punct(p) if p.as_char() == '.' || p.as_char() == ':');
        let takes = match &tts[head - 1] {
            TokenTree::Punct(p) => p.as_char() == '.' || p.as_char() == ':',
            TokenTree::Ident(_) | TokenTree::Literal(_) => {
                links || group(Some(next), Delimiter::Parenthesis).is_some()
            }
            TokenTree::Group(g) => g.delimiter() == Delimiter::Parenthesis && links,
        };
        if !takes {
            break;
        }
        head -= 1;
    }
    head
}

/// The channel a receiver chain names: its last field or variable, past method calls
/// (`self.gate.lock().unwrap()` is `gate`, `pick(release)` is `pick`).
fn root_name(chain: &[TokenTree]) -> String {
    let segments: Vec<&[TokenTree]> = chain.split(|tt| punct(Some(tt), '.')).collect();
    let field = segments
        .iter()
        .rev()
        .find(|s| !s.is_empty() && !s.iter().any(|tt| matches!(tt, TokenTree::Group(_))));
    let segment = field.or(segments.last()).copied().unwrap_or(&[]);
    let mut names = segment.iter().filter_map(|tt| match tt {
        TokenTree::Ident(i) => Some(i.to_string()),
        _ => None,
    });
    let name = if field.is_some() { names.next_back() } else { names.next() };
    name.unwrap_or_else(|| "?".to_owned())
}

/// Where the `while` is when the chain starting at `head` is what a `while let PATTERN =`
/// matches.
fn while_let_at(tts: &[TokenTree], head: usize) -> Option<usize> {
    let eq = head.checked_sub(1)?;
    let alone = matches!(&tts[eq], TokenTree::Punct(p) if p.as_char() == '=' && p.spacing() == Spacing::Alone);
    let joined =
        eq > 0 && matches!(&tts[eq - 1], TokenTree::Punct(p) if p.spacing() == Spacing::Joint);
    if !alone || joined {
        return None;
    }
    for k in (1..eq).rev() {
        if punct(tts.get(k), ';') || group(tts.get(k), Delimiter::Brace).is_some() {
            return None;
        }
        if word(tts.get(k), "let") {
            return word(tts.get(k - 1), "while").then_some(k - 1);
        }
    }
    None
}

/// Whether the brace group at `j` is a function's body: `fn` heads its statement.
fn is_fn_body(tts: &[TokenTree], j: usize) -> bool {
    for k in (0..j).rev() {
        if punct(tts.get(k), ';') || group(tts.get(k), Delimiter::Brace).is_some() {
            return false;
        }
        if word(tts.get(k), "fn") {
            return true;
        }
    }
    false
}

/// Whether the channel `receiver` reads has ended before the `while let` that drains it starts.
/// `path` is what runs first, in order: for each enclosing block of the loop's function, its
/// tokens before the block the loop is in, then the loop's own block up to the loop. On that
/// path the pair `let (sender, receiver)` is made, and then a statement drops the sender
/// (`drop(tx)`, `std::mem::drop(tx)`: [`drop_call_at`]) or closes the receiver. A drop in the
/// loop, after it, in a block beside it or in a closure ends nothing the loop can count on
/// (#41961 review F1).
fn ended_before(path: &[&[TokenTree]], receiver: &str, drops: &DropNames) -> bool {
    let names = |pair: &proc_macro2::Group| -> Vec<String> {
        let tts: Vec<TokenTree> = pair.stream().into_iter().collect();
        tts.split(|tt| punct(Some(tt), ','))
            .map(|part| {
                let part: Vec<&TokenTree> =
                    part.iter().filter(|tt| !word(Some(*tt), "mut")).collect();
                match part[..] {
                    [TokenTree::Ident(name)] => name.to_string(),
                    _ => String::new(),
                }
            })
            .collect()
    };
    // A statement starts the block or follows a `;` or a block.
    let statement = |level: &[TokenTree], k: usize| {
        k == 0
            || punct(level.get(k - 1), ';')
            || group(level.get(k - 1), Delimiter::Brace).is_some()
    };
    let (mut sender, mut ended) = (None, false);
    for level in path {
        for k in 0..level.len() {
            if word(level.get(k), "let")
                && let Some(pair) = group(level.get(k + 1), Delimiter::Parenthesis)
                && let [tx, rx] = &names(pair)[..]
                && rx == receiver
                && !tx.is_empty()
            {
                // A new pair: what ended the last one does not end it.
                (sender, ended) = (Some(tx.clone()), false);
                continue;
            }
            let Some(tx) = &sender else { continue };
            if !statement(level, k) {
                continue;
            }
            let dropped =
                drop_call_at(level, k, drops).is_some_and(|args| names(args) == [tx.clone()]);
            let closed = word(level.get(k), receiver)
                && punct(level.get(k + 1), '.')
                && word(level.get(k + 2), "close");
            ended |= dropped || closed;
        }
    }
    ended
}

/// #41842 review F1/F2 and its two follow-ups, the class: the bounded-wait scan reads Rust as
/// tokens and exempts a wait only for a reason it ends, never by the text around it. Each row is
/// source the scan must judge; the fixtures spell each call `RECV`.
#[test]
fn the_bounded_wait_scan_exempts_by_meaning_not_text_shape() {
    /// `(shape, test source)`: waits nothing bounds. Each must be flagged.
    const FLAGGED: &[(&str, &str)] = &[
        (
            "F1: a while-let on a hold whose sender the test keeps",
            "let (tx, held) = std::sync::mpsc::channel::<()>();\n\
             start(tx.clone());\n\
             while let Ok(_) = held.RECV {}\n",
        ),
        (
            "F1: a while-let whose sender is dropped only in another test",
            "fn a() {\n    let (tx, rx) = channel::<()>();\n    while let Ok(_) = rx.RECV {}\n}\n\
             fn b() {\n    let (tx, rx) = channel::<()>();\n    drop(tx);\n}\n",
        ),
        (
            "F1 at 699228e4: a drain whose sender is dropped inside the loop",
            "let (tx, rx) = channel::<()>();\n\
             while let Ok(_) = rx.RECV {\n    drop(tx);\n}\n",
        ),
        (
            "F1 at 699228e4: a drain whose sender is dropped after the loop",
            "let (tx, rx) = channel::<()>();\n\
             while let Ok(_) = rx.RECV {}\n\
             drop(tx);\n",
        ),
        (
            "#42023 F1: a drain whose sender std::mem::drop drops after the loop",
            "let (tx, rx) = channel::<()>();\n\
             while let Ok(_) = rx.RECV {}\n\
             std::mem::drop(tx);\n",
        ),
        (
            "#42023 F1: a drain whose sender a qualified drop in a closure drops",
            "let (tx, rx) = channel::<()>();\n\
             let later = move || std::mem::drop(tx);\n\
             while let Ok(_) = rx.RECV {}\n",
        ),
        (
            "#42081 F1: a local `mod mem` whose drop forgets the sender",
            "mod mem {\n    pub fn drop<T>(t: T) {\n        std::mem::forget(t)\n    }\n}\n\
             let (tx, rx) = channel::<u8>();\n\
             mem::drop(tx);\n\
             while let Ok(n) = rx.RECV {}\n",
        ),
        (
            "#42081 F1: a local `fn drop` that forgets the sender",
            "fn drop<T>(t: T) {\n    std::mem::forget(t)\n}\n\
             let (tx, rx) = channel::<u8>();\n\
             drop(tx);\n\
             while let Ok(n) = rx.RECV {}\n",
        ),
        (
            "#42081 F1: a `drop` imported from another module",
            "use other::drop;\n\
             let (tx, rx) = channel::<u8>();\n\
             drop(tx);\n\
             while let Ok(n) = rx.RECV {}\n",
        ),
        (
            "#42081 F1: a `mem` imported from another crate",
            "use other::mem;\n\
             let (tx, rx) = channel::<u8>();\n\
             mem::drop(tx);\n\
             while let Ok(n) = rx.RECV {}\n",
        ),
        (
            "#42111 F1: std's drop imported through a std root the source rebinds",
            "use crate::fake as std;\n\
             use std::mem::drop as release_tx;\n\
             let (tx, rx) = channel::<u8>();\n\
             release_tx(tx);\n\
             while let Ok(n) = rx.RECV {}\n",
        ),
        (
            "#42111 F1: core's mem imported through a core root the source rebinds",
            "use self::fake as core;\n\
             use core::mem;\n\
             let (tx, rx) = channel::<u8>();\n\
             mem::drop(tx);\n\
             while let Ok(n) = rx.RECV {}\n",
        ),
        (
            "#42111 F1: a local `mod std` whose mem::drop forgets",
            "mod std {\n    pub mod mem {\n        pub fn drop<T>(t: T) {\n            \
             core::mem::forget(t)\n        }\n    }\n}\n\
             let (tx, rx) = channel::<u8>();\n\
             std::mem::drop(tx);\n\
             while let Ok(n) = rx.RECV {}\n",
        ),
        (
            "#42111 F2: a method-local `use std::mem::forget as drop`",
            "impl Probe {\n    fn t() {\n        use std::mem::forget as drop;\n        \
             let (tx, rx) = channel::<u8>();\n        drop(tx);\n        \
             while let Ok(n) = rx.RECV {}\n    }\n}\n",
        ),
        (
            "#41970 F1 (same class): a `#[cfg(test)] fn drop` that forgets shadows test code",
            "#[cfg(test)]\nfn drop<T>(t: T) {\n    std::mem::forget(t)\n}\n\
             let (tx, rx) = channel::<u8>();\n\
             drop(tx);\n\
             while let Ok(n) = rx.RECV {}\n",
        ),
        (
            "#41970 F1 (same class): a platform-gated `mod mem` may be the one that runs",
            "#[cfg(windows)]\nmod mem {\n    pub fn drop<T>(t: T) {\n        \
             std::mem::forget(t)\n    }\n}\n\
             let (tx, rx) = channel::<u8>();\n\
             mem::drop(tx);\n\
             while let Ok(n) = rx.RECV {}\n",
        ),
        (
            "#41970 F1 (same class): a platform-gated `use std::mem::forget as drop`",
            "#[cfg(target_os = \"linux\")]\nuse std::mem::forget as drop;\n\
             let (tx, rx) = channel::<u8>();\n\
             drop(tx);\n\
             while let Ok(n) = rx.RECV {}\n",
        ),
        (
            "#42023 F1: a drain whose sender another function's drop drops",
            "let (tx, rx) = channel::<()>();\n\
             other::drop(tx);\n\
             while let Ok(_) = rx.RECV {}\n",
        ),
        (
            "F1 at 699228e4: a drain whose sender a closure drops, not a statement",
            "let (tx, rx) = channel::<()>();\n\
             let later = move || drop(tx);\n\
             while let Ok(_) = rx.RECV {}\n",
        ),
        (
            "F1 at 699228e4: a drain whose sender a block beside it drops",
            "let (tx, rx) = channel::<()>();\n\
             if done {\n    drop(tx);\n}\n\
             while let Ok(_) = rx.RECV {}\n",
        ),
        ("F2: a call's argument", "consume(rx.RECV);\n"),
        ("F2: a value used by drop", "drop(rx.RECV);\n"),
        ("F2: a call's last argument after a comma", "consume(1, rx.RECV);\n"),
        ("F2: an assert! argument", "assert!(rx.RECV.is_ok());\n"),
        ("F2: a format! argument", "let shown = format!(\"{:?}\", rx.RECV);\n"),
        ("F2: an assert_eq! argument", "assert_eq!(arrived.RECV, Ok(()));\n"),
        ("F2: an assert_eq! second argument", "assert_eq!(Ok(()), arrived.RECV);\n"),
        ("F2: an assert_eq! with a message", "assert_eq!(arrived.RECV, Ok(()), \"arrived\");\n"),
        ("F2: a blocking_recv argument", "consume(rx.blocking_RECV);\n"),
        ("#41842 F2: a blocking_recv in assert!", "assert!(rx.blocking_RECV.is_some());\n"),
        ("#41842 F2: a blocking_recv in assert_eq!", "assert_eq!(rx.blocking_RECV, Some(1));\n"),
        ("#41842 F2: a recv as assert_eq!'s last argument", "assert_eq!(Ok(1), rx.RECV);\n"),
        ("#41842 F2: a recv in a matches! in assert!", "assert!(matches!(rx.RECV, Ok(_)));\n"),
        ("F2: a blocking_recv handed to a timeout", "timeout(d, rx.blocking_RECV);\n"),
        ("sweep: a comparison", "let same = arrived.RECV == Ok(());\n"),
        ("sweep: a call's argument inside a timeout", "consume(timeout(d, wrap(rx.RECV)));\n"),
        ("sweep: a select! arm with no timeout", "tokio::select! {\n    n = rx.RECV => n,\n}\n"),
        (
            "a blocking receive in a timed select future",
            "timeout(d, async { tokio::select! { n = rx.blocking_RECV => n } }).await;",
        ),
        (
            "a synchronous receive in a timed select handler",
            "timeout(d, async { tokio::select! { n = ready() => rx.RECV } }).await;",
        ),
        (
            "a synchronous block evaluated before timeout",
            "timeout(d, { tokio::select! { n = rx.RECV => n } }).await;",
        ),
        (
            "a nested async block can outlive a timeout",
            "timeout(d, async { spawn(async { tokio::select! { n = rx.RECV => n } }); }).await;",
        ),
        (
            "a nested function does not inherit a timeout",
            "timeout(d, async { async fn other() { tokio::select! { n = rx.RECV => n } } }).await;",
        ),
        (
            "an async closure does not inherit a timeout",
            "timeout(d, async { let later = async || { tokio::select! { n = rx.RECV => n } }; }).await;",
        ),
        (
            "an unknown macro can move work outside a timeout",
            "timeout(d, async { spawn_work! { tokio::select! { n = rx.RECV => n } } }).await;",
        ),
        ("sweep: a park name in an argument, not the receiver", "pick(release).RECV.unwrap();\n"),
        ("sweep: a park name on another field", "self.release.held.RECV.unwrap();\n"),
    ];
    /// `(shape, file)`: a file's `#[cfg(test)]` module, which the scan must read (one range at
    /// least) and whose wait it must flag. The first three are the brace shapes that hid
    /// server/upload_frames.rs, forum.rs and hub/pool/spare.rs from 06f7b35a's scan.
    const MODULES: &[(&str, &str)] = &[
        (
            "F1': a `{` in a byte string (server/upload_frames.rs)",
            "fn live() {}\n#[cfg(test)]\nmod tests {\n    fn t() {\n        \
             let bad = b\"XXXX\\0\\0\\0\\x01{\";\n        arrived.RECV.unwrap();\n    }\n}\n",
        ),
        (
            "F1': a `{` in an escaped JSON string (forum.rs)",
            "#[cfg(test)]\nmod tests {\n    fn t() {\n        \
             f.write_all(b\"{\\\"type\\\":\\\"post\\\"\").unwrap();\n        \
             arrived.RECV.unwrap();\n    }\n}\n",
        ),
        (
            "F1': a `{` in a string (hub/pool/spare.rs)",
            "#[cfg(test)]\nmod tests {\n    fn t() {\n        \
             std::fs::write(&path, b\"{not json\").unwrap();\n        arrived.RECV.unwrap();\n    }\n}\n",
        ),
        (
            "F1': a `{` in a char and a comment",
            "#[cfg(test)]\nmod tests {\n    // an open `{`\n    fn t() {\n        \
             let open = '{';\n        arrived.RECV.unwrap();\n    }\n}\n",
        ),
        (
            "#41842 F1: a `}` in a string, a raw string and a comment (hub/restart_resume.rs)",
            "#[cfg(test)]\nmod tests {\n    fn t() {\n        let a = \"}\";\n        \
             let b = r#\"}\"#;\n        // }\n    }\n    fn u() {\n        \
             arrived.RECV.unwrap();\n    }\n}\n",
        ),
        (
            "F1': a `}` in a string closes nothing",
            "#[cfg(test)]\nmod tests {\n    fn t() {\n        \
             let close = \"}}\";\n    }\n    fn u() {\n        arrived.RECV.unwrap();\n    }\n}\n",
        ),
    ];
    /// `(shape, test source)`: waits that end on their own. None may be flagged.
    const EXEMPT: &[(&str, &str)] = &[
        (
            "F1: a real drain: the test drops the sender first",
            "let (tx, rx) = std::sync::mpsc::channel::<u8>();\n\
             tx.send(1).unwrap();\n\
             drop(tx);\n\
             while let Ok(n) = rx.RECV {\n    seen.push(n);\n}\n",
        ),
        (
            "F1: a real drain of a tokio channel the test closes",
            "let (mut tx, mut rx) = tokio::sync::mpsc::channel::<u8>(4);\n\
             rx.close();\n\
             while let Some(n) = rx.blocking_RECV {}\n",
        ),
        (
            "F1: a drain whose sender is dropped before the loop, in an enclosing block",
            "fn t() {\n    let (tx, rx) = channel::<u8>();\n    drop(tx);\n    \
             if go {\n        while let Ok(n) = rx.RECV {}\n    }\n}\n",
        ),
        (
            "#42023 F1: a drain whose sender std::mem::drop drops first",
            "let (tx, rx) = channel::<u8>();\n\
             std::mem::drop(tx);\n\
             while let Ok(n) = rx.RECV {}\n",
        ),
        (
            "#42023 F1: a drain whose sender core::mem::drop drops first",
            "let (tx, rx) = channel::<u8>();\n\
             ::core::mem::drop(tx);\n\
             while let Ok(n) = rx.RECV {}\n",
        ),
        (
            "#42023 F1: a drain whose sender mem::drop drops first, with `use std::mem;`",
            "use std::mem;\n\
             let (tx, rx) = channel::<u8>();\n\
             mem::drop(tx);\n\
             while let Ok(n) = rx.RECV {}\n",
        ),
        (
            "#42081 F1: std's drop imported under another name",
            "use std::mem::drop as release_tx;\n\
             let (tx, rx) = channel::<u8>();\n\
             release_tx(tx);\n\
             while let Ok(n) = rx.RECV {}\n",
        ),
        (
            "#42081 F1: std's mem imported under another name",
            "use std::mem as m;\n\
             let (tx, rx) = channel::<u8>();\n\
             m::drop(tx);\n\
             while let Ok(n) = rx.RECV {}\n",
        ),
        (
            "#42081 F1: core's drop imported by name",
            "use core::mem::drop;\n\
             let (tx, rx) = channel::<u8>();\n\
             drop(tx);\n\
             while let Ok(n) = rx.RECV {}\n",
        ),
        (
            "#42081 F1: a `Drop` impl's `fn drop` is a method, not a shadow of the prelude's",
            "impl Drop for Guard {\n    fn drop(&mut self) {}\n}\n\
             let (tx, rx) = channel::<u8>();\n\
             drop(tx);\n\
             while let Ok(n) = rx.RECV {}\n",
        ),
        (
            "#42111 F1: `::std::mem::drop` beside a rebound std root",
            "use crate::fake as std;\n\
             let (tx, rx) = channel::<u8>();\n\
             ::std::mem::drop(tx);\n\
             while let Ok(n) = rx.RECV {}\n",
        ),
        (
            "#42111 F1: `use ::std::mem::drop as release_tx` beside a rebound std root",
            "use crate::fake as std;\n\
             use ::std::mem::drop as release_tx;\n\
             let (tx, rx) = channel::<u8>();\n\
             release_tx(tx);\n\
             while let Ok(n) = rx.RECV {}\n",
        ),
        (
            "#42111 F2: a method-local `use std::mem`",
            "impl Probe {\n    fn t() {\n        use std::mem;\n        \
             let (tx, rx) = channel::<u8>();\n        mem::drop(tx);\n        \
             while let Ok(n) = rx.RECV {}\n    }\n}\n",
        ),
        (
            "#42023 F1: a drain whose sender a turbofish drop drops first",
            "let (tx, rx) = channel::<u8>();\n\
             std::mem::drop::<Sender<u8>>(tx);\n\
             while let Ok(n) = rx.RECV {}\n",
        ),
        ("F2: a tokio timeout", "let got = tokio::time::timeout(d, rx.RECV).await;\n"),
        (
            "F2: a tokio timeout across lines",
            "let got = tokio::time::timeout(\n    Duration::from_secs(5),\n    rx.RECV,\n)\n.await;\n",
        ),
        ("F2: a timeout_at", "let got = tokio::time::timeout_at(deadline, self.rx.RECV).await;\n"),
        (
            "an inbox acknowledgement selected inside a timed async block",
            "tokio::time::timeout(d, async { tokio::select! { result = &mut prompt => panic!(), ack = rx.RECV => ack.expect(\"acceptance\"), } }).await;",
        ),
        (
            "a selected receive in a timed async move block",
            "timeout_at(deadline, async move { if ready { tokio::select! { n = rx.RECV => n } } },).await;",
        ),
        (
            "F2: a timeout in a select! arm",
            "tokio::select! {\n    n = tokio::time::timeout(d, rx.RECV) => n,\n}\n",
        ),
        ("F2: a join! call", "let (a, b) = tokio::join!(left.RECV, right.RECV);\n"),
        ("F2: a join call", "let (a, b) = futures::future::join(left.RECV, right.RECV).await;\n"),
        ("an awaited future", "let line = rx.RECV.await;\n"),
        ("#41842 F2: an awaited future in assert_eq!", "assert_eq!(rx.RECV.await, Some(1));\n"),
        (
            "#41842 F2: an awaited future as assert_eq!'s last argument",
            "assert_eq!(Some(1), rx.RECV.await);\n",
        ),
        ("#41842 F2: an awaited future in assert!", "assert!(rx.RECV.await.is_some());\n"),
        ("a release park", "let _ = release.RECV;\n"),
        ("a release park behind a lock", "let _ = self.release.lock().unwrap().RECV;\n"),
        (
            "a release park in block_in_place",
            "let _ = tokio::task::block_in_place(|| release.blocking_RECV);\n",
        ),
        ("a release park across a line break", "release\n    .RECV\n    .unwrap();\n"),
        ("a gate park", "self.gate.lock().unwrap().RECV.unwrap();\n"),
        ("a comment naming a wait", "// waits on `rx.RECV` here\nlet x = 1;\n"),
        ("a string naming a wait", "let shown = \"rx.RECV\";\n"),
    ];
    let source = |text: &str| text.replace("RECV", "recv()");
    let mut wrong = Vec::new();
    for (shape, text) in FLAGGED {
        if scan_test_waits(&source(text), true).waits.is_empty() {
            wrong.push(format!("not flagged: {shape}"));
        }
    }
    for (shape, text) in MODULES {
        let scan = scan_test_waits(&source(text), false);
        if scan.ranges == 0 {
            wrong.push(format!("module not read: {shape}"));
        } else if scan.waits.is_empty() {
            wrong.push(format!("not flagged: {shape}"));
        }
    }
    for (shape, text) in EXEMPT {
        let waits = scan_test_waits(&source(text), true).waits;
        if !waits.is_empty() {
            let calls: Vec<&str> = waits.iter().map(|w| w.call.as_str()).collect();
            wrong.push(format!("flagged: {shape}: {calls:?}"));
        }
    }
    // F2 at 699228e4: a `mod child;` inside an inline `#[cfg(test)]` module is a test file, read
    // from where the module tree puts it (`#[path]` when given).
    type Files<'a> = &'a [(&'a str, &'a str)];
    let crates: &[(&str, Files<'_>)] = &[
        (
            "a raw-string brace before a wait in an extracted test module",
            &[
                ("hub/resume.rs", "#[cfg(test)]\n#[path = \"resume_checks.rs\"]\nmod tests;\n"),
                (
                    "hub/resume_checks.rs",
                    "fn before() { let text = r#\"}\"#; }\n\
                     fn after() { arrived.RECV.unwrap(); }\n",
                ),
            ],
        ),
        (
            "F2 at 699228e4: a child of an inline test module, by name",
            &[
                ("hub/foo.rs", "fn live() {}\n#[cfg(test)]\nmod tests {\n    mod child;\n}\n"),
                ("hub/foo/tests/child.rs", "fn t() {\n    arrived.RECV.unwrap();\n}\n"),
            ],
        ),
        (
            "F2 at 699228e4: a child of an inline test module in a mod.rs, as a folder",
            &[
                ("hub/mod.rs", "#[cfg(test)]\nmod checks {\n    mod deep;\n}\n"),
                ("hub/checks/deep/mod.rs", "fn t() {\n    arrived.RECV.unwrap();\n}\n"),
            ],
        ),
        (
            "F2 at 699228e4: a child of an inline test module, by #[path]",
            &[
                (
                    "hub/foo.rs",
                    "#[cfg(test)]\nmod tests {\n    #[path = \"probe.rs\"]\n    mod child;\n}\n",
                ),
                ("hub/foo/tests/probe.rs", "fn t() {\n    arrived.RECV.unwrap();\n}\n"),
            ],
        ),
        (
            "#42023 F2: a child of an inline test module, by a raw-string #[path]",
            &[
                (
                    "hub/foo.rs",
                    "#[cfg(test)]\nmod tests {\n    #[path = r\"raw.rs\"]\n    mod child;\n}\n",
                ),
                ("hub/foo/tests/raw.rs", "fn t() {\n    arrived.RECV.unwrap();\n}\n"),
            ],
        ),
        (
            "#42023 F2: a test file's child by a hashed raw-string #[path]",
            &[
                ("hub/foo_tests.rs", "#[path = r#\"support/hashed.rs\"#]\nmod held;\n"),
                ("hub/support/hashed.rs", "fn t() {\n    arrived.RECV.unwrap();\n}\n"),
            ],
        ),
        (
            "#42023 F2: a test file's child by an escaped #[path]",
            &[
                ("hub/foo_tests.rs", "#[path = \"support/\\x65scaped.rs\"]\nmod held;\n"),
                ("hub/support/escaped.rs", "fn t() {\n    arrived.RECV.unwrap();\n}\n"),
            ],
        ),
        (
            "F2: a test file's child by #[path] outside src/",
            &[
                ("hub/foo_tests.rs", "#[path = \"../../tests/support/held.rs\"]\nmod held;\n"),
                ("../tests/support/held.rs", "fn t() {\n    arrived.RECV.unwrap();\n}\n"),
            ],
        ),
        (
            "F2 at 699228e4: a grandchild of an inline test module",
            &[
                ("hub/foo.rs", "#[cfg(test)]\nmod tests {\n    mod child;\n}\n"),
                ("hub/foo/tests/child.rs", "mod grand;\n"),
                ("hub/foo/tests/child/grand.rs", "fn t() {\n    arrived.RECV.unwrap();\n}\n"),
            ],
        ),
    ];
    for (shape, files) in crates {
        let files: Vec<(PathBuf, String)> =
            files.iter().map(|(path, text)| (PathBuf::from(path), source(text))).collect();
        let child = files.last().map(|(path, _)| path.to_string_lossy().to_string());
        if !scan_crate(&files).waits.iter().any(|(path, _)| Some(path) == child.as_ref()) {
            wrong.push(format!("child file not read: {shape}"));
        }
    }
    // A test module's name is no test file elsewhere: stress/mod.rs's `#[cfg(test)] mod outbox;`
    // is stress/outbox.rs, not server/outbox.rs's live code.
    let files: Vec<(PathBuf, String)> = [
        ("stress/mod.rs", "#[cfg(test)]\nmod outbox;\n"),
        ("stress/outbox.rs", "fn t() {}\n"),
        ("server/outbox.rs", "fn live() {\n    arrived.RECV.unwrap();\n}\n"),
    ]
    .iter()
    .map(|(path, text)| (PathBuf::from(path), source(text)))
    .collect();
    let flagged: Vec<String> = scan_crate(&files).waits.into_iter().map(|(path, _)| path).collect();
    if !flagged.is_empty() {
        wrong.push(format!("a test module's name made another file test code: {flagged:?}"));
    }
    assert!(wrong.is_empty(), "the bounded-wait scan judges by text shape:\n{}", wrong.join("\n"));
}
