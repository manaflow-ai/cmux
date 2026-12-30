//! Thin re-export shim for `cmux_tui_cloud_chat_cli::chat_start`.

use super::cloud_start_chat::{install_hooks, to_ext_global};
use super::{GlobalArgs, OutputMode};

mod auto_place;

pub(crate) mod cloud_token {
    use super::super::cloud_start_chat::install_hooks;

    /// # Safety
    ///
    /// Call while this process has one thread (first in `run_main`).
    pub(crate) unsafe fn take_from_args(args: &[String]) {
        install_hooks();
        // SAFETY: forwarded from this function's own contract (see # Safety).
        unsafe { cmux_tui_cloud_chat_cli::chat_start::cloud_token::take_from_args(args) }
    }
}

pub(super) mod hybrid_start {
    use super::super::GlobalArgs;
    use super::super::cloud_start_chat::{install_hooks, to_ext_global};

    pub(in crate::cli) fn run_if_requested(args: &[String]) -> Option<i32> {
        install_hooks();
        cmux_tui_cloud_chat_cli::chat_start::hybrid_start::run_if_requested(args)
    }

    pub(in crate::cli) fn read_plan_answer() -> Option<serde_json::Value> {
        install_hooks();
        cmux_tui_cloud_chat_cli::chat_start::hybrid_start::read_plan_answer()
    }

    pub(in crate::cli) fn plan_of(answer: &serde_json::Value) -> Option<String> {
        cmux_tui_cloud_chat_cli::chat_start::hybrid_start::plan_of(answer)
    }

    pub(in crate::cli) fn account_now(
        global: &GlobalArgs,
    ) -> cmux_cloud_start_core::hybrid::Account {
        install_hooks();
        cmux_tui_cloud_chat_cli::chat_start::hybrid_start::account_now(&to_ext_global(global))
    }
}

pub(crate) mod joined {
    use super::super::GlobalArgs;
    use super::super::cloud_start_chat::{install_hooks, to_ext_global};

    pub(crate) use cmux_tui_cloud_chat_cli::chat_start::joined::{
        acp_command, acp_json, peers_within, run_acp,
    };

    pub(crate) fn app_token(global: &GlobalArgs) -> Result<String, String> {
        install_hooks();
        cmux_tui_cloud_chat_cli::chat_start::joined::app_token(&to_ext_global(global))
    }
}

#[cfg(test)]
pub(super) use cmux_tui_cloud_chat_cli::chat_start::{Parsed, parse};
pub(super) use cmux_tui_cloud_chat_cli::chat_start::{Route, Start, list_spellings, own_switch};

pub(super) fn run_if_requested(args: &[String]) -> Option<i32> {
    install_hooks();
    cmux_tui_cloud_chat_cli::chat_start::run_if_requested(args)
}

pub(super) fn auto_place_route_hook(
    global: &GlobalArgs,
    start: &Start,
) -> cmux_tui_cloud_chat_cli::host::AutoPlaceRoute {
    match auto_place::route(global, start) {
        Route::Here => cmux_tui_cloud_chat_cli::host::AutoPlaceRoute::Here,
        Route::Cloud(cmux_tui_cloud_chat_cli::cloud_start_chat::Machine::New) => {
            cmux_tui_cloud_chat_cli::host::AutoPlaceRoute::CloudNew
        }
        Route::Cloud(cmux_tui_cloud_chat_cli::cloud_start_chat::Machine::Target(id)) => {
            cmux_tui_cloud_chat_cli::host::AutoPlaceRoute::CloudTarget(id)
        }
        Route::Peer(peer) => cmux_tui_cloud_chat_cli::host::AutoPlaceRoute::Peer(peer),
        Route::Joined(_) | Route::Cloud(_) => cmux_tui_cloud_chat_cli::host::AutoPlaceRoute::Here,
    }
}

pub(super) fn auto_place_agent_vm_for_cloud_hook(
    listed: &serde_json::Value,
) -> Option<cmux_tui_cloud_chat_cli::cloud_start_chat::Machine> {
    auto_place::agent_vm_for_cloud(listed)
}

#[allow(dead_code)]
fn _keep_output(_: OutputMode, _: &GlobalArgs) {
    let _ = to_ext_global;
}

#[cfg(test)]
#[test]
fn the_attach_flag_is_off_unless_its_env_says_on_and_a_policy_can_still_turn_it_off() {
    use crate::feature_flags::{HYBRID_ATTACH, HYBRID_ATTACH_ENV, hybrid_attach_enabled};
    let env = |value: Option<&'static str>| {
        move |name: &str| (name == HYBRID_ATTACH_ENV).then_some(value).flatten().map(str::to_owned)
    };
    let none = |_: &str| false;
    assert!(!hybrid_attach_enabled(&env(None), &none));
    assert!(!hybrid_attach_enabled(&env(Some("0")), &none));
    assert!(!hybrid_attach_enabled(&env(Some("maybe")), &none));
    for on in ["1", "true", "on", "yes", " 1 "] {
        assert!(hybrid_attach_enabled(&env(Some(on)), &none), "{on}");
    }
    assert!(!hybrid_attach_enabled(&env(Some("1")), &|feature| feature == HYBRID_ATTACH));
}

#[cfg(test)]
#[test]
fn take_from_args_installs_host_hooks_before_delegating() {
    // Empty args are not a chat start, so no environment variable is mutated while still
    // exercising the startup entry point before any other CLI dispatch.
    unsafe { cloud_token::take_from_args(&[]) };
    assert!(cmux_tui_cloud_chat_cli::host::hooks_installed());
}
