use super::*;

/// `self::` and `super::` resolve through the module's own imports (the parent module's for
/// `super`), and a glob of `std::fs` claims only the names std::fs exports: any other name is
/// looked up in the scopes around it (#41970 review F1, F2).
#[test]
fn the_lint_resolves_self_super_and_std_fs_glob_names() {
    let fixture = r#"
        mod store {
            pub mod disk {
                pub struct Probe;
                pub fn exists(_: &Path) -> bool { true }
                pub fn metadata(_: &Path) -> Option<u64> { None }
            }
        }
        mod through_self {
            use std::fs::symlink_metadata;
            fn a(p: &Path) -> bool { self::symlink_metadata(p).is_ok() }
        }
        mod parent {
            use std::fs::metadata;
            mod child {
                fn a(p: &Path) -> bool { super::metadata(p).is_ok() }
            }
        }
        mod glob_in_a_block {
            use std::path::Path;
            fn a(p: &Path) -> bool {
                use std::fs::*;
                Path::exists(p)
            }
        }
        mod self_local {
            fn metadata(_: &Path) -> bool { true }
            fn a(p: &Path) -> bool {
                use std::fs::metadata;
                self::metadata(p)
            }
        }
        mod glob_falls_through {
            use crate::store::disk::Probe;
            fn a(p: &Path) -> bool {
                use std::fs::*;
                Probe::exists(p) && Probe::metadata(p).is_some()
            }
        }
    "#;
    let file = syn::parse_file(fixture).unwrap();
    let rows: Vec<String> = rows_in("x.rs", &file)
        .into_iter()
        .map(|row| row.split_once(' ').map(|(_, what)| what.to_string()).unwrap_or(row))
        .collect();
    assert_eq!(
        rows,
        [
            "self::symlink_metadata(..) (std::fs::symlink_metadata)",
            "super::metadata(..) (std::fs::metadata)",
            "Path::exists(..)",
        ],
    );
}

/// A `self::`/`super::` path an alias names resolves on (`use self::symlink_metadata as sm;`),
/// and a file-backed child module's `super::` sees the module that declares it: one class, "a
/// `self::`/`super::` resolution stops early" (#42003 review). A parent's `metadata` that is a
/// local fn is not std's.
#[test]
fn the_lint_resolves_self_super_through_aliases() {
    let fixture = r#"
        mod self_alias {
            use std::fs::symlink_metadata;
            use self::symlink_metadata as sm;
            fn a(p: &Path) -> bool { sm(p).is_ok() }
        }
        mod super_alias {
            use std::fs::metadata;
            mod child {
                use super::metadata as m;
                fn a(p: &Path) -> bool { m(p).is_ok() }
            }
        }
        mod self_alias_local {
            fn metadata(_: &Path) -> bool { true }
            use self::metadata as m;
            fn a(p: &Path) -> bool { m(p) }
        }
    "#;
    let file = syn::parse_file(fixture).unwrap();
    let rows: Vec<String> = rows_in("x.rs", &file)
        .into_iter()
        .map(|row| row.split_once(' ').map(|(_, what)| what.to_string()).unwrap_or(row))
        .collect();
    assert_eq!(rows, ["sm(..) (std::fs::symlink_metadata)", "m(..) (std::fs::metadata)"],);
}

/// A `#[cfg(test)]` or `#[test]` fn (or module) is not built outside tests, so it shadows no
/// import there: `metadata(p)` and a child's `super::metadata(p)` under `use std::fs::metadata;`
/// are std's although a test-only `fn metadata` sits beside the import (#42026 review). A plain
/// local `fn metadata` still shadows.
#[test]
fn the_lint_ignores_test_only_items_that_shadow_an_import() {
    let fixture = r#"
        mod own_cfg_test {
            use std::fs::metadata;
            #[cfg(test)]
            fn metadata(_: &Path) -> bool { true }
            fn a(p: &Path) -> bool { metadata(p).is_ok() }
        }
        mod own_test_attr {
            use std::fs::metadata;
            #[test]
            fn metadata() {}
            fn a(p: &Path) -> bool { metadata(p).is_ok() }
        }
        mod parent_cfg_test {
            use std::fs::metadata;
            #[cfg(test)]
            fn metadata(_: &Path) -> bool { true }
            mod child {
                fn a(p: &Path) -> bool { super::metadata(p).is_ok() }
            }
        }
        mod parent_test_mod {
            use std::fs::metadata;
            #[cfg(test)]
            mod metadata {}
            mod child {
                fn a(p: &Path) -> bool { super::metadata(p).is_ok() }
            }
        }
        mod own_local {
            fn metadata(_: &Path) -> bool { true }
            fn a(p: &Path) -> bool { metadata(p) }
        }
        mod parent_local {
            fn metadata(_: &Path) -> bool { true }
            mod child {
                fn a(p: &Path) -> bool { super::metadata(p) }
            }
        }
    "#;
    let file = syn::parse_file(fixture).unwrap();
    let rows: Vec<String> = rows_in("x.rs", &file)
        .into_iter()
        .map(|row| row.split_once(' ').map(|(_, what)| what.to_string()).unwrap_or(row))
        .collect();
    assert_eq!(
        rows,
        [
            "metadata(..) (std::fs::metadata)",
            "metadata(..) (std::fs::metadata)",
            "super::metadata(..) (std::fs::metadata)",
            "super::metadata(..) (std::fs::metadata)",
        ],
    );
}

/// The rows of the tree rooted at `src/store.rs` under `src`, sorted.
fn tree_rows(src: &Path) -> Vec<String> {
    let mut out = Vec::new();
    load(&src.join("store.rs"), &src.join("store"), vec!["crate".into()], &mut out);
    let modules = Modules::on_disk(&src.join("store.rs"), &src.join("store"));
    let mut rows: Vec<String> = out
        .iter()
        .flat_map(|(path, module, file)| {
            let rel = path.strip_prefix(src).unwrap_or(path).to_string_lossy().replace('\\', "/");
            rows_in_module(&rel, module, file, &modules)
        })
        .collect();
    rows.sort();
    rows
}

/// A file-backed child module (`mod child;`) is read inside the modules that declare it: its
/// `super::metadata(p)` resolves through the parent's `use std::fs::metadata;`, through an inline
/// parent too, and `super::super::` two modules out. A parent whose `metadata` is a local fn
/// gives no row.
#[test]
fn the_lint_reads_a_file_backed_child_in_its_parent() {
    let dir = tempfile::tempdir().unwrap();
    let src = dir.path();
    let files = [
        (
            "store.rs",
            "use std::fs::metadata;\nmod child;\nmod shadowed;\n\
             mod inline {\n    use std::fs::symlink_metadata;\n    mod deep;\n}\n",
        ),
        ("store/child.rs", "fn a(p: &Path) -> bool {\n    super::metadata(p).is_ok()\n}\n"),
        ("store/shadowed.rs", "fn metadata(_: &Path) -> bool { true }\nmod grandchild;\n"),
        (
            "store/shadowed/grandchild.rs",
            "fn a(p: &Path) -> bool {\n    super::metadata(p)\n}\n\
             fn b(p: &Path) -> bool {\n    super::super::metadata(p).is_ok()\n}\n",
        ),
        (
            "store/inline/deep.rs",
            "fn a(p: &Path) -> bool {\n    super::symlink_metadata(p).is_ok()\n}\n",
        ),
    ];
    for (rel, text) in files {
        let path = src.join(rel);
        std::fs::create_dir_all(path.parent().unwrap()).unwrap();
        std::fs::write(&path, text).unwrap();
    }
    assert_eq!(
        tree_rows(src),
        [
            "store/child.rs:2 super::metadata(..) (std::fs::metadata)",
            "store/inline/deep.rs:2 super::symlink_metadata(..) (std::fs::symlink_metadata)",
            "store/shadowed/grandchild.rs:5 super::super::metadata(..) (std::fs::metadata)",
        ],
    );
}

/// The rows of `fixture`, read as a crate's root module, without their locations.
fn rows_of(fixture: &str) -> Vec<String> {
    rows_in("x.rs", &syn::parse_file(fixture).unwrap())
        .into_iter()
        .map(|row| row.split_once(' ').map(|(_, what)| what.to_string()).unwrap_or(row))
        .collect()
}

/// #42003 review F1: "STD_FS_ITEMS lacks std::fs::try_exists (glob import misses it)".
#[test]
fn the_lint_reads_try_exists_through_a_std_fs_glob() {
    let rows = rows_of(
        r#"
        mod globbed {
            use std::fs::*;
            fn a(p: &Path) -> bool { try_exists(p).unwrap_or(false) }
        }
        "#,
    );
    assert_eq!(rows, ["try_exists(..) (std::fs::try_exists)"]);
}

/// #42139 review F1: an import under a `#[cfg(..)]` that aliases a std::fs function is followed
/// when it is written through another import (`fs::`) or `self::`, not only when it starts with
/// `std`.
#[test]
fn the_lint_follows_a_cfg_gated_import_alias() {
    let rows = rows_of(
        r#"
        mod gated_alias {
            use std::fs;
            #[cfg(unix)]
            use fs::symlink_metadata as sm;
            #[cfg(windows)]
            use self::fs::metadata as m;
            fn a(p: &Path) -> bool { sm(p).is_ok() }
            fn b(p: &Path) -> bool { m(p).is_ok() }
        }
        "#,
    );
    assert_eq!(rows, ["sm(..) (std::fs::symlink_metadata)", "m(..) (std::fs::metadata)"]);
}

/// The resolver fails closed (#42003 review: "a call the resolver can't settle to a known
/// non-fs path is reported, not skipped"): a `super::` past the crate root, another crate's
/// `metadata`, a module the lint cannot read, an import into one and a loop of imports are rows,
/// and a `crate::` path is followed to what it names. A call it settles on a known item that is
/// not a read (the prelude's, another crate's other functions, a local fn, `Self::`,
/// `crate::home_fs`, a fn or module defined once per `cfg` arm) is none, and so is test-only
/// code (`#[cfg(test)] if ..`).
#[test]
fn the_lint_reports_a_call_it_cannot_resolve() {
    let rows = rows_of(
        r#"
        mod gone;
        mod inner {
            pub use std::fs::metadata;
        }
        fn a(p: &Path) -> bool { super::metadata(p).is_ok() }
        fn b(p: &Path) -> bool { tokio::fs::metadata(p).is_ok() }
        fn c(p: &Path) -> bool { gone::probe(p) }
        fn d(p: &Path) -> bool {
            use self::gone::probe as q;
            q(p)
        }
        fn e(p: &Path) -> bool { crate::inner::metadata(p).is_ok() }
        mod cycle {
            use self::b as a;
            use self::a as b;
            fn c(p: &Path) -> bool { a(p) }
        }
        struct Store;
        impl Store {
            fn known(&self, p: &Path) -> bool {
                let _ = Vec::<u8>::new();
                let _ = String::from("x");
                let _ = serde_json::from_str::<u8>("1");
                let _ = crate::home_fs::metadata(p);
                Self::helper(p) && helper(p) && Some(1).is_some()
            }
            fn helper(_: &Path) -> bool { true }
        }
        fn helper(_: &Path) -> bool { true }
        mod arms {
            #[cfg(unix)]
            pub fn probe(_: &Path) -> bool { true }
            #[cfg(not(unix))]
            pub fn probe(_: &Path) -> bool { false }
        }
        #[cfg(windows)]
        mod win {
            pub fn open(_: &Path) -> bool { true }
        }
        fn per_platform(p: &Path) -> bool { crate::arms::probe(p) && crate::win::open(p) }
        fn test_only(p: &Path) {
            #[cfg(test)]
            if p.is_absolute() {
                gone::probe(p);
            }
        }
        "#,
    );
    assert_eq!(
        rows,
        [
            "super::metadata(..) (unresolved: super::metadata)",
            "tokio::fs::metadata(..)",
            "gone::probe(..) (unresolved: crate::gone::probe)",
            "q(..) (unresolved: crate::gone::probe)",
            "crate::inner::metadata(..)",
            "a(..) (unresolved: a loop of imports)",
        ],
    );
}

/// #42352 review F1: "a type alias is treated as the item's own path. With `type Path =
/// std::path::Path`, `Path::exists(p)` settles as Own and gives no row." The class: a name bound
/// to another path (a type alias, a `const` or `static` bound to a function, `Self` in an impl, a
/// `<T>::` qualified path) is followed to what it names, never settled as this crate's own item.
/// An alias of this crate's own type gives no row.
#[test]
fn the_lint_follows_type_aliases_and_other_names_for_a_path() {
    let rows = rows_of(
        r#"
        mod aliased {
            type Path = std::path::Path;
            fn a(p: &Path) -> bool { Path::exists(p) }
        }
        mod relative {
            use std::path;
            pub type P = path::PathBuf;
        }
        mod through_import {
            use crate::relative::P;
            fn a(p: &std::path::Path) -> bool { P::try_exists(p).unwrap_or(false) }
        }
        mod fn_const {
            const PROBE: fn(&std::path::Path) -> std::io::Result<std::fs::Metadata> =
                std::fs::metadata;
            fn a(p: &std::path::Path) -> bool { PROBE(p).is_ok() }
        }
        mod self_type {
            trait Probe { fn probe(&self) -> bool; }
            impl Probe for std::path::Path {
                fn probe(&self) -> bool { Self::exists(self) }
            }
        }
        mod qualified {
            type P = std::path::Path;
            fn a(p: &std::path::Path) -> bool { <P>::exists(p) }
        }
        mod own_alias {
            struct LocalStore;
            impl LocalStore { fn exists(_: &str) -> bool { true } }
            type Store = LocalStore;
            fn a() -> bool { Store::exists("x") && Self_::ok() }
            struct Self_;
            impl Self_ { fn ok() -> bool { Self::exists_here() } fn exists_here() -> bool { true } }
        }
        "#,
    );
    assert_eq!(
        rows,
        [
            "Path::exists(..)",
            "P::try_exists(..)",
            "std::fs::metadata as a value",
            "PROBE(..) (std::fs::metadata)",
            "Self::exists(..)",
            "<P>::exists(..)",
        ],
    );
}

/// #42352 review F2: "nested glob re-exports aren't followed. `mod a { pub use std::fs::metadata
/// as probe; } mod b { pub use crate::a::*; } use b::*;` then `probe(p)` gives no row." A glob is
/// followed through the globs it reaches, an `as` rename too; a glob into a module the lint
/// cannot read brings in any name, so the call is unresolved; a cycle of globs ends.
#[test]
fn the_lint_follows_nested_glob_re_exports() {
    let rows = rows_of(
        r#"
        mod a { pub use std::fs::metadata as probe; }
        mod b { pub use crate::a::*; }
        use b::*;
        fn review(p: &Path) -> bool { probe(p).is_ok() }
        mod c { pub use super::b::*; }
        mod deeper {
            use crate::c::*;
            fn f(p: &Path) -> bool { probe(p).is_ok() }
        }
        mod gone;
        mod into_unreadable {
            use crate::gone::*;
            fn f(p: &Path) -> bool { look(p) }
        }
        mod x { pub use super::y::*; }
        mod y { pub use super::x::*; }
        mod cycle {
            use crate::x::*;
            fn f(p: &Path) -> Result<bool, ()> { Ok(p.is_absolute()) }
        }
        "#,
    );
    assert_eq!(
        rows,
        [
            "probe(..) (std::fs::metadata)",
            "probe(..) (std::fs::metadata)",
            "look(..) (unresolved: crate::gone::look)",
        ],
    );
}

/// A read bound to a local is still a read: `let f = std::fs::metadata; f(p)`, and `let f =
/// metadata;` after `use std::fs::metadata;`, are rows at the binding (a read as a value) and at
/// the call. A local bound later does not hide an earlier call of the import it shadows, and
/// locals named like a read (`exists`, `metadata`, a closure's `try_exists`) are none.
#[test]
fn the_lint_follows_a_read_bound_to_a_local() {
    let rows = rows_of(
        r#"
        mod direct {
            fn a(p: &Path) -> bool {
                let f = std::fs::metadata;
                f(p).is_ok()
            }
        }
        mod imported {
            use std::fs::metadata;
            fn a(p: &Path) -> bool {
                let f = metadata;
                f(p).is_ok()
            }
        }
        mod shadowed_later {
            use std::fs::metadata;
            fn a(p: &Path) -> bool {
                let ok = metadata(p).is_ok();
                let metadata = 1;
                ok && metadata == 1
            }
        }
        mod plain_locals {
            fn a(exists: bool, p: &Path) -> bool {
                let metadata = p.as_os_str().len();
                let f = |try_exists: bool| try_exists;
                exists && metadata > 0 && f(exists)
            }
        }
        "#,
    );
    assert_eq!(
        rows,
        [
            "std::fs::metadata as a value",
            "f(..) (std::fs::metadata)",
            "metadata as a value (std::fs::metadata)",
            "f(..) (std::fs::metadata)",
            "metadata(..) (std::fs::metadata)",
        ],
    );
}

/// A read passed as a value is a read: `.map(std::fs::metadata)`, `.and_then(fs::symlink_metadata)`,
/// `.map(Path::exists)`, a struct field set to `fs::metadata`, `home_fs::exists_nofollow` as an
/// argument. Functions that are not reads (`Result::is_ok`, `Path::to_path_buf`, a local fn) and a
/// parameter called as a function are none.
#[test]
fn the_lint_reports_a_read_passed_as_a_value() {
    let rows = rows_of(
        r#"
        use std::fs;
        use std::path::Path;
        struct Probe { read: fn(&Path) -> std::io::Result<fs::Metadata> }
        fn a(paths: Vec<&Path>) -> usize {
            paths.into_iter().map(std::fs::metadata).filter(Result::is_ok).count()
        }
        fn b(p: Option<&Path>) -> bool {
            p.map(Path::exists).unwrap_or(false)
        }
        fn c(p: &Path) -> bool {
            Some(p).ok_or(()).and_then(fs::symlink_metadata).is_ok()
        }
        fn d() -> Probe { Probe { read: fs::metadata } }
        fn e(p: &Path) -> bool { run(crate::home_fs::exists_nofollow, p) }
        fn run(f: fn(&Path) -> bool, p: &Path) -> bool { f(p) }
        fn known(p: &Path) -> bool { Some(p).map(Path::to_path_buf).is_some() && run(own, p) }
        fn own(_: &Path) -> bool { true }
        "#,
    );
    assert_eq!(
        rows,
        [
            "std::fs::metadata as a value",
            "Path::exists as a value",
            "fs::symlink_metadata as a value",
            "fs::metadata as a value",
            "crate::home_fs::exists_nofollow as a value",
        ],
    );
}

/// A pattern's binding is visible only where Rust makes it so (#42366 review F1: "visit_expr_if
/// scopes locals across the whole `if`, so an `if let` binding is still visible in `else`. An
/// imported metadata/exists call in that else branch is read as the local and dropped from the
/// rows."): `if let` and a let chain in `then` only, never `else` or `else if`; `while let` in its
/// body; let-else in the rest of the block, not its `else`; a match arm in its guard and body;
/// a closure's parameters in its body; `for` in its body. Outside those, `metadata(p)` is the
/// import's, a row; inside, `metadata` is the local.
#[test]
fn the_lint_scopes_a_binding_where_rust_does() {
    let rows = rows_of(
        r#"
        use std::fs::metadata;
        fn review(x: Option<u8>, p: &Path) -> bool {
            if let Some(metadata) = x { metadata > 0 } else { metadata(p).is_ok() }
        }
        fn chain(x: Option<u8>, y: Option<u8>, p: &Path) -> bool {
            if let Some(a) = x && let Some(metadata) = y {
                a + metadata > 0
            } else {
                metadata(p).is_ok()
            }
        }
        fn else_if(x: Option<u8>, p: &Path) -> bool {
            if let Some(metadata) = x { metadata > 0 } else if metadata(p).is_ok() { true } else { false }
        }
        fn after_if(x: Option<u8>, p: &Path) -> bool {
            if let Some(metadata) = x { let _ = metadata; }
            metadata(p).is_ok()
        }
        fn while_let(mut x: Option<u8>, p: &Path) -> bool {
            while let Some(metadata) = x { x = None; let _ = metadata; }
            metadata(p).is_ok()
        }
        fn let_else(x: Option<u8>, p: &Path) -> u8 {
            let Some(metadata) = x else { return metadata(p).map_or(0, |_| 1); };
            metadata
        }
        fn arms(x: Option<u8>, p: &Path) -> bool {
            match x {
                Some(metadata) if metadata > 0 => metadata > 1,
                _ => metadata(p).is_ok(),
            }
        }
        fn closure(p: &Path) -> bool {
            let f = |metadata: u8| metadata > 0;
            f(1) && metadata(p).is_ok()
        }
        fn for_loop(xs: Vec<u8>, p: &Path) -> bool {
            for metadata in xs { let _ = metadata; }
            metadata(p).is_ok()
        }
        fn in_scope(x: Option<u8>) -> bool {
            if let Some(metadata) = x { metadata > 0 } else { false }
        }
        "#,
    );
    assert_eq!(rows, ["metadata(..) (std::fs::metadata)"; 9]);
}

/// Every operation in `home_fs.rs` whose Unix arm goes through the held home's descriptor
/// (`unix::...`) checks the held home in its other arms too (`held` or `held_read`): no
/// `home_fs` function that the store's reads go through is path-based on any platform (#41721
/// review F1: `exists_nofollow`'s Windows arm read by path with no check).
#[test]
fn every_home_fs_operation_checks_the_held_home_on_every_platform() {
    let path = PathBuf::from(crate::manifest_dir()).join("src/home_fs/ops.rs");
    let file = syn::parse_file(&std::fs::read_to_string(&path).unwrap()).unwrap();
    let red = unheld_arms(&file);
    assert!(
        red.is_empty(),
        "{} function(s) in home_fs.rs reach the held home on Unix and go by path elsewhere with \
         no check of the home: call `held` (a write) or `held_read` (a read) in that arm:\n  {}",
        red.len(),
        red.join("\n  ")
    );
}

/// The functions of `file` with a `#[cfg(unix)]` arm that calls `unix::...` and another `cfg`
/// arm that calls neither `held` nor `held_read`.
fn unheld_arms(file: &syn::File) -> Vec<String> {
    #[derive(Default)]
    struct Calls(HashSet<String>);
    impl<'ast> Visit<'ast> for Calls {
        fn visit_expr_call(&mut self, c: &'ast syn::ExprCall) {
            if let syn::Expr::Path(f) = &*c.func {
                let segments: Vec<String> =
                    f.path.segments.iter().map(|s| s.ident.to_string()).collect();
                self.0.insert(segments.join("::"));
            }
            syn::visit::visit_expr_call(self, c);
        }
    }
    fn cfg_text(attrs: &[syn::Attribute]) -> Option<String> {
        attrs.iter().find(|a| a.path().is_ident("cfg")).and_then(|a| match &a.meta {
            syn::Meta::List(list) => {
                Some(list.tokens.to_string().chars().filter(|c| !c.is_whitespace()).collect())
            }
            _ => None,
        })
    }
    let mut red = Vec::new();
    for item in &file.items {
        let syn::Item::Fn(f) = item else { continue };
        let mut arms: Vec<(String, Calls)> = Vec::new();
        for stmt in &f.block.stmts {
            let syn::Stmt::Expr(syn::Expr::Block(block), _) = stmt else { continue };
            let Some(cfg) = cfg_text(&block.attrs) else { continue };
            let mut calls = Calls::default();
            calls.visit_expr_block(block);
            arms.push((cfg, calls));
        }
        let via_descriptor = arms
            .iter()
            .any(|(cfg, calls)| cfg == "unix" && calls.0.iter().any(|c| c.starts_with("unix::")));
        if !via_descriptor {
            continue;
        }
        for (cfg, calls) in &arms {
            if cfg != "unix" && !calls.0.contains("held") && !calls.0.contains("held_read") {
                red.push(format!("{} (#[cfg({cfg})])", f.sig.ident));
            }
        }
    }
    red
}

/// The home_fs lint on a small file: an arm by path with no check is a row.
#[test]
fn the_home_fs_lint_finds_an_arm_by_path() {
    let fixture = r#"
        pub(crate) fn exists_nofollow(path: &Path) -> bool {
            #[cfg(unix)]
            { unix::exists_nofollow(path) }
            #[cfg(not(unix))]
            { std::fs::symlink_metadata(path).is_ok() }
        }
        pub(crate) fn remove_file(path: &Path) -> io::Result<()> {
            #[cfg(unix)]
            { unix::remove(path, 0) }
            #[cfg(not(unix))]
            { held(path)?; std::fs::remove_file(path) }
        }
        pub(crate) fn symlink_metadata(path: &Path) -> io::Result<Metadata> {
            #[cfg(unix)]
            { unix::symlink_metadata(path) }
            #[cfg(not(unix))]
            { held_read(path, || std::fs::symlink_metadata(path)) }
        }
        pub(crate) fn sync_dir(dir: &Path) -> io::Result<()> {
            #[cfg(unix)]
            { open(dir)?.sync_all() }
            #[cfg(not(unix))]
            { Ok(()) }
        }
    "#;
    let file = syn::parse_file(fixture).unwrap();
    assert_eq!(unheld_arms(&file), ["exists_nofollow (#[cfg(not(unix))])"]);
}
