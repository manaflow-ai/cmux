//! Output processing and atomic geometry-commit helpers for `TerminalManager`.

use crate::colors::DefaultColors;
use crate::manager::{
    SessionInner, TerminalManager, TerminalMetaEvent, TerminalOutputChunk, broadcast_tap_frame,
    flush_pty_replies, lock_unpoison,
};
use crate::osc::OscDelta;
use crate::replay::{VT_REPLAY_MAX_BYTES, VtReplayBundle};
use crate::screen::TerminalScreen;
use crate::tap::{AttachFrame, AttachTap};
use cmuxd_proto::TerminalId;
use std::io;
use std::sync::atomic::Ordering;
use std::sync::{Arc, Mutex};
use tokio::sync::broadcast;

impl TerminalManager {
    /// Atomically drain queued PTY bytes on the old grid, update kernel winsize + `TerminalScreen`,
    /// bump stream generation, and enqueue reflowed `Resized` / `LocalReady` frames onto all taps
    /// under one continuous `screen` lock hold.
    pub(crate) fn commit_geometry(
        &self,
        id: &TerminalId,
        inner: &SessionInner,
        cols: u16,
        rows: u16,
        cell_w: u16,
        cell_h: u16,
    ) -> io::Result<bool> {
        let cols = cols.max(1);
        let rows = rows.max(1);
        let cell_w = cell_w.max(1);
        let cell_h = cell_h.max(1);
        let defaults = *lock_unpoison(&self.default_colors);

        let (changed, pty_replies) = {
            let mut scr = lock_unpoison(&inner.screen);
            let prev_cols = scr.cols();
            let prev_rows = scr.rows();
            let (prev_cw, prev_ch) = *lock_unpoison(&inner.cell_px);
            let grid_changed = prev_cols != cols || prev_rows != rows;
            let px_changed = prev_cw != cell_w || prev_ch != cell_h;
            if !grid_changed && !px_changed {
                return Ok(false);
            }

            // 1. Drain any already-readable direct PTY bytes onto the OLD grid before TIOCSWINSZ.
            let mut replies = drain_pty_into_screen_locked(
                id,
                inner,
                scr.as_mut(),
                defaults,
                &self.tx,
                &self.meta_tx,
            );

            let scroll_before = scr.scroll_position();

            // 2. Check byte-mode tap replay resumability & budget before mutating screen.
            let mut has_byte_taps = {
                let mut taps = lock_unpoison(&inner.taps);
                taps.retain(|t| !t.is_canceled());
                taps.iter().any(|t| !t.is_snapshot())
            };
            if has_byte_taps && !scr.vt_replay_resumes_stream() {
                cancel_byte_taps(inner);
                has_byte_taps = false;
            }
            if has_byte_taps && scr.preflight_vt_replay(VT_REPLAY_MAX_BYTES).is_err() {
                cancel_byte_taps(inner);
                has_byte_taps = false;
            }

            // 3. Resize PTY master (single TIOCSWINSZ) + Ghostty screen (with rollback on error).
            if inner.alive.load(Ordering::Acquire) {
                lock_unpoison(&inner.pty).resize(cols, rows, cell_w, cell_h)?;
            }
            if let Err(err) = scr.resize_with_pixels(cols, rows, cell_w, cell_h) {
                if inner.alive.load(Ordering::Acquire) {
                    let _ =
                        lock_unpoison(&inner.pty).resize(prev_cols, prev_rows, prev_cw, prev_ch);
                }
                return Err(io::Error::other(err));
            }
            *lock_unpoison(&inner.cell_px) = (cell_w, cell_h);
            inner.cols.store(cols, Ordering::SeqCst);
            inner.rows.store(rows, Ordering::SeqCst);

            // 4. Advance generation and build reflowed replay / LocalReady under the SAME lock.
            if grid_changed {
                inner.position.bump_generation();
            }
            let (generation, off) = inner.position.load();

            let byte_replay: Option<Arc<VtReplayBundle>> = if has_byte_taps {
                match scr.vt_replay_bundle(VT_REPLAY_MAX_BYTES, defaults) {
                    Ok(bundle) => Some(Arc::new(bundle)),
                    Err(_) => {
                        cancel_byte_taps(inner);
                        None
                    }
                }
            } else {
                None
            };

            let wants_local_ready = grid_changed
                && lock_unpoison(&inner.taps)
                    .iter()
                    .any(AttachTap::wants_local_ready);
            let local_ready = if wants_local_ready {
                scr.encode_local_ready(generation, off, defaults)
                    .map(Arc::new)
            } else {
                None
            };

            let scroll_after = scr.scroll_position();
            let scroll_moved = (scroll_after != scroll_before)
                .then_some(scroll_after)
                .flatten();

            // 5. Publish resize boundary to every tap atomically before unlocking screen.
            {
                let mut taps = lock_unpoison(&inner.taps);
                taps.retain(|tap| {
                    if tap.is_canceled() {
                        return false;
                    }
                    if tap.is_snapshot() {
                        if !grid_changed {
                            return true;
                        }
                        if let Some(ref lr) = local_ready
                            && tap.wants_local_ready()
                        {
                            return tap.try_send(AttachFrame::LocalReady(Arc::clone(lr)));
                        }
                        tap.mark_needs_snapshot();
                        true
                    } else if let Some(ref replay) = byte_replay {
                        if !replay.pending_sequence.is_empty() && !tap.resumes_pending_sequence() {
                            tap.cancel();
                            return false;
                        }
                        tap.try_send(AttachFrame::Resized(Arc::clone(replay)))
                    } else {
                        true
                    }
                });
                if let Some(pos) = scroll_moved {
                    taps.retain(|tap| tap.try_send(AttachFrame::ScrollChanged(pos)));
                }
            }

            if byte_replay.is_some() {
                let live = scr.terminal_colors(defaults, false);
                *lock_unpoison(&inner.last_attach_colors) = Some(live);
            }
            replies.extend(scr.take_pty_replies());
            (true, replies)
        };

        flush_pty_replies(inner, pty_replies);
        if changed {
            let _ = self.meta_tx.send(TerminalMetaEvent::Resized {
                terminal_id: id.clone(),
                cols,
                rows,
            });
        }
        Ok(changed)
    }
}

pub(crate) fn handle_output_chunk(
    terminal_id: &TerminalId,
    inner: &SessionInner,
    defaults_lock: &Mutex<DefaultColors>,
    tx: &broadcast::Sender<TerminalOutputChunk>,
    meta_tx: &broadcast::Sender<TerminalMetaEvent>,
    chunk: &[u8],
) {
    let defaults = *lock_unpoison(defaults_lock);
    let (osc_delta, replies) = {
        let mut scr = lock_unpoison(&inner.screen);
        apply_chunk_locked(terminal_id, inner, scr.as_mut(), defaults, tx, chunk)
    };
    flush_pty_replies(inner, replies);
    emit_osc_meta(terminal_id, meta_tx, osc_delta);
}

fn cancel_byte_taps(inner: &SessionInner) {
    let mut taps = lock_unpoison(&inner.taps);
    taps.retain(|tap| {
        if !tap.is_snapshot() {
            tap.cancel();
            false
        } else {
            !tap.is_canceled()
        }
    });
}

fn drain_pty_into_screen_locked(
    terminal_id: &TerminalId,
    inner: &SessionInner,
    scr: &mut dyn TerminalScreen,
    defaults: DefaultColors,
    tx: &broadcast::Sender<TerminalOutputChunk>,
    meta_tx: &broadcast::Sender<TerminalMetaEvent>,
) -> Vec<Vec<u8>> {
    let mut replies = Vec::new();
    let mut buf = vec![0u8; 32_768];
    for _ in 0..8 {
        let n = lock_unpoison(&inner.pty).try_drain_nonblocking(&mut buf);
        if n == 0 {
            break;
        }
        let (osc, chunk_replies) =
            apply_chunk_locked(terminal_id, inner, scr, defaults, tx, &buf[..n]);
        replies.extend(chunk_replies);
        emit_osc_meta(terminal_id, meta_tx, osc);
    }
    replies
}

fn apply_chunk_locked(
    terminal_id: &TerminalId,
    inner: &SessionInner,
    scr: &mut dyn TerminalScreen,
    defaults: DefaultColors,
    tx: &broadcast::Sender<TerminalOutputChunk>,
    chunk: &[u8],
) -> (OscDelta, Vec<Vec<u8>>) {
    let feed = scr.feed_normalized(chunk);
    let replies = scr.take_pty_replies();

    let norm = if feed.normalized.is_empty() {
        chunk.to_vec()
    } else {
        feed.normalized
    };

    if !norm.is_empty() {
        inner.position.advance_output(norm.len());
        let color_update = if feed.color_changed {
            let live = scr.terminal_colors(defaults, feed.color_force);
            let mut last = lock_unpoison(&inner.last_attach_colors);
            if feed.color_force || last.as_ref() != Some(&live) {
                *last = Some(live);
                Some(Box::new(live))
            } else {
                None
            }
        } else {
            None
        };
        let frame = match color_update {
            Some(colors) => AttachFrame::OutputWithColors {
                output: norm.clone(),
                colors,
            },
            None => AttachFrame::Output(norm.clone()),
        };
        broadcast_tap_frame(inner, frame);
    }

    if let Some(pos) = feed.scroll_changed {
        broadcast_tap_frame(inner, AttachFrame::ScrollChanged(pos));
    }

    {
        let mut ring = lock_unpoison(&inner.byte_ring);
        let cap = inner.byte_ring_cap;
        if norm.len() >= cap {
            ring.clear();
            ring.extend(&norm[norm.len() - cap..]);
        } else {
            let overflow = (ring.len() + norm.len()).saturating_sub(cap);
            if overflow > 0 {
                ring.drain(0..overflow);
            }
            ring.extend(&norm);
        }
    }

    let offset = inner
        .output_bytes
        .fetch_add(norm.len() as u64, Ordering::SeqCst)
        + norm.len() as u64;
    let seq = inner.output_seq.fetch_add(1, Ordering::SeqCst) + 1;
    if tx.receiver_count() > 0 {
        let _ = tx.send(TerminalOutputChunk {
            terminal_id: terminal_id.clone(),
            seq,
            offset,
            bytes: norm,
        });
    }

    (feed.osc, replies)
}

fn emit_osc_meta(
    terminal_id: &TerminalId,
    meta_tx: &broadcast::Sender<TerminalMetaEvent>,
    delta: OscDelta,
) {
    if meta_tx.receiver_count() == 0 {
        return;
    }
    if let Some(title) = delta.title_changed {
        let _ = meta_tx.send(TerminalMetaEvent::TitleChanged {
            terminal_id: terminal_id.clone(),
            title,
        });
    }
    if let Some(cwd) = delta.cwd_changed {
        let _ = meta_tx.send(TerminalMetaEvent::CwdChanged {
            terminal_id: terminal_id.clone(),
            cwd,
        });
    }
    for notification in delta.notifications {
        let _ = meta_tx.send(TerminalMetaEvent::Notification {
            terminal_id: terminal_id.clone(),
            notification,
        });
    }
    for clipboard in delta.clipboard {
        let _ = meta_tx.send(TerminalMetaEvent::Clipboard {
            terminal_id: terminal_id.clone(),
            clipboard,
        });
    }
    for marker in delta.prompts {
        let _ = meta_tx.send(TerminalMetaEvent::Prompt {
            terminal_id: terminal_id.clone(),
            marker,
        });
    }
    for _ in 0..delta.bells {
        let _ = meta_tx.send(TerminalMetaEvent::Bell {
            terminal_id: terminal_id.clone(),
        });
    }
}
