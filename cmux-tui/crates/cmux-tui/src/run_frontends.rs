//! The TUI frontends and machine clients the run modes start. Moved out of `main.rs` as is, to keep
//! that file under the 100,000-byte limit.

use super::*;

/// `CMUX_TUI_REMOTE_WS_TRUSTED_CARRIER=1` is how a systemd drop-in turns the
/// trusted listener on for a daemon whose baked launch line predates the flag
/// (cmux Cloud machines healed in place). Only an exact truthy value counts.
#[cfg(unix)]
/// A Cloud machine's default chat folder (`~/work`), made at daemon start if an older image lacked
/// it (chats there were refused for want of a folder). Best effort; a failure leaves it to the caller.
#[cfg(unix)]
pub(crate) fn ensure_cloud_work_folder() {
    let Some(home) = std::env::var_os("HOME").filter(|home| !home.is_empty()) else { return };
    let work = Path::new(&home).join("work");
    if !work.is_dir()
        && let Err(error) = std::fs::create_dir_all(&work)
    {
        eprintln!("cmux-tui: could not make {}: {error}", work.display());
    }
}

pub(crate) fn remote_ws_trusted_carrier_from_env() -> bool {
    std::env::var("CMUX_TUI_REMOTE_WS_TRUSTED_CARRIER")
        .map(|value| matches!(value.trim(), "1" | "true" | "yes"))
        .unwrap_or(false)
}

#[cfg(not(unix))]
pub(crate) fn reject_unsupported_remote_options(args: &Args) -> anyhow::Result<()> {
    let requested = args.remote
        || args.remote_ws.is_some()
        || args.remote_ws_insecure_bind
        || args.remote_ws_trusted_carrier
        || args.remote_http.is_some()
        || args.remote_state_dir.is_some()
        || args.remote_link_socket.is_some()
        || args.remote_admin_socket.is_some()
        || !args.remote_local_sockets.is_empty()
        || !args.relay_endpoints.is_empty()
        || !args.relay_slots.is_empty()
        || !args.relay_credentials.is_empty()
        || args.iroh
        || !args.advertised_routes.is_empty();
    if requested {
        anyhow::bail!(
            "remote daemon mode requires Unix sockets and is unsupported on {}",
            std::env::consts::OS
        );
    }
    Ok(())
}

pub(crate) fn run_tui(
    session: Session,
    session_label: String,
    surface_only: Option<cmux_tui_core::SurfaceId>,
    config: config::StartupConfigSnapshot,
) -> anyhow::Result<()> {
    run_tui_with_owner(session, session_label, surface_only, None, config)
}

pub(crate) fn run_tui_with_owner(
    session: Session,
    session_label: String,
    surface_only: Option<cmux_tui_core::SurfaceId>,
    owner_mux: Option<Arc<Mux>>,
    config: config::StartupConfigSnapshot,
) -> anyhow::Result<()> {
    run_tui_with_owner_and_host_colors(
        session,
        session_label,
        surface_only,
        owner_mux,
        config,
        None,
        None,
    )
}

pub(crate) fn run_tui_with_owner_and_host_colors(
    session: Session,
    session_label: String,
    surface_only: Option<cmux_tui_core::SurfaceId>,
    owner_mux: Option<Arc<Mux>>,
    config: config::StartupConfigSnapshot,
    host_color_override: Option<cmux_tui_core::DefaultColors>,
    session_reconnector: Option<app::SessionReconnector>,
) -> anyhow::Result<()> {
    match run_tui_once(
        session,
        session_label,
        surface_only,
        owner_mux,
        None,
        None,
        config,
        host_color_override,
        session_reconnector,
    )? {
        app::RunOutcome::Quit => Ok(()),
        app::RunOutcome::Machine(_) => {
            anyhow::bail!("machine request returned without a machine runtime")
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum SessionClientMode {
    Plain,
    Machines,
}

pub(crate) fn session_client_mode(config: &config::Config) -> SessionClientMode {
    if config.machine_sidebar.enabled
        || !config.machine_sidebar.create_sources.is_empty()
        || !config.machines.is_empty()
    {
        SessionClientMode::Machines
    } else {
        SessionClientMode::Plain
    }
}

pub(crate) fn interactive_stdio_is_terminal() -> bool {
    io::stdin().is_terminal() && io::stdout().is_terminal()
}

/// True when a plain interactive launch should connect through a detached
/// session owner instead of hosting the mux inside this TUI process.
///
/// `provider_owned` covers the modes whose mux must live in this process
/// (provider workspace authority from the environment or a management
/// listener). Ephemeral state is in-memory and dies with its process by
/// contract, so it is never delegated to an owner. Non-terminal stdio keeps
/// the legacy path: the TUI cannot start there, and spawning an owner first
/// would leak it when the client then fails.
pub(crate) fn detached_owner_launch_applicable(
    args: &Args,
    config: &config::Config,
    ws_addr: &Option<String>,
    ws_token: &Option<String>,
    provider_owned: bool,
    stdio_is_terminal: bool,
) -> bool {
    args.should_attach_existing(ws_addr, ws_token)
        && config.server.detached_owner
        && !args.ephemeral
        && !args.agent_browser_provider
        && !provider_owned
        && stdio_is_terminal
}

pub(crate) fn start_detached_owner_session(
    args: Args,
    config: config::StartupConfigSnapshot,
    socket_path: PathBuf,
) -> anyhow::Result<()> {
    let messages = &localization::catalog().local_server;
    // The terminal input line discipline is still active before the TUI
    // starts. Enable raw mode while asking the host for its OSC replies so
    // the replies are available to this process immediately.
    crossterm::terminal::enable_raw_mode()?;
    let host_colors = host_colors::probe_default_colors();
    crossterm::terminal::disable_raw_mode()?;
    // Capture the client's truthful terminal identity once. The detached
    // owner may outlive this client and must not derive TERM from a different
    // launch environment, or prompt palettes can diverge between clients.
    let owner_term = args.term.clone().unwrap_or_else(cmux_tui_core::default_child_term);
    let spec = local_owner::OwnerSpec {
        session: args.session.clone(),
        socket: socket_path.clone(),
        socket_is_derived: args.socket.is_none(),
        state: args.state.clone(),
        term: Some(owner_term),
        initial_host_colors: Some(host_colors),
        terminal_reap_grace: args.terminal_reap_grace,
        exit_with_pid: None,
        install_key: None,
        chief_tools_socket: None,
        chief_brains: None,
        websocket: None,
        carried_env: Vec::new(),
        take_over_from: None,
    };
    let deadline = std::time::Instant::now() + local_owner::ENSURE_DEADLINE;
    // A restore can take minutes on a loaded machine: say so once instead of
    // a silent terminal (cx-n3bs).
    let told = std::cell::Cell::new(false);
    let report = |_: &local_owner::Restoring| {
        if !told.replace(true) {
            eprintln!("{}", messages.owner_restoring);
        }
    };
    let progress = local_owner::RestoreProgress::new(&report);
    if let Err(error) = local_owner::ensure_owner(&spec, Some(&args.session), deadline, &progress) {
        anyhow::bail!("{}", messages.ensure_failed(&error));
    }
    // The owner was started from a staged build this call installed: this
    // client still runs the old image, so the new file attaches instead.
    #[cfg(unix)]
    if let Some(binary) = staged_update::promoted() {
        match staged_update::run_installed(binary) {
            Ok(code) => client_log::exit(code),
            Err(error) => {
                client_log::warn("staged-update", &format!("run the installed build: {error}"));
            }
        }
    }
    #[cfg(unix)]
    if let Some(notice) = staged_update::notice_for_owner(&socket_path) {
        staged_update::set_startup_notice(notice);
    }
    let remote = RemoteSession::connect_session(&socket_path, spec.socket_is_derived)
        .context("connect the interactive client to its detached session owner")?;
    run_connected_session_client(
        socket_path,
        spec.socket_is_derived,
        args.session,
        config,
        Session::Remote(remote),
        None,
        Some(host_colors),
    )
}

/// Connects to the session socket again after its daemon was replaced
/// (`cmux daemon restart`): the TUI keeps its view and reattaches.
pub(crate) fn session_reconnector(
    socket_path: PathBuf,
    socket_is_derived: bool,
) -> app::SessionReconnector {
    Arc::new(move || {
        RemoteSession::connect_session(&socket_path, socket_is_derived).map(Session::Remote)
    })
}

#[allow(clippy::too_many_arguments)]
pub(crate) fn run_connected_session_client(
    socket_path: PathBuf,
    socket_is_derived: bool,
    session_label: String,
    config: config::StartupConfigSnapshot,
    session: Session,
    surface_only: Option<cmux_tui_core::SurfaceId>,
    host_colors: Option<cmux_tui_core::DefaultColors>,
) -> anyhow::Result<()> {
    if surface_only.is_some() {
        return run_tui_with_owner_and_host_colors(
            session,
            session_label,
            surface_only,
            None,
            config,
            host_colors,
            None,
        );
    }
    match session_client_mode(&config) {
        SessionClientMode::Plain => run_tui_with_owner_and_host_colors(
            session,
            session_label,
            None,
            None,
            config,
            host_colors,
            Some(session_reconnector(socket_path, socket_is_derived)),
        ),
        SessionClientMode::Machines => {
            let runtime = MachineRuntime::with_creation_sources(
                socket_path,
                config.machines.clone(),
                config.machine_sidebar.create_sources.clone(),
            );
            run_machine_client_with_initial(runtime, session, None, config, host_colors)
        }
    }
}

pub(crate) fn run_machine_client(
    runtime: MachineRuntime,
    owner_mux: Arc<Mux>,
    config: config::StartupConfigSnapshot,
) -> anyhow::Result<()> {
    let active = runtime.initial_key();
    let connections = MachineConnectionHub::new(runtime.connection_connectors());
    let session = connections.connect(active)?;
    run_machine_client_with_hub(runtime, session, connections, Some(owner_mux), config, None)
}

pub(crate) fn run_machine_client_with_initial(
    runtime: MachineRuntime,
    session: Session,
    active_lease: Option<Box<dyn MachineConnectionLease>>,
    config: config::StartupConfigSnapshot,
    host_colors: Option<cmux_tui_core::DefaultColors>,
) -> anyhow::Result<()> {
    let active = runtime.initial_key();
    let connections = MachineConnectionHub::new(runtime.connection_connectors());
    connections
        .insert_ready(active, MachineConnection { session: session.clone(), _lease: active_lease });
    run_machine_client_with_hub(runtime, session, connections, None, config, host_colors)
}

pub(crate) fn run_machine_client_with_hub(
    runtime: MachineRuntime,
    session: Session,
    connections: MachineConnectionHub,
    owner_mux: Option<Arc<Mux>>,
    config: config::StartupConfigSnapshot,
    host_colors: Option<cmux_tui_core::DefaultColors>,
) -> anyhow::Result<()> {
    let active = runtime.initial_key();
    let label = runtime.name(active).unwrap_or("machine").to_string();
    let mut machine_ui = runtime.ui_state(active);
    machine_ui.set_connection_phases(connections.phases());
    connections.note_presented(Some(active));
    let controller: Box<dyn MachineController> =
        Box::new(StaticMachineController { runtime, active, connections, pending: None });
    match run_tui_once(
        session,
        label,
        None,
        owner_mux,
        Some(machine_ui),
        Some(controller),
        config,
        host_colors,
        None,
    )? {
        app::RunOutcome::Quit => Ok(()),
        app::RunOutcome::Machine(_) => {
            anyhow::bail!("machine request escaped its in-place controller")
        }
    }
}

pub(crate) struct StaticMachineController {
    pub(crate) runtime: MachineRuntime,
    pub(crate) active: machine::MachineKey,
    pub(crate) connections: MachineConnectionHub,
    pub(crate) pending: Option<machine::MachineKey>,
}

impl MachineController for StaticMachineController {
    fn perform(&mut self, request: MachineRequest) -> anyhow::Result<MachineActionResult> {
        match request {
            MachineRequest::Switch(machine) => self.switch(machine),
            MachineRequest::Connect { target, route: MachineConnectRoute::Local } => {
                let machine = self.runtime.connect_machine(&target)?;
                self.register(machine)?;
                self.switch(machine)
            }
            MachineRequest::Connect { route: MachineConnectRoute::Provider, .. } => Ok(self
                .notice(
                    localization::catalog().sidebar.machine_catalog_provider_actions_unsupported,
                )),
            MachineRequest::Create => {
                Ok(self.notice(localization::catalog().sidebar.machine_catalog_create_unsupported))
            }
            MachineRequest::CreateFrom { source_id } => {
                let (machine, name) = self.runtime.create_from(&source_id)?;
                self.register(machine)?;
                let message =
                    format!("{}: {name}", localization::catalog().sidebar.prototype_machine_added);
                Ok(self.notice(message))
            }
            MachineRequest::RenameClientMachine { machine, name } => {
                let name = self.runtime.rename_machine(machine, &name)?;
                let result = MachineActionResult::ui(self.ui_state(self.active));
                Ok(if machine == self.active { result.with_session_label(name) } else { result })
            }
            MachineRequest::SelectProviderScope(_)
            | MachineRequest::InvokeProviderAction { .. }
            | MachineRequest::ReconnectProvider => Ok(self.notice(
                localization::catalog().sidebar.machine_catalog_provider_actions_unsupported,
            )),
            MachineRequest::CreateManagedIsolatedWorkspace(_)
            | MachineRequest::CreateManagedHostWorkspace(_)
            | MachineRequest::RenameManagedMachine { .. }
            | MachineRequest::DeleteManagedMachine { .. }
            | MachineRequest::RestoreManagedMachine { .. }
            | MachineRequest::PurgeManagedMachine { .. }
            | MachineRequest::RenameManagedWorkspace { .. }
            | MachineRequest::DeleteManagedWorkspace { .. }
            | MachineRequest::RestoreManagedWorkspace { .. }
            | MachineRequest::PurgeManagedWorkspace { .. } => {
                Ok(self.notice(localization::catalog().sidebar.managed_workspace_unsupported))
            }
        }
    }

    fn commit_replacement(&mut self, present: bool) -> anyhow::Result<()> {
        let machine = self.pending.take().ok_or_else(|| {
            anyhow::anyhow!(localization::catalog().sidebar.machine_replacement_target_missing)
        })?;
        if present {
            self.active = machine;
            self.connections.note_presented(Some(machine));
        }
        Ok(())
    }

    fn abort_replacement(&mut self) {
        if let Some(machine) = self.pending.take()
            && machine != self.active
        {
            self.connections.remove(machine);
        }
    }

    fn close(&mut self) {
        self.pending = None;
        self.connections.close();
    }
}

impl StaticMachineController {
    fn switch(&mut self, machine: machine::MachineKey) -> anyhow::Result<MachineActionResult> {
        self.register(machine)?;
        let (session, reused) = self.connections.connect_tracked(machine)?;
        let label = self.runtime.name(machine).unwrap_or("machine").to_string();
        self.pending = Some(machine);
        let ui = self.ui_state(machine);
        Ok(MachineActionResult::replace(ui, session, label).with_reused_session(reused))
    }

    fn notice(&self, notice: impl Into<String>) -> MachineActionResult {
        let mut ui = self.ui_state(self.active);
        ui.notice = Some(notice.into());
        MachineActionResult::ui(ui)
    }

    fn register(&self, machine: machine::MachineKey) -> anyhow::Result<()> {
        let connector = self.runtime.connection_connector(machine).ok_or_else(|| {
            anyhow::anyhow!(localization::catalog().sidebar.client_machine_unavailable)
        })?;
        self.connections.register(machine, connector);
        Ok(())
    }

    fn ui_state(&self, active: machine::MachineKey) -> MachineUiState {
        let mut ui = self.runtime.ui_state(active);
        ui.set_connection_phases(self.connections.phases());
        ui
    }
}

#[cfg(unix)]
pub(crate) fn run_provider_machine_client(
    connector: Arc<dyn MachineProviderConnector>,
    local_machines: Vec<config::MachineConfig>,
    connect_external: bool,
    config: config::StartupConfigSnapshot,
) -> anyhow::Result<()> {
    let state_root = cmux_tui_core::platform::workspace_state_dir();
    let mut runtime = ProviderMachineController::connect_with(
        connector,
        local_machines,
        connect_external,
        state_root,
    )?;

    let (session, label, machine_ui) = match runtime.open_selected() {
        Ok(opened) => opened,
        Err(error) => runtime.placeholder(initial_provider_connection_notice(
            &localization::catalog().sidebar,
            &error,
        )),
    };
    runtime.sync_connections();
    let controller: Box<dyn MachineController> = Box::new(runtime);
    match run_tui_once(
        session,
        label,
        None,
        None,
        Some(machine_ui),
        Some(controller),
        config,
        None,
        None,
    )? {
        app::RunOutcome::Quit => Ok(()),
        app::RunOutcome::Machine(_) => {
            anyhow::bail!("provider request escaped its in-place controller")
        }
    }
}

pub(crate) fn initial_provider_connection_notice(
    messages: &localization::SidebarMessages,
    error: &dyn std::fmt::Display,
) -> String {
    format!("{}: {error}", messages.initial_machine_connection_failed)
}

pub(crate) fn frontend_default_colors(
    mut configured: cmux_tui_core::DefaultColors,
    host: cmux_tui_core::DefaultColors,
) -> cmux_tui_core::DefaultColors {
    // Host OSC 10/11 replies describe this frontend. They may select
    // compatible local chrome, but never become shared session defaults.
    if host.fg.is_some() {
        configured.fg = host.fg;
    }
    if host.bg.is_some() {
        configured.bg = host.bg;
    }
    configured
}

pub(crate) fn owner_startup_defaults(
    mut configured: cmux_tui_core::DefaultColors,
    host: cmux_tui_core::DefaultColors,
) -> cmux_tui_core::DefaultColors {
    if configured.fg.is_none() {
        configured.fg = host.fg;
    }
    if configured.bg.is_none() {
        configured.bg = host.bg;
    }
    configured
}

pub(crate) struct FrontendSessionPreparation {
    pub(crate) session: Session,
    pub(crate) colors: cmux_tui_core::DefaultColors,
}

/// Resolve host-dependent colors for one frontend without publishing them to
/// the shared session. The probe is supplied at the startup boundary so this
/// color projection does not own terminal I/O.
pub(crate) fn prepare_frontend_session(
    session: Session,
    configured: cmux_tui_core::DefaultColors,
    host_probe: impl FnOnce() -> cmux_tui_core::DefaultColors,
) -> FrontendSessionPreparation {
    // A locally owned mux is the authority for new terminal defaults. Seed it
    // from this client's configured Ghostty defaults before projecting host
    // colors onto the frontend chrome. Remote sessions keep their server-side
    // defaults unchanged.
    if let Session::Local(mux) = &session {
        mux.seed_default_colors_if_no_durable_override(configured);
    }
    FrontendSessionPreparation {
        session,
        colors: frontend_default_colors(configured, host_probe()),
    }
}

// The renderer entrypoint receives the independent session, machine, and
// frontend color lifetimes explicitly. Keep those ownership boundaries visible
// rather than hiding them in a mutable global startup context.
#[allow(clippy::too_many_arguments)]
pub(crate) fn run_tui_once(
    session: Session,
    session_label: String,
    surface_only: Option<cmux_tui_core::SurfaceId>,
    owner_mux: Option<Arc<Mux>>,
    machine_ui: Option<MachineUiState>,
    machine_controller: Option<Box<dyn MachineController>>,
    config: config::StartupConfigSnapshot,
    host_color_override: Option<cmux_tui_core::DefaultColors>,
    session_reconnector: Option<app::SessionReconnector>,
) -> anyhow::Result<app::RunOutcome> {
    crossterm::terminal::enable_raw_mode()?;
    let FrontendSessionPreparation { session, colors } =
        prepare_frontend_session(session, config.terminal_defaults, || {
            host_color_override.unwrap_or_else(host_colors::probe_default_colors)
        });
    crossterm::terminal::disable_raw_mode()?;
    app::run_with_machine_updates(app::RunRequest {
        session,
        session_label,
        default_colors: colors,
        surface_only,
        owner_mux,
        machine_ui,
        machine_controller,
        startup_config: config,
        session_reconnector,
    })
}
