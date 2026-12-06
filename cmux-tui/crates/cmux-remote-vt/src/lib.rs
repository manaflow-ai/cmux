//! `ghostty-vt` implementation of `cmux_remote::workspace::ProcessTerminalBackend`.
//!
//! Kept in its own leaf crate so `cmux-remote` (and `acpmux` through it) carries no direct
//! dependency on `ghostty-vt` / `ghostty-vt-sys`, allowing `acpmux` and `ghostty-vt-sys` to
//! compile concurrently on clean builds.

use cmux_remote::workspace::{ProcessTerminalBackend, install_terminal_factory};
use cmux_remote_protocol::{
    ProcessId, ProcessTerminalColor, ProcessTerminalCursor, ProcessTerminalCursorStyle,
    ProcessTerminalRow, ProcessTerminalSize, ProcessTerminalSnapshot, ProcessTerminalStyledRun,
    ProcessTerminalUnderline, RpcError,
};

struct GhosttyProcessTerminal {
    terminal: ghostty_vt::Terminal,
    render: ghostty_vt::RenderState,
}

impl ProcessTerminalBackend for GhosttyProcessTerminal {
    fn vt_write(&mut self, bytes: &[u8]) {
        self.terminal.vt_write(bytes);
    }

    fn resize(&mut self, cols: u16, rows: u16) -> Result<(), RpcError> {
        self.terminal.resize(cols, rows, 0, 0).map_err(terminal_model_error)
    }

    fn cols(&self) -> u16 {
        self.terminal.cols()
    }

    fn rows(&self) -> u16 {
        self.terminal.rows()
    }

    fn snapshot(
        &mut self,
        process: ProcessId,
        through_sequence: u64,
    ) -> Result<ProcessTerminalSnapshot, RpcError> {
        self.render.update(&mut self.terminal).map_err(terminal_model_error)?;
        let scrollback_rows = self.terminal.history_rows();
        let frame = self.render.build_frame().map_err(terminal_model_error)?;
        Ok(process_terminal_snapshot(process, &frame, scrollback_rows, through_sequence))
    }
}

/// Installs the `ghostty-vt` terminal model factory into `cmux-remote`.
/// Idempotent: subsequent calls are harmless no-ops.
pub fn install() -> bool {
    install_terminal_factory(create_terminal)
}

fn create_terminal(
    cols: u16,
    rows: u16,
    scrollback_bytes: usize,
) -> Result<Box<dyn ProcessTerminalBackend>, RpcError> {
    let terminal =
        ghostty_vt::Terminal::new(cols, rows, scrollback_bytes, ghostty_vt::Callbacks::default())
            .map_err(terminal_model_error)?;
    let render = ghostty_vt::RenderState::new().map_err(terminal_model_error)?;
    Ok(Box::new(GhosttyProcessTerminal { terminal, render }))
}

fn process_terminal_snapshot(
    process: ProcessId,
    frame: &ghostty_vt::RenderFrame,
    scrollback_rows: u32,
    through_sequence: u64,
) -> ProcessTerminalSnapshot {
    let (cols, rows) = frame.size;
    let rows = (0..rows)
        .map(|row| ProcessTerminalRow {
            row,
            runs: frame
                .row_runs(row)
                .unwrap_or_default()
                .into_iter()
                .map(process_terminal_run)
                .collect(),
        })
        .collect();
    let (style, blink) = frame.cursor_visual;
    let (x, y, visible) =
        frame.cursor.map(|cursor| (cursor.x, cursor.y, true)).unwrap_or((0, 0, false));
    ProcessTerminalSnapshot {
        process,
        size: ProcessTerminalSize { cols, rows: frame.size.1 },
        rows,
        cursor: ProcessTerminalCursor {
            x,
            y,
            style: process_terminal_cursor_style(style),
            blink,
            visible,
            color: frame.cursor_color.map(process_terminal_color),
        },
        default_fg: process_terminal_color(frame.default_colors.1),
        default_bg: process_terminal_color(frame.default_colors.0),
        scrollback_rows,
        through_sequence,
    }
}

fn process_terminal_run(run: ghostty_vt::StyledRun) -> ProcessTerminalStyledRun {
    ProcessTerminalStyledRun {
        text: run.text,
        fg: run.fg.map(process_terminal_color),
        bg: run.bg.map(process_terminal_color),
        attrs: run.attrs,
        underline: run.underline.map(process_terminal_underline),
        width_hint: run.width_hint,
    }
}

fn process_terminal_color(color: ghostty_vt::Rgb) -> ProcessTerminalColor {
    ProcessTerminalColor { r: color.r, g: color.g, b: color.b }
}

fn process_terminal_cursor_style(style: ghostty_vt::CursorShape) -> ProcessTerminalCursorStyle {
    match style {
        ghostty_vt::CursorShape::Bar => ProcessTerminalCursorStyle::Bar,
        ghostty_vt::CursorShape::Underline => ProcessTerminalCursorStyle::Underline,
        ghostty_vt::CursorShape::Block | ghostty_vt::CursorShape::BlockHollow => {
            ProcessTerminalCursorStyle::Block
        }
    }
}

fn process_terminal_underline(underline: ghostty_vt::UnderlineStyle) -> ProcessTerminalUnderline {
    match underline {
        ghostty_vt::UnderlineStyle::Single => ProcessTerminalUnderline::Single,
        ghostty_vt::UnderlineStyle::Double => ProcessTerminalUnderline::Double,
        ghostty_vt::UnderlineStyle::Curly => ProcessTerminalUnderline::Curly,
        ghostty_vt::UnderlineStyle::Dotted => ProcessTerminalUnderline::Dotted,
        ghostty_vt::UnderlineStyle::Dashed => ProcessTerminalUnderline::Dashed,
    }
}

fn terminal_model_error(error: ghostty_vt::Error) -> RpcError {
    RpcError::new("terminal-model-failed", error.to_string())
}
