//! Recognizes a bundled `cmux` tool-pack stub (e.g. `cmux-cloud-v2-bridge`) relaying to its
//! cached tool-pack binary (`<cache>/tool-packs/<64-hex>/<name>`) with the same argv.

use super::*;

/// Whether `who`, a direct child of `leader`, is the cached tool-pack binary that a bundled
/// `cmux` symlink (`cmux_tui_runtime::tool_packs::run_as`, e.g. `cmux-cloud-v2-bridge`) spawned
/// as its child with the same argv. Without this, every idle `cloud-v2` session stayed up forever
/// because the tool-pack child's `exe` (`.../tool-packs/<64-hex>/cmux-cloud-v2-bridge`) was
/// treated as unknown work under the harness (`comm=cmux`).
#[cfg(unix)]
pub(super) fn relay(
    who: &crate::agent_host::tree::Identity,
    leader: &crate::agent_host::tree::Identity,
    path: Option<&str>,
) -> bool {
    let Some(program) = leader.argv.first() else { return false };
    if is_interpreter(program) {
        return false;
    }
    let same_argv = who.argv == leader.argv
        || (who.argv.get(1..) == leader.argv.get(1..)
            && who.argv.first().is_some_and(|w| runs_file(who, w)));
    if !same_argv {
        return false;
    }
    let Some(name) = Path::new(program).file_name().and_then(|n| n.to_str()) else {
        return false;
    };
    let runs_leader = if program.contains('/') {
        program.starts_with('/') && runs_file(leader, program)
    } else {
        path.and_then(|p| first_on_path(program, p)).is_some_and(|w| runs_file(leader, &w))
    };
    if !runs_leader {
        return false;
    }
    if who.exe.file_name().and_then(|n| n.to_str()) != Some(name) {
        return false;
    }
    let Some(sha_dir) = who.exe.parent() else { return false };
    let Some(sha) = sha_dir.file_name().and_then(|n| n.to_str()) else { return false };
    let Some(packs_dir) = sha_dir.parent().and_then(Path::file_name).and_then(|n| n.to_str())
    else {
        return false;
    };
    packs_dir == "tool-packs" && sha.len() == 64 && sha.bytes().all(|b| b.is_ascii_hexdigit())
}

#[cfg(all(test, acpmux_tests_rest, unix))]
#[path = "tool_pack_tests.rs"]
mod tests;
