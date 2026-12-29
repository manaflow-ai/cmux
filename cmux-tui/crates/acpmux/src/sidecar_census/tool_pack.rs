//! A `cmux` tool-pack relay (`cmux-tui-runtime/src/tool_packs.rs` `run_as`): when a harness runs
//! as a `bin/<tool>` link to `cmux` (e.g. `/Applications/cmux NIGHTLY.app/Contents/Resources/bin/
//! cmux-cloud-v2-bridge`), `cmux` downloads and spawns `<cache>/<sha256>/<tool>` as its direct
//! child with the exact same argv and forwards signals to it.
//!
//! Without recognizing that child as the harness itself, every idle Cloud v2 session stayed up
//! forever (`idle harness stays up: a process that is not one of its MCP servers runs under it`,
//! logged as `comm=cmux` because `ps` whitespace-split `cmux NIGHTLY.app`).

use std::path::Path;

use crate::agent_host::tree::Identity;

/// Downloaded tool packs `cmux` dispatches through `tool_packs::run_as` (`tool_packs::TOOLS`).
const TOOLS: &[&str] = &["cmux-cloud-v2-bridge", "cmux-mobile-host"];

const CACHE_ENV: &str = "CMUX_TOOL_PACKS_CACHE";

/// Whether `child`, a direct child of `leader`, is the downloaded tool-pack binary that `leader`
/// (`cmux` invoked via its `bin/<tool>` link) spawned via `tool_packs::run_as`.
///
/// The match is strict:
/// - `leader.argv[0]` names a known tool pack (`TOOLS`), and the kernel says `leader` runs `cmux`
///   or that tool link (including after an app update moved/deleted the old bundle).
/// - `child.argv` is word-for-word identical to `leader.argv` (`command.arg0(argv0).args(args)`).
/// - `child.exe` (kernel-verified, unforgeable by `exec -a`) lives at
///   `.../tool-packs/<64-hex-sha256>/<tool>` (or `<CMUX_TOOL_PACKS_CACHE>/<64-hex-sha256>/<tool>`).
pub(super) fn relays(
    child: &Identity,
    leader: &Identity,
    path: Option<&str>,
    runs_file: impl Fn(&Identity, &str) -> bool,
    first_on_path: impl Fn(&str, &str) -> Option<String>,
) -> bool {
    let Some(program) = leader.argv.first() else {
        return false;
    };
    let Some(tool) = Path::new(program).file_name().and_then(|n| n.to_str()) else {
        return false;
    };
    if !TOOLS.contains(&tool) || child.argv != leader.argv {
        return false;
    }
    if !leader_runs_tool_shim(leader, program, path, runs_file, first_on_path) {
        return false;
    }
    is_tool_pack_exe(&child.exe, tool)
}

fn leader_runs_tool_shim(
    leader: &Identity,
    program: &str,
    path: Option<&str>,
    runs_file: impl Fn(&Identity, &str) -> bool,
    first_on_path: impl Fn(&str, &str) -> Option<String>,
) -> bool {
    // Normal run or post-update retired bundle: `proc_pidpath` resolves the `bin/<tool>` symlink
    // to `.../bin/cmux` (or `cmux.prev` / `cmux.heal-*`).
    let exe_is_cmux = leader
        .exe
        .file_name()
        .and_then(|n| n.to_str())
        .is_some_and(|name| super::super::program_stem(name) == "cmux");
    if exe_is_cmux {
        // When `exec` (macOS KERN_PROCARGS2) is available, require it to agree with `program` if
        // `program` is an absolute path, so an `exec -a .../cmux-cloud-v2-bridge` spoof cannot
        // pose as the shim.
        if program.starts_with('/')
            && let Some(exec) = &leader.exec
            && exec != Path::new(program)
        {
            return false;
        }
        return true;
    }
    // After a nightly update deletes the retired bundle, macOS `proc_pidpath` fails and
    // `tree::exe` falls back to `KERN_PROCARGS2` (`.../bin/<tool>`), where `runs_file` matches.
    if program.contains('/') {
        program.starts_with('/') && runs_file(leader, program)
    } else {
        path.and_then(|p| first_on_path(program, p)).is_some_and(|w| runs_file(leader, &w))
    }
}

fn is_tool_pack_exe(exe: &Path, tool: &str) -> bool {
    if exe.file_name().and_then(|n| n.to_str()) != Some(tool) {
        return false;
    }
    let Some(sha_dir) = exe.parent() else {
        return false;
    };
    let Some(sha) = sha_dir.file_name().and_then(|n| n.to_str()) else {
        return false;
    };
    if !is_sha256_hex(sha) {
        return false;
    }
    let Some(cache_root) = sha_dir.parent() else {
        return false;
    };
    if cache_root.file_name().and_then(|n| n.to_str()) == Some("tool-packs") {
        return true;
    }
    std::env::var_os(CACHE_ENV)
        .map(std::path::PathBuf::from)
        .filter(|p| p.is_absolute())
        .is_some_and(|configured| {
            cache_root == configured
                || std::fs::canonicalize(&configured)
                    .ok()
                    .zip(std::fs::canonicalize(cache_root).ok())
                    .is_some_and(|(a, b)| a == b)
        })
}

fn is_sha256_hex(s: &str) -> bool {
    s.len() == 64 && s.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f'))
}

/// The display name of an unaccounted process: its `argv[0]` basename from `identity` when
/// available (so paths with spaces like `/Applications/cmux NIGHTLY.app/Contents/Resources/bin/
/// cmux-cloud-v2-bridge` report `cmux-cloud-v2-bridge`, not `cmux`), else the first whitespace
/// word of `ps` `args`.
pub(in crate::sidecar_census) fn display_comm(args: &str, identity: Option<&Identity>) -> String {
    let program = identity
        .and_then(|who| who.argv.first().map(String::as_str))
        .unwrap_or_else(|| args.split_whitespace().next().unwrap_or_default());
    Path::new(program).file_name().map_or(program.into(), |n| n.to_string_lossy()).into_owned()
}

#[cfg(all(test, acpmux_tests_rest, unix))]
#[path = "tool_pack_tests.rs"]
mod tests;
