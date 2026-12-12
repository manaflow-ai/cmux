//! Atomic terminal attachment, GHOSTSNP snapshot workers, sizing transitions, paste/key I/O,
//! scrollback, clear-history, and default color broadcasting for `TerminalManager`.

use crate::colors::DefaultColors;
use crate::manager::{
    ManagedTerminal, SessionInner, TerminalManager, broadcast_tap_frame, flush_pty_replies,
    lock_unpoison,
};
use crate::replay::{
    ClearHistoryOutcome, IdleDigestData, ProtocolKeyInput, ScreenDigestData, ScrollbackPage,
    SnapshotBundle, VT_REPLAY_MAX_BYTES, VtReplayBundle,
};
use crate::sizing::{
    SizingClientIdentity, SizingMutationOutcome, TerminalGridSize, TerminalSizingPolicy,
    TerminalSizingState,
};
use crate::tap::{AttachFrame, AttachTap, AttachTapConfig, AttachTapReceiver, SnapshotGate};
use cmuxd_proto::TerminalId;
use std::io;
use std::sync::Arc;
use std::sync::atomic::Ordering;
use std::time::Duration;

/// Broadcast whenever a terminal's shared sizing state changes (`size-state` wire event).
#[derive(Debug, Clone)]
pub struct TerminalSizeStateEvent {
    pub terminal_id: TerminalId,
    pub state: TerminalSizingState,
}

/// Handle returned by `TerminalManager::attach_byte_stream`.
pub struct ByteAttachHandle {
    pub replay: VtReplayBundle,
    pub stream_offset: u64,
    pub receiver: AttachTapReceiver,
    pub lease: String,
    pub participant: String,
    pub size_state: TerminalSizingState,
    pub exited: bool,
}

/// Handle returned by `TerminalManager::attach_snapshot_stream`.
pub struct SnapshotAttachHandle {
    pub initial: SnapshotBundle,
    pub receiver: AttachTapReceiver,
    pub gate: SnapshotGate,
    pub lease: String,
    pub participant: String,
    pub size_state: TerminalSizingState,
    pub exited: bool,
}

impl TerminalManager {
    /// Atomically apply optional `initial_size`, capture a bounded VT replay, and register a
    /// byte-mode `AttachTap` under the exact same `screen` lock hold.
    pub fn attach_byte_stream(
        &self,
        id: &TerminalId,
        identity: &SizingClientIdentity,
        initial_size: Option<(u16, u16)>,
        resumes_pending_sequence: bool,
    ) -> io::Result<ByteAttachHandle> {
        let sess = self.get(id)?;
        let (lease, participant, new_grid, state_changed, size_state) =
            lock_unpoison(&sess.inner.sizing).attach_view(identity, initial_size);
        if let Some(grid) = new_grid {
            let (cw, ch) = *lock_unpoison(&sess.inner.cell_px);
            let _ = self.commit_geometry(id, &sess.inner, grid.cols, grid.rows, cw, ch);
        }
        if state_changed {
            self.emit_size_state(id, &size_state);
        }

        let defaults = *lock_unpoison(&self.default_colors);
        let (replay, stream_offset, receiver, exited) = {
            let mut scr = lock_unpoison(&sess.inner.screen);
            let exited = !sess.inner.alive.load(Ordering::Acquire);
            let replay = scr
                .vt_replay_bundle(VT_REPLAY_MAX_BYTES, defaults)
                .map_err(io::Error::other)?;
            let (_, stream_offset) = sess.inner.position.load();
            let (tap, rx) = AttachTap::pair(AttachTapConfig::byte_replay(resumes_pending_sequence));
            if exited {
                tap.try_send(AttachFrame::Exited);
            } else {
                let mut taps = lock_unpoison(&sess.inner.taps);
                if taps.is_empty() {
                    let live = scr.terminal_colors(defaults, false);
                    *lock_unpoison(&sess.inner.last_attach_colors) = Some(live);
                }
                taps.push(tap);
            }
            (replay, stream_offset, rx, exited)
        };

        Ok(ByteAttachHandle {
            replay,
            stream_offset,
            receiver,
            lease,
            participant,
            size_state,
            exited,
        })
    }

    /// Atomically apply optional `initial_size`, encode a COMPLETE GHOSTSNP snapshot, and
    /// register a snapshot-mode `AttachTap` under the exact same `screen` lock hold.
    pub fn attach_snapshot_stream(
        &self,
        id: &TerminalId,
        identity: &SizingClientIdentity,
        initial_size: Option<(u16, u16)>,
        local_history: bool,
        viewer_backlog_bytes: Option<usize>,
    ) -> io::Result<SnapshotAttachHandle> {
        let sess = self.get(id)?;
        let (lease, participant, new_grid, state_changed, size_state) =
            lock_unpoison(&sess.inner.sizing).attach_view(identity, initial_size);
        if let Some(grid) = new_grid {
            let (cw, ch) = *lock_unpoison(&sess.inner.cell_px);
            let _ = self.commit_geometry(id, &sess.inner, grid.cols, grid.rows, cw, ch);
        }
        if state_changed {
            self.emit_size_state(id, &size_state);
        }

        let defaults = *lock_unpoison(&self.default_colors);
        let (initial, receiver, exited) = {
            let scr = lock_unpoison(&sess.inner.screen);
            let exited = !sess.inner.alive.load(Ordering::Acquire);
            let (generation, off) = sess.inner.position.load();
            let bundle = scr
                .encode_snapshot_complete(generation, off, defaults)
                .map_err(io::Error::other)?;
            let (tap, rx) = AttachTap::pair(AttachTapConfig::snapshot(
                local_history,
                viewer_backlog_bytes,
            ));
            if exited {
                tap.try_send(AttachFrame::Exited);
            } else {
                let mut taps = lock_unpoison(&sess.inner.taps);
                if taps.is_empty() {
                    let live = scr.terminal_colors(defaults, false);
                    *lock_unpoison(&sess.inner.last_attach_colors) = Some(live);
                }
                taps.push(tap);
            }
            (bundle, rx, exited)
        };

        Ok(SnapshotAttachHandle {
            initial,
            receiver,
            gate: SnapshotGate::new(),
            lease,
            participant,
            size_state,
            exited,
        })
    }

    /// Encode a fresh COMPLETE snapshot for a snapshot viewer under the `screen` lock and
    /// atomically clear its `needs_snapshot` flag (`defer_snapshot_locked` if continuation > 1 MiB).
    pub fn take_snapshot_for_receiver(
        &self,
        id: &TerminalId,
        receiver: &AttachTapReceiver,
    ) -> io::Result<Option<SnapshotBundle>> {
        let sess = self.get(id)?;
        let defaults = *lock_unpoison(&self.default_colors);
        let scr = lock_unpoison(&sess.inner.screen);
        let (generation, off) = sess.inner.position.load();
        match scr.encode_snapshot_complete(generation, off, defaults) {
            Ok(bundle) => {
                receiver.finish_snapshot_locked();
                Ok(Some(bundle))
            }
            Err(_) => {
                receiver.defer_snapshot_locked();
                Ok(None)
            }
        }
    }

    /// Compute the idle digest only if the terminal's `(generation, offset)` still matches the
    /// viewer's published stream position.
    pub fn compute_idle_digest_if_at(
        &self,
        id: &TerminalId,
        expected_generation: u64,
        expected_offset: u64,
    ) -> Option<IdleDigestData> {
        let sess = self.get(id).ok()?;
        let scr = lock_unpoison(&sess.inner.screen);
        let (generation, off) = sess.inner.position.load();
        if generation != expected_generation || off != expected_offset {
            return None;
        }
        scr.compute_idle_digest(generation, off)
    }

    pub fn screen_digest(&self, id: &TerminalId) -> io::Result<Option<ScreenDigestData>> {
        let sess = self.get(id)?;
        Ok(lock_unpoison(&sess.inner.screen).screen_digest())
    }

    pub fn detach_view(&self, id: &TerminalId, lease: &str) -> io::Result<SizingMutationOutcome> {
        let sess = self.get(id)?;
        let outcome = lock_unpoison(&sess.inner.sizing).detach_lease(lease);
        self.apply_sizing_grid(id, &sess.inner, &outcome);
        Ok(outcome)
    }

    pub fn resize_attached_view(
        &self,
        id: &TerminalId,
        lease: &str,
        cols: u16,
        rows: u16,
    ) -> io::Result<SizingMutationOutcome> {
        let sess = self.get(id)?;
        let outcome = lock_unpoison(&sess.inner.sizing).resize_lease(lease, cols, rows);
        self.apply_sizing_grid(id, &sess.inner, &outcome);
        Ok(outcome)
    }

    pub fn resize_surface_for_client(
        &self,
        id: &TerminalId,
        client_id: u64,
        cols: u16,
        rows: u16,
    ) -> io::Result<SizingMutationOutcome> {
        let sess = self.get(id)?;
        let outcome = lock_unpoison(&sess.inner.sizing).resize_direct(client_id, cols, rows);
        self.apply_sizing_grid(id, &sess.inner, &outcome);
        Ok(outcome)
    }

    pub fn release_attached_view_size(
        &self,
        id: &TerminalId,
        lease: &str,
    ) -> io::Result<SizingMutationOutcome> {
        let sess = self.get(id)?;
        let outcome = lock_unpoison(&sess.inner.sizing).release_lease_size(lease);
        self.apply_sizing_grid(id, &sess.inner, &outcome);
        Ok(outcome)
    }

    pub fn release_surface_size(
        &self,
        id: &TerminalId,
        client_id: u64,
    ) -> io::Result<SizingMutationOutcome> {
        let sess = self.get(id)?;
        let outcome = lock_unpoison(&sess.inner.sizing).release_client_size(client_id);
        self.apply_sizing_grid(id, &sess.inner, &outcome);
        Ok(outcome)
    }

    pub fn set_client_sizing(
        &self,
        id: &TerminalId,
        client_id: u64,
        enabled: bool,
        exclusive: bool,
    ) -> Result<SizingMutationOutcome, String> {
        let sess = self.get(id).map_err(|e| e.to_string())?;
        let outcome =
            lock_unpoison(&sess.inner.sizing).set_client_sizing(client_id, enabled, exclusive)?;
        self.apply_sizing_grid(id, &sess.inner, &outcome);
        Ok(outcome)
    }

    pub fn set_size_counts(
        &self,
        id: &TerminalId,
        lease: Option<&str>,
        participant: Option<&str>,
        client_id: u64,
        counts: Option<bool>,
    ) -> io::Result<SizingMutationOutcome> {
        let sess = self.get(id)?;
        let outcome = lock_unpoison(&sess.inner.sizing).set_size_counts(
            lease,
            participant,
            client_id,
            counts,
        );
        self.apply_sizing_grid(id, &sess.inner, &outcome);
        Ok(outcome)
    }

    pub fn set_size_policy(
        &self,
        id: &TerminalId,
        policy: Option<TerminalSizingPolicy>,
    ) -> io::Result<SizingMutationOutcome> {
        let sess = self.get(id)?;
        let outcome = lock_unpoison(&sess.inner.sizing).set_policy(policy);
        self.apply_sizing_grid(id, &sess.inner, &outcome);
        Ok(outcome)
    }

    pub fn get_size_state(
        &self,
        id: &TerminalId,
        client_id: u64,
    ) -> io::Result<(TerminalSizingState, Option<String>)> {
        let sess = self.get(id)?;
        let sz = lock_unpoison(&sess.inner.sizing);
        let self_p = sz.participant_for_client(client_id).map(ToOwned::to_owned);
        Ok((sz.current_state(), self_p))
    }

    pub fn note_size_activity(
        &self,
        id: &TerminalId,
        client_id: u64,
    ) -> io::Result<Option<SizingMutationOutcome>> {
        let sess = self.get(id)?;
        let outcome = lock_unpoison(&sess.inner.sizing).note_activity(client_id);
        if let Some(ref o) = outcome {
            self.apply_sizing_grid(id, &sess.inner, o);
        }
        Ok(outcome)
    }

    pub fn reattach_view(
        &self,
        id: &TerminalId,
        identity: &SizingClientIdentity,
        counts: Option<bool>,
    ) -> io::Result<(String, TerminalSizingState)> {
        let sess = self.get(id)?;
        let (pid, new_grid, changed, state) =
            lock_unpoison(&sess.inner.sizing).reattach_view(identity, counts);
        if let Some(grid) = new_grid {
            let (cw, ch) = *lock_unpoison(&sess.inner.cell_px);
            let _ = self.commit_geometry(id, &sess.inner, grid.cols, grid.rows, cw, ch);
        }
        if changed {
            self.emit_size_state(id, &state);
        }
        Ok((pid, state))
    }

    /// Update default colors across all live terminals and broadcast `ColorsChanged` to taps.
    pub fn set_default_colors(&self, defaults: DefaultColors) {
        *lock_unpoison(&self.default_colors) = defaults;
        let sessions: Vec<_> = lock_unpoison(&self.sessions).values().cloned().collect();
        for sess in sessions {
            let colors = {
                let mut scr = lock_unpoison(&sess.inner.screen);
                scr.apply_default_colors(defaults);
                scr.terminal_colors(defaults, true)
            };
            *lock_unpoison(&sess.inner.last_attach_colors) = Some(colors);
            broadcast_tap_frame(&sess.inner, AttachFrame::ColorsChanged(Box::new(colors)));
        }
    }

    pub fn default_colors(&self) -> DefaultColors {
        *lock_unpoison(&self.default_colors)
    }

    /// Write pasted bytes, wrapping with bracketed paste (`\x1b[200~...\x1b[201~`) if DEC 2004
    /// is active and stripping embedded `\x1b[201~` end markers.
    pub fn write_paste(&self, id: &TerminalId, payload: &[u8]) -> io::Result<()> {
        let sess = self.get(id)?;
        let bracketed = lock_unpoison(&sess.inner.screen).modes().bracketed_paste;
        let mut wire = Vec::with_capacity(payload.len() + 16);
        if bracketed {
            wire.extend_from_slice(b"\x1b[200~");
            let sanitized = strip_bracketed_paste_end(payload);
            wire.extend_from_slice(&sanitized);
            wire.extend_from_slice(b"\x1b[201~");
        } else {
            wire.extend_from_slice(payload);
        }
        // Write in bounded chunks so large pastes never stall the PTY buffer.
        for (idx, chunk) in wire.chunks(4096).enumerate() {
            if idx > 0 {
                std::thread::sleep(Duration::from_millis(2));
            }
            lock_unpoison(&sess.inner.pty).write_all(chunk)?;
        }
        Ok(())
    }

    /// Encode one or more key chords using the terminal's live keyboard modes (`KeyEncoder`)
    /// and write the resulting bytes to the PTY.
    pub fn send_key_chords(&self, id: &TerminalId, chords: &[String]) -> Result<(), String> {
        let sess = self.get(id).map_err(|e| e.to_string())?;
        let encoded = lock_unpoison(&sess.inner.screen).encode_key_chords(chords)?;
        if !encoded.is_empty() {
            lock_unpoison(&sess.inner.pty)
                .write_all(&encoded)
                .map_err(|e| e.to_string())?;
        }
        Ok(())
    }

    /// Clear primary-screen scrollback preserving the prompt (broadcasting the erase VT to taps),
    /// or encode `fallback_key` into the PTY when on the alternate screen.
    pub fn clear_history(
        &self,
        id: &TerminalId,
        fallback_key: Option<&ProtocolKeyInput>,
    ) -> Result<(), String> {
        let sess = self.get(id).map_err(|e| e.to_string())?;
        let (outcome, replies) = {
            let mut scr = lock_unpoison(&sess.inner.screen);
            let before = scr.scroll_position();
            let outcome = scr.clear_history_or_encode_key(fallback_key)?;
            if let ClearHistoryOutcome::Cleared(ref vt) = outcome {
                if !vt.is_empty() {
                    sess.inner.position.advance_output(vt.len());
                    broadcast_tap_frame(&sess.inner, AttachFrame::Output(vt.clone()));
                }
                let after = scr.scroll_position();
                if after != before
                    && let Some(pos) = after
                {
                    broadcast_tap_frame(&sess.inner, AttachFrame::ScrollChanged(pos));
                }
            }
            let replies = scr.take_pty_replies();
            (outcome, replies)
        };
        flush_pty_replies(&sess.inner, replies);
        match outcome {
            ClearHistoryOutcome::EncodedFallback(bytes) => {
                if !bytes.is_empty() {
                    lock_unpoison(&sess.inner.pty)
                        .write_all(&bytes)
                        .map_err(|e| e.to_string())?;
                }
                Ok(())
            }
            ClearHistoryOutcome::Cleared(_) | ClearHistoryOutcome::Noop => Ok(()),
            ClearHistoryOutcome::Blocked => {
                Err("clear-history blocked by incomplete escape sequence".into())
            }
        }
    }

    pub fn styled_scrollback(
        &self,
        id: &TerminalId,
        start: u32,
        count: u16,
    ) -> io::Result<ScrollbackPage> {
        let sess = self.get(id)?;
        Ok(lock_unpoison(&sess.inner.screen).styled_scrollback(start, count))
    }

    pub fn active_text(&self, id: &TerminalId) -> io::Result<String> {
        let sess = self.get(id)?;
        Ok(lock_unpoison(&sess.inner.screen).active_text())
    }

    pub fn plain_text(&self, id: &TerminalId) -> io::Result<String> {
        let sess = self.get(id)?;
        Ok(lock_unpoison(&sess.inner.screen).plain_text())
    }

    pub fn default_cell_pixels(&self) -> (u16, u16) {
        *lock_unpoison(&self.default_cell_px)
    }

    pub fn terminal_cell_pixels(&self, id: &TerminalId) -> io::Result<(u16, u16)> {
        let sess = self.get(id)?;
        Ok(*lock_unpoison(&sess.inner.cell_px))
    }

    /// Update default cell pixel dimensions and propagate to every live terminal's PTY & Ghostty
    /// screen (updating `ws_xpixel`/`ws_ypixel` and `term.resize(cols, rows, cols*w, rows*h)`).
    pub fn set_cell_pixels(&self, width_px: u16, height_px: u16) -> Vec<(TerminalId, u16, u16)> {
        let w = width_px.max(1);
        let h = height_px.max(1);
        *lock_unpoison(&self.default_cell_px) = (w, h);
        let sessions: Vec<Arc<ManagedTerminal>> =
            lock_unpoison(&self.sessions).values().cloned().collect();
        let mut updated = Vec::new();
        for sess in sessions {
            let cols = sess.inner.cols.load(Ordering::SeqCst);
            let rows = sess.inner.rows.load(Ordering::SeqCst);
            if self
                .commit_geometry(&sess.id, &sess.inner, cols, rows, w, h)
                .is_ok()
            {
                updated.push((sess.id.clone(), cols, rows));
            }
        }
        updated
    }

    pub fn scroll_delta(&self, id: &TerminalId, delta: isize) -> io::Result<()> {
        let sess = self.get(id)?;
        let moved = {
            let mut scr = lock_unpoison(&sess.inner.screen);
            let before = scr.scroll_position();
            scr.scroll_delta(delta);
            let after = scr.scroll_position();
            (after != before).then_some(after).flatten()
        };
        if let Some(pos) = moved {
            broadcast_tap_frame(&sess.inner, AttachFrame::ScrollChanged(pos));
        }
        Ok(())
    }

    fn apply_sizing_grid(
        &self,
        id: &TerminalId,
        inner: &SessionInner,
        outcome: &SizingMutationOutcome,
    ) {
        if let Some(TerminalGridSize { cols, rows }) = outcome.new_grid {
            let (cw, ch) = *lock_unpoison(&inner.cell_px);
            let _ = self.commit_geometry(id, inner, cols, rows, cw, ch);
        }
        if outcome.state_changed {
            self.emit_size_state(id, &outcome.state);
        }
    }

    fn emit_size_state(&self, id: &TerminalId, state: &TerminalSizingState) {
        if self.size_tx.receiver_count() > 0 {
            let _ = self.size_tx.send(TerminalSizeStateEvent {
                terminal_id: id.clone(),
                state: state.clone(),
            });
        }
    }
}

fn strip_bracketed_paste_end(input: &[u8]) -> Vec<u8> {
    const END: &[u8] = b"\x1b[201~";
    let mut out = Vec::with_capacity(input.len());
    let mut i = 0;
    while i < input.len() {
        if input[i..].starts_with(END) {
            i += END.len();
        } else {
            out.push(input[i]);
            i += 1;
        }
    }
    out
}
