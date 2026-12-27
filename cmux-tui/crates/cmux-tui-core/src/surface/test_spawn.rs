//! Test constructors for surfaces: local PTY surfaces over in-memory or real
//! test PTYs, with optional resource identity, cell pixels and lifetime.

use super::*;

impl Surface {
    #[cfg(test)]
    pub(crate) fn spawn_for_test(
        id: SurfaceId,
        opts: SurfaceOptions,
        mux: Weak<Mux>,
    ) -> anyhow::Result<Arc<Surface>> {
        let cell_pixels =
            mux.upgrade().map(|mux| mux.cell_pixel_creation_size()).unwrap_or((8, 16));
        Self::spawn_for_test_with_resource_identity_at_cell_pixels(
            id,
            opts,
            mux,
            Some(TabResourceIdentity::terminal(None)?),
            cell_pixels,
        )
    }

    #[cfg(test)]
    pub(crate) fn spawn_for_test_at_cell_pixels(
        id: SurfaceId,
        opts: SurfaceOptions,
        mux: Weak<Mux>,
        cell_pixels: (u16, u16),
    ) -> anyhow::Result<Arc<Surface>> {
        Self::spawn_for_test_with_resource_identity_at_cell_pixels(
            id,
            opts,
            mux,
            Some(TabResourceIdentity::terminal(None)?),
            cell_pixels,
        )
    }

    #[cfg(test)]
    pub(crate) fn spawn_for_test_with_resource_identity(
        id: SurfaceId,
        opts: SurfaceOptions,
        mux: Weak<Mux>,
        resource_identity: Option<TabResourceIdentity>,
    ) -> anyhow::Result<Arc<Surface>> {
        let cell_pixels =
            mux.upgrade().map(|mux| mux.cell_pixel_creation_size()).unwrap_or((8, 16));
        Self::spawn_for_test_with_resource_identity_at_cell_pixels(
            id,
            opts,
            mux,
            resource_identity,
            cell_pixels,
        )
    }

    #[cfg(test)]
    pub(crate) fn spawn_for_test_with_resource_identity_at_cell_pixels(
        id: SurfaceId,
        opts: SurfaceOptions,
        mux: Weak<Mux>,
        resource_identity: Option<TabResourceIdentity>,
        cell_pixels: (u16, u16),
    ) -> anyhow::Result<Arc<Surface>> {
        Self::spawn_for_test_with_lifetime_at_cell_pixels(
            id,
            opts,
            mux,
            resource_identity,
            PtyLifetime::SessionOwned,
            cell_pixels,
        )
    }

    #[cfg(test)]
    pub(crate) fn spawn_auxiliary_for_test_at_cell_pixels(
        id: SurfaceId,
        opts: SurfaceOptions,
        mux: Weak<Mux>,
        cell_pixels: (u16, u16),
    ) -> anyhow::Result<Arc<Surface>> {
        Self::spawn_for_test_with_lifetime_at_cell_pixels(
            id,
            opts,
            mux,
            None,
            PtyLifetime::DaemonOwned,
            cell_pixels,
        )
    }

    #[cfg(test)]
    pub(super) fn spawn_for_test_with_lifetime_at_cell_pixels(
        id: SurfaceId,
        opts: SurfaceOptions,
        mux: Weak<Mux>,
        resource_identity: Option<TabResourceIdentity>,
        lifetime: PtyLifetime,
        cell_pixels: (u16, u16),
    ) -> anyhow::Result<Arc<Surface>> {
        let terminal_public_id = resource_identity
            .as_ref()
            .map(|identity| {
                terminal_public_id_from_resource_identity(
                    identity,
                    "terminal surface cannot use a browser resource identity",
                )
            })
            .transpose()?;
        let kitty_reservation =
            mux.upgrade().map(|mux| mux.reserve_kitty_image_surface(id)).transpose()?;
        let initial_kitty_limits = kitty_reservation
            .as_ref()
            .map(crate::mux::KittyImageBudgetReservation::initial_limits)
            .unwrap_or_default();
        let initial_geometry = PtyGeometry {
            cols: opts.cols,
            rows: opts.rows,
            cell_width: cell_pixels.0,
            cell_height: cell_pixels.1,
        };
        let initial_pty_size = initial_geometry.pty_size();
        let callbacks = Callbacks {
            on_bell: Some(Box::new({
                let mux = mux.clone();
                move || {
                    if let Some(mux) = mux.upgrade() {
                        mux.emit_terminal_bell(id);
                    }
                }
            })),
            ..Callbacks::default()
        };

        let mut term = Terminal::new(opts.cols, opts.rows, opts.scrollback, callbacks)?;
        term.resize(opts.cols, opts.rows, u32::from(cell_pixels.0), u32::from(cell_pixels.1))?;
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
        let test_master_control = Arc::new(TestMasterPtyControl::default());
        let frame_producer_before_upgrade = Arc::new(Mutex::new(None));

        let surface = Arc::new(Surface::Pty(PtySurface {
            meta: SurfaceMeta {
                id,
                resource_identity,
                name: Mutex::new(None),
                selection: Mutex::new(None),
            },
            terminal: Arc::new(PtyTerminalRuntime {
                event_surface_id: id,
                pid: terminal_runtime::terminal_seat(&mux, Some(id as u32), &terminal_public_id),
                terminal_public_id: terminal_public_id.map(Arc::new),
                journal_generation: Arc::from(format!("test-{id}")),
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
                terminal_metadata: Mutex::new(Default::default()),
                tail_pin: Default::default(),
                port_mark: Default::default(),
                hookless_probe: Default::default(),
                command_tracker: Mutex::new(Default::default()),
                mouse_encoders: RankedMutex::new(
                    LockRank::Leaf,
                    "pty.mouse_encoders",
                    Box::new(mouse_encoders),
                ),
                #[cfg(any(unix, windows))]
                input_route: arc_swap::ArcSwapOption::empty(),
                #[cfg(any(unix, windows))]
                input_port: Default::default(),
                paste_pacer: Mutex::default(),
                runtime: RankedMutex::new(
                    LockRank::Runtime,
                    "pty.runtime",
                    PtyRuntime::Local {
                        writer: Box::new(std::io::sink()),
                        master: Some(Box::new(TestMasterPty {
                            size: Mutex::new(initial_pty_size),
                            control: test_master_control.clone(),
                        })),
                        killer: Box::new(TestChildKiller),
                        #[cfg(unix)]
                        holder: None,
                    },
                ),
                lifetime,
                supports_clear_history_key_fallback: AtomicBool::new(false),
                host_identity: None,
                #[cfg(any(unix, windows))]
                pending_host_binding: Mutex::new(None),
                #[cfg(any(unix, windows))]
                host_exit_record_path: None,
                command: opts.command.unwrap_or_else(|| vec![platform::default_shell()]),
                cwd: opts.cwd,
                exit: Mutex::new(None),
                local_pty_drained: AtomicBool::new(false),
                exit_notified: AtomicBool::new(false),
                dead: AtomicBool::new(false),
                owner_detaching: AtomicBool::new(false),
                recover_requested: AtomicBool::new(false),
                #[cfg(unix)]
                host_fence_wait: Default::default(),
                host_connection_state: AtomicU8::new(TerminalHostConnectionState::Connected as u8),
                host_fallback: std::sync::OnceLock::new(),
                dirty: AtomicBool::new(false),
                title: RankedMutex::new(LockRank::Leaf, "pty.title", String::new()),
                pwd: Mutex::new(None),
                published_directory: Mutex::new(PublishedDirectory::Reported(None)),
                directory_pending: AtomicBool::new(true),
                directory_reported: AtomicBool::new(false),
                geometry: RankedMutex::new(LockRank::Geometry, "pty.geometry", initial_geometry),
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
                geometry_test_hook: Mutex::new(None),
                deferred_cell_pixel_ack_test_hook: Mutex::new(None),
                test_master_control: Some(test_master_control),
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
                frame_producer_before_upgrade,
            }),
            viewport: Mutex::new(TerminalViewportState::default()),
        }));
        if let Some(reservation) = kitty_reservation {
            reservation.commit(&surface, initial_kitty_limits)?;
        }
        Ok(surface)
    }

    /// A hosted terminal surface on `attachment` (a fake host connection), whose launch waits
    /// for its Activate frame as a created terminal's does (`defer_launch_activation`), with
    /// the tab and terminal identity `identity`.
    #[cfg(all(test, unix))]
    pub(crate) fn spawn_hosted_awaiting_activation_for_test(
        id: SurfaceId,
        mux: Weak<Mux>,
        mut attachment: crate::terminal_host_runtime::HostAttachment,
        identity: TabResourceIdentity,
    ) -> anyhow::Result<Arc<Surface>> {
        let terminal_public_id = terminal_public_id_from_resource_identity(
            &identity,
            "a hosted terminal cannot use a browser resource identity",
        )?;
        attachment.launch_activation_pending = true;
        Self::spawn_hosted(
            id,
            SurfaceOptions::default(),
            mux,
            HostedSurfaceLaunch {
                adopted: false,
                attachment,
                kitty_reservation: None,
                terminate_on_error: false,
                defer_launch_activation: true,
                lifetime: PtyLifetime::SessionOwned,
                terminal_public_id: Some(terminal_public_id),
                resource_identity: Some(identity),
            },
        )
    }

    /// A hosted terminal surface on `attachment` (a fake host connection) whose program already
    /// runs, as an adoption at daemon start makes one after its connect
    /// (`adopt_hosted_with_resource_identity`), with the tab and terminal identity `identity`.
    #[cfg(all(test, unix))]
    pub(crate) fn spawn_hosted_adopted_for_test(
        id: SurfaceId,
        mux: Weak<Mux>,
        attachment: crate::terminal_host_runtime::HostAttachment,
        identity: TabResourceIdentity,
    ) -> anyhow::Result<Arc<Surface>> {
        let terminal_public_id = terminal_public_id_from_resource_identity(
            &identity,
            "a hosted terminal cannot use a browser resource identity",
        )?;
        Self::spawn_hosted(
            id,
            SurfaceOptions::default(),
            mux,
            HostedSurfaceLaunch {
                adopted: true,
                attachment,
                kitty_reservation: None,
                terminate_on_error: false,
                defer_launch_activation: false,
                lifetime: PtyLifetime::SessionOwned,
                terminal_public_id: Some(terminal_public_id),
                resource_identity: Some(identity),
            },
        )
    }

    /// [`Self::spawn_hosted_adopted_for_test`] for a terminal with no tab
    /// (`adopt_hosted_with_terminal_public_id`).
    #[cfg(all(test, unix))]
    pub(crate) fn spawn_hosted_adopted_without_tab_for_test(
        id: SurfaceId,
        mux: Weak<Mux>,
        attachment: crate::terminal_host_runtime::HostAttachment,
        terminal_public_id: TerminalPublicId,
    ) -> anyhow::Result<Arc<Surface>> {
        Self::spawn_hosted(
            id,
            SurfaceOptions::default(),
            mux,
            HostedSurfaceLaunch {
                adopted: true,
                attachment,
                kitty_reservation: None,
                terminate_on_error: false,
                defer_launch_activation: false,
                lifetime: PtyLifetime::SessionOwned,
                terminal_public_id: Some(terminal_public_id),
                resource_identity: None,
            },
        )
    }

    /// Finish `command` with `exit_code` on this terminal's tracker, as the
    /// shell's OSC 133 marks do.
    #[cfg(test)]
    pub(crate) fn finish_command_for_test(&self, command: &str, exit_code: i32) {
        struct Line<'a>(&'a str);
        impl crate::shell_history::CommandScreen for Line<'_> {
            fn input_text(&mut self) -> Option<String> {
                Some(self.0.to_owned())
            }
            fn cwd(&mut self) -> Option<String> {
                None
            }
        }
        let pty = self.as_pty().expect("a PTY surface");
        let mut tracker = pty.command_tracker.lock().unwrap();
        let start = crate::shell_history::ShellMark::CommandStart;
        tracker.apply(start, 1_000, &mut Line(command));
        let end = crate::shell_history::ShellMark::CommandEnd { exit_code: Some(exit_code) };
        tracker.apply(end, 3_000, &mut Line(""));
    }

    /// Applies the shell mark `mark` at `at_ms` to this terminal's activity (busy, prompt), as an
    /// OSC 133 mark in its output does.
    #[cfg(test)]
    pub(crate) fn shell_mark_for_test(&self, mark: crate::shell_history::ShellMark, at_ms: u64) {
        let pty = self.as_pty().expect("a PTY surface");
        pty.terminal_metadata.lock().unwrap().activity.observe(mark, at_ms);
    }

    /// Start `command` on this terminal's tracker (OSC 133 C) without
    /// finishing it, as a dev server that still runs.
    #[cfg(test)]
    pub(crate) fn start_command_for_test(&self, command: &str) {
        struct Line<'a>(&'a str);
        impl crate::shell_history::CommandScreen for Line<'_> {
            fn input_text(&mut self) -> Option<String> {
                Some(self.0.to_owned())
            }
            fn cwd(&mut self) -> Option<String> {
                None
            }
        }
        let pty = self.as_pty().expect("a PTY surface");
        let start = crate::shell_history::ShellMark::CommandStart;
        pty.command_tracker.lock().unwrap().apply(start, 5_000, &mut Line(command));
    }

    /// Notes output at `at_ms`, as the output reader does with the real
    /// clock, so a test runs minutes of printing in no time.
    #[cfg(test)]
    pub(crate) fn note_output_at_for_test(&self, at_ms: u64) {
        let pty = self.as_pty().expect("a PTY surface");
        pty.terminal_metadata.lock().unwrap().activity.note_output(at_ms);
    }

    /// Applies one OSC 7501 report of `state` (the root record of app
    /// `make`) at `at_ms`, as the terminal parser's callback does: the test
    /// terminal has no such callback.
    #[cfg(test)]
    pub(crate) fn report_program_status_for_test(
        &self,
        state: ghostty_vt::ProgramStatusState,
        at_ms: u64,
    ) {
        self.report_program_status_progress_for_test(state, None, at_ms);
    }

    /// `report_program_status_for_test` with the report's `progress` value.
    #[cfg(test)]
    pub(crate) fn report_program_status_progress_for_test(
        &self,
        state: ghostty_vt::ProgramStatusState,
        progress: Option<u8>,
        at_ms: u64,
    ) {
        let pty = self.as_pty().expect("a PTY surface");
        let report = ghostty_vt::ProgramStatusReport {
            state,
            kind: None,
            progress,
            id: String::new(),
            app: "make".into(),
            title: String::new(),
            message: String::new(),
        };
        pty.program_status_records()
            .lock()
            .unwrap()
            .apply(ghostty_vt::ProgramStatusEvent::Report(report), at_ms);
    }
    /// The OSC 7501 `alerts` as the output reader and the terminal publisher
    /// handle them: this terminal's rate limit, then the mux's post.
    #[cfg(test)]
    pub(crate) fn post_program_status_alerts_for_test(
        &self,
        alerts: Vec<crate::program_status::ProgramStatusAlert>,
    ) {
        let pty = self.as_pty().expect("a PTY surface");
        let mux = pty.mux.upgrade().expect("a live mux");
        let notifications = pty
            .terminal_metadata
            .lock()
            .unwrap()
            .admit_program_status_alerts(alerts, Instant::now());
        mux.post_terminal_notifications(self.id, notifications);
    }

    /// Clears this terminal's notification rate limit, as a second without a
    /// notification would.
    #[cfg(test)]
    pub(crate) fn forget_notification_rate_limit_for_test(&self) {
        let pty = self.as_pty().expect("a PTY surface");
        pty.terminal_metadata.lock().unwrap().forget_rate_limit_for_test();
    }
}
