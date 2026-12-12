use std::env;
use std::path::{Path, PathBuf};
use std::process::Command;

#[path = "build_support.rs"]
mod build_support;

fn main() {
    let manifest_dir = PathBuf::from(env::var("CARGO_MANIFEST_DIR").unwrap());
    let out_dir = PathBuf::from(env::var("OUT_DIR").unwrap());
    let target = env::var("TARGET").unwrap();

    println!("cargo:rerun-if-env-changed=CMUX_GHOSTTY_VT_ARCHIVE");
    println!("cargo:rerun-if-env-changed=CMUX_GHOSTTY_VT_BINDINGS");

    // Fast path: reuse a prebuilt, target-matched libghostty-vt static archive
    // (and optional prebuilt bindings.rs) provided by CI CAS or local cache.
    if let Ok(archive_env) = env::var("CMUX_GHOSTTY_VT_ARCHIVE")
        && !archive_env.is_empty()
    {
        let archive_src = PathBuf::from(&archive_env);
        if archive_src.is_file() {
            emit_cargo_path_directive("rerun-if-changed", &archive_src);
            let lib_dir = out_dir.join("ghostty-vt").join("lib");
            std::fs::create_dir_all(&lib_dir)
                .unwrap_or_else(|e| panic!("failed to create {}: {e}", lib_dir.display()));
            if target.contains("windows") {
                let dst_name = if target.contains("windows-gnu") {
                    "libghostty-vt-static.a"
                } else {
                    "ghostty-vt-static.lib"
                };
                let dst = lib_dir.join(dst_name);
                std::fs::copy(&archive_src, &dst).unwrap_or_else(|e| {
                    panic!("failed to copy {} to {}: {e}", archive_src.display(), dst.display())
                });
                emit_cargo_path_directive("rustc-link-search=native", &lib_dir);
                println!("cargo:rustc-link-lib=static=ghostty-vt-static");
            } else {
                let dst = lib_dir.join("libghostty-vt.a");
                std::fs::copy(&archive_src, &dst).unwrap_or_else(|e| {
                    panic!("failed to copy {} to {}: {e}", archive_src.display(), dst.display())
                });
                emit_cargo_path_directive("rustc-link-search=native", &lib_dir);
                println!("cargo:rustc-link-lib=static=ghostty-vt");
            }

            if let Ok(bindings_env) = env::var("CMUX_GHOSTTY_VT_BINDINGS")
                && !bindings_env.is_empty()
            {
                let bindings_src = PathBuf::from(&bindings_env);
                if bindings_src.is_file() {
                    emit_cargo_path_directive("rerun-if-changed", &bindings_src);
                    std::fs::copy(&bindings_src, out_dir.join("bindings.rs")).unwrap_or_else(|e| {
                        panic!("failed to copy {} to bindings.rs: {e}", bindings_src.display())
                    });
                    return;
                }
            }

            let ghostty_dir = match env::var("CMUX_GHOSTTY_SRC") {
                Ok(p) if !p.is_empty() => PathBuf::from(p),
                _ => manifest_dir.join("../../../ghostty-next"),
            };
            let ghostty_dir = require_vt_source(&ghostty_dir);
            println!("cargo:rerun-if-env-changed=CMUX_GHOSTTY_SRC");
            emit_cargo_path_directive("rerun-if-changed", &ghostty_dir.join("include"));
            generate_bindings(&ghostty_dir, &out_dir);
            return;
        }
    }

    // libghostty-vt comes from the `ghostty-next` submodule at the cmux repo
    // root (manaflow-ai/ghostty-next: upstream libghostty-vt with the snapshot
    // encoder, plus the ported fork VT patches). The `ghostty` submodule is
    // the Mac app's GhosttyKit source and is never used here: a missing
    // ghostty-next checkout is a hard error, not a fallback.
    // CMUX_GHOSTTY_SRC overrides the source for out-of-tree builds.
    // An empty CMUX_GHOSTTY_SRC means unset: CI workflows set it empty so a
    // runner-level value can never redirect the build away from the gitlink.
    let ghostty_dir = match env::var("CMUX_GHOSTTY_SRC") {
        Ok(p) if !p.is_empty() => PathBuf::from(p),
        _ => manifest_dir.join("../../../ghostty-next"),
    };
    let ghostty_dir = require_vt_source(&ghostty_dir);

    println!("cargo:rerun-if-env-changed=CMUX_GHOSTTY_SRC");
    println!("cargo:rerun-if-env-changed=ZIG");
    println!("cargo:rerun-if-env-changed=CMUX_ZIG");
    println!("cargo:rerun-if-env-changed=CMUX_GHOSTTY_VT_ZIG_CPU");
    println!("cargo:rerun-if-env-changed=CMUX_ZIG_MIRROR_ONLY");
    emit_cargo_path_directive("rerun-if-changed", &ghostty_dir.join("include"));
    // Keep the generated binding fingerprint tied to the public terminal API.
    // Hosted build caches can otherwise restore bindings from an older
    // submodule revision even after checkout replaced this header.
    emit_cargo_path_directive(
        "rerun-if-changed",
        &ghostty_dir.join("include/ghostty/vt/terminal.h"),
    );
    emit_cargo_path_directive("rerun-if-changed", &ghostty_dir.join("build.zig"));
    emit_cargo_path_directive("rerun-if-changed", &ghostty_dir.join("src"));

    // Build libghostty-vt.a with zig. ReleaseFast regardless of the cargo
    // profile: the VT parser is on the PTY hot path and a debug zig build
    // is an order of magnitude slower.
    let required_zig = build_support::zon_minimum_zig(&ghostty_dir.join("build.zig.zon"));
    let zig_candidates = build_support::zig_candidates(
        build_support::zig_program(env::var("ZIG").ok(), env::var("CMUX_ZIG").ok()),
        env::var_os("PATH").as_deref(),
        required_zig.as_deref(),
    );
    let version_of = |zig: &str| {
        let output = Command::new(zig).arg("version").output().ok()?;
        output.status.success().then(|| String::from_utf8_lossy(&output.stdout).trim().to_string())
    };
    let (zig, why) =
        build_support::select_zig(&zig_candidates, required_zig.as_deref(), version_of);
    if let Some(why) = why {
        println!("cargo:warning={why}");
    }
    // No zig of the pinned series: stop here with what was tried and how to get it, not in
    // Ghostty's own version check halfway through `zig build`.
    if let Some(required) = required_zig.as_deref()
        && !version_of(&zig).is_some_and(|v| build_support::zig_compatible(&v, required))
    {
        let tried: Vec<(String, Option<String>)> =
            zig_candidates.iter().map(|z| (z.clone(), version_of(z))).collect();
        // `cargo::error` fails the build with the message and no panic backtrace.
        for line in build_support::pin_unmet_message(required, &tried).lines() {
            println!("cargo::error={line}");
        }
        return;
    }
    // No build fetches from a third-party host: every package this build
    // fetches comes from our mirror first (scripts/ci/zig-packages.lock), and in
    // CI Zig gets no route to anywhere else. codeberg.org's outage on
    // 2026-11-11 failed every cold build here (translate_c's aro is
    // git+https://codeberg.org/ziglang/arocc).
    let mirror_only = build_support::mirror_only(
        env::var("CMUX_ZIG_MIRROR_ONLY").ok().as_deref(),
        env::var("CI").ok().as_deref(),
    );
    let prefix = out_dir.join("ghostty-vt");
    let host = env::var("HOST").unwrap();
    let mut command = Command::new(&zig);
    command
        .current_dir(&ghostty_dir)
        .arg("build")
        .arg("-Demit-lib-vt=true")
        .arg("-Demit-xcframework=false")
        // No build fetches packages it does not use, so each source archive
        // equals the real fetch list: libghostty-vt never needs the iTerm2
        // theme set (emit-themes defaults to true and fetches it lazily).
        .arg("-Demit-themes=false")
        .arg("-Doptimize=ReleaseFast");
    // ghostty-next publishes releases as git tags (xcframework-<sha>-<flavor>)
    // on main commits. Ghostty's build reads `git describe` and panics on a
    // tag that is not vX.Y.Z, so a checkout that fetched tags could not build.
    // An explicit version string skips git detection.
    if let Some(version) = build_support::zon_version(&ghostty_dir.join("build.zig.zon")) {
        command.arg(format!("-Dversion-string={version}"));
    }
    // Pass the target when cross-compiling, and always for windows-gnu:
    // zig defaults to the msvc ABI on Windows, so a native *-windows-gnu
    // host (no Visual Studio, e.g. a rustup gnu toolchain with MSYS2) would
    // otherwise get `-target native-native-msvc` and fail the zig build with
    // "failed to find libc installation: WindowsSdkNotFound".
    // macOS targets name Ghostty's own macOS minimum (see zig_target_arg).
    let config_zig = ghostty_dir.join("src/build/Config.zig");
    let macos_min = if target.ends_with("-apple-darwin") {
        std::fs::read_to_string(&config_zig)
            .ok()
            .and_then(|text| build_support::ghostty_macos_min(&text))
            .unwrap_or_else(|| {
                panic!("no macOS minimum (osVersionMin .macos) found in {}", config_zig.display())
            })
    } else {
        String::new()
    };
    if let Some(target_arg) = build_support::zig_target_arg(&target, &host, &macos_min) {
        command.arg(target_arg);
    }
    // Every build uses a baseline CPU, not the build host's: zig's default
    // (the host's CPU, e.g. AVX-512 on a Zen 4 fleet host) SIGILLs the binary
    // on any older CPU it is copied to, and under valgrind, whose emulation
    // lacks some AVX-512 variants. CMUX_GHOSTTY_VT_ZIG_CPU overrides it
    // (`native` for a build that never leaves its host).
    let cpu = env::var("CMUX_GHOSTTY_VT_ZIG_CPU").ok();
    if let Some(cpu_arg) = build_support::zig_cpu_arg(&target, cpu.as_deref()) {
        command.arg(cpu_arg);
    }
    if mirror_only {
        for name in build_support::PROXY_VARS {
            command.env(name, build_support::NO_ROUTE_PROXY);
        }
        // An inherited bypass list (`NO_PROXY=*`, or a host) would route around the proxy.
        for name in build_support::NO_PROXY_VARS {
            command.env_remove(name);
        }
    }
    // The host cache of finished `zig build` outputs (libghostty-vt.a and its headers), keyed by
    // what the build reads: the ghostty-next tree, the zig version and every argument. Zig's own
    // cache is per checkout path (`.zig-cache` in the source folder), so each new worktree paid the
    // whole build again: 75 s at a second path on a warm host, 168 s on the clean build's critical
    // path. A dirty ghostty-next tree or CMUX_GHOSTTY_VT_CACHE=off builds as before.
    println!("cargo:rerun-if-env-changed=CMUX_GHOSTTY_VT_CACHE");
    let vt_cache = build_support::vt_cache_root(
        env::var("CMUX_GHOSTTY_VT_CACHE").ok().as_deref(),
        env::var("HOME").or_else(|_| env::var("USERPROFILE")).ok().as_deref(),
    )
    .and_then(|root| {
        let tree = clean_git_tree(&ghostty_dir)?;
        let args: Vec<String> =
            command.get_args().map(|arg| arg.to_string_lossy().into_owned()).collect();
        let key = build_support::vt_cache_key(&tree, &version_of(&zig)?, &target, &args);
        Some((root.join(build_support::vt_cache_dir_name(&key)), key))
    });
    println!("cargo:rerun-if-env-changed=CMUX_GHOSTTY_VT_SHARED");
    let shared = build_support::vt_shared_tool(env::var("CMUX_GHOSTTY_VT_SHARED").ok().as_deref());
    if let Some((entry, key)) = &vt_cache
        && (vt_cache_restore(entry, key, &prefix, &target)
            || (shared.as_deref().is_some_and(|tool| vt_shared_fetch(tool, entry, key))
                && vt_cache_restore(entry, key, &prefix, &target)))
    {
        println!("cargo:warning=libghostty-vt from the cache {}", entry.display());
        finish_link(&prefix, &target);
        generate_bindings(&ghostty_dir, &out_dir);
        return;
    }
    seed_zig_packages(
        &zig,
        &ghostty_dir,
        &manifest_dir.join(build_support::ZIG_PACKAGE_LOCK),
        mirror_only,
    );
    command.arg("--prefix").arg(&prefix);
    let run = |command: &mut Command| {
        let out = command.output().unwrap_or_else(|e| {
            panic!("failed to run `{zig} build` in {}: {e}", ghostty_dir.display())
        });
        eprint!("{}", String::from_utf8_lossy(&out.stderr));
        out
    };
    let mut out = run(&mut command);
    // `failed to spawn and capture stdio from ./.zig-cache/o/<hash>/translate-c: InvalidExe`
    // (ENOEXEC) is a cache entry whose executable is not a whole binary (a concurrent build on
    // the same pool checkout, or an entry restored half-written): it fails the same way on every
    // rerun of that entry, and cost a PR a full land cycle (PR 81002, job 55a8367ab233f76235bf9ab9).
    // Drop the named entry once and let zig rebuild it.
    if !out.status.success() {
        let stderr = String::from_utf8_lossy(&out.stderr).into_owned();
        let broken = build_support::invalid_exe_cache_entries(&stderr);
        if !broken.is_empty() {
            for rel in &broken {
                let entry = ghostty_dir.join(rel);
                println!(
                    "cargo:warning=zig spawn of a cached tool failed with InvalidExe; dropping {} and retrying",
                    entry.display()
                );
                let _ = std::fs::remove_dir_all(&entry);
            }
            out = run(&mut command);
        }
    }
    let status = out.status;
    if !status.success() {
        if mirror_only {
            panic!(
                "zig build of libghostty-vt failed with {status}. Zig could fetch only from our \
                 mirror (CMUX_ZIG_MIRROR_ONLY, on in CI): a package it could not fetch is not in \
                 scripts/ci/zig-packages.lock's `vt` set or its mirror; see \
                 scripts/ci/zig_package_mirror.py"
            );
        }
        panic!("zig build of libghostty-vt failed with {status}");
    }
    if let Some((entry, key)) = &vt_cache {
        if vt_cache_store(entry, key, &prefix, &target)
            && let Some(tool) = shared.as_deref()
        {
            vt_shared_publish(tool, entry);
        }
    }
    finish_link(&prefix, &target);
    generate_bindings(&ghostty_dir, &out_dir);
}

fn finish_link(prefix: &Path, target: &str) {
    let lib_dir = prefix.join("lib");
    emit_cargo_path_directive("rustc-link-search=native", &lib_dir);
    if target.contains("windows") {
        // zig installs the Windows static archive as `ghostty-vt-static.lib`
        // (distinct from the DLL import library `ghostty-vt.lib`), but rustc's
        // *-windows-gnu targets only search the MinGW name `lib<name>.a`.
        // Mirror the archive under that name; the contents are identical.
        if target.contains("windows-gnu") {
            let src = lib_dir.join("ghostty-vt-static.lib");
            let dst = lib_dir.join("libghostty-vt-static.a");
            std::fs::copy(&src, &dst).unwrap_or_else(|e| {
                panic!("failed to copy {} to {}: {e}", src.display(), dst.display())
            });
        }
        println!("cargo:rustc-link-lib=static=ghostty-vt-static");
    } else {
        println!("cargo:rustc-link-lib=static=ghostty-vt");
    }
}

fn generate_bindings(ghostty_dir: &Path, out_dir: &Path) {
    // Generate bindings from the public C header.
    let include_dir = ghostty_dir.join("include");
    let bindings = bindgen::Builder::default()
        .header(include_dir.join("ghostty/vt.h").to_str().unwrap().to_string())
        .clang_arg(format!("-I{}", include_dir.display()))
        .allowlist_function("ghostty_.*")
        .allowlist_type("Ghostty.*")
        .allowlist_var("GHOSTTY_.*")
        .prepend_enum_name(false)
        .derive_default(true)
        .layout_tests(false)
        .generate()
        .expect("bindgen failed for ghostty/vt.h");
    bindings.write_to_file(out_dir.join("bindings.rs")).expect("failed to write bindings.rs");
}

/// Put the `vt` packages of our mirror into Zig's global cache as
/// p/<hash>.tar.gz, which Zig reads before it fetches a URL and checks against
/// the package hash (lib/compiler/Maker/Fetch.zig). A package already unpacked
/// in the source's zig-pkg/ or archived in p/ is skipped. A download that fails
/// is left to Zig: upstream outside CI, a named failure in mirror-only mode.
fn seed_zig_packages(zig: &str, ghostty_dir: &Path, lock: &Path, mirror_only: bool) {
    let Ok(text) = std::fs::read_to_string(lock) else {
        if mirror_only {
            println!(
                "cargo:warning=no Zig package lock at {}; Zig fetches nothing",
                lock.display()
            );
        }
        return;
    };
    let packages = build_support::mirrored_packages(&text, "vt");
    let cache =
        Command::new(zig).arg("env").output().ok().and_then(|out| {
            build_support::zig_env_global_cache(&String::from_utf8_lossy(&out.stdout))
        });
    let Some(cache) = cache else {
        println!(
            "cargo:warning=`{zig} env` named no global cache; the Zig package mirror is not used"
        );
        return;
    };
    let archives = cache.join("p");
    if let Err(error) = std::fs::create_dir_all(&archives) {
        println!("cargo:warning=cannot create {}: {error}", archives.display());
        return;
    }
    for package in packages {
        let archive = archives.join(format!("{}.tar.gz", package.hash));
        if archive.exists() || ghostty_dir.join("zig-pkg").join(&package.hash).exists() {
            continue;
        }
        // Under a name with no archive suffix until whole, so a cut-short
        // download never takes the name Zig reads.
        let part = archives.join(format!(".seed-{}-{}", package.hash, std::process::id()));
        // The machine's git cache proxy first when it runs (loopback HTTP, same bytes), then
        // the original URL. `CMUX_TRANSPORT_REWRITE=0` skips the proxy.
        let cached = cmux_transport_rewrite::cached_url(&package.url).is_some_and(|cached| {
            Command::new("curl")
                .args([
                    "-fsSL",
                    "--proto",
                    "=http,https",
                    "--connect-timeout",
                    "5",
                    "--max-time",
                    "300",
                ])
                .arg("-o")
                .arg(&part)
                .arg(&cached)
                .status()
                .is_ok_and(|status| status.success())
        });
        let fetched = cached
            || Command::new("curl")
                .args(["-fsSL", "--proto", "=https", "--retry", "3", "--retry-all-errors"])
                .args(["--connect-timeout", "20", "--max-time", "300", "-o"])
                .arg(&part)
                .arg(&package.url)
                .status()
                .is_ok_and(|status| status.success());
        if fetched && std::fs::rename(&part, &archive).is_ok() {
            continue;
        }
        let _ = std::fs::remove_file(&part);
        println!("cargo:warning=could not download {} from the Zig package mirror", package.url);
    }
}

/// `HEAD^{tree}` of a ghostty-next checkout with no change to a tracked or untracked file, else None.
fn clean_git_tree(dir: &Path) -> Option<String> {
    let git = |args: &[&str]| {
        let out = Command::new("git").arg("-C").arg(dir).args(args).output().ok()?;
        out.status.success().then(|| String::from_utf8_lossy(&out.stdout).trim().to_string())
    };
    let status = git(&["status", "--porcelain", "--untracked-files=normal"])?;
    if !status.is_empty() {
        return None;
    }
    git(&["rev-parse", "HEAD^{tree}"]).filter(|tree| !tree.is_empty())
}

fn copy_tree(from: &Path, to: &Path) -> std::io::Result<()> {
    std::fs::create_dir_all(to)?;
    for item in std::fs::read_dir(from)? {
        let item = item?;
        let dest = to.join(item.file_name());
        if item.file_type()?.is_dir() {
            copy_tree(&item.path(), &dest)?;
        } else {
            std::fs::copy(item.path(), &dest)?;
        }
    }
    Ok(())
}

/// The static archive `finish_link` links from a prefix's `lib`: zig installs it as
/// `ghostty-vt-static.lib` on Windows and `libghostty-vt.a` elsewhere.
fn vt_static_lib(target: &str) -> &'static str {
    if target.contains("windows") { "ghostty-vt-static.lib" } else { "libghostty-vt.a" }
}

/// Copies a cached prefix whose recorded key matches into `prefix`; false on any miss or error.
/// An entry with the right key but no static archive is dropped, so zig builds and stores a whole
/// one: restoring it linked nothing (`could not find native static library ghostty-vt`, cmux-tui
/// artifacts run 48850278435's daemon tests), and every later build on that host failed the same way.
fn vt_cache_restore(entry: &Path, key: &str, prefix: &Path, target: &str) -> bool {
    if std::fs::read_to_string(entry.join(build_support::VT_CACHE_KEY_FILE)).ok().as_deref()
        != Some(key)
    {
        return false;
    }
    if !entry.join("prefix/lib").join(vt_static_lib(target)).is_file() {
        println!(
            "cargo:warning=libghostty-vt cache entry {} has no {}; dropping it and building",
            entry.display(),
            vt_static_lib(target)
        );
        let _ = std::fs::remove_dir_all(entry);
        return false;
    }
    let _ = std::fs::remove_dir_all(prefix);
    if copy_tree(&entry.join("prefix"), prefix).is_err()
        || !prefix.join("lib").join(vt_static_lib(target)).is_file()
    {
        let _ = std::fs::remove_dir_all(prefix);
        return false;
    }
    // Recently used entries survive the prune in vt_cache_store.
    let _ = std::fs::File::open(entry.join(build_support::VT_CACHE_KEY_FILE))
        .and_then(|file| file.set_modified(std::time::SystemTime::now()));
    true
}

/// Publishes `prefix` under `entry` (a temporary folder renamed into place, so a reader sees a whole
/// entry or none), then keeps the newest VT_CACHE_KEEP entries. Errors only skip the cache; a prefix
/// with no static archive is never stored. True when `entry` now holds this build.
fn vt_cache_store(entry: &Path, key: &str, prefix: &Path, target: &str) -> bool {
    if !prefix.join("lib").join(vt_static_lib(target)).is_file() {
        return false;
    }
    let Some(root) = entry.parent() else { return false };
    let stamp = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or_default();
    let staging = root.join(format!(".tmp-{}-{stamp}", std::process::id()));
    let staged = copy_tree(prefix, &staging.join("prefix"))
        .and_then(|()| std::fs::write(staging.join(build_support::VT_CACHE_KEY_FILE), key));
    if staged.is_err() || std::fs::rename(&staging, entry).is_err() {
        let _ = std::fs::remove_dir_all(&staging);
        return false;
    }
    let mut entries: Vec<(std::time::SystemTime, PathBuf)> = std::fs::read_dir(root)
        .into_iter()
        .flatten()
        .flatten()
        .filter(|item| !item.file_name().to_string_lossy().starts_with('.'))
        .filter_map(|item| {
            let modified = item
                .path()
                .join(build_support::VT_CACHE_KEY_FILE)
                .metadata()
                .ok()?
                .modified()
                .ok()?;
            Some((modified, item.path()))
        })
        .collect();
    entries.sort_by_key(|entry| std::cmp::Reverse(entry.0));
    for (_, old) in entries.into_iter().skip(build_support::VT_CACHE_KEEP) {
        let _ = std::fs::remove_dir_all(old);
    }
    true
}

fn require_vt_source(dir: &Path) -> PathBuf {
    match build_support::resolve_vt_source(dir) {
        Ok(resolved) => strip_windows_verbatim(resolved),
        Err(message) => panic!("{message}"),
    }
}

fn emit_cargo_path_directive(directive: &str, path: &Path) {
    let value = path
        .to_str()
        .unwrap_or_else(|| panic!("cargo:{directive} path is not valid UTF-8: {}", path.display()));
    if value.bytes().any(|byte| matches!(byte, b'\r' | b'\n')) {
        panic!("cargo:{directive} path contains CR or LF: {}", path.display());
    }
    println!("cargo:{directive}={value}");
}

// std::fs::canonicalize on Windows returns \\?\-prefixed extended-length
// paths. clang accepts such a path for the root header but cannot resolve
// nested relative includes from it (ghostty/vt.h -> "ghostty/vt/types.h"
// fails with file-not-found), which broke the windows-gnu bindgen step.
// Strip the verbatim prefix so bindgen/clang see plain paths.
fn strip_windows_verbatim(path: PathBuf) -> PathBuf {
    if cfg!(windows) {
        let s = path.to_str().unwrap_or_else(|| {
            panic!("canonical Ghostty source path is not valid UTF-8: {}", path.display())
        });
        if let Some(rest) = s.strip_prefix(r"\\?\UNC\") {
            return PathBuf::from(format!(r"\\{rest}"));
        }
        if let Some(rest) = s.strip_prefix(r"\\?\") {
            return PathBuf::from(rest);
        }
    }
    path
}

/// The shared store's name for a host cache entry: the entry's directory name (a hash of the key).
fn vt_shared_name(entry: &Path) -> Option<String> {
    Some(format!("ghostty-vt-{}", entry.file_name()?.to_string_lossy()))
}

/// The shared tool's command with its lane fixed, so every run and host reads the same names.
fn vt_shared_command(tool: &str) -> Command {
    let mut command = Command::new(tool);
    command.env("CMUX_ARTIFACT_LANE", build_support::VT_SHARED_LANE);
    command
}

/// Fetches a host cache entry another host published (`cmux-artifact get`). True when the entry is now on this host with this key. A missing tool, a
/// missing name or any failure is a miss: zig builds as before.
fn vt_shared_fetch(tool: &str, entry: &Path, key: &str) -> bool {
    let (Some(root), Some(name)) = (entry.parent(), vt_shared_name(entry)) else {
        return false;
    };
    let staging = root.join(format!(".fetch-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&staging);
    // The tool bounds its own network reads (fleet_client); a failure of any kind is a miss.
    let ok = vt_shared_command(tool)
        .args(["get", &name])
        .arg(&staging)
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::null())
        .status()
        .is_ok_and(|status| status.success());
    let fetched = staging.join(entry.file_name().unwrap_or_default());
    let fits = ok
        && std::fs::read_to_string(fetched.join(build_support::VT_CACHE_KEY_FILE)).ok().as_deref()
            == Some(key);
    let placed = fits && (entry.exists() || std::fs::rename(&fetched, entry).is_ok());
    let _ = std::fs::remove_dir_all(&staging);
    placed
}

/// Publishes a host cache entry (`cmux-artifact put`) for other hosts: once per new ghostty tree,
/// a few MB; a name another host already bound stays as it is, and a failure only skips it.
fn vt_shared_publish(tool: &str, entry: &Path) {
    if let Some(name) = vt_shared_name(entry) {
        let _ = vt_shared_command(tool)
            .args(["put", &name])
            .arg(entry)
            .stdin(std::process::Stdio::null())
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .status();
    }
}
