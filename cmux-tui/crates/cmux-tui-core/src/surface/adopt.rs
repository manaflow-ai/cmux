//! Surfaces built from existing terminals: adopting a running terminal host, and
//! placeholders for terminals whose host already exited.

use super::*;

/// Test seam (fault injection, debug builds): an adoption holds its Kitty
/// image reservation this long before it connects to its host, as a slow
/// host handshake or a long replay does.
fn hold_adoption_after_kitty_reservation_for_test() {
    #[cfg(debug_assertions)]
    if let Some(ms) = std::env::var("CMUX_TUI_TEST_ADOPT_CONNECT_DELAY_MS")
        .ok()
        .and_then(|value| value.parse::<u64>().ok())
    {
        std::thread::sleep(Duration::from_millis(ms.min(5_000)));
    }
}

impl Surface {
    #[cfg(any(unix, windows))]
    pub fn adopt_hosted(
        id: SurfaceId,
        opts: SurfaceOptions,
        mux: Weak<Mux>,
        record: crate::terminal_host_runtime::TerminalHostRecord,
        record_path: PathBuf,
    ) -> anyhow::Result<Arc<Surface>> {
        Self::adopt_hosted_with_resource_identity(
            id,
            opts,
            mux,
            record,
            record_path,
            TabResourceIdentity::terminal(None)?,
        )
    }

    #[cfg(any(unix, windows))]
    pub fn adopt_hosted_with_resource_identity(
        id: SurfaceId,
        opts: SurfaceOptions,
        mux: Weak<Mux>,
        record: crate::terminal_host_runtime::TerminalHostRecord,
        record_path: PathBuf,
        resource_identity: TabResourceIdentity,
    ) -> anyhow::Result<Arc<Surface>> {
        let terminal_public_id = terminal_public_id_from_resource_identity(
            &resource_identity,
            "hosted terminal cannot use a browser resource identity",
        )?;
        let kitty_reservation =
            mux.upgrade().map(|mux| mux.reserve_kitty_image_surface(id)).transpose()?;
        let initial_kitty_limits = kitty_reservation
            .as_ref()
            .map(crate::mux::KittyImageBudgetReservation::initial_limits)
            .unwrap_or_default();
        hold_adoption_after_kitty_reservation_for_test();
        let attachment = crate::terminal_host_runtime::adopt_terminal_host_with_kitty_limits(
            record,
            record_path,
            initial_kitty_limits,
        )?;
        Self::spawn_hosted(
            id,
            opts,
            mux,
            HostedSurfaceLaunch {
                adopted: true,
                attachment,
                kitty_reservation,
                terminate_on_error: false,
                defer_launch_activation: false,
                lifetime: PtyLifetime::SessionOwned,
                terminal_public_id: Some(terminal_public_id),
                resource_identity: Some(resource_identity),
            },
        )
    }

    #[cfg(any(unix, windows))]
    pub fn adopt_hosted_with_terminal_public_id(
        id: SurfaceId,
        opts: SurfaceOptions,
        mux: Weak<Mux>,
        record: crate::terminal_host_runtime::TerminalHostRecord,
        record_path: PathBuf,
        terminal_public_id: TerminalPublicId,
    ) -> anyhow::Result<Arc<Surface>> {
        let kitty_reservation =
            mux.upgrade().map(|mux| mux.reserve_kitty_image_surface(id)).transpose()?;
        let initial_kitty_limits = kitty_reservation
            .as_ref()
            .map(crate::mux::KittyImageBudgetReservation::initial_limits)
            .unwrap_or_default();
        hold_adoption_after_kitty_reservation_for_test();
        let attachment = crate::terminal_host_runtime::adopt_terminal_host_with_kitty_limits(
            record,
            record_path,
            initial_kitty_limits,
        )?;
        Self::spawn_hosted(
            id,
            opts,
            mux,
            HostedSurfaceLaunch {
                adopted: true,
                attachment,
                kitty_reservation,
                terminate_on_error: false,
                defer_launch_activation: false,
                lifetime: PtyLifetime::SessionOwned,
                terminal_public_id: Some(terminal_public_id),
                resource_identity: None,
            },
        )
    }

    /// Construct a dead hosted surface for lifecycle tests without inventing
    /// a live host connection. Production keeps exit receipts in the registry.
    #[cfg(all(unix, any(test, feature = "test-support")))]
    pub fn exited_terminal_placeholder(
        id: SurfaceId,
        opts: SurfaceOptions,
        mux: Weak<Mux>,
        identity: crate::terminal_host_runtime::TerminalHostIdentity,
    ) -> anyhow::Result<Arc<Surface>> {
        Self::exited_terminal_placeholder_with_resource_identity(
            id,
            opts,
            mux,
            identity,
            TabResourceIdentity::terminal(None)?,
        )
    }

    #[cfg(all(unix, any(test, feature = "test-support")))]
    pub fn exited_terminal_placeholder_with_resource_identity(
        id: SurfaceId,
        opts: SurfaceOptions,
        mux: Weak<Mux>,
        identity: crate::terminal_host_runtime::TerminalHostIdentity,
        resource_identity: TabResourceIdentity,
    ) -> anyhow::Result<Arc<Surface>> {
        let terminal_public_id = terminal_public_id_from_resource_identity(
            &resource_identity,
            "exited terminal cannot use a browser resource identity",
        )?;
        Self::exited_terminal_placeholder_with_identities(
            id,
            opts,
            mux,
            identity,
            terminal_public_id,
            Some(resource_identity),
        )
    }

    #[cfg(all(unix, any(test, feature = "test-support")))]
    pub fn exited_terminal_placeholder_with_terminal_public_id(
        id: SurfaceId,
        opts: SurfaceOptions,
        mux: Weak<Mux>,
        identity: crate::terminal_host_runtime::TerminalHostIdentity,
        terminal_public_id: TerminalPublicId,
    ) -> anyhow::Result<Arc<Surface>> {
        Self::exited_terminal_placeholder_with_identities(
            id,
            opts,
            mux,
            identity,
            terminal_public_id,
            None,
        )
    }

    /// Also the runtime of a never-started lazy tab (`mux/terminal_respawn/lazy.rs`).
    #[cfg(unix)]
    pub fn exited_terminal_placeholder_with_identities(
        id: SurfaceId,
        opts: SurfaceOptions,
        mux: Weak<Mux>,
        identity: crate::terminal_host_runtime::TerminalHostIdentity,
        terminal_public_id: TerminalPublicId,
        resource_identity: Option<TabResourceIdentity>,
    ) -> anyhow::Result<Arc<Surface>> {
        let journal_generation = Arc::from(identity.incarnation.clone());
        let initial_kitty_limits = KittyGraphicsLimits::disabled();
        let title_changed = Arc::new(AtomicBool::new(false));
        let terminal_metadata = crate::terminal_metadata::TerminalMetadata::default();
        let records = terminal_metadata.program_status();
        let callbacks = hosted_terminal_callbacks(&PendingBells::default(), title_changed, records);
        let (cols, rows) = (opts.cols.max(1), opts.rows.max(1));
        let cell_pixels =
            mux.upgrade().map(|mux| mux.cell_pixel_creation_size()).unwrap_or((8, 16));
        let mut term = Terminal::new(cols, rows, opts.scrollback, callbacks)?;
        term.resize(cols, rows, u32::from(cell_pixels.0), u32::from(cell_pixels.1))?;
        term.set_kitty_graphics_limits(initial_kitty_limits)?;
        if let Some(mux) = mux.upgrade() {
            let colors = mux.default_colors();
            term.replace_default_colors(colors.fg, colors.bg, colors.cursor);
            term.set_default_palette(&colors.palette);
            replace_ghostty_cursor_defaults(&mut term, colors);
        }
        let mut mouse_encoders = MouseEncoders::new()?;
        mouse_encoders.sync_from_terminal(&term);
        let render_state = RenderState::new()?;
        let frame_requests = frame_producer::FrameRequests::new();
        #[cfg(any(test, feature = "test-support"))]
        let frame_producer_before_upgrade = Arc::new(Mutex::new(None));
        let command = opts
            .command
            .clone()
            .filter(|command| !command.is_empty())
            .unwrap_or_else(|| vec![platform::default_shell()]);
        let surface = Arc::new(Surface::Pty(PtySurface {
            meta: SurfaceMeta {
                id,
                resource_identity,
                name: Mutex::new(None),
                selection: Mutex::new(None),
            },
            terminal: Arc::new(PtyTerminalRuntime {
                event_surface_id: id,
                terminal_public_id: Some(Arc::new(terminal_public_id)),
                journal_generation,
                journal_capture_supported: true,
                output_log: Default::default(),
                #[cfg(unix)]
                local_output: None,
                journal_capture_epoch: AtomicU64::new(0),
                journal_capture_gate: Mutex::new(()),
                journal_capture_idle: Condvar::new(),
                journal_capture_open: AtomicBool::new(true),
                journal_capture_reserved: AtomicBool::new(false),
                journal_capture_active: AtomicBool::new(false),
                reader_thread: Mutex::new(None),
                reader_detached: AtomicBool::new(false),
                reader_completion: Arc::new(ReaderCompletion::default()),
                reaper_thread: Mutex::new(None),
                reaper_completion: Arc::new(ReaderCompletion::default()),
                term: TerminalMirror::new(Box::new(term), opts.scrollback),
                stream_progress: Box::new(TerminalStreamProgress::default()),
                terminal_metadata: Mutex::new(terminal_metadata),
                tail_pin: Default::default(),
                port_mark: Default::default(),
                hookless_probe: Default::default(),
                command_tracker: Mutex::new(Default::default()),
                mouse_encoders: RankedMutex::new(
                    LockRank::Leaf,
                    "pty.mouse_encoders",
                    Box::new(mouse_encoders),
                ),
                input_route: arc_swap::ArcSwapOption::new(Some(Arc::new(
                    input_port::InputRoute::Exited,
                ))),
                input_port: Default::default(),
                paste_pacer: Mutex::default(),
                runtime: RankedMutex::new(
                    LockRank::Runtime,
                    "pty.runtime",
                    PtyRuntime::ExitedHosted,
                ),
                lifetime: PtyLifetime::SessionOwned,
                supports_clear_history_key_fallback: AtomicBool::new(false),
                host_identity: Some(identity),
                pending_host_binding: Mutex::new(None),
                host_exit_record_path: None,
                pid: Default::default(),
                command,
                cwd: opts.cwd,
                exit: Mutex::new(None),
                local_pty_drained: AtomicBool::new(true),
                exit_notified: AtomicBool::new(true),
                dead: AtomicBool::new(true),
                owner_detaching: AtomicBool::new(false),
                recover_requested: AtomicBool::new(false),
                #[cfg(unix)]
                host_fence_wait: Default::default(),
                host_connection_state: AtomicU8::new(TerminalHostConnectionState::Exited as u8),
                host_fallback: std::sync::OnceLock::new(),
                dirty: AtomicBool::new(true),
                title: RankedMutex::new(LockRank::Leaf, "pty.title", String::new()),
                pwd: Mutex::new(None),
                published_directory: Mutex::new(PublishedDirectory::Reported(None)),
                directory_pending: AtomicBool::new(true),
                directory_reported: AtomicBool::new(false),
                geometry: RankedMutex::new(
                    LockRank::Geometry,
                    "pty.geometry",
                    PtyGeometry {
                        cols,
                        rows,
                        cell_width: cell_pixels.0,
                        cell_height: cell_pixels.1,
                    },
                ),
                kitty_graphics_limits: Box::new(RankedMutex::new(
                    LockRank::KittyLimits,
                    "pty.kitty_graphics_limits",
                    initial_kitty_limits,
                )),
                kitty_limits_request: RankedMutex::new(
                    LockRank::KittyLimitsRequest,
                    "pty.kitty_limits_request",
                    (),
                ),
                #[cfg(any(test, feature = "test-support"))]
                geometry_test_hook: Mutex::new(None),
                #[cfg(any(test, feature = "test-support"))]
                deferred_cell_pixel_ack_test_hook: Mutex::new(None),
                #[cfg(any(test, feature = "test-support"))]
                test_master_control: None,
                #[cfg(any(test, feature = "test-support"))]
                vt_replay_builds: AtomicUsize::new(0),
                mux,
                taps: RankedMutex::new(LockRank::AttachTaps, "pty.taps", Vec::new()),
                attach_colors_pending: AtomicBool::new(false),
                attach_colors_force_pending: AtomicBool::new(false),
                sizing_fast_path: Default::default(),
                snapshot_position: Default::default(),
                last_attach_colors: RankedMutex::new(
                    LockRank::Leaf,
                    "pty.last_attach_colors",
                    None,
                ),
                render: Arc::new(RankedMutex::new(
                    LockRank::Leaf,
                    "pty.render",
                    RenderHub {
                        state: Box::new(render_state),
                        built_generation: 0,
                        latest: None,
                        initial_graphics: None,
                        final_initial: None,
                        taps: Vec::new(),
                    },
                )),
                render_generation: AtomicU64::new(1),
                frame_requests,
                #[cfg(any(test, feature = "test-support"))]
                frame_producer_before_upgrade,
            }),
            viewport: Mutex::new(TerminalViewportState::default()),
        }));
        spawn_frame_producer(&surface)?;
        Ok(surface)
    }
}
