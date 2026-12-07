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

/// `move-tab-to-split` `pane_id`: the caller mints the new pane's id, so a client that shows the
/// split before the reply (a tab dropped on a pane edge) sees the daemon's pane replace its
/// provisional one by id, as `tab-column-client-pane-v1` does for `move-tab-to-column`.
pub const TAB_SPLIT_CLIENT_PANE_CAPABILITY: &str = "tab-split-client-pane-v1";

/// `move-tab-to-split`: a new split beside `pane` on `edge` holding the tab.
#[derive(Deserialize)]
pub(super) struct MoveTabToSplitParams {
    surface: SurfaceId,
    pane: PaneId,
    edge: String,
    #[serde(default)]
    ratio: Option<f32>,
    #[serde(default)]
    sizing: Option<crate::SplitSizingPolicy>,
    #[serde(default)]
    respawn: Option<SplitRespawnRequest>,
    /// `tab-split-keep-focus-v1`: the focused pane stays focused.
    #[serde(default)]
    keep_focus: bool,
    /// `tab-split-client-pane-v1`: the new pane's public id, `pane_` and 32 hex digits.
    #[serde(default)]
    pane_id: Option<String>,
    #[serde(default)]
    transaction: Option<String>,
}

/// `move-tab-to-split`, with `respawn` when the request carries one.
pub(super) fn move_tab_to_split(
    mux: &Arc<Mux>,
    client: u64,
    params: MoveTabToSplitParams,
) -> anyhow::Result<Value> {
    let MoveTabToSplitParams {
        surface,
        pane,
        edge,
        ratio,
        sizing,
        respawn,
        keep_focus,
        pane_id,
        transaction,
    } = params;
    validate_client_transaction(transaction.as_deref())?;
    let pane_id = pane_id
        .map(|requested| {
            crate::resource::PanePublicId::parse(requested.clone())
                .map_err(|_| anyhow::anyhow!("bad request: pane_id {requested:?} is not a pane id"))
        })
        .transpose()?;
    anyhow::ensure!(
        !(keep_focus && respawn.is_some()),
        "bad request: keep_focus does not apply with respawn"
    );
    anyhow::ensure!(
        !(pane_id.is_some() && respawn.is_some()),
        "bad request: pane_id does not apply with respawn"
    );
    get_surface(mux, surface)?;
    let edge = crate::TabDropEdge::parse(&edge)?;
    let actor = origin_gate::connection_actor(mux, client);
    let outcome = match respawn {
        None => mux.move_tab_to_split_keyed_as(
            &actor,
            surface,
            crate::mux::SplitMove { pane, edge, ratio, sizing },
            pane_id,
            keep_focus,
            transaction,
        )?,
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
            )?
        }
    };
    Ok(tab_drag_outcome_json(&outcome))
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
    ) -> anyhow::Result<crate::mux::SplitRespawn> {
        match self.kind.as_str() {
            "terminal" => Ok(crate::mux::SplitRespawn::Terminal(placement_spawn_options(
                self.cwd,
                self.env.as_ref(),
                self.terminal_id,
                self.shell_args,
                frontend_shell,
            )?)),
            "browser" => {
                let record = crate::workspace_registry::FrontendBrowserRecord {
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
                Ok(crate::mux::SplitRespawn::Browser(record))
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
) -> anyhow::Result<crate::TerminalSpawnOptions> {
    let mut env = env.map(crate::mux::validate_terminal_env).transpose()?.unwrap_or_default();
    let argv = shell_argv(&env, shell_args, frontend_shell);
    crate::login_shell::mark(&mut env, argv.as_deref());
    Ok(crate::TerminalSpawnOptions { cwd, env, terminal_id, argv, ..Default::default() })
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
