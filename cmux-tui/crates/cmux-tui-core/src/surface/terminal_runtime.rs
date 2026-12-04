//! PTY terminal runtime: the per-terminal runtime state shared by surface views,
//! reader completion tracking, the local or hosted runtime enum, and the child
//! startup guard.

use super::*;

#[derive(Default)]
pub(super) struct ReaderCompletion {
    finished: Mutex<bool>,
    changed: Condvar,
}

impl ReaderCompletion {
    pub(super) fn reset(&self) {
        *self.finished.lock().unwrap_or_else(std::sync::PoisonError::into_inner) = false;
    }

    /// Whether the reader thread has ended.
    pub(super) fn is_complete(&self) -> bool {
        *self.finished.lock().unwrap_or_else(std::sync::PoisonError::into_inner)
    }

    pub(super) fn complete(&self) {
        let mut finished = self.finished.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        *finished = true;
        self.changed.notify_all();
    }

    pub(super) fn wait_until(&self, deadline: Instant) -> bool {
        let mut finished = self.finished.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        while !*finished {
            let remaining = deadline.saturating_duration_since(Instant::now());
            if remaining.is_zero() {
                return false;
            }
            let (next, result) = self.changed.wait_timeout(finished, remaining).unwrap();
            finished = next;
            if result.timed_out() && !*finished {
                return false;
            }
        }
        true
    }
}

/// The seat of a terminal whose child is `process`, held by the terminal's
/// runtime from here to its drop. It is taken when the runtime is made, which
/// is before the terminal enters the session state: the accept loop counts
/// the terminal's connections as a terminal's from this moment, and asks no
/// session state for it (`diagnostics/terminal_seats.rs`). The seat names
/// `terminal`, so the accept also reads from it which terminal a client is in.
pub(super) fn terminal_seat(
    mux: &Weak<Mux>,
    process: Option<u32>,
    terminal: &Option<TerminalPublicId>,
) -> crate::diagnostics::TerminalSeat {
    let terminal = terminal.as_ref().map(TerminalPublicId::as_str);
    match mux.upgrade() {
        Some(mux) => mux.connection_stats().seat_terminal(process, terminal),
        None => crate::diagnostics::TerminalSeat::unseated(process),
    }
}

/// Where the host that starts a terminal of `mux` takes its seat
/// (`diagnostics/terminal_seats.rs`, `HostSeating`): before the host starts
/// the terminal's child, so that child's first connection is the terminal's.
#[cfg(any(unix, windows))]
pub(super) fn host_seating(
    mux: &Weak<Mux>,
    terminal: &Option<TerminalPublicId>,
) -> crate::diagnostics::HostSeating {
    let terminal = terminal.as_ref().map(TerminalPublicId::as_str);
    match mux.upgrade() {
        Some(mux) => crate::diagnostics::HostSeating::of(mux.connection_stats().clone(), terminal),
        None => crate::diagnostics::HostSeating::default(),
    }
}

pub(super) struct ReaderCompletionGuard(pub(super) Arc<ReaderCompletion>);

impl Drop for ReaderCompletionGuard {
    fn drop(&mut self) {
        self.0.complete();
    }
}

impl PtyTerminalRuntime {
    /// The input route of `runtime`, for the input port (R-DAEMON-STATE stage S1 step 6).
    #[cfg(any(unix, windows))]
    pub(super) fn input_route_of(runtime: &PtyRuntime) -> Option<Arc<input_port::InputRoute>> {
        match runtime {
            PtyRuntime::Hosted(host) => {
                Some(Arc::new(input_port::InputRoute::Hosted(host.input_route())))
            }
            PtyRuntime::ExitedHosted => Some(Arc::new(input_port::InputRoute::Exited)),
            PtyRuntime::Local { .. } => None,
        }
    }

    /// Replaces the terminal's runtime and republishes its input route, under the runtime lock the caller holds.
    /// Every replacement goes through here, so the port always writes to the connection the runtime has.
    #[cfg(any(unix, windows))]
    pub(super) fn replace_runtime(&self, runtime: &mut PtyRuntime, next: PtyRuntime) {
        *runtime = next;
        // The new connection's other frames go after the keys the port took (S1.6b).
        if let PtyRuntime::Hosted(host) = runtime {
            host.set_input_order(self.input_port.order());
        }
        self.input_route.store(Self::input_route_of(runtime));
        // After the store: a port writer waiting for a reconnect writes the keys it holds to the new connection now,
        // before any other frame on it (#35082 review 1).
        self.input_port.route_changed();
    }

    /// The reader will install no host connection now (it ended, gave the host up, or the owner detaches the
    /// terminal): input that waits out a lost connection fails now, as the old path's write failed then.
    pub(super) fn reader_gave_up(&self) {
        self.stream_progress.notify();
        // The input port's writer waits on its own route epoch, not on the stream (#35082 review 2).
        self.input_port.reconnect_ended();
    }

    /// The terminal closes or its owner lets it go: a reader that waits for the PTY fence of its dead host stops
    /// the wait and starts no replacement host. The handle's lock is a leaf, so it is safe under the runtime lock.
    pub(super) fn cancel_host_fence_wait(&self) {
        #[cfg(unix)]
        self.host_fence_wait.cancel();
    }

    /// The reader shut the current host connection down and keeps retrying (`Failed`): input is refused until a
    /// replacement connection is installed ([`Self::replace_runtime`] publishes its route), as the old path's write
    /// to the shut connection failed. Takes the held runtime so it is ordered with every replacement.
    #[cfg(any(unix, windows))]
    pub(super) fn input_route_failed(&self, _runtime: &PtyRuntime) {
        self.input_route.store(Some(Arc::new(input_port::InputRoute::Failed)));
        // A port writer waiting for a reconnect fails its frame now, as the old path's write failed then.
        self.input_port.route_changed();
    }
}

impl PtyTerminalRuntime {
    /// Feed raw child output to the generic terminal metadata parser. The
    /// parser has no knowledge of agents or plugins and keeps only bounded
    /// terminal protocol state. Returns the desktop notifications (OSC 9,
    /// OSC 777, OSC 99) the output asked for that pass Ghostty's rate limit;
    /// the caller posts them after it releases the terminal lock.
    pub(super) fn observe_terminal_output(
        &self,
        bytes: &[u8],
    ) -> Vec<crate::terminal_metadata::TerminalNotification> {
        let mut metadata =
            self.terminal_metadata.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        if !bytes.is_empty() {
            metadata.activity.note_output(crate::workspace_registry::unix_epoch_ms().unwrap_or(0));
        }
        metadata.observe_output(bytes);
        self.after_observed_output(metadata, bytes)
    }

    /// [`Self::observe_terminal_output`] that also rewrites the title ops
    /// ghostty-vt skips (`titles`, the stream's
    /// [`ShellMarks::titles_mut`](crate::prompt_mode_reset::ShellMarks::titles_mut)),
    /// in the same one walk of the bytes. Returns the rewritten bytes, for
    /// `crate::prompt_mode_reset::write_rewritten_output`, and the
    /// notifications.
    pub(super) fn observe_terminal_output_rewriting_titles<'a>(
        &self,
        titles: &mut crate::terminal_title::TitleTracker,
        bytes: &'a [u8],
    ) -> (Cow<'a, [u8]>, Vec<crate::terminal_metadata::TerminalNotification>) {
        let mut metadata =
            self.terminal_metadata.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        if !bytes.is_empty() {
            metadata.activity.note_output(crate::workspace_registry::unix_epoch_ms().unwrap_or(0));
        }
        let rewritten = metadata.observe_output_rewriting_titles(titles, bytes);
        (rewritten, self.after_observed_output(metadata, bytes))
    }

    fn after_observed_output(
        &self,
        mut metadata: std::sync::MutexGuard<'_, crate::terminal_metadata::TerminalMetadata>,
        bytes: &[u8],
    ) -> Vec<crate::terminal_metadata::TerminalNotification> {
        if self.tail_pin.feed(bytes)
            && let Some(mux) = self.mux.upgrade()
        {
            mux.queue_terminal_tail(self.event_surface_id);
        }
        // Mark and wake: the ports pass reads the screen later, off the reader.
        if !bytes.is_empty()
            && self.port_mark.mark()
            && let Some(mux) = self.mux.upgrade()
        {
            mux.queue_terminal_ports(self.event_surface_id);
        }
        metadata.take_admitted_notifications(Instant::now())
    }

    /// Applies the OSC 133 marks of the output just written to `term`. With
    /// `recording` [`Off`](crate::shell_history::Recording::Off) (the
    /// default) marks are dropped, any running command and the last one are
    /// forgotten, and nothing is read from the screen for history (the
    /// resume offer still reads a started command's program word, in memory
    /// only: [`Self::note_started_program`]); with `LastCommand` the
    /// tracker keeps its newest command and returns none. The command line
    /// comes from Ghostty's semantic input cells, so a command typed before
    /// recording turned on is still read whole at `C`. It also notes whether
    /// a running command set the terminal up for interactive use
    /// (`terminal-activity-v1` `in_use`), recording or not.
    pub(super) fn observe_shell_marks(
        &self,
        term: &mut Terminal,
        recording: impl FnOnce() -> crate::shell_history::Recording,
    ) -> Vec<crate::shell_history::FinishedCommand> {
        use crate::shell_history::Recording;
        let marks = {
            let mut metadata =
                self.terminal_metadata.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
            // The modes after this output: a running command that took the
            // terminal for interaction is `in_use`, not `running`.
            metadata.observe_modes(|| crate::terminal_activity::terminal_modes(term));
            metadata.take_shell_marks()
        };
        if marks.is_empty() {
            return Vec::new();
        }
        self.note_started_program(term, &marks);
        let mut tracker =
            self.command_tracker.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        let recording = recording();
        if recording == Recording::Off {
            tracker.reset();
            return Vec::new();
        }
        let mut screen = crate::shell_history::TerminalCommandScreen(term);
        let now_ms = crate::workspace_registry::unix_epoch_ms().unwrap_or(0);
        let finished: Vec<_> =
            marks.into_iter().filter_map(|mark| tracker.apply(mark, now_ms, &mut screen)).collect();
        if recording == Recording::History { finished } else { Vec::new() }
    }

    /// A command started (OSC 133 `C`) while the daemon offers agent hooks:
    /// keep its program word for the mux's publisher
    /// (mux/agent_resume_offer.rs), whatever the history recording is.
    fn note_started_program(&self, term: &mut Terminal, marks: &[crate::shell_history::ShellMark]) {
        use crate::shell_history::{CommandScreen as _, ShellMark, TerminalCommandScreen};
        if !marks.contains(&ShellMark::CommandStart)
            || !crate::mux::program_resume::agent_resume_offers_enabled()
        {
            return;
        }
        let Some(program) = TerminalCommandScreen(term)
            .input_text()
            .and_then(|line| crate::mux::program_resume::program_word(&line))
        else {
            return;
        };
        self.terminal_metadata
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .note_started_program(program);
    }

    /// The newest finished command the tracker kept, if any.
    pub(super) fn last_finished_command(&self) -> Option<crate::shell_history::FinishedCommand> {
        self.command_tracker
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .last()
            .cloned()
    }

    /// The command a park keeps: the running one, else the newest finished one.
    pub(super) fn kept_command(&self) -> Option<crate::shell_history::FinishedCommand> {
        let now_ms = crate::workspace_registry::unix_epoch_ms().unwrap_or(0);
        self.command_tracker.lock().unwrap_or_else(std::sync::PoisonError::into_inner).kept(now_ms)
    }

    pub(super) fn terminal_osc_progress(&self) -> String {
        self.terminal_metadata
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .osc_progress()
            .to_string()
    }

    pub(super) fn begin_terminal_journal_update(&self) -> Option<TerminalJournalUpdateGuard<'_>> {
        let _gate =
            self.journal_capture_gate.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        if !self.journal_capture_open.load(Ordering::Acquire) {
            return None;
        }
        let reserved = self.journal_capture_reserved.swap(true, Ordering::AcqRel);
        debug_assert!(!reserved, "terminal journal reads must not overlap");
        Some(TerminalJournalUpdateGuard { owner: self })
    }

    pub(super) fn close_terminal_journal_capture_when_idle(&self, deadline: Instant) -> bool {
        let mut gate =
            self.journal_capture_gate.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        let active_deadline = deadline + Duration::from_secs(2);
        loop {
            if !self.journal_capture_reserved.load(Ordering::Acquire)
                && self.journal_capture_epoch.load(Ordering::Acquire) & 1 == 0
            {
                self.journal_capture_open.store(false, Ordering::Release);
                return false;
            }
            if Instant::now() >= deadline {
                if !self.journal_capture_active.load(Ordering::Acquire) {
                    // A read is still blocked or has not started terminal
                    // mutation. Revoke its reservation. The reader checks the
                    // gate before parsing and exits without changing state.
                    self.journal_capture_open.store(false, Ordering::Release);
                    return false;
                }
                let remaining = active_deadline.saturating_duration_since(Instant::now());
                if remaining.is_zero() {
                    // Keep shutdown bounded if a source-owned parser or
                    // callback violates the active-update time contract. The
                    // closed gate prevents a late journal insert after the
                    // final barrier, and the daemon is already stopping.
                    self.journal_capture_open.store(false, Ordering::Release);
                    eprintln!(
                        "cmux-tui: active terminal journal update exceeded shutdown grace; closing capture and recording an output gap"
                    );
                    return true;
                }
                let (next, _) = self.journal_capture_idle.wait_timeout(gate, remaining).unwrap();
                gate = next;
            } else {
                let remaining = deadline.saturating_duration_since(Instant::now());
                let (next, _) = self.journal_capture_idle.wait_timeout(gate, remaining).unwrap();
                gate = next;
            }
        }
    }
}

/// Content runtime shared by every view placement of one terminal.
///
/// A [`PtySurface`] is a lightweight placement carrying tab-local metadata.
/// This object owns the process, terminal emulator, ordered input/output, and
/// canonical geometry. Keeping the two identities distinct makes a terminal
/// projectable into any number of panes without cloning its PTY or VT state.
///
/// Lock order (outer first): `Mux::state` -> `kitty_limits_request` ->
/// `geometry` -> local output parser (direct PTYs only) -> `term` ->
/// `runtime` -> `kitty_graphics_limits` -> `taps` ->
/// leaf locks (`render`, `title`, `mouse_encoders`, `last_attach_colors`,
/// `Mux::default_colors`, ...). These locks carry the ranks
/// `LockRank::{MuxState, KittyLimitsRequest, Geometry, Terminal, Runtime,
/// KittyLimits, AttachTaps, Leaf}`
/// (crate::lock_rank; `Mux::state` through `StateMutex`, the others as
/// [`RankedMutex`]): in debug and test builds a blocking acquisition at a rank
/// equal to or before one the thread holds panics and names both locks;
/// release builds compile the check out. Mux code holds `Mux::state` while it reads
/// `geometry` (`Surface::size`), and a resize holds `geometry` while it takes
/// `term`. So no path may call a mux method that takes `Mux::state` (every
/// `emit_terminal_*`, `mark_output_dirty`) while it holds `term` or
/// `geometry`: collect the event under the lock, release it, then emit.
/// Parser callbacks run inside `vt_write` under `term`, so they only record
/// flags or counters that the reader publishes after it unlocks.
pub struct PtyTerminalRuntime {
    pub(super) event_surface_id: SurfaceId,
    /// Stable public content identity. This belongs to the terminal runtime,
    /// while `SurfaceMeta::resource_identity` belongs to one view placement.
    pub(super) terminal_public_id: Option<Arc<TerminalPublicId>>,
    pub(super) journal_generation: Arc<str>,
    /// This terminal's handle on its output store log (record_output).
    pub(super) output_log: crate::output_store::OutputLogCache,
    /// Legacy terminal hosts remain attachable, but cannot source-fence
    /// output at daemon shutdown and therefore never enter journal capture.
    pub(super) journal_capture_supported: bool,
    /// Shared read/parser state for a direct PTY. A geometry transaction drains
    /// its queued bytes before TIOCSWINSZ, using the reader's normalizer and
    /// observer path. Holder streams and byte backends are not direct PTYs.
    #[cfg(unix)]
    pub(super) local_output: Option<Arc<Mutex<local_output::LocalOutput>>>,
    /// Even while the emulator and terminal journal agree, odd while one
    /// output frame has updated one side but not yet reached the other.
    pub(super) journal_capture_epoch: AtomicU64,
    pub(super) journal_capture_gate: Mutex<()>,
    pub(super) journal_capture_idle: Condvar,
    pub(super) journal_capture_open: AtomicBool,
    pub(super) journal_capture_reserved: AtomicBool,
    pub(super) journal_capture_active: AtomicBool,
    /// Owned reader join fence. Shutdown gives this reader a bounded drain
    /// interval, then closes journal capture before it inserts the final
    /// journal barrier.
    pub(super) reader_thread: Mutex<Option<std::thread::JoinHandle<()>>>,
    /// The reader let go of its first thread's handle when it parked (a
    /// quiet holder terminal): that thread has ended, and an unjoined
    /// handle keeps its whole stack mapped for as long as the tab lives.
    /// Shutdown then waits on `reader_completion` alone.
    pub(super) reader_detached: AtomicBool,
    pub(super) reader_completion: Arc<ReaderCompletion>,
    /// Owned child-reaper join fence. Shutdown uses the same bounded deadline
    /// as the reader so the child wait cannot outlive terminal teardown.
    pub(super) reaper_thread: Mutex<Option<std::thread::JoinHandle<()>>>,
    pub(super) reaper_completion: Arc<ReaderCompletion>,
    pub(super) term: TerminalMirror,
    pub(super) stream_progress: Box<TerminalStreamProgress>,
    /// Generic metadata parsed from raw PTY output. This field has no agent
    /// or roster knowledge, so userland plugins can consume it through the
    /// resource API without moving detection policy into core.
    pub(super) terminal_metadata: Mutex<crate::terminal_metadata::TerminalMetadata>,
    /// The last line of a pinned terminal (`terminal-tail-pin-v1`); idle
    /// unless the terminal is pinned.
    pub(crate) tail_pin: crate::terminal_tail::TailPinSlot,
    /// Set when the terminal printed since the last ports pass
    /// (`mux/terminal_port_watch.rs`); the reader only sets it.
    pub(crate) port_mark: crate::mux::PortMark,
    /// What the daemon last saw of the foreground job, for a hookless
    /// agent CLI's session (`mux/hookless_agent.rs`); idle until the
    /// terminal publishes.
    pub(crate) hookless_probe: Mutex<crate::mux::HooklessProbe>,
    /// OSC 133 command tracking (`terminal-command-history-v1`); idle unless
    /// the daemon records terminal commands.
    pub(super) command_tracker: Mutex<crate::shell_history::CommandTracker>,
    pub(super) mouse_encoders: RankedMutex<Box<MouseEncoders>>,
    pub(super) runtime: RankedMutex<PtyRuntime>,
    /// A local PTY's paste pacer (`paste_pacing`): taken before `runtime`, never while holding it.
    pub(super) paste_pacer: Mutex<crate::paste_pacing::PastePacer>,
    /// Explicit lifecycle authority for this process. Session content may
    /// survive a daemon replacement through a durable host; daemon-owned
    /// auxiliaries must terminate with the backend that created them.
    pub(super) lifetime: PtyLifetime,
    pub(super) supports_clear_history_key_fallback: AtomicBool,
    pub(super) host_identity: Option<crate::terminal_host_runtime::TerminalHostIdentity>,
    #[cfg(any(unix, windows))]
    pub(super) pending_host_binding: Mutex<Option<crate::mux::PendingTerminalHostBinding>>,
    #[cfg(any(unix, windows))]
    pub(super) host_exit_record_path: Option<PathBuf>,
    /// The child's process id, with the terminal's seat among the session's
    /// terminals (`terminal_seat`).
    pub(super) pid: crate::diagnostics::TerminalSeat,
    pub(super) command: Vec<String>,
    pub(super) cwd: Option<String>,
    /// How this incarnation ended, with its provenance (process end versus
    /// host loss); see [`TerminalEnd`].
    pub(super) exit: Mutex<Option<TerminalEnd>>,
    pub(super) local_pty_drained: AtomicBool,
    pub(super) exit_notified: AtomicBool,
    pub(super) dead: AtomicBool,
    /// The daemon is intentionally dropping its compatibility proxy while
    /// leaving the terminal host alive for a later daemon to adopt.
    pub(super) owner_detaching: AtomicBool,
    /// The user asked to recover a terminal whose host link failed
    /// (`restart-tab` on a `failed` tab): its host was ended, so the
    /// reconnect loop stops its wait and retries at once.
    pub(super) recover_requested: AtomicBool,
    /// The wait of this terminal's reader for the PTY fence of its dead
    /// host, before it starts the replacement host. Each place that sets
    /// `owner_detaching` cancels it ([`Self::cancel_host_fence_wait`]).
    #[cfg(unix)]
    pub(super) host_fence_wait: crate::terminal_host_runtime::PtyFenceWait,
    /// The host socket ended without a sequenced Exit. Closing this proxy
    /// must retain the host record so a fresh snapshot can recover it.
    pub(super) host_connection_state: AtomicU8,
    /// Why this terminal runs in the daemon process although terminal hosts
    /// are on (cx-ko2e); unset for a hosted terminal and for every terminal
    /// where hosts are off. Set before the surface is published.
    pub(super) host_fallback: std::sync::OnceLock<TerminalHostFallback>,
    /// Set when output arrived since the last render; cleared by the
    /// frontend when it draws.
    pub(super) dirty: AtomicBool,
    pub(super) title: RankedMutex<String>,
    pub(super) pwd: Mutex<Option<String>>,
    pub(super) published_directory: Mutex<PublishedDirectory>,
    pub(super) directory_pending: AtomicBool,
    /// A shell has reported a directory at least once; only then is a later
    /// absent report a clear rather than the still-unreported launch directory.
    pub(super) directory_reported: AtomicBool,
    pub(super) geometry: RankedMutex<PtyGeometry>,
    /// The Kitty limits this surface last committed. Ranked between the
    /// runtime and the attach taps: a request reads it under the runtime,
    /// and a commit holds it with the terminal while it resynchronizes taps.
    pub(super) kitty_graphics_limits: Box<RankedMutex<KittyGraphicsLimits>>,
    /// Serializes Kitty limits requests for this surface. A request waits
    /// for the host's acknowledgement without the runtime lock (the
    /// reconnecting reader needs that lock), so this keeps a slower request
    /// from committing its limits after a newer one.
    pub(super) kitty_limits_request: RankedMutex<()>,
    #[cfg(test)]
    pub(super) geometry_test_hook: Mutex<Option<PtyGeometryTestHook>>,
    #[cfg(test)]
    pub(super) deferred_cell_pixel_ack_test_hook: Mutex<Option<DeferredCellPixelAckTestHook>>,
    #[cfg(test)]
    pub(super) test_master_control: Option<Arc<TestMasterPtyControl>>,
    #[cfg(test)]
    pub(super) vt_replay_builds: AtomicUsize,
    pub(super) mux: Weak<Mux>,
    /// Live output subscribers (attach streams). Guarded by the terminal
    /// lock ordering: the reader thread broadcasts while holding the
    /// terminal lock, and [`Surface::attach_stream`] registers taps under
    /// the same lock, so a subscriber sees exactly the bytes applied
    /// after its replay snapshot — no gap, no duplication.
    pub(super) taps: RankedMutex<Vec<AttachTap>>,
    /// A PTY color mutation awaiting bounded attach-stream fan-out.
    pub(super) attach_colors_pending: AtomicBool,
    /// A reset or cursor-semantic transition requires reapplying equal state:
    /// byte frontends may reset palettes or switch per-screen cursor storage
    /// even when the final effective values compare equal.
    pub(super) attach_colors_force_pending: AtomicBool,
    /// Published byte offset and grid generation for snapshot viewers.
    pub(super) snapshot_position: snapshot_attach::SnapshotStreamPosition,
    /// Last effective color state emitted to attach streams. This suppresses
    /// repeated OSC sets that advance Ghostty's revision without changing the
    /// frontend-visible state.
    pub(super) last_attach_colors: RankedMutex<Option<Box<TerminalColors>>>,
    /// Single consume-once Ghostty render state shared by the local TUI and
    /// every protocol-v7 render attachment.
    pub(super) render: Arc<RankedMutex<RenderHub>>,
    pub(super) render_generation: AtomicU64,
    pub(super) frame_requests: frame_producer::FrameRequests,
    /// The view a key may skip its sizing note for, published by the terminal's sizing entry (R-DAEMON-STATE stage
    /// S1, `mux::sizing_fast_path`); shared by every view of the terminal.
    pub(super) sizing_fast_path: crate::mux::sizing_fast_path::SizingFastPathSlot,
    /// The terminal's input port: on the input lane, interactive input to a hosted terminal goes through it
    /// (R-DAEMON-STATE stage S1 step 6, `surface::input_port`).
    #[cfg(any(unix, windows))]
    pub(super) input_port: input_port::InputPort,
    /// Where the port writes: the current host connection, the exited final screen, or `None` (not hosted).
    /// Published by [`Self::replace_runtime`] and the constructors, so the port never takes the runtime lock.
    #[cfg(any(unix, windows))]
    pub(super) input_route: arc_swap::ArcSwapOption<input_port::InputRoute>,
    #[cfg(test)]
    pub(super) frame_producer_before_upgrade: FrameProducerTestHook,
}

pub(crate) struct TerminalJournalGap {
    pub(crate) terminal_id: Arc<TerminalPublicId>,
    pub(crate) generation: Arc<str>,
    pub(crate) reason: &'static str,
}

pub(super) enum PtyRuntime {
    Local {
        writer: Box<dyn Write + Send>,
        master: Option<Box<dyn MasterPty + Send>>,
        killer: Box<dyn ChildKiller + Send>,
        /// The holder runs this terminal's shell (`holder_runtime`): a
        /// daemon shutdown detaches instead of killing it.
        #[cfg(unix)]
        holder: Option<Arc<crate::holder_runtime::HolderTerminal>>,
    },
    #[cfg(any(unix, windows))]
    Hosted(Box<crate::terminal_host_runtime::HostAttachment>),
    #[cfg(any(unix, windows))]
    ExitedHosted,
}

/// Owns a freshly spawned PTY child until the child reaper has taken over.
///
/// `portable_pty::Child` does not stop or reap a process when its handle is
/// dropped. Startup performs several fallible operations after spawning, so a
/// guard keeps every error path terminating and reaping the child. The guard
/// moves into the reaper closure; if thread creation fails, dropping that
/// closure runs this cleanup instead.
pub(super) struct PtyChildStartupGuard {
    child: Box<dyn cmux_pty::Child + Send + Sync>,
    reaped: bool,
}

impl PtyChildStartupGuard {
    pub(super) fn new(child: Box<dyn cmux_pty::Child + Send + Sync>) -> Self {
        Self { child, reaped: false }
    }

    pub(super) fn process_id(&self) -> Option<u32> {
        self.child.process_id()
    }

    pub(super) fn clone_killer(&self) -> Box<dyn ChildKiller + Send + Sync> {
        self.child.clone_killer()
    }

    pub(super) fn wait_for_exit(&mut self) -> TerminalExit {
        let (exit, reaped) = wait_for_native_child_status_with_reap_result(self.child.as_mut());
        self.reaped = reaped;
        exit
    }
}

impl Drop for PtyChildStartupGuard {
    fn drop(&mut self) {
        if self.reaped {
            return;
        }
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}
