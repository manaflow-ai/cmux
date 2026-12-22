//! The run modes `run_main` dispatches to: attach, relay, the owning server and its local event loop.
//! Moved out of `main.rs` as is, to keep that file under the 100,000-byte limit.

use super::*;

pub(crate) fn run_terminal_host_process(args: &[String]) -> anyhow::Result<()> {
    cmux_tui_core::terminal_host_runtime::enter_terminal_host_process()?;
    cmux_tui_core::terminal_host_runtime::serve_terminal_host_process(args)
}

pub(crate) fn run_attach(args: Args, config: config::StartupConfigSnapshot) -> anyhow::Result<()> {
    let (socket_path, socket_is_derived) = match args.socket {
        Some(path) => (path, false),
        None => (cmux_tui_core::server::try_default_socket_path(&args.session)?, true),
    };
    let messages = &localization::catalog().attach;
    let terminal = args
        .terminal
        .as_deref()
        .map(|reference| {
            TerminalPublicId::parse(reference.to_string())
                .map_err(|_| anyhow::anyhow!(messages.unknown_terminal(reference)))
        })
        .transpose()?;
    let remote = if terminal.is_some() {
        RemoteSession::connect_session_for_terminal_attach(&socket_path, socket_is_derived)?
    } else {
        RemoteSession::connect_session(&socket_path, socket_is_derived)?
    };
    let surface_only = if let Some(terminal) = terminal.as_ref() {
        let tree = remote.refresh_tree()?;
        let surface = tree
            .resolve_terminal(terminal)
            .ok_or_else(|| anyhow::anyhow!(messages.unknown_terminal(terminal.as_str())))?;
        if !remote.supports_surface_subscription_filter() {
            anyhow::bail!(messages.filtered_subscription_unavailable);
        }
        remote.scope_events_to_surface(surface)?;
        let tree = remote.refresh_tree()?;
        if tree.resolve_terminal(terminal) != Some(surface) {
            anyhow::bail!(messages.unknown_terminal(terminal.as_str()));
        }
        Some(surface)
    } else {
        None
    };
    run_connected_session_client(
        socket_path,
        socket_is_derived,
        args.session,
        config,
        Session::Remote(remote),
        surface_only,
        None,
    )
}

#[cfg(unix)]
pub(crate) fn relay_daemon_options(
    endpoints: Vec<String>,
    slots: Vec<String>,
    credentials: Vec<RelayCredentialArg>,
) -> anyhow::Result<Vec<remote_runtime::RelayDaemonOptions>> {
    // Relay registrations are not capped by count: each is one tokio task holding one
    // WebSocket to its relay, a constant cost.
    if endpoints.len() != slots.len() || endpoints.len() != credentials.len() {
        anyhow::bail!(
            "each relay registration needs one --relay, one --relay-slot, and one relay credential source"
        );
    }
    endpoints
        .into_iter()
        .zip(slots)
        .zip(credentials)
        .map(|((endpoint, slot), credentials)| {
            let credentials = match credentials {
                RelayCredentialArg::File(path) => {
                    cmux_remote::provider::RelayCredentialSource::file(path)
                }
                // The daemon's own Register: the ticket command's answer may take up to its 30 s read.
                RelayCredentialArg::Command { program, args } => {
                    cmux_remote::provider::RelayCredentialSource::daemon_command(program, args)
                }
            };
            Ok(remote_runtime::RelayDaemonOptions {
                endpoint: endpoint
                    .parse()
                    .map_err(|error| anyhow::anyhow!("invalid relay endpoint: {error}"))?,
                slot,
                credentials,
            })
        })
        .collect()
}

/// Copy the control protocol byte-for-byte between stdio and a local session.
///
/// This is intentionally a transport primitive rather than an SSH feature.
/// `ssh -T machine cmux-tui relay` is one consumer; cloud providers can run
/// the same command through their authenticated process transport.
pub(crate) fn run_relay(args: Args) -> anyhow::Result<()> {
    if args.provider_cli_requested() {
        anyhow::bail!("relay cannot also select a machine provider");
    }
    let (socket_path, socket_is_derived) = match args.socket {
        Some(path) => (path, false),
        None => (cmux_tui_core::server::try_default_socket_path(&args.session)?, true),
    };
    let stream = cmux_tui_core::server::connect_session_socket(&socket_path, socket_is_derived)
        .map_err(|error| {
            anyhow::anyhow!(
                "cannot connect relay to session socket {}: {error}",
                socket_path.display()
            )
        })?;
    let mut reader = stream.try_clone_box()?;
    let mut writer = stream;

    // Provider APIs commonly allocate a PTY. Raw mode prevents echo, newline
    // rewriting, and signal processing from corrupting JSONL protocol bytes.
    let raw_stdio = io::stdin().is_terminal();
    if raw_stdio {
        crossterm::terminal::enable_raw_mode()?;
    }

    let input = std::thread::Builder::new().name("relay-input".into()).spawn(move || {
        let result = io::copy(&mut io::stdin().lock(), &mut writer);
        let _ = writer.shutdown(Shutdown::Write);
        result
    })?;
    let output_result = io::copy(&mut reader, &mut io::stdout().lock());
    let _ = reader.shutdown(Shutdown::Read);
    if raw_stdio {
        let _ = crossterm::terminal::disable_raw_mode();
    }
    output_result?;
    if input.is_finished() {
        input.join().map_err(|_| anyhow::anyhow!("relay input thread panicked"))??;
    }
    Ok(())
}

pub(crate) fn new_mux_generation() -> anyhow::Result<String> {
    let mut bytes = [0u8; 16];
    getrandom::fill(&mut bytes)
        .map_err(|_| anyhow::anyhow!("could not create provider mux generation"))?;
    let mut generation = String::with_capacity(32);
    use std::fmt::Write as _;
    for byte in bytes {
        write!(&mut generation, "{byte:02x}").expect("writing to String cannot fail");
    }
    Ok(generation)
}

#[cfg(target_os = "linux")]
pub(crate) fn take_provider_management_listener()
-> anyhow::Result<Option<std::os::unix::net::UnixListener>> {
    use std::os::fd::{FromRawFd, OwnedFd, RawFd};

    const SYSTEMD_FIRST_FD: RawFd = 3;
    const FD_NAME: &str = "cmux-provider-authority";
    let listen_pid = std::env::var("LISTEN_PID").ok();
    let listen_fds = std::env::var("LISTEN_FDS").ok();
    let listen_names = std::env::var("LISTEN_FDNAMES").ok();
    unsafe {
        std::env::remove_var("LISTEN_PID");
        std::env::remove_var("LISTEN_FDS");
        std::env::remove_var("LISTEN_FDNAMES");
    }
    if listen_pid.is_none() && listen_fds.is_none() && listen_names.is_none() {
        return Ok(None);
    }
    let pid = listen_pid
        .as_deref()
        .and_then(|value| value.parse::<u32>().ok())
        .ok_or_else(|| anyhow::anyhow!("invalid systemd LISTEN_PID"))?;
    if pid != std::process::id() {
        anyhow::bail!("systemd listener belongs to a different process");
    }
    if listen_fds.as_deref() != Some("1") || listen_names.as_deref() != Some(FD_NAME) {
        anyhow::bail!("expected exactly one named provider management listener");
    }
    let socket_type = socket_option(SYSTEMD_FIRST_FD, libc::SO_TYPE)?;
    let accepting = socket_option(SYSTEMD_FIRST_FD, libc::SO_ACCEPTCONN)?;
    if socket_type != libc::SOCK_STREAM || accepting != 1 {
        anyhow::bail!("provider management descriptor is not a listening stream socket");
    }
    let flags = unsafe { libc::fcntl(SYSTEMD_FIRST_FD, libc::F_GETFD) };
    if flags < 0
        || unsafe { libc::fcntl(SYSTEMD_FIRST_FD, libc::F_SETFD, flags | libc::FD_CLOEXEC) } < 0
    {
        return Err(io::Error::last_os_error().into());
    }
    let owned = unsafe { OwnedFd::from_raw_fd(SYSTEMD_FIRST_FD) };
    Ok(Some(std::os::unix::net::UnixListener::from(owned)))
}

#[cfg(target_os = "linux")]
pub(crate) fn socket_option(
    fd: std::os::fd::RawFd,
    option: libc::c_int,
) -> io::Result<libc::c_int> {
    use std::mem::size_of;

    let mut value = 0;
    let mut length = size_of::<libc::c_int>() as libc::socklen_t;
    let result = unsafe {
        libc::getsockopt(fd, libc::SOL_SOCKET, option, (&raw mut value).cast(), &raw mut length)
    };
    if result != 0 {
        return Err(io::Error::last_os_error());
    }
    if length as usize != size_of::<libc::c_int>() {
        return Err(io::Error::new(io::ErrorKind::InvalidData, "invalid socket option length"));
    }
    Ok(value)
}

pub(crate) struct ServedMuxCleanup {
    pub(crate) mux: Option<Arc<Mux>>,
    socket_path: PathBuf,
}

impl ServedMuxCleanup {
    pub(crate) fn new(mux: Arc<Mux>, socket_path: PathBuf) -> Self {
        Self { mux: Some(mux), socket_path }
    }

    pub(crate) fn disarm(&mut self) {
        self.mux = None;
    }
}

impl Drop for ServedMuxCleanup {
    fn drop(&mut self) {
        if let Some(mux) = self.mux.take() {
            mux.shutdown();
            mux.release_ownership(&self.socket_path);
        }
    }
}

pub(crate) struct LocalOwnerEventLoop {
    stop: Option<cmux_tui_core::MuxEventReceiver>,
    thread: Option<std::thread::JoinHandle<()>>,
}

impl LocalOwnerEventLoop {
    pub(crate) fn finish(mut self) -> anyhow::Result<()> {
        self.stop_and_join()
    }

    #[cfg(test)]
    pub(crate) fn stop_handle(&self) -> cmux_tui_core::MuxEventReceiver {
        self.stop.as_ref().expect("owner event loop is active").clone()
    }

    fn stop_and_join(&mut self) -> anyhow::Result<()> {
        if let Some(stop) = self.stop.take() {
            stop.close();
        }
        self.thread.take().map_or(Ok(()), |thread| {
            thread.join().map_err(|_| anyhow::anyhow!("local owner event loop panicked"))
        })
    }
}

impl Drop for LocalOwnerEventLoop {
    fn drop(&mut self) {
        let _ = self.stop_and_join();
    }
}

/// Settles a try-on whose time is up and waits for one still running, on
/// its own thread. The thread ends once no try-on is left (its stop
/// condition), so an owner with nothing being tried on costs two file reads.
pub(crate) fn start_try_on_timer() {
    let Ok(customize) = cmux_customize::Customize::from_env() else { return };
    let _ = std::thread::Builder::new().name("cmux-customize-try-on".into()).spawn(move || {
        if let Err(error) = customize.run_try_on_timer() {
            crate::client_log::stderr_log!(
                "customize",
                "customize try-on ({}): {error}",
                error.code()
            );
        }
    });
}

/// Starts the session server: surface environment, state root, mux, and listeners.
pub(crate) fn run_server(
    args: Args,
    provider_workspace_authority: Option<ProviderWorkspaceAuthority>,
    config: config::StartupConfigSnapshot,
) -> anyhow::Result<()> {
    cmux_tui_core::startup_timings::process_mark("process.provider");
    #[cfg(not(unix))]
    reject_unsupported_remote_options(&args)?;
    daemon_build::install();
    #[cfg(unix)]
    let mut link_startup = link::DaemonEntryStartup::capture();
    // Windows hosts get no orphan grace (no app bundles there to classify).
    #[cfg(unix)]
    host_orphan_policy::install();
    owner_start::prepare(&args)?;
    cmux_tui_core::startup_timings::process_mark("process.owner_prepare");
    let owner_host_colors = args.owner_host_colors();
    #[cfg(target_os = "linux")]
    let provider_management_listener = take_provider_management_listener()?;
    #[cfg(not(target_os = "linux"))]
    let provider_management_listener: Option<()> = None;
    if provider_workspace_authority.is_some() && provider_management_listener.is_some() {
        anyhow::bail!(
            "provider workspace authority cannot use both environment and management socket"
        );
    }
    let ws_addr = args.ws.clone().or(config.server.ws.clone());
    let headless::WsToken { token: ws_token, minted: ws_token_minted } =
        headless::ws_token(&args, &ws_addr, &config.server.ws_token)?;
    // Whether clients find this owner only through its socket's folder (the
    // lost-paths watch, headless/lost_paths.rs): not a Cloud daemon's remote
    // runtime or link entry, not a provider management socket from systemd,
    // and no WebSocket listener but a loopback one whose token is minted into
    // a file beside the socket.
    #[cfg(any(target_os = "macos", target_os = "linux"))]
    let reached_only_by_socket = !args.remote
        && !args.link_entry
        && provider_management_listener.is_none()
        && (ws_addr.is_none() || ws_token_minted);
    let mut loopback_forward_policy =
        loopback_forward_policy(config.server.loopback_forward.as_ref());
    // Compute the socket path up front so a normal interactive launch can
    // reuse an existing local session and surface children inherit it.
    let socket_path = match args.socket.clone() {
        Some(path) => path,
        None => cmux_tui_core::server::try_default_socket_path(&args.session)?,
    };
    let socket_is_derived = args.socket.is_none();
    if args.should_attach_existing(&ws_addr, &ws_token)
        && socket_path.exists()
        && let Ok(remote) = RemoteSession::connect_session(&socket_path, socket_is_derived)
    {
        return run_connected_session_client(
            socket_path,
            socket_is_derived,
            args.session,
            config,
            Session::Remote(remote),
            None,
            None,
        );
    }
    // Plain interactive launches do not host the session themselves: a
    // detached headless owner is started (or reused) so every `cmux` for the
    // same session is an equal client and the session survives any client
    // detaching. Modes whose owner must live in this process (ephemeral
    // state, provider authority, WebSocket/remote serving) keep hosting
    // in-process below, as does `server.detached_owner = false`.
    if detached_owner_launch_applicable(
        &args,
        &config,
        &ws_addr,
        &ws_token,
        provider_workspace_authority.is_some() || provider_management_listener.is_some(),
        interactive_stdio_is_terminal(),
    ) {
        return start_detached_owner_session(args, config, socket_path);
    }
    // A customization someone is trying on reverts at its time also when
    // the app quit through it: the owner settles one that is due now and
    // waits for one still running (cmux-customize `try_on.rs`). A Cloud
    // daemon hosts no person's setup.
    if !args.remote {
        start_try_on_timer();
    }
    #[cfg(unix)]
    let (remote_relays, remote_direct_websocket, remote_workspace_http) = if args.remote {
        let relays =
            relay_daemon_options(args.relay_endpoints, args.relay_slots, args.relay_credentials)?;
        let direct_websocket = args
            .remote_ws
            .map(|address| {
                address
                    .parse()
                    .map_err(|error| anyhow::anyhow!("invalid remote WebSocket address: {error}"))
            })
            .transpose()?;
        let workspace_http = args
            .remote_http
            .map(|address| {
                address
                    .parse()
                    .map_err(|error| anyhow::anyhow!("invalid remote HTTP address: {error}"))
            })
            .transpose()?;
        (relays, direct_websocket, workspace_http)
    } else {
        (Vec::new(), None, None)
    };

    localization::terminal_respawn::install();
    let mut surface_options = SurfaceOptions::default();
    config::apply_browser_to_surface_options(&config, &mut surface_options);
    surface_options.scrollback = config.scrollback_limit_bytes();
    if let Some(term) = args.term {
        surface_options.term = term;
    }
    cmux_tui_core::daemon_env::add_daemon_socket_env(&socket_path, &mut surface_options);
    #[cfg(unix)]
    if args.agent_browser_provider {
        agent_browser_provider::configure_surface_options(&mut surface_options)?;
    }
    // `claude` and `codex` resolve to shims that add the session's agent
    // hooks (even under launchers with their own settings and config
    // directory), and the hooks run this build's helper. Codex runs its hooks
    // in a shared daemon that cannot see the terminal's environment, so only
    // its shim routes them. All three are this build's own, never the copies
    // another install on this machine wrote.
    cmux_tui_core::startup_timings::process_mark("process.pane_options");
    #[cfg(unix)]
    own_build_helpers::configure_pane(&mut surface_options);
    cmux_tui_core::startup_timings::process_mark("process.build_helpers");
    // The app's bundled `cmux` (the app starts the daemon with it) stays
    // first after the shim on a caller PATH (`terminal_spawn_options`).
    surface_options.bundled_cli = cmux_tui_core::daemon_env::bundled_cli_from_process_env();

    let state_root = if args.ephemeral {
        None
    } else {
        Some(match args.state {
            Some(path) => path,
            None => cmux_tui_core::platform::workspace_state_dir()
                .ok_or_else(|| anyhow::anyhow!("cannot determine durable state directory"))?,
        })
    };
    if let Some(state_root) = state_root.as_deref() {
        surface_options.terminal_host_root = Some(
            cmux_tui_core::terminal_host_runtime::terminal_host_root(state_root, &args.session),
        );
        // Set by the Cloud VM boot supervisor on a snapshot clone; see
        // SurfaceOptions::adopt_template_terminal.
        if let Some(template) = CLOUD_TEMPLATE_ENV.get() {
            surface_options.adopt_template_terminal = template.adopt;
            surface_options.template_bound_file = template.bound_file.clone();
            surface_options.template_workspace_name = template.workspace_name.clone();
        }
    }
    let provider_management_pending = provider_management_listener.is_some();
    // Bind and serve the session socket before the restore below (registry
    // load, terminal host adoption), which can take minutes on a loaded
    // machine (cx-n3bs). For that whole time the socket names this process
    // as the session's owner: `server ensure` sees a restoring owner and
    // waits for it on every platform, and a second owner loses the bind and
    // exits before it touches the registry or a terminal host.
    // A saved state this build cannot open fails before the bind, so its
    // recovery text can still tell whether another server holds the socket.
    // Each start's steps to its first answer (startup-timings.jsonl in the session directory).
    let mut startup_timings =
        cmux_tui_core::startup_timings::StartupTimings::from_process_start("process.server_setup");
    if let Some(root) = state_root.as_deref()
        && let Err(error) =
            cmux_tui_core::WorkspaceRegistry::check_supported_schema(root, &args.session)
    {
        return Err(workspace_schema_startup_error(error, &args.session, &socket_path, Some(root)));
    }
    let restoring_server =
        bind_or_take_over(&args.session, args.socket.clone(), args.take_over_from.as_deref())?
            .serve_restoring()?;
    startup_timings.lap("socket.bind");
    // Taken over: the former owner still holds the session lease until it
    // has saved and released the session; it says so on the side socket.
    if !restoring_server.wait_for_previous_owner(TAKE_OVER_RELEASE_WITHIN) {
        eprintln!("cmux-tui: takeover: the former owner did not release the session in time");
    }
    local_owner::debug_slow_restore();
    let mux =
        match (state_root.as_deref(), provider_workspace_authority, provider_management_pending) {
            (Some(root), Some(authority), false) => Mux::open_persistent_provider_managed(
                args.session.clone(),
                surface_options,
                root,
                authority,
            ),
            (Some(root), None, true) => Mux::open_persistent_provider_managed_pending(
                args.session.clone(),
                surface_options,
                root,
                new_mux_generation()?,
            ),
            (Some(root), None, false) => {
                Mux::open_persistent(args.session.clone(), surface_options, root)
            }
            (None, Some(authority), false) => {
                Ok(Mux::new_provider_managed(args.session.clone(), surface_options, authority))
            }
            (None, None, true) => Mux::new_provider_managed_pending(
                args.session.clone(),
                surface_options,
                new_mux_generation()?,
            ),
            (None, None, false) => Ok(Mux::new(args.session.clone(), surface_options)),
            (_, Some(_), true) => {
                unreachable!("conflicting provider authority inputs rejected above")
            }
        };
    let mux = match mux {
        Ok(mux) => mux,
        Err(error) => {
            // Release the socket first: the recovery text probes it to say
            // whether a server still listens there, and this process no
            // longer will.
            drop(restoring_server);
            return Err(workspace_schema_startup_error(
                error,
                &args.session,
                &socket_path,
                state_root.as_deref(),
            ));
        }
    };
    match mux.take_startup_timings() {
        Some(open) => startup_timings.absorb(open, "open.other"),
        None => startup_timings.lap("open.in_memory"),
    }
    // Cloud's trusted-carrier daemon owns the initial session shape. It creates
    // workspace-1 with one terminal before accepting clients, and the
    // idempotent Session bootstrap preserves existing names and sessions.
    #[cfg(unix)]
    let trusted_carrier =
        args.remote && (args.remote_ws_trusted_carrier || remote_ws_trusted_carrier_from_env());
    #[cfg(unix)]
    if trusted_carrier {
        Session::Local(mux.clone()).ensure_initial(None)?;
        ensure_cloud_work_folder();
    }
    // Background mux workers can report reconnect diagnostics before an
    // interactive client attaches. Install the non-terminal sink as soon as
    // the owner mux exists, before serving or adopting clients.
    app::install_mux_diagnostic_logger(&mux);
    local_owner::install_key_from_launcher(&mux, args.owner_install_key_fd);
    // Headless sessions have no host terminal to query. The first
    // interactive client may provide a private host-color handoff; use it
    // only to fill unspecified config values before any surface is created,
    // and on every config reload (the mux keeps it as its own layer).
    mux.set_owner_host_default_colors(owner_host_colors);
    mux.seed_default_colors_if_no_durable_override(config.terminal_defaults);
    mux.configure_sidebar_plugin(config.sidebar.plugin.clone());
    mux.configure_journal_plugin(config.agents.plugin.clone());
    // Check installed plugins in the background so a remote Git host never
    // delays the daemon's first response. The worker's daily marker and
    // source/working-tree checks keep local development installs untouched.
    let _plugin_auto_update = plugin_manager::start_auto_update();
    mux.configure_browser_host(&socket_path);
    remote_host::configure_daemon(&mux, &socket_path);
    #[cfg(target_os = "linux")]
    let _provider_management = provider_management_listener
        .map(|listener| cmux_tui_core::provider_management::serve(listener, mux.clone()))
        .transpose()?;
    let owner_event_loop =
        background_owner_reload_completion(args.headless).map(|complete_reload| {
            if complete_reload {
                start_headless_local_owner_event_loop(&mux)
            } else {
                start_local_owner_event_loop(&mux)
            }
        });
    // `identify` answers from the attach below: announce the reaper first.
    if let Some(idle) = args.freeing_idle {
        mux.set_freeing_idle_override(idle);
    }
    if let Some(fifo) = &args.measure_freeing_clock_fifo {
        measure_clock::start_measure_freeing_clock(&mux, fifo)?;
    }
    if let Some(grace) = args.terminal_reap_grace {
        mux.set_terminal_reap_grace(grace)?;
        mux.announce_terminal_reaper();
    }
    let pending_server = hook_helper::resume(restoring_server.attach(mux.clone()), &socket_path);
    // From here the restoring server's waiting clients get answers.
    startup_timings.lap("server.attach");
    mux.record_startup_timings(&startup_timings);
    // Kept alive until this function returns; dropping it removes the socket.
    #[cfg(unix)]
    let _link_entry = link_startup
        .start_entry(args.link_entry, &mux, &socket_path)
        .inspect_err(|_| mux.shutdown())?;

    #[cfg(unix)]
    let remote_runtime = if args.remote {
        let runtime = match remote_runtime::start_daemon_runtime(
            socket_path.clone(),
            remote_runtime::DaemonRuntimeOptions {
                session: args.session.clone(),
                state_dir: args.remote_state_dir,
                link_socket: args.remote_link_socket,
                admin_socket: args.remote_admin_socket,
                direct_websocket: remote_direct_websocket,
                allow_insecure_non_loopback: args.remote_ws_insecure_bind,
                trusted_carrier_websocket: trusted_carrier,
                workspace_http: remote_workspace_http,
                relays: remote_relays,
                carrier_grant_config: args.carrier_grant_config,
                iroh: args.iroh,
                advertised_routes: args.advertised_routes,
                resume_lease: std::time::Duration::from_secs(args.remote_resume_lease_seconds),
                replaceable_sidecar: false,
                local_sockets: args.remote_local_sockets,
            },
        ) {
            Ok(runtime) => runtime,
            Err(error) => {
                mux.shutdown();
                return Err(error);
            }
        };
        crate::client_log::stderr_log!(
            "startup",
            "{BIN}: remote daemon {}, link {}, admin {}",
            runtime.info().daemon_fingerprint,
            runtime.info().link_socket.display(),
            runtime.info().admin_socket.display()
        );
        for route in &runtime.info().routes {
            crate::client_log::stderr_log!("startup", "{BIN}: remote route {route}");
        }
        Some(runtime)
    } else {
        None
    };

    let websocket_server = match (|| -> anyhow::Result<_> {
        Ok(match ws_addr {
            Some(addr) => {
                let addr = addr
                    .parse()
                    .map_err(|error| anyhow::anyhow!("invalid WebSocket address: {error}"))?;
                Some(cmux_tui_core::server::serve_websocket_with_pages(
                    mux.clone(),
                    addr,
                    ws_token.clone(),
                    args.ws_insecure_bind,
                    &args.ws_access,
                    cmux_tui_core::server::page_bundle_dir(),
                )?)
            }
            None => None,
        })
    })() {
        Ok(server) => server,
        Err(error) => {
            #[cfg(unix)]
            if let Some(runtime) = remote_runtime {
                let _ = runtime.shutdown();
            }
            mux.shutdown();
            return Err(error);
        }
    };
    if let Some(server) = &websocket_server {
        crate::client_log::stderr_log!(
            "startup",
            "{BIN}: WebSocket control at ws://{}",
            server.local_addr()
        );
        // A forwarded page must never reach the daemon's own control port.
        loopback_forward_policy.deny_port(server.local_addr().port());
    }
    let websocket_server = websocket_server.map(|server| {
        websocket_credential::attach(server, &socket_path, ws_token_minted, &ws_token)
    });
    // `ws-listen` (ws-listen-v1): an owner without the listener opens it on request.
    let page_listener = page_listener::PageListener::install(
        &mux,
        socket_path.clone(),
        args.ws_access.clone(),
        websocket_server,
        ws_token.filter(|_| ws_token_minted),
    );
    // Nor the remote runtime's listeners: a Cloud daemon serves its
    // trusted-carrier link on `--remote-ws` (port 1337) and workspace HTTP on
    // `--remote-http`, both reachable at a loopback address on the machine.
    #[cfg(unix)]
    {
        let bound = remote_runtime.as_ref().and_then(|runtime| runtime.info().direct_websocket);
        deny_daemon_listener_ports(
            &mut loopback_forward_policy,
            [bound, remote_direct_websocket, remote_workspace_http],
        );
    }
    loopback_policy::install(&mux, loopback_forward_policy);
    mux.start_terminal_warm_compact();
    #[cfg(unix)]
    mux.watch_agent_chats(acp::daemon_socket_path());
    #[cfg(unix)]
    acp::install_daemon_acpmux(&mux, &socket_path);
    #[cfg(unix)]
    mux.set_agent_start_host(agent_start_host::source());
    let served_socket = pending_server.into_bound_path();
    mux.start_journal_plugin(served_socket.clone());
    let mut served_mux_cleanup = ServedMuxCleanup::new(mux.clone(), served_socket);
    #[cfg(unix)]
    cloud_conversations_backend::install(&mux);
    #[cfg(unix)]
    cmux_tui_core::server::set_link_share_app_scheme(&mux, share_room::app_scheme().as_deref());
    #[cfg(unix)]
    cmux_tui_core::server::start_link_share_bridge(&mux, share_room::url().as_deref());
    // Ends unkept terminals with no tab for the reap grace (`terminal-reap-v1`;
    // announced above). Every owner `ensure` starts (`cmux`, `cmux-tui`, `daemon
    // ensure`, over SSH: iOS, `remote_host/serve.rs`), `remote-link`'s owner
    // (remote_cli/remote_link_mux.rs) and the chatmux relay's owner
    // (chatmux-relay/src/pty_deps.rs) get 30 s unless the client names another
    // (local_owner.rs, W5-O). An owner reached through `--remote-mux-socket`
    // (`remote-link --mux-socket`) reaps only if its own supervisor passed the
    // option; a direct `--headless` with no option does not reap.
    let terminal_reaper = if mux.terminal_reaper_advertised() {
        match cmux_tui_core::start_terminal_reaper(&mux) {
            Ok(reaper) => Some(reaper),
            Err(error) => {
                crate::client_log::stderr_log!(
                    "startup",
                    "{BIN}: unplaced terminal reaper unavailable: {error}"
                );
                None
            }
        }
    } else {
        None
    };
    // Closes terminals whose idle-close policy (`set-terminal-idle-policy`)
    // has elapsed with no attached view.
    let idle_terminal_reaper = match cmux_tui_core::start_idle_terminal_reaper(
        Arc::downgrade(&mux),
        cmux_tui_core::IDLE_CLOSE_REAP_INTERVAL,
    ) {
        Ok(reaper) => Some(reaper),
        Err(error) => {
            crate::client_log::stderr_log!(
                "startup",
                "{BIN}: idle terminal reaper unavailable: {error}"
            );
            None
        }
    };
    // Keeps launch-snapshot.json (`launch-snapshot-v1`) next to the session
    // registry so a frontend can draw the last layout before it connects.
    let launch_snapshot_writer = match cmux_tui_core::server::start_launch_snapshot_writer(&mux) {
        Ok(writer) => writer,
        Err(error) => {
            crate::client_log::stderr_log!(
                "startup",
                "{BIN}: launch snapshot writer unavailable: {error}"
            );
            None
        }
    };

    let machine_runtime = (config.machine_sidebar.enabled
        || !config.machine_sidebar.create_sources.is_empty()
        || !config.machines.is_empty())
    .then(|| {
        MachineRuntime::with_creation_sources(
            socket_path.clone(),
            config.machines.clone(),
            config.machine_sidebar.create_sources.clone(),
        )
    });
    // Read before the readiness byte: once `server ensure` has it, the
    // process that started this owner may exit and remove the owner's root
    // at once (headless/lost_paths.rs).
    #[cfg(any(target_os = "macos", target_os = "linux"))]
    let reachable = (args.headless && reached_only_by_socket)
        .then(|| headless::lost_paths::Reachable::for_owner(&mux, &socket_path))
        .flatten();
    let result = if args.headless {
        mux.mark_server_lifecycle_ready();
        mux.wedge_registry_if_asked();
        if let Some(fd) = args.owner_ready_fd {
            local_owner::signal_ready(fd);
        }
        #[cfg(any(target_os = "macos", target_os = "linux"))]
        {
            run_headless(&mux, &socket_path, args.exit_with_pid, reachable, || {
                remote_runtime
                    .as_ref()
                    .is_some_and(remote_runtime::DaemonRuntimeHandle::is_finished)
            })
        }
        #[cfg(all(unix, not(any(target_os = "macos", target_os = "linux"))))]
        {
            run_headless(&mux, &socket_path, args.exit_with_pid, || {
                remote_runtime
                    .as_ref()
                    .is_some_and(remote_runtime::DaemonRuntimeHandle::is_finished)
            })
        }
        #[cfg(not(unix))]
        {
            run_headless(&mux, &socket_path, args.exit_with_pid, || false)
        }
    } else if let Some(runtime) = machine_runtime {
        run_machine_client(runtime, mux.clone(), config)
    } else {
        match RemoteSession::connect_session(&socket_path, socket_is_derived)
            .context("connect the interactive client to its session server")
        {
            Ok(remote) => run_tui_with_owner(
                Session::Remote(remote),
                args.session,
                None,
                Some(mux.clone()),
                config,
            ),
            Err(error) => Err(error),
        }
    };
    // The owner's loop ended (a termination signal, shutdown-daemon or the
    // last client): record the session shutdown before any teardown, so a
    // shell that dies of the same logout signal is a host loss
    // (`session-shutdown`), not a real end.
    mux.begin_session_shutdown();
    let owner_event_result = owner_event_loop.map_or(Ok(()), LocalOwnerEventLoop::finish);
    if let Some(reaper) = idle_terminal_reaper {
        reaper.stop();
    }
    if let Some(reaper) = terminal_reaper {
        reaper.stop();
    }
    if let Some(writer) = launch_snapshot_writer {
        writer.stop();
    }
    #[cfg(unix)]
    let remote_shutdown = remote_runtime.map(|runtime| runtime.shutdown()).transpose();
    #[cfg(unix)]
    {
        let shutdown_result = headless::finish_server_shutdown(
            page_listener.take(),
            &mux,
            &socket_path,
            remote_shutdown,
            result.and(owner_event_result),
        );
        served_mux_cleanup.disarm();
        drop(served_mux_cleanup);
        shutdown_result
    }
    #[cfg(not(unix))]
    {
        drop(page_listener.take());
        mux.shutdown();
        mux.release_ownership(&socket_path);
        served_mux_cleanup.disarm();
        drop(served_mux_cleanup);
        result.and(owner_event_result)
    }
}

pub(crate) fn dispatch_local_owner_event(event: &cmux_tui_core::MuxEvent, reload: impl FnOnce()) {
    if matches!(event, cmux_tui_core::MuxEvent::ConfigReloadRequested) {
        reload();
    }
}

pub(crate) fn local_owner_reload_events(mux: &Mux) -> cmux_tui_core::MuxEventReceiver {
    mux.subscribe_config_reload()
}

pub(crate) fn background_owner_reload_completion(headless: bool) -> Option<bool> {
    headless.then_some(true)
}

pub(crate) fn start_local_owner_event_loop(mux: &Arc<Mux>) -> LocalOwnerEventLoop {
    start_local_owner_event_loop_with_completion(mux, false)
}

pub(crate) fn start_headless_local_owner_event_loop(mux: &Arc<Mux>) -> LocalOwnerEventLoop {
    start_local_owner_event_loop_with_completion(mux, true)
}

pub(crate) fn start_local_owner_event_loop_with_completion(
    mux: &Arc<Mux>,
    complete_reload: bool,
) -> LocalOwnerEventLoop {
    let weak_mux = Arc::downgrade(mux);
    let events = local_owner_reload_events(mux);
    let stop = events.clone();
    let thread = std::thread::spawn(move || {
        while let Ok(event) = events.recv() {
            let mux = weak_mux.upgrade();
            dispatch_local_owner_event(&event, move || {
                if let Some(mux) = mux {
                    let request = mux.begin_config_reload_application();
                    let config = config::load();
                    session::apply_config_to_local_owner(&mux, &config);
                    if complete_reload {
                        mux.complete_config_reload_application(request);
                    }
                }
            });
        }
    });
    LocalOwnerEventLoop { stop: Some(stop), thread: Some(thread) }
}
