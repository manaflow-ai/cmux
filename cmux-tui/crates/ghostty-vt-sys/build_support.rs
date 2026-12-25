use std::path::{Path, PathBuf};

/// Files a libghostty-vt source tree must carry. The snapshot header is the
/// one the cmux `ghostty` fork lacks, so pointing the build at that tree (or
/// at an uninitialized, empty submodule directory) fails here instead of
/// later in bindgen or the session host.
pub const REQUIRED_VT_SOURCE_FILES: [&str; 3] =
    ["build.zig", "include/ghostty/vt.h", "include/ghostty/vt/snapshot.h"];

/// Resolve the libghostty-vt source tree, or explain how to fix it. Never
/// falls back to another tree.
pub fn resolve_vt_source(dir: &Path) -> Result<PathBuf, String> {
    let fix = "Run `git submodule update --init ghostty-next` at the cmux repo root, \
               or set CMUX_GHOSTTY_SRC to a manaflow-ai/ghostty-next checkout.";
    let resolved = dir.canonicalize().map_err(|error| {
        format!("libghostty-vt source not found at {} ({error}). {fix}", dir.display())
    })?;
    for required in REQUIRED_VT_SOURCE_FILES {
        if !resolved.join(required).is_file() {
            return Err(format!(
                "libghostty-vt source at {} is missing {required}: the ghostty-next \
                 submodule is empty or the tree is not manaflow-ai/ghostty-next. {fix}",
                resolved.display()
            ));
        }
    }
    Ok(resolved)
}

/// The `-Dtarget=` argument for zig, if any.
///
/// macOS builds always name the target with Ghostty's macOS minimum
/// (`ghostty_macos_min`). Ghostty's build (`src/build/Config.zig`) replaces a
/// macOS target with its generic macOS target at that minimum when the build
/// host is macOS, so neither MACOSX_DEPLOYMENT_TARGET nor rustc's default
/// reaches libghostty-vt's objects on a Mac. Naming the same minimum
/// explicitly gives the same objects on every build host.
pub fn zig_target_arg(target: &str, host: &str, ghostty_macos_min: &str) -> Option<String> {
    if let Some(arch) = macos_arch(target) {
        return Some(format!("-Dtarget={arch}-macos.{ghostty_macos_min}"));
    }
    // Preserve Zig's native target selection for other native builds. The
    // GNU Windows host is the exception: Zig otherwise defaults to MSVC and
    // requires a Windows SDK even when the Rust toolchain is MinGW-only.
    if target == host && !target.ends_with("-windows-gnu") {
        return None;
    }
    zig_target_for_rust_target(target).map(|zig_target| format!("-Dtarget={zig_target}"))
}

/// Ghostty's macOS minimum, `MAJOR.MINOR`: the `.macos` arm of `osVersionMin`
/// in a Ghostty `src/build/Config.zig`. `genericMacOSTarget` (the target a
/// macOS build host uses) takes its minimum from that function.
pub fn ghostty_macos_min(config_zig: &str) -> Option<String> {
    let body = &config_zig[config_zig.find("pub fn osVersionMin(")?..];
    let body = &body[..body.find("\n}").unwrap_or(body.len())];
    let arm = &body[body.find(".macos =>")?..];
    let arm = &arm[..arm.find("},").unwrap_or(arm.len())];
    let field = |name: &str| -> Option<u32> {
        let rest = &arm[arm.find(name)? + name.len()..];
        let rest = rest.trim_start().strip_prefix('=')?.trim_start();
        let digits: String = rest.chars().take_while(char::is_ascii_digit).collect();
        digits.parse().ok()
    };
    Some(format!("{}.{}", field(".major")?, field(".minor")?))
}

/// The `-Dcpu=` argument for zig: `CMUX_GHOSTTY_VT_ZIG_CPU` when set, else a
/// baseline CPU for every target. Zig's default is the build host's own CPU,
/// and a cmux-tui built on one fleet host is run on others: a journey binary
/// built on an AVX-512 host died by SIGILL on the runner that ran it
/// (cloudflare-relay run 46130928565). `CMUX_GHOSTTY_VT_ZIG_CPU=native` keeps
/// the host's CPU for a build that never leaves it. On a macOS build host
/// Ghostty's generic macOS target drops `-Dcpu` and resolves to the same
/// baseline CPU, so the override has no effect there for macOS targets.
pub fn zig_cpu_arg(_target: &str, cpu_override: Option<&str>) -> Option<String> {
    Some(format!("-Dcpu={}", cpu_override.unwrap_or("baseline")))
}

fn macos_arch(target: &str) -> Option<&'static str> {
    match target {
        "aarch64-apple-darwin" => Some("aarch64"),
        "x86_64-apple-darwin" => Some("x86_64"),
        _ => None,
    }
}

fn zig_target_for_rust_target(target: &str) -> Option<&'static str> {
    match target {
        "x86_64-pc-windows-gnu" => Some("x86_64-windows-gnu"),
        "x86_64-pc-windows-msvc" => Some("x86_64-windows-msvc"),
        "aarch64-pc-windows-msvc" => Some("aarch64-windows-msvc"),
        // iOS device and simulator targets.
        "aarch64-apple-ios" => Some("aarch64-ios"),
        "aarch64-apple-ios-sim" => Some("aarch64-ios-simulator"),
        "x86_64-apple-ios" => Some("x86_64-ios-simulator"),
        "x86_64-unknown-linux-gnu" => Some("x86_64-linux-gnu"),
        "aarch64-unknown-linux-gnu" => Some("aarch64-linux-gnu"),
        "x86_64-unknown-linux-musl" => Some("x86_64-linux-musl"),
        "aarch64-unknown-linux-musl" => Some("aarch64-linux-musl"),
        _ => None,
    }
}

/// The `.version = "X.Y.Z[-pre]"` of a Ghostty `build.zig.zon`.
pub fn zon_version(path: &Path) -> Option<String> {
    let text = std::fs::read_to_string(path).ok()?;
    text.lines().find_map(|line| {
        let rest = line.trim().strip_prefix(".version")?.trim_start().strip_prefix('=')?;
        let version = rest.trim().trim_end_matches(',').trim().trim_matches('"');
        let core = version.split(['-', '+']).next()?;
        let parts: Vec<&str> = core.split('.').collect();
        (parts.len() == 3 && parts.iter().all(|part| part.parse::<u32>().is_ok()))
            .then(|| version.to_string())
    })
}

/// The zig program the build runs: `ZIG` when set, else the pinned zig that
/// `scripts/install-zig-ci.sh` publishes as `CMUX_ZIG`, else `zig` on PATH.
/// PATH comes last because a runner may hold an older zig ahead of the pin.
pub fn zig_program(zig: Option<String>, cmux_zig: Option<String>) -> String {
    [zig, cmux_zig]
        .into_iter()
        .flatten()
        .find(|path| !path.is_empty())
        .unwrap_or_else(|| "zig".to_string())
}

/// `.minimum_zig_version` from a build.zig.zon (`X.Y.Z`), the Zig the tree
/// pins (scripts/ghostty-zig-version.sh reads the same field).
pub fn zon_minimum_zig(path: &Path) -> Option<String> {
    let text = std::fs::read_to_string(path).ok()?;
    text.lines().find_map(|line| {
        let rest =
            line.trim().strip_prefix(".minimum_zig_version")?.trim_start().strip_prefix('=')?;
        let version = rest.trim().trim_end_matches(',').trim().trim_matches('"');
        let parts: Vec<&str> = version.split('.').collect();
        (parts.len() == 3 && parts.iter().all(|part| part.parse::<u32>().is_ok()))
            .then(|| version.to_string())
    })
}

/// Whether zig `actual` builds a tree that needs `required`: the same major and
/// minor and at least its patch (scripts/ghostty-zig-version.sh's rule).
pub fn zig_compatible(actual: &str, required: &str) -> bool {
    let parse = |v: &str| -> Option<(u32, u32, u32)> {
        let mut parts = v.trim().split('.').map(|part| part.parse::<u32>().ok());
        let version = (parts.next()??, parts.next()??, parts.next()??);
        parts.next().is_none().then_some(version)
    };
    match (parse(actual), parse(required)) {
        (Some(a), Some(r)) => a.0 == r.0 && a.1 == r.1 && a.2 >= r.2,
        _ => false,
    }
}

/// Where a host keeps zig `version` beside PATH: the fleet's Linux pool image
/// installs every Zig it carries as `/opt/zig-<version>`, and
/// scripts/install-zig-ci.sh without sudo installs `zig-<arch>-<os>-<version>`
/// under ~/.local/zig-ci (the dev Macs' copy) or /tmp/cmux-zig-ci (its default
/// with no RUNNER_TEMP). A Mac whose PATH zig is Homebrew's older one (0.16
/// while ghostty-next pins 0.17) found none of them and failed in `zig build`.
pub fn installed_zig_paths(version: &str) -> Vec<String> {
    local_zig_paths(
        version,
        std::env::var_os("HOME").as_deref(),
        std::env::consts::ARCH,
        std::env::consts::OS,
    )
}

/// [`installed_zig_paths`] for a given HOME, arch and OS (`std::env::consts` names).
pub fn local_zig_paths(
    version: &str,
    home: Option<&std::ffi::OsStr>,
    arch: &str,
    os: &str,
) -> Vec<String> {
    let exe = if os == "windows" { "zig.exe" } else { "zig" };
    let name = format!("zig-{arch}-{os}-{version}");
    let mut paths = vec![format!("/opt/zig-{version}/zig")];
    if let Some(home) = home.filter(|h| !h.is_empty()) {
        let dir = Path::new(home).join(".local/zig-ci").join(&name).join(exe);
        paths.push(dir.display().to_string());
    }
    paths.push(format!("/tmp/cmux-zig-ci/{name}/{exe}"));
    paths
}

/// The panic a build with no zig of the pinned series stops with, before `zig build`
/// runs: the pin, each zig tried with its version, and how to get the pinned one.
pub fn pin_unmet_message(required: &str, tried: &[(String, Option<String>)]) -> String {
    let mut seen: Vec<&str> = Vec::new();
    let mut lines = String::new();
    for (zig, version) in tried {
        if zig.is_empty() || seen.contains(&zig.as_str()) {
            continue;
        }
        seen.push(zig);
        let version = version.as_deref().unwrap_or("not found");
        lines.push_str(&format!("\n  {zig}: {version}"));
    }
    format!(
        "ghostty-next pins Zig {required} (build.zig.zon minimum_zig_version) and no zig of that series was found. \
         Tried:{lines}\n\
         Install it with `ZIG_FORCE_LOCAL_INSTALL=1 ZIG_INSTALL_ROOT=$HOME/.local/zig-ci GHOSTTY_ZIG_SOURCE=ghostty-next \
         scripts/install-zig-ci.sh` from the cmux checkout, or point ZIG (or CMUX_ZIG) at a Zig {required}."
    )
}

/// The zigs the build tries, in order: `explicit` (``zig_program``'s pick), PATH's
/// first `zig`, every other `zig` on PATH, then ``installed_zig_paths`` of the pin.
///
/// Every PATH entry, not only the first: a host that keeps an older Zig early on PATH
/// (cmux10s's ~/.cargo/bin/zig, 0.16) hid setup-zig's pinned one further down.
pub fn zig_candidates(
    explicit: String,
    path: Option<&std::ffi::OsStr>,
    required: Option<&str>,
) -> Vec<String> {
    let mut candidates = vec![explicit, "zig".to_string()];
    let exe = if cfg!(windows) { "zig.exe" } else { "zig" };
    for dir in path.into_iter().flat_map(std::env::split_paths) {
        let zig = dir.join(exe);
        if zig.is_file() {
            candidates.push(zig.display().to_string());
        }
    }
    if let Some(required) = required {
        candidates.extend(installed_zig_paths(required));
    }
    candidates
}

/// The zig the build runs: the first of `candidates` (``zig_program``'s pick,
/// then PATH, then ``installed_zig_paths``) whose `zig version` serves
/// `required`. With no pin, or when none serves it, the first candidate, which
/// then fails with Ghostty's own version message. The second value says why a
/// later candidate replaced the first (a cargo warning).
///
/// A builder whose recipe still hands over an older zig (the Linux pool ran a
/// baked recipe with Zig 0.16 for days after ghostty-next moved to 0.17, while
/// its image already held /opt/zig-0.17.0) builds with the tree's pin instead.
pub fn select_zig(
    candidates: &[String],
    required: Option<&str>,
    version_of: impl Fn(&str) -> Option<String>,
) -> (String, Option<String>) {
    let first = candidates.first().cloned().unwrap_or_else(|| "zig".to_string());
    let Some(required) = required else { return (first, None) };
    let mut seen = Vec::new();
    for candidate in candidates.iter().filter(|c| !c.is_empty()) {
        if seen.contains(candidate) {
            continue;
        }
        seen.push(candidate.clone());
        if let Some(actual) = version_of(candidate)
            && zig_compatible(&actual, required)
        {
            let why = (candidate != &first).then(|| {
                format!(
                    "{first} does not serve the pinned Zig {required}; building libghostty-vt with {candidate} ({actual})"
                )
            });
            return (candidate.clone(), why);
        }
    }
    (first, None)
}

/// The lock of our Zig package mirror, from the crate directory
/// (scripts/ci/zig-packages.lock at the cmux repo root).
pub const ZIG_PACKAGE_LOCK: &str = "../../../scripts/ci/zig-packages.lock";

/// What Zig's HTTP client is pointed at when the mirror is the only source:
/// it reads these proxies (std.http.Client.initDefaultProxies) and nothing
/// listens on port 9, so any fetch Zig itself makes fails at once.
pub const NO_ROUTE_PROXY: &str = "http://127.0.0.1:9";
pub const PROXY_VARS: [&str; 6] =
    ["http_proxy", "https_proxy", "all_proxy", "HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY"];
/// Bypass lists Zig honors; mirror-only removes them so nothing routes around the proxy.
pub const NO_PROXY_VARS: [&str; 2] = ["NO_PROXY", "no_proxy"];

/// One package of the mirror: its Zig package hash and the copy's URL.
#[derive(Debug, PartialEq, Eq)]
pub struct MirroredPackage {
    pub hash: String,
    pub url: String,
}

/// The packages of scripts/ci/zig-packages.lock tagged `tag` (`vt`: what this
/// crate's zig build fetches), at `<mirror><hash>.tar.gz`. Lines are
/// `mirror PREFIX` and `HASH SHA256 TAGS UPSTREAM DEPS`; a line that starts
/// with `#` is a comment.
pub fn mirrored_packages(lock: &str, tag: &str) -> Vec<MirroredPackage> {
    let lines: Vec<Vec<&str>> = lock
        .lines()
        .map(|line| line.split_whitespace().collect())
        // A line that starts with # is a comment (a git+ URL's #commit is not).
        .filter(|parts: &Vec<&str>| parts.first().is_some_and(|first| !first.starts_with('#')))
        .collect();
    let Some(mirror) = lines.iter().find_map(|parts| match parts.as_slice() {
        ["mirror", prefix] => Some(*prefix),
        _ => None,
    }) else {
        return Vec::new();
    };
    lines
        .iter()
        .filter_map(|parts| match parts.as_slice() {
            [hash, _sha, tags, _upstream, _deps] if tags.split(',').any(|t| t == tag) => {
                Some(MirroredPackage {
                    hash: (*hash).to_string(),
                    url: format!("{mirror}{hash}.tar.gz"),
                })
            }
            _ => None,
        })
        .collect()
}

/// Whether zig stopped on its own cache: `.zig-cache` records an output as built that is missing
/// or not a whole executable. A build killed while zig writes leaves that behind (a cancelled CI
/// job, 2026-12-25), and every later build in the checkout then fails the same way:
/// `checking cache failed: file_open FileNotFound .zig-cache/o/<hash>/uucode_generate`, or
/// `failed to spawn and capture stdio from ./.zig-cache/o/<hash>/translate-c: InvalidExe`.
pub fn zig_cache_broken(stderr: &str) -> bool {
    stderr.lines().any(|line| {
        let line = line.trim();
        let path = line
            .strip_prefix("error: checking cache failed: file_open FileNotFound ")
            .or_else(|| {
                line.strip_prefix("error: failed to spawn and capture stdio from ")?
                    .strip_suffix(": InvalidExe")
            });
        // relative to the step's own folder: `./.zig-cache/..`, `./../../.zig-cache/..`
        let mut parts =
            path.unwrap_or_default().split('/').skip_while(|part| matches!(*part, "." | ".."));
        parts.next() == Some(".zig-cache")
            && parts.next() == Some("o")
            && parts
                .next()
                .is_some_and(|h| !h.is_empty() && h.bytes().all(|b| b.is_ascii_hexdigit()))
            && parts.next().is_some()
    })
}

/// Whether Zig may fetch only from our mirror: `CMUX_ZIG_MIRROR_ONLY` (1 or 0),
/// else on in CI (`CI=true`), off elsewhere.
pub fn mirror_only(setting: Option<&str>, ci: Option<&str>) -> bool {
    match setting.map(str::trim) {
        Some("1") | Some("true") => true,
        Some("0") | Some("false") => false,
        _ => ci.is_some_and(|ci| ci.trim().eq_ignore_ascii_case("true")),
    }
}

/// Zig's global cache directory from `zig env` (ZON: `.global_cache_dir = "..."`,
/// or the JSON older Zigs print).
pub fn zig_env_global_cache(output: &str) -> Option<PathBuf> {
    let start = output.find("global_cache_dir")? + "global_cache_dir".len();
    let rest = &output[start..];
    // Past the key's own closing quote (JSON), the `=` or `:`, then the value's quote.
    let sep = rest.find(['=', ':'])?;
    let open = sep + rest[sep..].find('"')?;
    let mut value = String::new();
    let mut chars = rest[open + 1..].chars();
    while let Some(c) = chars.next() {
        match c {
            '\\' => value.push(chars.next()?),
            '"' => return (!value.is_empty()).then(|| PathBuf::from(value)),
            _ => value.push(c),
        }
    }
    None
}

/// The file in a host cache entry that holds its full key (checked on every hit).
pub const VT_CACHE_KEY_FILE: &str = "key";
/// How many libghostty-vt builds the host cache keeps (about 36 MB each), newest used first.
/// The shared store's lane for libghostty-vt entries (`CMUX_ARTIFACT_LANE` of `cmux-artifact`).
pub const VT_SHARED_LANE: &str = "ghostty-vt";

/// The shared store's command (`CMUX_GHOSTTY_VT_SHARED`): none when it is `0` or `off`, the
/// setting when it names a program, else `cmux-artifact` when that is on PATH.
pub fn vt_shared_tool(setting: Option<&str>) -> Option<String> {
    match setting.map(str::trim) {
        Some("" | "0" | "off") => None,
        Some(tool) => Some(tool.to_owned()),
        None => {
            let path = std::env::var_os("PATH")?;
            std::env::split_paths(&path)
                .map(|dir| dir.join("cmux-artifact"))
                .find(|candidate| candidate.is_file())
                .map(|found| found.to_string_lossy().into_owned())
        }
    }
}

pub const VT_CACHE_KEEP: usize = 6;

/// The host cache folder for finished libghostty-vt builds: CMUX_GHOSTTY_VT_CACHE when set to a path,
/// none when it is empty, `0` or `off`, else `~/.cache/ghostty-vt-prefix`.
pub fn vt_cache_root(setting: Option<&str>, home: Option<&str>) -> Option<PathBuf> {
    match setting.map(str::trim) {
        Some("" | "0" | "off") => None,
        Some(path) => Some(PathBuf::from(path)),
        None => {
            home.filter(|h| !h.is_empty()).map(|h| Path::new(h).join(".cache/ghostty-vt-prefix"))
        }
    }
}

/// Everything a libghostty-vt `zig build` output depends on: the source tree, the zig version, the
/// Rust target and zig's arguments (optimize mode, target, CPU, version string), but not the
/// checkout's path, so two worktrees of one ghostty-next commit share an entry.
pub fn vt_cache_key(tree: &str, zig_version: &str, target: &str, zig_args: &[String]) -> String {
    format!(
        "v1\ntree={tree}\nzig={zig_version}\ntarget={target}\nargs={}\n",
        zig_args.join("\u{1f}")
    )
}

/// The entry's folder name: FNV-1a 64 of the key (the full key is checked inside the entry).
pub fn vt_cache_dir_name(key: &str) -> String {
    let mut hash: u64 = 0xcbf2_9ce4_8422_2325;
    for byte in key.bytes() {
        hash ^= u64::from(byte);
        hash = hash.wrapping_mul(0x0100_0000_01b3);
    }
    format!("{hash:016x}")
}

#[cfg(test)]
#[path = "build_support_tests.rs"]
mod tests;
