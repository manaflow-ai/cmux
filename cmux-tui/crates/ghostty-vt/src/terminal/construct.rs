//! The terminal's constructors: a new terminal, and one restored from another
//! terminal's GHOSTSNP READY snapshot (the iOS grid parity check reads the
//! phone surface's cells this way).

use super::*;

impl Terminal {
    /// The terminal a GHOSTSNP snapshot's READY prefix describes (a COMPLETE
    /// snapshot restores its READY part): its grid, screens, styles, modes
    /// and the program's color overrides. The defaults (palette, colors) are
    /// this terminal's own, as on any restore: set them after. Used to read
    /// another terminal's cells, e.g. the phone's surface's
    /// (`ghostty_surface_encode_snapshot`) in the iOS grid parity check.
    pub fn restore_snapshot_ready(
        snapshot: &[u8],
        max_scrollback: usize,
        callbacks: Callbacks,
    ) -> Result<Self> {
        kitty::install_png_decoder()?;
        let mut decoder: sys::GhosttySnapshotDecoder = ptr::null_mut();
        // SAFETY: `snapshot` outlives the decoder, freed below.
        check(unsafe {
            sys::ghostty_snapshot_decoder_new_buf(
                ptr::null(),
                &mut decoder,
                snapshot.as_ptr(),
                snapshot.len(),
            )
        })?;
        let mut raw: sys::GhosttyTerminal = ptr::null_mut();
        // SAFETY: the decoder is live; on success the terminal is ours.
        let result = unsafe { sys::ghostty_snapshot_decoder_ready(decoder, &mut raw) };
        // SAFETY: freeing the decoder leaves the READY terminal usable (snapshot.h).
        unsafe { sys::ghostty_snapshot_decoder_free(decoder) };
        check(result)?;
        let mut cols = 0u16;
        let mut rows = 0u16;
        // SAFETY: COLS and ROWS are u16 (terminal.h); the terminal is live.
        unsafe {
            sys::ghostty_terminal_get(
                raw,
                sys::GHOSTTY_TERMINAL_DATA_COLS,
                (&mut cols as *mut u16).cast(),
            );
            sys::ghostty_terminal_get(
                raw,
                sys::GHOSTTY_TERMINAL_DATA_ROWS,
                (&mut rows as *mut u16).cast(),
            );
        }
        Self::wrap(raw, cols, rows, max_scrollback, callbacks)
    }

    pub fn new(cols: u16, rows: u16, max_scrollback: usize, callbacks: Callbacks) -> Result<Self> {
        kitty::install_png_decoder()?;
        let mut raw: sys::GhosttyTerminal = ptr::null_mut();
        check(unsafe {
            sys::ghostty_terminal_new(ptr::null(), &mut raw, cols.max(1), rows.max(1))
        })?;
        Self::wrap(raw, cols, rows, max_scrollback, callbacks)
    }

    /// Configures a new or restored terminal and takes ownership of it (it is
    /// freed on an error).
    fn wrap(
        raw: sys::GhosttyTerminal,
        cols: u16,
        rows: u16,
        max_scrollback: usize,
        callbacks: Callbacks,
    ) -> Result<Self> {
        let mouse_mode_probe = match MouseModeProbe::new() {
            Ok(probe) => probe,
            Err(error) => {
                unsafe { sys::ghostty_terminal_free(raw) };
                return Err(error);
            }
        };
        // The scrollback limit is retained storage in bytes (Ghostty's page
        // budget), not a line count. Snapshots need the continuation of an
        // unfinished escape sequence, so tracking is on from the first byte.
        let configured = check(unsafe {
            sys::ghostty_terminal_set(
                raw,
                sys::GHOSTTY_TERMINAL_OPT_SCROLLBACK_MAX_BYTES,
                (&max_scrollback as *const usize).cast(),
            )
        })
        .and_then(|()| {
            let limit = SNAPSHOT_CONTINUATION_MAX_BYTES;
            check(unsafe {
                sys::ghostty_terminal_set(
                    raw,
                    sys::GHOSTTY_TERMINAL_OPT_CONTINUATION_MAX_BYTES,
                    (&limit as *const usize).cast(),
                )
            })
        });
        if let Err(error) = configured {
            unsafe { sys::ghostty_terminal_free(raw) };
            return Err(error);
        }
        if let Err(error) = configure_kitty_graphics(raw) {
            unsafe { sys::ghostty_terminal_free(raw) };
            return Err(error);
        }
        // Grapheme clustering (DEC mode 2027) defaults on, as Ghostty's
        // `grapheme-width-method = unicode` default sets it in every viewer
        // that loads a Ghostty config. With it off here the host grid and the
        // viewers disagree on emoji widths, so cursors and reflow drift apart.
        let grapheme_default = sys::GhosttyTerminalModeConfig {
            mode: sys::ghostty_mode_new(2027, false),
            value: true,
        };
        if let Err(error) = check(unsafe {
            sys::ghostty_terminal_set(
                raw,
                sys::GHOSTTY_TERMINAL_OPT_MODE_DEFAULT,
                (&grapheme_default as *const sys::GhosttyTerminalModeConfig).cast(),
            )
        }) {
            unsafe { sys::ghostty_terminal_free(raw) };
            return Err(error);
        }
        // A resize's prompt clear (OSC 133 redraw=1) waits for the shell's
        // next byte and runs only if the grid then differs from the grid
        // the shell drew at. A bounce (34 -> 35 -> 34 columns) whose
        // SIGWINCHes the shell reads as one keeps its prompt: zsh redraws
        // nothing for an unchanged size, so an immediate clear left a new
        // pane empty (close-then-type P0). The host and the daemon's
        // mirror get the same bytes and resizes, so both stay the same.
        let prompt_clear_waits = true;
        if let Err(error) = check(unsafe {
            sys::ghostty_terminal_set(
                raw,
                sys::GHOSTTY_TERMINAL_OPT_PROMPT_REDRAW_WAITS_FOR_SHELL,
                (&prompt_clear_waits as *const bool).cast(),
            )
        }) {
            unsafe { sys::ghostty_terminal_free(raw) };
            return Err(error);
        }

        let mut term = Terminal {
            raw,
            instance_id: NEXT_TERMINAL_ID.fetch_add(1, Ordering::Relaxed),
            history_epoch: NEXT_HISTORY_EPOCH.fetch_add(1, Ordering::Relaxed),
            history_anchor: ptr::null_mut(),
            mouse_mode_revision: 0,
            kitty_inflight: Box::new(KittyInFlightTracker::default()),
            kitty_replay_pixel_cache: Box::default(),
            mouse_mode_bits: 0,
            mouse_mode_signature: MouseModeSignature::default(),
            mouse_mode_probe,
            active_mouse_format: MouseWireFormat::default(),
            mouse_mode_change_detector: MouseModeChangeDetector::default(),
            vt_boundary: VtBoundaryTracker::default(),
            prompt_semantic: PromptSemanticTracker::default(),
            hooks: Box::new(callbacks::Hooks::new(callbacks, cols.max(1), rows.max(1))),
            cursor_override: CursorOverrideTracker::default(),
            palette_override: Box::default(),
            color_overrides: ColorOverrideTracker::default(),
            c1_normalizer: C1Normalizer::default(),
            history_markers: Default::default(),
            empty_kitty_probe_filter: EmptyKittyProbeFilter,
            prompt_clear_may_wait: false,
        };
        // SAFETY: `hooks` is heap-pinned for the terminal's lifetime and
        // Drop uninstalls the trampolines before the Box is freed.
        unsafe { callbacks::install(raw, &mut term.hooks) };
        term.mouse_mode_bits = term.current_mouse_mode_bits();
        term.mouse_mode_signature = term.mouse_mode_probe.signature(term.raw);
        Ok(term)
    }
}
