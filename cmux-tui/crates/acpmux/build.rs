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

/// Writes `$OUT_DIR/browser_app_assets.rs`: `SHIPPED`, the files of
/// `ACPMUX_BUNDLED_APP_ASSETS_DIR` (the output of `build-agent-pane-web.sh`) sorted by
/// path, each zstd-packed by `cmux_embed`. Without the variable it is empty and the
/// daemon reads the pane from disk (`app_assets.rs`).
fn browser_assets() -> Result<()> {
    println!("cargo:rerun-if-env-changed=ACPMUX_BUNDLED_APP_ASSETS_DIR");
    println!("cargo:rerun-if-changed=src/server/app_asset_paths.rs");
    let mut files = match std::env::var_os("ACPMUX_BUNDLED_APP_ASSETS_DIR") {
        Some(directory) => pane_files(&std::fs::canonicalize(directory)?)?,
        None => Vec::new(),
    };
    files.sort();
    // An array by value: a `PackedStr` holds a `OnceLock`, which a static may own but not borrow.
    let mut generated =
        format!("static SHIPPED: [(&str, cmux_embed::PackedStr); {}] = [\n", files.len());
    for (name, file) in &files {
        println!("cargo:rerun-if-changed={}", file.display());
        let path = file
            .to_str()
            .ok_or_else(|| Error::other(format!("non-UTF-8 path {}", file.display())))?;
        let _ =
            writeln!(generated, "    ({name:?}, cmux_embed::packed_str!(include_str!({path:?}))),");
    }
    generated.push_str("];\n");
    let out = std::env::var_os("OUT_DIR").ok_or_else(|| Error::other("OUT_DIR is unset"))?;
    std::fs::write(PathBuf::from(out).join("browser_app_assets.rs"), generated)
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

/// Writes `$OUT_DIR/server_methods.rs` (`src/server/methods/mod.rs`): a module for each
/// `src/server/methods/<name>.rs` but `mod.rs` and `*_tests.rs`, sorted by name, and `dispatch`,
/// which runs the one whose `METHOD` is the request's method.
fn methods_dispatch() -> Result<()> {
    let folder = std::fs::canonicalize("src/server/methods")?;
    println!("cargo:rerun-if-changed={}", folder.display());
    let mut names = Vec::new();
    for entry in std::fs::read_dir(&folder)? {
        let path = entry?.path();
        let Some(name) = path.file_name().and_then(|name| name.to_str()) else {
            return Err(Error::other(format!("non-UTF-8 name in {}", folder.display())));
        };
        // `mod.rs` holds `dispatch`; a `<name>_tests.rs` is its method file's test module.
        if let Some(stem) = name.strip_suffix(".rs")
            && stem != "mod"
            && !stem.ends_with("_tests")
        {
            println!("cargo:rerun-if-changed={}", path.display());
            names.push((stem.to_owned(), path));
        }
    }
    names.sort();
    let mut generated = String::new();
    for (name, path) in &names {
        let path = path
            .to_str()
            .ok_or_else(|| Error::other(format!("non-UTF-8 path {}", path.display())))?;
        let _ = writeln!(generated, "#[path = {path:?}]\npub(crate) mod {name};");
    }
    generated.push_str(concat!(
        "\n/// The reply future of the method file whose `METHOD` is `m`; `None` when no file has it.\n",
        "pub(super) fn dispatch<'a>(\n",
        "    hub: &'a Arc<Hub>,\n",
        "    conn: &'a Conn,\n",
        "    m: &str,\n",
        "    params: &'a Value,\n",
        ") -> Option<crate::heap_future::BoxFuture<'a, Result<Value, RpcError>>> {\n",
        "    match m {\n",
    ));
    for (name, _) in &names {
        let _ = writeln!(
            generated,
            "        {name}::METHOD => Some(crate::heap_future::box_fut(|| {name}::handle(hub, conn, params))),"
        );
    }
    generated.push_str("        _ => None,\n    }\n}\n");
    let out = std::env::var_os("OUT_DIR").ok_or_else(|| Error::other("OUT_DIR is unset"))?;
    std::fs::write(PathBuf::from(out).join("server_methods.rs"), generated)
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
}
