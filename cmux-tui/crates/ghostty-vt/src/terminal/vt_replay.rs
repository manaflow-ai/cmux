//! VT replay serialization, bounded history layout, and state suffixes for
//! [`Terminal`].

use std::ptr;

use ghostty_vt_sys as sys;

use super::kitty_replay_plan::{
    KittyReplayCatalog, KittyReplayRowIndex, ReplayRowRange, ReplayText, vt_replay_row_window,
};
#[cfg(test)]
use super::{FORCE_TWO_PASS, REPLAY_TEXT_LAYOUTS};
use super::{PendingSequenceReplay, Terminal, VtReplay, VtReplayTail};
use crate::formatter_options::{
    FormatterScreenExtra, FormatterTerminalExtra, FormatterTerminalOptions,
};
use crate::kitty;
use crate::mouse::MouseWireFormat;
use crate::render::{CellWidth, read_grid_ref_cell, terminal_palette};
use crate::{Error, Result};

impl Terminal {
    /// Replay of the terminal's current state.
    ///
    /// Feeding `bytes` into a fresh terminal of the same size and restoring
    /// `kitty_image_aliases` reproduces
    /// the screen contents, styles, cursor, modes, palette, keyboard
    /// state, charsets, tabstops, and title. This is the attach primitive: a new
    /// frontend replays this, then follows the live pty stream.
    pub fn vt_replay(&mut self) -> Result<VtReplay> {
        self.vt_replay_bounded(usize::MAX)
    }

    /// Byte-only compatibility replay. This discards Kitty number aliases.
    pub fn vt_replay_bytes(&mut self) -> Result<Vec<u8>> {
        Ok(self.vt_replay()?.into_self_contained_bytes())
    }

    /// Reject replay state that cannot fit under `max_bytes` regardless of
    /// text or completed graphics truncation. Callers can use this before a
    /// destructive geometry change, then build the full replay afterward.
    pub fn preflight_vt_replay_bounded(&self, max_bytes: usize) -> Result<()> {
        let (inflight, pending) = self.replay_inflight_and_pending(max_bytes)?;
        let pending = pending.as_slice();
        let suffix_len = self.replay_state_suffix().len();
        if inflight
            .len()
            .checked_add(suffix_len)
            .and_then(|total| total.checked_add(pending.len()))
            .is_none_or(|total| total > max_bytes)
        {
            return Err(Error::OutOfSpace);
        }
        Ok(())
    }

    /// The completed Kitty upload chunks a replay restores, and the
    /// incomplete sequence it hands back separately. The generic pending
    /// bytes already contain any partial Kitty command; a Kitty command past
    /// their budget comes from the Kitty tracker instead.
    pub(super) fn replay_inflight_and_pending(
        &self,
        max_bytes: usize,
    ) -> Result<(Vec<u8>, Vec<u8>)> {
        // Always ask the Kitty tracker, so its per-surface upload budget
        // applies whichever tracker supplies the partial command.
        let (inflight, kitty_partial) =
            self.kitty_inflight.replay_prefix_and_partial_checked(max_bytes)?;
        let pending = match self.pending_sequence_replay() {
            Some(PendingSequenceReplay::Bytes(pending)) => pending.to_vec(),
            Some(PendingSequenceReplay::KittyCommand) => kitty_partial,
            Some(PendingSequenceReplay::None) | None => Vec::new(),
        };
        Ok((inflight, pending))
    }

    /// VT replay bounded to `max_bytes`, retaining the newest complete rows.
    ///
    /// Formatting begins with a recent row window derived from the budget. A
    /// fitting window grows geometrically up to the complete history, while an
    /// oversized window shrinks until the active screen fits. This preserves
    /// full history when it fits without first scanning unbounded scrollback.
    /// A pathological screen whose newest row alone exceeds the budget falls
    /// back to a terminal reset so callers can still attach and receive live
    /// output instead of entering a permanent overflow loop.
    pub fn vt_replay_bounded(&mut self, max_bytes: usize) -> Result<VtReplay> {
        self.vt_replay_bounded_with_palette(max_bytes, true)
    }

    /// Tests: [`Self::vt_replay_bounded_with_palette`] with the second text
    /// layout always run, as before the one-pass reuse, as the reference.
    #[cfg(test)]
    pub(crate) fn vt_replay_bounded_two_pass_for_test(
        &mut self,
        max_bytes: usize,
        include_palette: bool,
    ) -> Result<VtReplay> {
        FORCE_TWO_PASS.with(|force| force.set(true));
        let replay = self.vt_replay_bounded_with_palette(max_bytes, include_palette);
        FORCE_TWO_PASS.with(|force| force.set(false));
        replay
    }

    /// Theme-portable replay for process-separated renderers.
    ///
    /// This reproduces cells, styles, modes, cursor, history, and Kitty
    /// graphics but omits terminal palette/default-color OSC state. Pair it
    /// with a sparse [`TerminalColorOverrides`](super::TerminalColorOverrides)
    /// snapshot so the receiving renderer keeps its own Ghostty theme for every
    /// color the application did not set. This byte-only compatibility API
    /// discards Kitty number aliases.
    pub fn vt_replay_bounded_theme_portable(&mut self, max_bytes: usize) -> Result<Vec<u8>> {
        Ok(self
            .vt_replay_bounded_theme_portable_with_aliases(max_bytes)?
            .into_self_contained_bytes())
    }

    /// Theme-portable replay retaining aliases for the Kitty images admitted
    /// by the bounded replay plan.
    pub fn vt_replay_bounded_theme_portable_with_aliases(
        &mut self,
        max_bytes: usize,
    ) -> Result<VtReplay> {
        self.vt_replay_bounded_with_palette(max_bytes, false)
    }

    /// [`Self::vt_replay_bounded_theme_portable_with_aliases`] that keeps at
    /// most `max_history_rows` rows of scrollback above the active area: the
    /// latest screen first, for a viewer that fetches older rows later. The
    /// active area itself always comes whole, and so do the rows of the
    /// visible Kitty images' anchors.
    /// `history_rows_omitted` says how many older rows were left out (0: the
    /// replay holds the whole history).
    pub fn vt_replay_tail_theme_portable_with_aliases(
        &mut self,
        max_bytes: usize,
        max_history_rows: u64,
    ) -> Result<VtReplayTail> {
        self.vt_replay_bounded_tail(max_bytes, false, Some(max_history_rows))
    }

    /// Bytes appended after the formatted replay for state Ghostty's VT
    /// formatter does not emit.
    pub(super) fn replay_state_suffix(&self) -> Vec<u8> {
        let mut suffix = self.mouse_format_replay_suffix();
        suffix.extend_from_slice(&self.title_replay_suffix());
        suffix
    }

    /// OSC 2 that restores the title. The formatter emits OSC 7 for the
    /// working directory but never the title, so without this every mirror
    /// rebuilt from a replay (attach, resync, host resize) loses the title an
    /// application set. Control characters cannot appear inside an OSC
    /// payload, so they are replaced with spaces.
    fn title_replay_suffix(&self) -> Vec<u8> {
        let Some(title) = self.title() else {
            return Vec::new();
        };
        let title: String = title.chars().map(|c| if c.is_control() { ' ' } else { c }).collect();
        format!("\x1b]2;{title}\x1b\\").into_bytes()
    }

    /// Correction bytes appended to a serialized replay so the replayed
    /// terminal ends with the same ACTIVE extended mouse coordinate format as
    /// this one. The formatter emits mode flags in numeric order (1005, 1006,
    /// 1015, 1016), so whenever more than one format flag is set, or the
    /// flags alone would replay a different format than the last-set-wins
    /// value, the suffix resets the non-active format flags and re-asserts
    /// the active selector last. Replays therefore carry only the active
    /// selector; the inactive flags are deliberately dropped because they
    /// have no encoding semantics.
    fn mouse_format_replay_suffix(&self) -> Vec<u8> {
        const FORMAT_MODES: [(u16, MouseWireFormat); 4] = [
            (1005, MouseWireFormat::Utf8),
            (1006, MouseWireFormat::Sgr),
            (1015, MouseWireFormat::Urxvt),
            (1016, MouseWireFormat::SgrPixels),
        ];
        let active = self.active_mouse_format;
        let set_modes: Vec<(u16, MouseWireFormat)> =
            FORMAT_MODES.into_iter().filter(|(mode, _)| self.mode(*mode, false)).collect();
        // What a numeric-order flag dump would leave active: the highest
        // numbered set format flag.
        let dump_would_activate =
            set_modes.last().map(|(_, format)| *format).unwrap_or(MouseWireFormat::X10);
        if set_modes.len() <= 1 && dump_would_activate == active {
            return Vec::new();
        }
        let mut suffix = Vec::new();
        for (mode, format) in &set_modes {
            if *format != active {
                suffix.extend_from_slice(format!("\x1b[?{mode}l").as_bytes());
            }
        }
        if let Some(mode) = active.dec_mode() {
            suffix.extend_from_slice(format!("\x1b[?{mode}h").as_bytes());
        }
        suffix
    }

    pub(super) fn vt_replay_bounded_with_palette(
        &mut self,
        max_bytes: usize,
        include_palette: bool,
    ) -> Result<VtReplay> {
        self.vt_replay_bounded_tail(max_bytes, include_palette, None).map(|tail| tail.replay)
    }

    fn vt_replay_bounded_tail(
        &mut self,
        max_bytes: usize,
        include_palette: bool,
        max_history_rows: Option<u64>,
    ) -> Result<VtReplayTail> {
        let (inflight, pending) = self.replay_inflight_and_pending(max_bytes)?;
        let state_suffix = self.replay_state_suffix();
        let remaining = max_bytes
            .checked_sub(inflight.len())
            .and_then(|remaining| remaining.checked_sub(state_suffix.len()))
            .and_then(|remaining| remaining.checked_sub(pending.len()))
            .ok_or(Error::OutOfSpace)?;
        let mut pixel_cache = std::mem::take(&mut self.kitty_replay_pixel_cache.0);
        let snapshot = kitty::snapshot_for_replay(self, &mut pixel_cache, true);
        self.kitty_replay_pixel_cache.0 = pixel_cache;
        let snapshot = snapshot?;
        let catalog =
            KittyReplayCatalog::new(&snapshot, self.cell_pixel_size(), self.rows().max(1));

        let active_start = self.scrollbar().map(|scrollbar| {
            let viewport_start = scrollbar.total.saturating_sub(scrollbar.len);
            let visible_start = catalog.visible_anchor_start().unwrap_or(viewport_start);
            viewport_start.min(visible_start)
        });
        // While a resize's prompt clear waits for the shell, the text comes
        // from a copy that has run it, so a byte mirror matches this
        // terminal after the shell's redraw (`settled_replay`).
        let settled = self.settled_prompt_copy();
        let active_text = self.with_replay_grid(settled.as_ref(), |term| {
            term.vt_replay_text_layout_bounded(
                remaining,
                catalog.placement_rows(),
                active_start,
                include_palette,
                max_history_rows,
            )
        })?;
        let visible_cost =
            active_text.range.map(|range| catalog.visible_cost(range, remaining)).unwrap_or(0);

        let text_budget = remaining.saturating_sub(visible_cost);
        // With no visible image to make room for, the budget is the one the
        // text was just laid out with, and the layout (a read of the screen
        // with the same arguments) is the same: no second formatter pass.
        #[cfg(test)]
        let reuse = text_budget == remaining && !FORCE_TWO_PASS.with(std::cell::Cell::get);
        #[cfg(not(test))]
        let reuse = text_budget == remaining;
        let text = if reuse {
            active_text
        } else {
            self.with_replay_grid(settled.as_ref(), |term| {
                term.vt_replay_text_layout_bounded(
                    text_budget,
                    catalog.placement_rows(),
                    active_start,
                    include_palette,
                    max_history_rows,
                )
            })?
        };
        let history_rows_omitted = text.range.map_or(0, |range| range.start);
        let graphics_budget = remaining.saturating_sub(text.bytes.len());
        let graphics = catalog.plan(text.range, graphics_budget, false);
        let reset_before_images = text.range.is_none();
        let interleaved = text.interleave(&graphics.placements).ok_or(Error::OutOfSpace)?;

        let total = graphics
            .image_bytes
            .len()
            .checked_add(interleaved.len())
            .and_then(|total| total.checked_add(inflight.len()))
            .and_then(|total| total.checked_add(state_suffix.len()))
            .and_then(|total| total.checked_add(pending.len()))
            .ok_or(Error::OutOfSpace)?;
        if total > max_bytes || graphics.total_len > graphics_budget {
            return Err(Error::OutOfSpace);
        }
        // Under an alternate screen, the primary screen and its history go
        // first, in what the alternate replay left (`alternate_replay`). Not
        // before a reset, which would clear them.
        let primary = if reset_before_images {
            None
        } else {
            self.primary_under_alternate_replay(
                max_bytes.saturating_sub(total),
                include_palette,
                max_history_rows,
            )
        }
        .unwrap_or_default();
        let mut bytes = Vec::with_capacity(total.saturating_add(primary.len()));
        bytes.extend_from_slice(&primary);
        if reset_before_images {
            bytes.extend_from_slice(&interleaved);
            bytes.extend_from_slice(&graphics.image_bytes);
        } else {
            bytes.extend_from_slice(&graphics.image_bytes);
            bytes.extend_from_slice(&interleaved);
        }
        // State the formatter cannot express: the active mouse coordinate
        // format and the OSC 0/2 title.
        bytes.extend_from_slice(&state_suffix);
        let replay_cursor_offset = u32::try_from(bytes.len()).map_err(|_| Error::OutOfSpace)?;
        bytes.extend_from_slice(&inflight);
        let replay = VtReplay {
            bytes,
            kitty_image_aliases: graphics.aliases,
            kitty_state: self.kitty_replay_state(replay_cursor_offset)?,
            pending_sequence: pending,
        };
        Ok(VtReplayTail { replay, history_rows_omitted })
    }

    /// Bounded byte-only compatibility replay. This discards Kitty aliases.
    pub fn vt_replay_bounded_bytes(&mut self, max_bytes: usize) -> Result<Vec<u8>> {
        Ok(self.vt_replay_bounded(max_bytes)?.into_self_contained_bytes())
    }

    pub(super) fn vt_replay_text_layout_bounded(
        &mut self,
        max_bytes: usize,
        placement_rows: &KittyReplayRowIndex,
        minimum_start: Option<u64>,
        include_palette: bool,
        max_history_rows: Option<u64>,
    ) -> Result<ReplayText> {
        #[cfg(test)]
        REPLAY_TEXT_LAYOUTS.with(|count| count.set(count.get().saturating_add(1)));
        let Some(scrollbar) = self.scrollbar() else {
            return Ok(ReplayText::minimal(max_bytes));
        };
        let Some(last_row) = scrollbar.total.checked_sub(1) else {
            return Ok(ReplayText::minimal(max_bytes));
        };

        let screen_rows = scrollbar.len.min(scrollbar.total).max(1);
        let minimum_start = minimum_start
            .unwrap_or_else(|| scrollbar.total.saturating_sub(screen_rows))
            .min(last_row);
        let minimum_rows = scrollbar.total.saturating_sub(minimum_start).max(screen_rows);
        // The newest rows a tail replay may hold: the screen and its history
        // allowance, never fewer than the rows that must come whole.
        let limit = max_history_rows
            .map_or(scrollbar.total, |history| {
                screen_rows.saturating_add(history).max(minimum_rows)
            })
            .min(scrollbar.total);
        let mut tail_rows =
            vt_replay_row_window(scrollbar.total, screen_rows, self.cols(), max_bytes)
                .max(minimum_rows)
                .min(limit);
        let mut best = None;
        let mut failed_start = None;

        loop {
            let range =
                ReplayRowRange { start: scrollbar.total.saturating_sub(tail_rows), end: last_row };
            if let Some(replay) = self.vt_replay_text_range_bounded(
                range,
                placement_rows,
                max_bytes,
                include_palette,
            )? {
                if tail_rows == limit {
                    return Ok(replay);
                }
                if let Some(failed_start) = failed_start {
                    return self.vt_replay_text_at_oldest_fitting_anchor(
                        replay,
                        failed_start,
                        placement_rows,
                        max_bytes,
                        include_palette,
                    );
                }
                best = Some(replay);
                let next = tail_rows.saturating_mul(2).min(limit);
                if next == tail_rows {
                    break;
                }
                tail_rows = next;
                continue;
            }
            failed_start = Some(range.start);
            if let Some(replay) = best {
                return self.vt_replay_text_at_oldest_fitting_anchor(
                    replay,
                    range.start,
                    placement_rows,
                    max_bytes,
                    include_palette,
                );
            }
            if tail_rows <= minimum_rows {
                break;
            }
            let next = minimum_rows.max(tail_rows / 2);
            if next == tail_rows {
                break;
            }
            tail_rows = next;
        }

        Ok(ReplayText::minimal(max_bytes))
    }

    fn vt_replay_text_at_oldest_fitting_anchor(
        &mut self,
        mut best: ReplayText,
        failed_start: u64,
        placement_rows: &KittyReplayRowIndex,
        max_bytes: usize,
        include_palette: bool,
    ) -> Result<ReplayText> {
        let Some(best_range) = best.range else {
            return Ok(best);
        };
        let candidates = placement_rows
            .anchors
            .range(failed_start..best_range.start)
            .copied()
            .collect::<Vec<_>>();
        let mut low = 0;
        let mut high = candidates.len();
        while low < high {
            let middle = low.saturating_add(high.saturating_sub(low) / 2);
            let Some(&start) = candidates.get(middle) else {
                break;
            };
            let range = ReplayRowRange { start, end: best_range.end };
            if let Some(replay) = self.vt_replay_text_range_bounded(
                range,
                placement_rows,
                max_bytes,
                include_palette,
            )? {
                best = replay;
                high = middle;
            } else {
                low = middle.saturating_add(1);
            }
        }
        Ok(best)
    }

    pub(super) fn screen_selection(
        &self,
        start_row: u64,
        end_row: u64,
    ) -> Result<sys::GhosttySelection> {
        let cols = self.cols();
        if cols == 0 || start_row > end_row {
            return Err(Error::InvalidValue);
        }
        Ok(sys::GhosttySelection {
            start: self
                .grid_ref(sys::GHOSTTY_POINT_TAG_SCREEN, 0, start_row)
                .ok_or(Error::InvalidValue)?,
            end: self
                .grid_ref(sys::GHOSTTY_POINT_TAG_SCREEN, cols.saturating_sub(1), end_row)
                .ok_or(Error::InvalidValue)?,
            rectangle: false,
        })
    }

    pub(super) fn cursor_position_escape(&mut self) -> Result<Option<Vec<u8>>> {
        let Some((x, y)) = self.cursor_position() else { return Ok(None) };
        // With DECOM on, the ghostty-next formatter already emits the cursor,
        // including a pending wrap. An appended CUP would reinterpret
        // active-area coordinates relative to the scrolling region, and a
        // reprint of the cursor cell would land before the cursor moved.
        if self.mode(6, false) {
            return Ok(None);
        }
        if !self.get::<bool>(sys::GHOSTTY_TERMINAL_DATA_CURSOR_PENDING_WRAP).unwrap_or(false) {
            return Ok(Some(
                format!(
                    "\x1b[{};{}H",
                    u32::from(y).saturating_add(1),
                    u32::from(x).saturating_add(1)
                )
                .into_bytes(),
            ));
        }

        // No standard cursor-positioning sequence can restore pending wrap:
        // CUP clears it. Reprint the authoritative cursor cell last instead.
        // The one-cell formatter includes a wide cell's lead grapheme, then
        // restores active cursor state without moving the cursor again.
        let cursor_ref = self
            .grid_ref(sys::GHOSTTY_POINT_TAG_ACTIVE, x, u64::from(y))
            .ok_or(Error::InvalidValue)?;
        let palette = terminal_palette(self.raw, sys::GHOSTTY_TERMINAL_DATA_COLOR_PALETTE)?;
        let mut grapheme = Vec::new();
        let cursor_cell = read_grid_ref_cell(&cursor_ref, &palette, &mut grapheme)?;
        let start_x = if cursor_cell.width == CellWidth::SpacerTail {
            x.checked_sub(1).ok_or(Error::InvalidValue)?
        } else {
            x
        };
        let selection = sys::GhosttySelection {
            start: self
                .grid_ref(sys::GHOSTTY_POINT_TAG_ACTIVE, start_x, u64::from(y))
                .ok_or(Error::InvalidValue)?,
            end: cursor_ref,
            rectangle: false,
        };
        let opts = FormatterTerminalOptions {
            emit: sys::GHOSTTY_FORMATTER_FORMAT_VT,
            unwrap: false,
            trim: false,
            extra: FormatterTerminalExtra {
                palette: false,
                modes: false,
                scrolling_region: false,
                tabstops: false,
                pwd: false,
                keyboard: false,
                screen: FormatterScreenExtra {
                    cursor: false,
                    style: true,
                    hyperlink: true,
                    protection: true,
                    kitty_keyboard: true,
                    charsets: true,
                },
            },
            selection: &selection,
        };
        let mut suffix = format!(
            "\x1b[{};{}H",
            u32::from(y).saturating_add(1),
            u32::from(start_x).saturating_add(1)
        )
        .into_bytes();
        suffix.extend_from_slice(&self.format(opts)?);
        Ok(Some(suffix))
    }

    pub(super) fn vt_replay_segment_options(
        selection: &sys::GhosttySelection,
        first: bool,
        last: bool,
        include_palette: bool,
        unwrap_soft_wrap: bool,
    ) -> FormatterTerminalOptions {
        let mut options =
            Self::vt_replay_options(Some(selection), include_palette, unwrap_soft_wrap);
        options.extra.palette = include_palette && first;
        options.extra.modes = first;
        options.extra.scrolling_region = last;
        options.extra.tabstops = last;
        options.extra.pwd = last;
        options.extra.keyboard = last;
        options.extra.screen.cursor = last;
        options.extra.screen.style = last;
        options.extra.screen.hyperlink = last;
        options.extra.screen.protection = last;
        options.extra.screen.kitty_keyboard = last;
        options.extra.screen.charsets = last;
        options
    }

    pub(super) fn vt_replay_options(
        selection: Option<&sys::GhosttySelection>,
        include_palette: bool,
        unwrap_soft_wrap: bool,
    ) -> FormatterTerminalOptions {
        FormatterTerminalOptions {
            emit: sys::GHOSTTY_FORMATTER_FORMAT_VT,
            unwrap: unwrap_soft_wrap,
            trim: false,
            extra: FormatterTerminalExtra {
                palette: include_palette,
                modes: true,
                scrolling_region: true,
                tabstops: true,
                pwd: true,
                keyboard: true,
                screen: FormatterScreenExtra {
                    cursor: true,
                    style: true,
                    hyperlink: true,
                    protection: true,
                    kitty_keyboard: true,
                    charsets: true,
                },
            },
            selection: selection.map_or(ptr::null(), |value| value),
        }
    }
}
