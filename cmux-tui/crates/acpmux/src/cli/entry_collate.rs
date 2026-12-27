//! The call a collate shim makes, answered before the CLI's own parse (`entry.rs`).

use std::ffi::OsString;

/// `run-vm --shim collate-PROGRAM -- ARGS` (what a collate shim runs, `collate.rs`): the exit of
/// [`crate::collate::shim_main`]. `None` for anything else, or a word that is not UTF-8 (the
/// CLI's own parse then answers it, as before).
pub(super) fn collate_shim_call(args: &[OsString]) -> Option<i32> {
    let [run_vm, shim, program, dashes, rest @ ..] = args else { return None };
    if run_vm != "run-vm" || shim != "--shim" || dashes != "--" {
        return None;
    }
    let program = program.to_str()?.strip_prefix(crate::collate::SHIM_PREFIX)?;
    let rest: Vec<String> =
        rest.iter().map(|a| a.to_str().map(str::to_owned)).collect::<Option<_>>()?;
    Some(crate::collate::shim_main(program, &rest))
}
