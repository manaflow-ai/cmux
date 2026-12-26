//! The other spellings of a command, each rewritten to the one its module reads: `device doctor`
//! and `vm add` are `machine …`, `login` is `vm sign-in`, `vm VERB` is `cloud VERB`.
//!
//! A command that takes a `--machine` of its own keeps it through every spelling: a rewrite that
//! would lose it is refused ([`kept`]), because the command would act on this machine.

use std::io::Write as _;

use super::{
    OutputMode, app, auth_token, community, machine_gate, machine_join, parse_globals, vm,
};

fn output(args: &[String]) -> OutputMode {
    parse_globals(args).map(|(global, _)| global.output).unwrap_or_default()
}

/// `rewritten`, when it still names the machine `args` names for itself; else its refusal's exit
/// code.
fn kept(args: &[String], rewritten: Vec<String>) -> Result<Vec<String>, i32> {
    machine_gate::lost_its_machine(args, &rewritten).map_or(Ok(rewritten), Err)
}

/// The devices' spellings, and an App Store link.
pub(super) fn of_devices(typed: &[String]) -> Result<Vec<String>, i32> {
    let mut args = typed.to_vec();
    // `device revoke|rotate|doctor|vault` and `device SELECTOR show --catalog|session|doctor` are
    // `machine …` (`machine` is `device`'s old name); a VM verb under `device` is `cmux vm`'s.
    // A plain `device SELECTOR show` ran in devices/mod.rs (the device list, then this route).
    match vm::device_alias(&args) {
        Some(vm::DeviceRoute::Machine(rewritten)) => args = rewritten,
        Some(vm::DeviceRoute::Vm(verb)) => {
            let message = format!("cmux: {}", vm::device_vm_refusal(&verb));
            return Err(app::failure("usage.invalid", &message, output(&args), 2));
        }
        None => {}
    }
    // `apps install-link URL`: cmux.com's "Open in cmux" link (`cmux://apps/install?repo=…&commit=…`),
    // which the Mac app hands here, is `apps install REF`: a theme or snippet through the community
    // install, an extension through the App Store's consent card.
    match community::install_link(&args) {
        Some(Ok(rewritten)) => args = rewritten,
        Some(Err(why)) => {
            return Err(app::failure("community.link", &format!("cmux: {why}"), output(&args), 2));
        }
        None => {}
    }
    // `vm add|revoke|rotate|doctor` is `machine …` (`vm` was `machine`'s old name).
    if let Some(rewritten) = vm::machine_alias(&args) {
        args = rewritten;
    }
    kept(typed, args)
}

/// The account's and the Cloud's spellings.
pub(super) fn of_cloud(typed: &[String]) -> Result<Vec<String>, i32> {
    let mut args = typed.to_vec();
    // `login` and `logout` are `vm sign-in` and `vm sign-out`, which the Cloud alias below runs.
    if let Some(rewritten) = auth_token::account_alias(&args) {
        // `cmux login --help`: name the spelling asked for before `vm sign-in`'s help.
        if let Some(note) = auth_token::account_alias_help_note(&args) {
            print!("{note}");
            let _ = std::io::stdout().flush();
        }
        args = rewritten;
    }
    // `vm VERB` is `cloud VERB` for every Cloud verb (`cmux cloud` is now `cmux vm`).
    if let Some(rewritten) = vm::cloud_alias(&args) {
        args = rewritten;
    } else {
        vm::cloud_rename_note(&args);
        if let Some(rewritten) = vm::cloud_yes(&args) {
            args = rewritten;
        }
    }
    if let Some(rewritten) = vm::cloud_open_alias(&args) {
        args = rewritten;
    }
    // `machine list --cloud-token-file F`: the flags are for its joined rows, not the daemon.
    if let Some(rest) = machine_join::take_list_auth(&args) {
        args = rest;
    }
    kept(typed, args)
}
