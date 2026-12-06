//! Pluggable headless VT backend for remote PTY process snapshots.
//!
//! Decoupled from `ghostty-vt` via a `OnceLock` factory so `cmux-remote` (and `acpmux`
//! through it) compiles in parallel with `ghostty-vt-sys`'s Zig build. The `cmux-remote-vt`
//! crate installs the real `ghostty-vt` factory at startup; `cmux-remote`'s own unit tests
//! fall back to `ghostty-vt` directly through `[dev-dependencies]`.

use std::sync::OnceLock;

use cmux_remote_protocol::{ProcessId, ProcessTerminalSnapshot, RpcError};

/// Headless VT emulator backing `WorkspaceService` PTY process snapshots.
pub trait ProcessTerminalBackend: Send {
    fn vt_write(&mut self, bytes: &[u8]);
    fn resize(&mut self, cols: u16, rows: u16) -> Result<(), RpcError>;
    fn cols(&self) -> u16;
    fn rows(&self) -> u16;
    fn snapshot(
        &mut self,
        process: ProcessId,
        through_sequence: u64,
    ) -> Result<ProcessTerminalSnapshot, RpcError>;
}

pub type ProcessTerminalFactory =
    fn(u16, u16, usize) -> Result<Box<dyn ProcessTerminalBackend>, RpcError>;

static TERMINAL_FACTORY: OnceLock<ProcessTerminalFactory> = OnceLock::new();

/// Installs the headless VT backend factory (`cmux_remote_vt::install`).
pub fn install_terminal_factory(factory: ProcessTerminalFactory) -> bool {
    TERMINAL_FACTORY.set(factory).is_ok()
}

pub(super) fn create_terminal(
    cols: u16,
    rows: u16,
    scrollback_bytes: usize,
) -> Result<Box<dyn ProcessTerminalBackend>, RpcError> {
    if let Some(factory) = TERMINAL_FACTORY.get() {
        return factory(cols, rows, scrollback_bytes);
    }
    #[cfg(test)]
    {
        test_ghostty::create_terminal(cols, rows, scrollback_bytes)
    }
    #[cfg(not(test))]
    Err(RpcError::new(
        "terminal-model-failed",
        "process terminal backend not installed (call cmux_remote_vt::install)",
    ))
}

#[cfg(test)]
mod test_ghostty {
    use cmux_remote_protocol::{
        ProcessId, ProcessTerminalColor, ProcessTerminalCursor, ProcessTerminalCursorStyle,
        ProcessTerminalRow, ProcessTerminalSize, ProcessTerminalSnapshot, ProcessTerminalStyledRun,
        ProcessTerminalUnderline, RpcError,
    };

    use super::ProcessTerminalBackend;

    struct TestGhosttyTerminal {
        terminal: ghostty_vt::Terminal,
        render: ghostty_vt::RenderState,
    }

    impl ProcessTerminalBackend for TestGhosttyTerminal {
        fn vt_write(&mut self, bytes: &[u8]) {
            self.terminal.vt_write(bytes);
        }

        fn resize(&mut self, cols: u16, rows: u16) -> Result<(), RpcError> {
            self.terminal.resize(cols, rows, 0, 0).map_err(err)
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
            self.render.update(&mut self.terminal).map_err(err)?;
            let scrollback_rows = self.terminal.history_rows();
            let frame = self.render.build_frame().map_err(err)?;
            let (cols, rows) = frame.size;
            let rows = (0..rows)
                .map(|row| ProcessTerminalRow {
                    row,
                    runs: frame
                        .row_runs(row)
                        .unwrap_or_default()
                        .into_iter()
                        .map(|run| ProcessTerminalStyledRun {
                            text: run.text,
                            fg: run.fg.map(rgb),
                            bg: run.bg.map(rgb),
                            attrs: run.attrs,
                            underline: run.underline.map(ul),
                            width_hint: run.width_hint,
                        })
                        .collect(),
                })
                .collect();
            let (style, blink) = frame.cursor_visual;
            let (x, y, visible) = frame.cursor.map(|c| (c.x, c.y, true)).unwrap_or((0, 0, false));
            Ok(ProcessTerminalSnapshot {
                process,
                size: ProcessTerminalSize { cols, rows: frame.size.1 },
                rows,
                cursor: ProcessTerminalCursor {
                    x,
                    y,
                    style: match style {
                        ghostty_vt::CursorShape::Bar => ProcessTerminalCursorStyle::Bar,
                        ghostty_vt::CursorShape::Underline => ProcessTerminalCursorStyle::Underline,
                        ghostty_vt::CursorShape::Block | ghostty_vt::CursorShape::BlockHollow => {
                            ProcessTerminalCursorStyle::Block
                        }
                    },
                    blink,
                    visible,
                    color: frame.cursor_color.map(rgb),
                },
                default_fg: rgb(frame.default_colors.1),
                default_bg: rgb(frame.default_colors.0),
                scrollback_rows,
                through_sequence,
            })
        }
    }

    pub(super) fn create_terminal(
        cols: u16,
        rows: u16,
        scrollback_bytes: usize,
    ) -> Result<Box<dyn ProcessTerminalBackend>, RpcError> {
        let terminal = ghostty_vt::Terminal::new(
            cols,
            rows,
            scrollback_bytes,
            ghostty_vt::Callbacks::default(),
        )
        .map_err(err)?;
        let render = ghostty_vt::RenderState::new().map_err(err)?;
        Ok(Box::new(TestGhosttyTerminal { terminal, render }))
    }

    fn rgb(color: ghostty_vt::Rgb) -> ProcessTerminalColor {
        ProcessTerminalColor { r: color.r, g: color.g, b: color.b }
    }

    fn ul(underline: ghostty_vt::UnderlineStyle) -> ProcessTerminalUnderline {
        match underline {
            ghostty_vt::UnderlineStyle::Single => ProcessTerminalUnderline::Single,
            ghostty_vt::UnderlineStyle::Double => ProcessTerminalUnderline::Double,
            ghostty_vt::UnderlineStyle::Curly => ProcessTerminalUnderline::Curly,
            ghostty_vt::UnderlineStyle::Dotted => ProcessTerminalUnderline::Dotted,
            ghostty_vt::UnderlineStyle::Dashed => ProcessTerminalUnderline::Dashed,
        }
    }

    fn err(error: ghostty_vt::Error) -> RpcError {
        RpcError::new("terminal-model-failed", error.to_string())
    }
}
