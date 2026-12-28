// The link arguments of acpmux's own binary. The build id is stamped in the
// leaf crate acpmux-build-id instead (its build.rs reruns on every new stamp and
// every commit, and a rerun recompiles every target of its package); this script
// reads no stamp. A shipping build also embeds the production browser pane.
use std::fmt::Write as _;
use std::io::{Error, Result};
use std::path::{Path, PathBuf};

#[path = "src/server/app_asset_paths.rs"]
mod app_asset_paths;

/// What every production pane holds; a build missing one embeds nothing broken.
const REQUIRED: [&str; 9] = [
    "index.html",
    "pane.js",
    "pane.css",
    "pane-copy.css",
    "highlight-worker.js",
    "image-worker.js",
    "chat-snapshot.js",
    "nt-boot.js",
    "locales/loader.js",
];

/// Writes `$OUT_DIR/browser_app_assets.rs`: `SHIPPED_BUNDLE` + `SHIPPED_INDEX`, the
/// files of `ACPMUX_BUNDLED_APP_ASSETS_DIR` (the output of `build-agent-pane-web.sh`)
/// concatenated by extension/directory into one solid `cmux_embed::PackedStr` (~225 KiB
/// smaller than per-file zstd-19 frames, plus fewer static relocations). Without the
/// variable the index is empty and the daemon reads the pane from disk (`app_assets.rs`).
fn browser_assets() -> Result<()> {
    println!("cargo:rerun-if-env-changed=ACPMUX_BUNDLED_APP_ASSETS_DIR");
    println!("cargo:rerun-if-changed=src/server/app_asset_paths.rs");
    let mut files = match std::env::var_os("ACPMUX_BUNDLED_APP_ASSETS_DIR") {
        Some(directory) => pane_files(&std::fs::canonicalize(directory)?)?,
        None => Vec::new(),
    };
    let out =
        PathBuf::from(std::env::var_os("OUT_DIR").ok_or_else(|| Error::other("OUT_DIR is unset"))?);
    if files.is_empty() {
        let generated = concat!(
            "static SHIPPED_BUNDLE: Option<&cmux_embed::PackedStr> = None;\n",
            "static SHIPPED_INDEX: &[(&str, usize, usize)] = &[];\n",
        );
        return write_if_changed(&out.join("browser_app_assets.rs"), generated.as_bytes());
    }

    // Group files by extension and directory inside the solid stream so similar JS, CSS,
    // and locale files sit adjacent for cross-file zstd-19 matches.
    files.sort_by(|(a, _), (b, _)| {
        let key = |name: &str| {
            let ext = name.rsplit_once('.').map_or("", |(_, e)| e);
            let dir = name.split_once('/').map_or("", |(d, _)| d);
            (ext, dir, name)
        };
        key(a).cmp(&key(b))
    });

    let mut bundle = String::new();
    let mut index: Vec<(&str, usize, usize)> = Vec::with_capacity(files.len());
    for (name, file) in &files {
        println!("cargo:rerun-if-changed={}", file.display());
        let content = std::fs::read_to_string(file)?;
        let start = bundle.len();
        bundle.push_str(&content);
        index.push((name.as_str(), start, content.len()));
    }
    let bundle_path = out.join("browser_app_bundle.txt");
    write_if_changed(&bundle_path, bundle.as_bytes())?;
    let bundle_path_str = bundle_path
        .to_str()
        .ok_or_else(|| Error::other(format!("non-UTF-8 path {}", bundle_path.display())))?;

    index.sort_by(|(a, _, _), (b, _, _)| a.cmp(b));
    let mut generated = format!(concat!(
        "static SHIPPED_BUNDLE_DATA: cmux_embed::PackedStr =\n",
        "    cmux_embed::packed_str!(include_str!({bundle_path_str:?}));\n",
        "static SHIPPED_BUNDLE: Option<&cmux_embed::PackedStr> = Some(&SHIPPED_BUNDLE_DATA);\n",
        "static SHIPPED_INDEX: &[(&str, usize, usize)] = &[\n",
    ));
    for (name, start, len) in index {
        let _ = writeln!(generated, "    ({name:?}, {start}, {len}),");
    }
    generated.push_str("];\n");
    write_if_changed(&out.join("browser_app_assets.rs"), generated.as_bytes())
}

/// Writes `content` to `path` only when the file is missing or its bytes differ,
/// preserving mtime so Cargo does not recompile the crate after an identical regeneration.
fn write_if_changed(path: &Path, content: &[u8]) -> Result<()> {
    if std::fs::read(path).ok().as_deref() == Some(content) {
        return Ok(());
    }
    std::fs::write(path, content)
}

/// Every file of the pane at `root`, as (path under `/app/`, file). Each must be one the
/// listener serves (`app_asset_paths::asset`), so a new builder output fails the build
/// instead of shipping unreachable.
fn pane_files(root: &Path) -> Result<Vec<(String, PathBuf)>> {
    let mut files = Vec::new();
    for subdir in ["", "chunks", "chunks/c", "locales"] {
        let folder = root.join(subdir);
        // chunks/c holds the lazy chunks' classic copies (agent-pane/classicScript.mjs), when written.
        if subdir == "chunks/c" && !folder.is_dir() {
            continue;
        }
        println!("cargo:rerun-if-changed={}", folder.display());
        for entry in std::fs::read_dir(&folder)? {
            let entry = entry?;
            let name = entry.file_name();
            let name = name
                .to_str()
                .ok_or_else(|| Error::other(format!("non-UTF-8 name in {}", folder.display())))?;
            let kind = entry.file_type()?;
            if kind.is_dir()
                && ((subdir.is_empty() && matches!(name, "chunks" | "locales"))
                    || (subdir == "chunks" && name == "c"))
            {
                continue;
            }
            let relative =
                if subdir.is_empty() { name.to_owned() } else { format!("{subdir}/{name}") };
            if !kind.is_file() || app_asset_paths::asset(&format!("/app/{relative}")).is_none() {
                return Err(Error::other(format!("unsupported production pane asset: {relative}")));
            }
            files.push((relative, entry.path()));
        }
    }
    if let Some(missing) =
        REQUIRED.iter().find(|required| !files.iter().any(|(name, _)| name == *required))
    {
        return Err(Error::other(format!("missing production pane asset: {missing}")));
    }
    Ok(files)
}

/// The shards of the lib's own `#[cfg(test)]` modules, by top-level module: `hub`, `server`,
/// `cli` and `rest`. One rustc compiled all of them with the lib (about 305k test lines on 650k)
/// and peaked past a 16 GiB runner before codegen. `ACPMUX_TEST_SHARD=hub,cli` compiles only
/// those shards' test modules, so each `cargo test -p acpmux --lib` holds the lib and one part;
/// unset, every shard compiles, as before. Only acpmux rebuilds when it changes.
fn test_shards() {
    const SHARDS: [&str; 4] = ["hub", "server", "cli", "rest"];
    println!("cargo:rerun-if-env-changed=ACPMUX_TEST_SHARD");
    let chosen = std::env::var("ACPMUX_TEST_SHARD").ok().filter(|value| !value.trim().is_empty());
    for shard in SHARDS {
        println!("cargo::rustc-check-cfg=cfg(acpmux_tests_{shard})");
    }
    println!("cargo::rustc-check-cfg=cfg(acpmux_test_shard)");
    let Some(chosen) = chosen else {
        for shard in SHARDS {
            println!("cargo:rustc-cfg=acpmux_tests_{shard}");
        }
        return;
    };
    println!("cargo:rustc-cfg=acpmux_test_shard");
    for name in chosen.split(',').map(str::trim).filter(|name| !name.is_empty()) {
        assert!(
            name == "none" || SHARDS.contains(&name),
            "ACPMUX_TEST_SHARD names {name:?}; the shards are {SHARDS:?} (or none)"
        );
        if name != "none" {
            println!("cargo:rustc-cfg=acpmux_tests_{name}");
        }
    }
}

/// Writes `$OUT_DIR/server_methods.rs` (`src/server/methods/mod.rs`): `dispatch`, which runs the
/// method module (each `src/server/methods/<name>.rs` but `mod.rs` and `*_tests.rs`, sorted by
/// name, declared in `mod.rs`) whose `METHOD` is the request's method.
fn methods_dispatch() -> Result<()> {
    let folder = Path::new("src/server/methods");
    // Package-relative paths: this script reads only the directory listing and `mod.rs`,
    // never individual method bodies, so editing a method file does not rerun build.rs.
    println!("cargo:rerun-if-changed=src/server/methods");
    println!("cargo:rerun-if-changed=src/server/methods/mod.rs");
    let mut names = Vec::new();
    for entry in std::fs::read_dir(folder)? {
        let path = entry?.path();
        let Some(name) = path.file_name().and_then(|name| name.to_str()) else {
            return Err(Error::other(format!("non-UTF-8 name in {}", folder.display())));
        };
        // `mod.rs` holds `dispatch`; a `<name>_tests.rs` is its method file's test module.
        if let Some(stem) = name.strip_suffix(".rs")
            && stem != "mod"
            && !stem.ends_with("_tests")
        {
            names.push((stem.to_owned(), path));
        }
    }
    names.sort();
    // `mod.rs` declares each method module itself: a `mod` here would resolve under OUT_DIR, and
    // an absolute `#[path]` put the checkout's path in the generated source, so the compile cache
    // keyed acpmux per checkout and a new worktree rebuilt it whole. A method file missing there
    // fails the build here, so adding a file still registers it.
    let declared = std::fs::read_to_string(folder.join("mod.rs"))?;
    let missing: Vec<_> = names
        .iter()
        .filter(|(name, _)| !declared.contains(&format!("pub(crate) mod {name};")))
        .map(|(name, _)| format!("pub(crate) mod {name};"))
        .collect();
    if !missing.is_empty() {
        return Err(Error::other(format!(
            "src/server/methods/mod.rs lacks {}: add it beside the other method modules",
            missing.join(" ")
        )));
    }
    let mut generated = String::new();
    generated.push_str(concat!(
        "\n/// The reply of the method file whose `METHOD` is `m`; `None` when no file has it.\n",
        "pub(super) async fn dispatch(\n",
        "    hub: &Arc<Hub>,\n",
        "    conn: &Conn,\n",
        "    m: &str,\n",
        "    params: &Value,\n",
        ") -> Option<Result<Value, RpcError>> {\n",
        "    match m {\n",
    ));
    for (name, _) in &names {
        let _ = writeln!(
            generated,
            "        {name}::METHOD => Some(crate::heap_future::heap(|| {name}::handle(hub, conn, params)).await),"
        );
    }
    generated.push_str("        _ => None,\n    }\n}\n");
    let out = std::env::var_os("OUT_DIR").ok_or_else(|| Error::other("OUT_DIR is unset"))?;
    write_if_changed(&PathBuf::from(out).join("server_methods.rs"), generated.as_bytes())
}

fn main() {
    println!("cargo:rerun-if-changed=build.rs");
    if let Err(error) = browser_assets() {
        panic!("embedding the production browser pane: {error}");
    }
    test_shards();
    if let Err(error) = methods_dispatch() {
        panic!("registering the request methods in src/server/methods: {error}");
    }
    // clap builds the complete acpmux command tree before dispatch. On Windows,
    // that now exceeds the linker's 1 MiB default main-thread stack and the
    // process aborts before parsing even `status`. Reserve 8 MiB (committed
    // pages still grow on demand) for both supported Windows linkers.
    if std::env::var("CARGO_CFG_TARGET_OS").as_deref() == Ok("windows") {
        let flag = match std::env::var("CARGO_CFG_TARGET_ENV").as_deref() {
            Ok("msvc") => "/STACK:8388608",
            _ => "-Wl,--stack,8388608",
        };
        println!("cargo:rustc-link-arg-bin=acpmux={flag}");
    }
    // The shipped Linux build is a static PIE (musl), which relocates itself before main: every
    // short-lived acpmux (each hook, each CLI call) walks one 24-byte RELA entry per pointer in
    // its data, and a cold start first pages that table in. Packed relative relocations (DT_RELR)
    // store the same pointers as a bitmap of about one bit each. musl reads them since 1.2.4 (Rust
    // 1.95 ships 1.2.5); glibc only since 2.36, so the glibc builds keep RELA for older hosts.
    // Both linkers the Linux legs use take the flag (GNU ld 2.38+, lld 15+ through zig).
    if std::env::var("CARGO_CFG_TARGET_OS").as_deref() == Ok("linux")
        && std::env::var("CARGO_CFG_TARGET_ENV").as_deref() == Ok("musl")
    {
        println!("cargo:rustc-link-arg-bin=acpmux=-Wl,-z,pack-relative-relocs");
    }
}
