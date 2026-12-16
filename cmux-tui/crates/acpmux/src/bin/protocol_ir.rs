//! Prints acpmux's protocol IR (`spec/acpmux-protocol.json`) as the registry emits it, or with
//! `--check` compares it with the committed file and exits 1 when that is stale. Dev only, built
//! only with `--features protocol-ir`; nothing ships it.
//!
//! The same text as `protocol_ir_is_current` (src/protocol/tests.rs) without building acpmux's lib
//! test target, whose rustc alone peaks at about 18 GiB: the landing check
//! (ci/steps.d/acpmux-protocol-ir-landing.toml) runs this on a pull request that changes a protocol
//! type, so a stale IR is red there and not on feat-cmux-next after the merge.

use std::path::PathBuf;
use std::process::ExitCode;

fn main() -> ExitCode {
    let fresh = acpmux::protocol::ir_text();
    if !std::env::args().any(|arg| arg == "--check") {
        print!("{fresh}");
        return ExitCode::SUCCESS;
    }
    let path = PathBuf::from(acpmux::manifest_dir()).join("spec/acpmux-protocol.json");
    let committed = match std::fs::read_to_string(&path) {
        Ok(text) => text,
        Err(e) => {
            eprintln!("read {}: {e}", path.display());
            return ExitCode::FAILURE;
        }
    };
    if committed == fresh {
        println!("{} is current", path.display());
        return ExitCode::SUCCESS;
    }
    eprintln!(
        "{} is stale: in cmux-tui run ACPMUX_PROTOCOL_BLESS=1 cargo test -p acpmux --lib -- protocol::, \
         then bun run acpmux-protocol:codegen in webviews, and commit both",
        path.display()
    );
    ExitCode::FAILURE
}
