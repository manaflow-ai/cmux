//! `move-tab-to-split` `respawn` (`tab-split-respawn-v1`): a pane's only
//! tab dropped on its own pane's edge splits that pane and leaves a fresh tab
//! of the given kind, plus the spawn fields every terminal placement shares.

use super::*;

/// `move-tab-to-split` `respawn`: a pane's only tab dropped on its own
/// pane's edge splits the pane and leaves a fresh tab of the given kind.
pub const TAB_SPLIT_RESPAWN_CAPABILITY: &str = "tab-split-respawn-v1";

/// `move-tab-to-split` `keep_focus`: the new pane does not take focus, so an
/// app can open a pane for an agent while the user types elsewhere.
pub const TAB_SPLIT_KEEP_FOCUS_CAPABILITY: &str = "tab-split-keep-focus-v1";

/// `move-tab-to-split`, with `respawn` when the request carries one.
#[allow(clippy::too_many_arguments)]
pub(super) fn split_tab(
    mux: &Arc<Mux>,
    client: u64,
    surface: SurfaceId,
    pane: PaneId,
    edge: cmux_tui_core::TabDropEdge,
    ratio: Option<f32>,
    sizing: Option<cmux_tui_core::SplitSizingPolicy>,
    respawn: Option<SplitRespawnRequest>,
    keep_focus: bool,
    transaction: Option<String>,
) -> anyhow::Result<cmux_tui_core::TabDragOutcome> {
    anyhow::ensure!(
        !(keep_focus && respawn.is_some()),
        "bad request: keep_focus does not apply with respawn"
    );
    let actor = origin_gate::connection_actor(mux, client);
    match respawn {
        None => mux.move_tab_to_split_with_sizing_as(
            &actor,
            surface,
            pane,
            edge,
            ratio,
            sizing,
            keep_focus,
            transaction,
        ),
        Some(respawn) => {
            let respawn = respawn.into_respawn(frontend_shell(mux, client))?;
            mux.move_tab_to_split_respawning_with_sizing_as(
                &actor,
                surface,
                pane,
                edge,
                ratio,
                sizing,
                respawn,
                transaction,
            )
        }
    }
}

/// `move-tab-to-split` `respawn` (`tab-split-respawn-v1`): the fresh tab a
/// split of a pane's only tab leaves in that pane. A terminal takes the
/// `new-tab` spawn fields; a browser tab takes a frontend browser record.
#[derive(Debug, Clone, Deserialize)]
pub(crate) struct SplitRespawnRequest {
    kind: String,
    #[serde(default)]
    cwd: Option<String>,
    #[serde(default)]
    env: Option<BTreeMap<String, String>>,
    #[serde(default)]
    terminal_id: Option<String>,
    #[serde(default)]
    shell_args: Option<Vec<String>>,
    #[serde(default)]
    url: Option<String>,
    #[serde(default)]
    engine: Option<String>,
    #[serde(default)]
    profile_id: Option<String>,
}

impl SplitRespawnRequest {
    pub(super) fn into_respawn(
        self,
        frontend_shell: bool,
    ) -> anyhow::Result<cmux_tui_core::mux::SplitRespawn> {
        match self.kind.as_str() {
            "terminal" => Ok(cmux_tui_core::mux::SplitRespawn::Terminal(placement_spawn_options(
                self.cwd,
                self.env.as_ref(),
                self.terminal_id,
                self.shell_args,
                frontend_shell,
            )?)),
            "browser" => {
                let record = cmux_tui_core::workspace_registry::FrontendBrowserRecord {
                    engine: self
                        .engine
                        .context("bad request: respawn kind browser requires engine")?,
                    url: self.url.context("bad request: respawn kind browser requires url")?,
                    title: None,
                    favicon_url: None,
                    profile_id: self.profile_id,
                    owner: None,
                };
                record.validate()?;
                Ok(cmux_tui_core::mux::SplitRespawn::Browser(record))
            }
            other => anyhow::bail!(
                "bad request: respawn kind must be \"terminal\" or \"browser\", not {other:?}"
            ),
        }
    }
}

/// Whether `client` resolves Ghostty's shell integration itself
/// (`terminal-frontend-shell-integration-v1`).
pub(super) fn frontend_shell(mux: &Mux, client: u64) -> bool {
    mux.control_clients()
        .supports_capability(client, TERMINAL_FRONTEND_SHELL_INTEGRATION_CAPABILITY)
}

pub(super) fn placement_spawn_options(
    cwd: Option<String>,
    env: Option<&BTreeMap<String, String>>,
    terminal_id: Option<String>,
    shell_args: Option<Vec<String>>,
    frontend_shell: bool,
) -> anyhow::Result<cmux_tui_core::TerminalSpawnOptions> {
    let mut env = env.map(cmux_tui_core::mux::validate_terminal_env).transpose()?.unwrap_or_default();
    let argv = shell_argv(&env, shell_args, frontend_shell);
    cmux_tui_core::login_shell::mark(&mut env, argv.as_deref());
    Ok(cmux_tui_core::TerminalSpawnOptions { cwd, env, terminal_id, argv, ..Default::default() })
}

/// `terminal-shell-args-v1`: the shell the terminal would run with no
/// arguments, given `shell_args`, so a frontend can pass the argv Ghostty's
/// shell integration needs (bash `--posix` with `ENV`, nushell `--execute`).
/// The shell is the terminal's own `SHELL` from its `env` (the frontend
/// chose the arguments for it), else the daemon's default shell. None or an
/// empty list keeps the plain default shell, which the host integrates.
/// With `frontend_shell` (`terminal-frontend-shell-integration-v1`) and a
/// `SHELL` in `env`, the frontend resolved the integration for that shell,
/// so the shell is always explicit and the host adds nothing; without a
/// `SHELL` the frontend resolved nothing, and the host integrates as before.
pub(super) fn shell_argv(
    env: &[(String, String)],
    shell_args: Option<Vec<String>>,
    frontend_shell: bool,
) -> Option<Vec<String>> {
    let env_shell = env
        .iter()
        .find(|(key, value)| key == "SHELL" && !value.is_empty())
        .map(|(_, value)| value.clone());
    let shell_args = match shell_args.filter(|arguments| !arguments.is_empty()) {
        Some(arguments) => arguments,
        None if frontend_shell && env_shell.is_some() => Vec::new(),
        None => return None,
    };
    let shell = env_shell.unwrap_or_else(platform::default_shell);
    Some(std::iter::once(shell).chain(shell_args).collect())
}

#[cfg(test)]
#[path = "split_respawn_tests.rs"]
mod tests;

#[cfg(test)]
#[path = "shell_args_tests.rs"]
mod shell_args_tests;

#[cfg(test)]
#[path = "daemon_env_tests.rs"]
mod daemon_env_tests;

#[cfg(test)]
#[path = "create_terminal_scope_tests.rs"]
mod create_terminal_scope_tests;
