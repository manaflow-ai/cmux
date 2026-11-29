//! The `cmux acp` a `cmux chat` verb spawns, aimed at the acpmux the cmux app's own chats run
//! in.

use std::path::Path;

use cmux_process::Command;

/// `command` (`cmux acp …`) aimed at `app`, the acpmux the cmux app's own chats run in
/// (`chat::app_acpmux`), when that is not the one `cmux acp` derives from here. A chat the
/// app started lives in the app's daemon: `cmux chat move` and `cmux chat pause|resume` from a
/// shell whose HOME or acpmux names are not the app's (a Chief turn, another terminal app, a
/// fleet step) otherwise dialed a daemon that never had the chat, then auto-started a second
/// one in their own home, and failed there (journey run 46241551416: `Permission denied (os
/// error 13)` from `cmux acp session place --on local` on a chat started 418 ms before). With
/// `ACPMUX_SOCKET` set and no `ACPMUX_HOME`, a dial that fails refuses to start a daemon
/// (`acpmux::config::autostart_refusal`) instead of starting the wrong one.
pub(super) fn at_app_acpmux(mut command: Command, app: Option<&Path>) -> Command {
    if let Some(socket) = app {
        command.env("ACPMUX_SOCKET", socket);
    }
    command
}

#[cfg(test)]
#[path = "chat_acp_tests.rs"]
mod tests;
