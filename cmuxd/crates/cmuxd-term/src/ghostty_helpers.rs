//! `ghostty-vt` key conversion, color/cursor helpers, and snapshot/digest encoders.

#![cfg(feature = "ghostty")]

use crate::colors::{CursorStyle, DefaultColors, Rgb, TerminalColors};
use crate::replay::{
    IdleDigestData, LocalReadySnapshot, ProtocolKeyInput, ScreenDigestData, ScrollbackPage,
    ScrollbackRun, SnapshotBundle, hex_lower,
};
use sha2::{Digest as _, Sha256};
use std::sync::Arc;

pub(crate) fn apply_defaults_to_term(term: &mut ghostty_vt::Terminal, defaults: DefaultColors) {
    term.replace_default_colors(
        defaults.fg.map(to_g_rgb),
        defaults.bg.map(to_g_rgb),
        defaults.cursor.map(to_g_rgb),
    );
    let mut pal = [None; 256];
    for (i, c) in defaults.palette.iter().enumerate() {
        pal[i] = c.map(to_g_rgb);
    }
    term.set_default_palette(&pal);
    term.replace_default_cursor(
        defaults.cursor_style.map(to_g_cursor),
        Some(defaults.cursor_blink.unwrap_or(true)),
    );
}

pub(crate) fn build_terminal_colors(
    term: &ghostty_vt::Terminal,
    defaults: DefaultColors,
    include_cursor: bool,
) -> TerminalColors {
    let (fg, bg, cursor) = term.effective_colors();
    let overrides = term.color_overrides();
    let mut palette = [None; 256];
    for (i, c) in overrides.palette.iter().enumerate() {
        palette[i] = c.map(from_g_rgb);
    }
    let cursor_visual = overrides.cursor_visual;
    let mut colors = TerminalColors {
        fg: fg.map(from_g_rgb),
        bg: bg.map(from_g_rgb),
        cursor: cursor.map(from_g_rgb),
        fg_override: overrides.foreground.map(from_g_rgb),
        bg_override: overrides.background.map(from_g_rgb),
        cursor_override: overrides.cursor.map(from_g_rgb),
        selection_bg: defaults.selection_bg,
        selection_fg: defaults.selection_fg,
        cursor_style: cursor_visual
            .map(|(s, _)| from_g_cursor(s))
            .or(defaults.cursor_style),
        cursor_blink: cursor_visual.map(|(_, b)| b).or(defaults.cursor_blink),
        palette,
    };
    if !include_cursor {
        colors = colors.without_cursor();
    }
    colors
}

pub(crate) fn encode_snapshot_complete(
    term: &ghostty_vt::Terminal,
    generation: u64,
    offset: u64,
    defaults: DefaultColors,
) -> Result<SnapshotBundle, String> {
    let complete = term
        .encode_snapshot(ghostty_vt::SnapshotPhase::Complete)
        .map_err(|e| format!("encode_snapshot(Complete) failed: {e:?}"))?;
    let version = ghostty_vt::snapshot_envelope_version(&complete)
        .ok_or_else(|| "snapshot missing envelope version".to_string())?;
    let ready_len = ghostty_vt::snapshot_ready_len(&complete)
        .ok_or_else(|| "snapshot missing READY record".to_string())?;
    let ready = Arc::from(&complete[..ready_len]);
    let history = complete[ready_len..].to_vec();
    Ok(SnapshotBundle {
        version,
        generation,
        offset,
        cols: term.cols(),
        rows: term.rows(),
        colors: build_terminal_colors(term, defaults, true),
        marker_epoch: term.history_marker_epoch(),
        active_top_marker: term.active_top_marker(),
        ready,
        history,
    })
}

pub(crate) fn encode_local_ready(
    term: &ghostty_vt::Terminal,
    generation: u64,
    offset: u64,
    defaults: DefaultColors,
) -> Option<LocalReadySnapshot> {
    let ready = term
        .encode_snapshot(ghostty_vt::SnapshotPhase::Ready)
        .ok()?;
    // Must be called immediately after encode_snapshot(Ready) under the same lock.
    let hd = term.history_digest()?;
    let version = ghostty_vt::snapshot_envelope_version(&ready)?;
    Some(LocalReadySnapshot {
        version,
        generation,
        offset,
        cols: term.cols(),
        rows: term.rows(),
        colors: build_terminal_colors(term, defaults, true),
        marker_epoch: term.history_marker_epoch(),
        active_top_marker: term.active_top_marker(),
        ready: Arc::from(ready),
        history_rows: hd.rows,
        history_digest_hex: hex_lower(&hd.digest),
    })
}

pub(crate) fn compute_idle_digest(
    term: &ghostty_vt::Terminal,
    generation: u64,
    offset: u64,
) -> Option<IdleDigestData> {
    let ready = term
        .encode_snapshot(ghostty_vt::SnapshotPhase::Ready)
        .ok()?;
    let version = ghostty_vt::snapshot_envelope_version(&ready)?;
    let digest_input = ghostty_vt::snapshot_digest_input(&ready);
    let sha = Sha256::digest(&digest_input);
    let screen = screen_digest(term);
    Some(IdleDigestData {
        generation,
        offset,
        version,
        sha256_hex: hex_lower(&sha),
        screen,
    })
}

pub(crate) fn screen_digest(term: &ghostty_vt::Terminal) -> Option<ScreenDigestData> {
    let d = term.screen_digest()?;
    Some(ScreenDigestData {
        version: d.version,
        alternate: d.alternate,
        cols: d.cols,
        rows: d.rows,
        cursor_x: d.cursor_x,
        cursor_y: d.cursor_y,
        row_hashes: d.row_hashes,
    })
}

pub(crate) fn styled_scrollback(
    term: &ghostty_vt::Terminal,
    start: u32,
    count: u16,
) -> ScrollbackPage {
    let total = term.history_rows();
    let clamped_start = start.min(total);
    let epoch = term.history_epoch();
    let rows = match term.styled_history_rows(clamped_start, count) {
        Ok(cell_rows) => ghostty_vt::rows_to_runs(&cell_rows)
            .into_iter()
            .map(|runs| {
                runs.into_iter()
                    .map(|r| ScrollbackRun {
                        text: r.text,
                        fg: r.fg.map(from_g_rgb),
                        bg: r.bg.map(from_g_rgb),
                        attrs: r.attrs,
                    })
                    .collect()
            })
            .collect(),
        Err(_) => Vec::new(),
    };
    ScrollbackPage {
        rows,
        start: clamped_start,
        total,
        epoch,
    }
}

pub(crate) fn protocol_key_to_ghostty(
    input: &ProtocolKeyInput,
) -> Result<ghostty_vt::KeyInput, String> {
    let utf8 = input.utf8.clone().unwrap_or_default();
    if utf8.len() > 4096 || utf8.bytes().any(|b| b < 0x20 || b == 0x7f) {
        return Err("cannot encode clear-history fallback key: invalid utf8".into());
    }
    let mods = parse_mods(&input.mods)?;
    let consumed_mods = parse_mods(&input.consumed_mods)?;
    if consumed_mods.0 & !mods.0 != 0 {
        return Err("cannot encode clear-history fallback key: consumed mods not active".into());
    }
    let norm_key = input
        .key
        .strip_prefix("key-")
        .unwrap_or(&input.key)
        .to_ascii_lowercase();
    let mut ki = ghostty_vt::key_input_from_chord(&norm_key).unwrap_or_default();
    ki.mods = mods;
    ki.consumed_mods = consumed_mods;
    ki.composing = input.composing;
    ki.utf8 = utf8;
    ki.unshifted_codepoint = input.unshifted_codepoint.map_or(0, u32::from);
    ki.shifted_codepoint = input.shifted_codepoint.map_or(0, u32::from);
    ki.base_layout_codepoint = input.base_layout_codepoint.map_or(0, u32::from);
    ki.action = match input.action.as_deref() {
        Some("press") => Some(ghostty_vt::KeyAction::Press),
        Some("release") => Some(ghostty_vt::KeyAction::Release),
        Some("repeat") => Some(ghostty_vt::KeyAction::Repeat),
        None => None,
        Some(other) => {
            return Err(format!(
                "cannot encode clear-history fallback key: unknown action {other:?}"
            ));
        }
    };
    ki.macos_option_as_alt = input.macos_option_as_alt;
    Ok(ki)
}

fn to_g_rgb(c: Rgb) -> ghostty_vt::Rgb {
    ghostty_vt::Rgb {
        r: c.r,
        g: c.g,
        b: c.b,
    }
}

fn from_g_rgb(c: ghostty_vt::Rgb) -> Rgb {
    Rgb::new(c.r, c.g, c.b)
}

fn to_g_cursor(s: CursorStyle) -> ghostty_vt::CursorShape {
    match s {
        CursorStyle::Block => ghostty_vt::CursorShape::Block,
        CursorStyle::Underline => ghostty_vt::CursorShape::Underline,
        CursorStyle::Bar => ghostty_vt::CursorShape::Bar,
    }
}

fn from_g_cursor(s: ghostty_vt::CursorShape) -> CursorStyle {
    match s {
        ghostty_vt::CursorShape::Bar => CursorStyle::Bar,
        ghostty_vt::CursorShape::Underline => CursorStyle::Underline,
        ghostty_vt::CursorShape::Block | ghostty_vt::CursorShape::BlockHollow => CursorStyle::Block,
    }
}

fn parse_mods(names: &[String]) -> Result<ghostty_vt::Mods, String> {
    let mut m = ghostty_vt::Mods::default();
    for name in names {
        match name.as_str() {
            "shift" => m = m | ghostty_vt::Mods::SHIFT,
            "control" | "ctrl" => m = m | ghostty_vt::Mods::CTRL,
            "alt" | "option" => m = m | ghostty_vt::Mods::ALT,
            "super" | "cmd" | "command" => m = m | ghostty_vt::Mods::SUPER,
            "caps_lock" | "caps-lock" => m = m | ghostty_vt::Mods::CAPS_LOCK,
            "num_lock" | "num-lock" => m = m | ghostty_vt::Mods::NUM_LOCK,
            other => {
                return Err(format!(
                    "cannot encode clear-history fallback key: unknown mod {other:?}"
                ));
            }
        }
    }
    Ok(m)
}
