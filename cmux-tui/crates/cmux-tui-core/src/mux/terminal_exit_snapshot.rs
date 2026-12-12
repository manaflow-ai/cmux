//! Terminal output and exit snapshots read from state: plain output rendering, output read results, run placements, and exit snapshots.

use super::*;
use cmux_json::JsonSet as _;

/// Render raw terminal output bytes to plain text by replaying them through
/// a fresh terminal emulator sized to the recorded geometry, then formatting
/// the full page list without escapes ([`ghostty_vt::Terminal::plain_text`]).
///
/// The emulator's scrollback budget is a fixed cap (pages are allocated as
/// rows arrive, so the cap costs nothing until it is used). Ghostty evicts
/// the oldest page only once its pages would pass the cap, so resident pages
/// below the last quarter of it prove no row was lost. A projection that
/// reaches that zone may have lost its oldest rows and is refused with
/// [`ProjectionTooLarge`] rather than claimed complete; the reader then
/// renders a smaller window. (The input byte count says nothing about rows:
/// many short lines take far more resident bytes than their replay.)
///
/// Line feeds are no row count: a full-screen program (an agent's TUI, a
/// scroll region, the alternate screen) moves the cursor up and prints line
/// feeds again over the same rows, so thousands of line feeds can leave a
/// screenful. Comparing the two refused every such window above a few KiB
/// (FEEDBACK 9a: 12000 bytes failed where 8192 read).
///
/// The formatter trims trailing blank rows, so a window that ends on a line
/// feed would lose it, and a client that appends each window from its
/// `next_offset` would run the next window's first line into this one's last
/// (`2` and `3` read `23`). The text ends with as many line feeds as the
/// bytes did after their last printed character.
pub(super) fn render_terminal_output_plain<'a>(
    chunks: impl Iterator<Item = &'a [u8]> + Clone,
    cols: u16,
    rows: u16,
) -> anyhow::Result<String> {
    render_terminal_output_plain_with_scrollback(chunks, cols, rows, MAX_RENDER_SCROLLBACK_BYTES)
}

/// [`render_terminal_output_plain`] that keeps what survives instead of
/// refusing: for a window that cannot get smaller (a few KiB whose scroll
/// sequences alone make more rows than the cap holds).
pub(super) fn render_terminal_output_plain_lossy(
    bytes: &[u8],
    cols: u16,
    rows: u16,
) -> anyhow::Result<String> {
    render(std::iter::once(bytes), cols, rows, MAX_RENDER_SCROLLBACK_BYTES, false)
}

/// The projection's scrollback cap.
const MAX_RENDER_SCROLLBACK_BYTES: usize = 64 * 1024 * 1024;

/// A projection that may have evicted rows: its resident pages reached the
/// last quarter of its scrollback budget, where Ghostty starts reusing the
/// oldest page (a page is far under a quarter of the budget). The window is
/// too large to render whole; read a smaller one.
#[derive(Debug)]
pub(crate) struct ProjectionTooLarge;

impl fmt::Display for ProjectionTooLarge {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("terminal output projection exceeded its bounded history budget")
    }
}

impl std::error::Error for ProjectionTooLarge {}

pub(super) fn render_terminal_output_plain_with_scrollback<'a>(
    chunks: impl Iterator<Item = &'a [u8]> + Clone,
    cols: u16,
    rows: u16,
    scrollback: usize,
) -> anyhow::Result<String> {
    render(chunks, cols, rows, scrollback, true)
}

fn render<'a>(
    chunks: impl Iterator<Item = &'a [u8]>,
    cols: u16,
    rows: u16,
    scrollback: usize,
    refuse_eviction: bool,
) -> anyhow::Result<String> {
    let mut terminal = ghostty_vt::Terminal::new(
        cols.max(1),
        rows.max(1),
        scrollback,
        ghostty_vt::Callbacks::default(),
    )?;
    let mut ends = TrailingLineFeeds::default();
    for chunk in chunks {
        terminal.vt_write(chunk);
        ends.scan(chunk);
    }
    let eviction_zone = (scrollback as u64).saturating_mul(3) / 4;
    if refuse_eviction
        && terminal.primary_resident_bytes().is_some_and(|resident| resident >= eviction_zone)
    {
        return Err(ProjectionTooLarge.into());
    }
    let mut text = terminal.plain_text()?;
    text.truncate(text.trim_end_matches('\n').len());
    text.extend(std::iter::repeat_n('\n', ends.count));
    Ok(text)
}

/// The line feeds after the last printed character of a byte stream, read
/// across chunk boundaries. Carriage returns, spaces, tabs, other controls and
/// escape sequences (CSI, the string sequences, two-byte) print nothing, so they neither count
/// nor reset the count.
#[derive(Default)]
struct TrailingLineFeeds {
    count: usize,
    state: EscapeState,
}

#[derive(Default, Clone, Copy, PartialEq, Eq)]
enum EscapeState {
    #[default]
    Ground,
    Escape,
    Csi,
    Osc,
}

impl TrailingLineFeeds {
    fn scan(&mut self, bytes: &[u8]) {
        for &b in bytes {
            self.state = match (self.state, b) {
                (EscapeState::Ground, b'\n') => {
                    self.count += 1;
                    EscapeState::Ground
                }
                (_, 0x1b) => EscapeState::Escape,
                (EscapeState::Ground, b) if b <= b' ' || b == 0x7f => EscapeState::Ground,
                (EscapeState::Ground, _) => {
                    self.count = 0;
                    EscapeState::Ground
                }
                (EscapeState::Escape, b'[') => EscapeState::Csi,
                // OSC, DCS, SOS, PM and APC strings end at BEL or ST (ESC \).
                (EscapeState::Escape, b']' | b'P' | b'X' | b'^' | b'_') => EscapeState::Osc,
                (EscapeState::Escape, _) => EscapeState::Ground,
                (EscapeState::Csi, 0x40..=0x7e) => EscapeState::Ground,
                (EscapeState::Csi, _) => EscapeState::Csi,
                (EscapeState::Osc, 0x07) => EscapeState::Ground,
                (EscapeState::Osc, _) => EscapeState::Osc,
            };
        }
    }
}

pub(super) fn terminal_output_read_result(
    text: String,
    start_offset: u64,
    next_offset: u64,
    complete: bool,
    snapshot: bool,
) -> Value {
    serde_json::json!({
        "text": text,
        "start_offset": start_offset.to_string(),
        "next_offset": next_offset.to_string(),
        "complete": complete,
        "snapshot": snapshot,
    })
}

pub(super) fn run_placement_for_surface(state: &State, surface: SurfaceId) -> Option<RunPlacement> {
    let pane = state.pane_of(surface)?;
    let (workspace_index, screen_index) = state.screen_of(pane)?;
    Some(RunPlacement {
        surface,
        pane,
        screen: state.workspaces[workspace_index].screens[screen_index].id,
        workspace: state.workspaces[workspace_index].id,
    })
}

pub(super) fn terminal_exit_snapshot_in_state(
    registry: &WorkspaceRegistry,
    state: &State,
    terminal_id: &str,
) -> anyhow::Result<Value> {
    let public_id = registry
        .terminal_resource_id(terminal_id)?
        .ok_or_else(|| anyhow::anyhow!("terminal {terminal_id} has no public resource id"))?;
    let content_id = ContentPublicId::Terminal(public_id.clone());
    // The terminal's own tabs by the content index, in the topology's order
    // (pane, position). Loading the whole topology per exit made a reboot's
    // adoption O(lost terminals x topology): 1.5 s of 2.8 s for 462 losses on
    // a nightly registry (Lawrence 2026-10-29).
    let tab_ids = registry
        .resource_tabs_of_content(public_id.as_str())?
        .into_iter()
        .map(|tab| tab.public_id)
        .collect::<Vec<_>>();
    let surface = state.surface_by_content_public_id(&content_id);
    let (cols, rows) = surface.map(|surface| surface.size()).unwrap_or((80, 24));
    let mut snapshot = serde_json::json!({
        "id": public_id,
        "tab_id": tab_ids.first(),
        "tab_ids": tab_ids,
        "title": surface.map(|surface| surface.title()).unwrap_or_default(),
        "cols": cols.max(1),
        "rows": rows.max(1),
        "running": false,
    });
    if let Some(cwd) = surface.and_then(|surface| surface.published_directory()) {
        snapshot.set("cwd", serde_json::json!(cwd));
    }
    Ok(snapshot)
}
