//! Thin re-export shim for `cmux_tui_cloud_chat_cli::vm_words`.

use super::cloud_start_chat::install_hooks;

pub(super) use cmux_tui_cloud_chat_cli::vm_words::{
    STEP_ENV, active, app_target, bare_id, respell, respell_value,
};

pub(super) fn activate_for(words: &[String]) {
    install_hooks();
    cmux_tui_cloud_chat_cli::vm_words::activate_for(words);
}
