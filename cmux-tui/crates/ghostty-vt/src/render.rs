use std::collections::HashMap;
use std::ffi::c_void;
use std::mem::MaybeUninit;
use std::ptr;
use std::sync::Arc;

use ghostty_vt_sys as sys;

use crate::kitty::{self, KittyGraphicsSnapshot};
use crate::render_cells::{self, CellBitLayout, FrameRowCache};
use crate::terminal::{Rgb, Terminal};
use crate::{Result, check};

/// Global dirty state after a [`RenderState::update`].
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Dirty {
    Clean,
    Partial,
    Full,
}

/// Cursor visual shape.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CursorShape {
    Bar,
    Block,
    Underline,
    BlockHollow,
}

/// Cursor state within the viewport.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct CursorInfo {
    pub x: u16,
    pub y: u16,
    pub shape: CursorShape,
    pub blinking: bool,
}

/// A terminal color as authored by the application, before palette resolution.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum ColorSpec {
    #[default]
    Default,
    Palette(u8),
    Rgb(Rgb),
}

/// The width role of a cell in Ghostty's grid.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum CellWidth {
    /// A normal one-column cell.
    #[default]
    Narrow,
    /// The lead cell of a two-column grapheme.
    Wide,
    /// The trailing spacer cell of a two-column grapheme.
    SpacerTail,
    /// An end-of-row spacer inserted before a wide grapheme soft-wraps.
    SpacerHead,
}

/// The exact SGR underline variant for a cell or rendered run.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum UnderlineStyle {
    Single,
    Double,
    Curly,
    Dotted,
    Dashed,
}

/// Protocol-v7 attribute bits produced by [`Cell::attrs`].
pub const ATTR_BOLD: u16 = 0x0001;
pub const ATTR_ITALIC: u16 = 0x0002;
pub const ATTR_STRIKETHROUGH: u16 = 0x0004;
pub const ATTR_INVERSE: u16 = 0x0008;
pub const ATTR_FAINT: u16 = 0x0010;
pub const ATTR_INVISIBLE: u16 = 0x0020;
pub const ATTR_BLINK: u16 = 0x0040;

/// One rendered cell.
///
/// `text` is empty for blank cells (draw a space with `bg`). [`Cell::width`]
/// distinguishes those blanks from the empty trailing cell of a wide
/// grapheme. `fg` and `bg` preserve the authored color form for the local
/// TUI, while `resolved_fg` and `resolved_bg` contain protocol-ready RGB.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Cell {
    pub text: String,
    pub width: CellWidth,
    pub fg: ColorSpec,
    pub bg: ColorSpec,
    pub resolved_fg: Option<Rgb>,
    pub resolved_bg: Option<Rgb>,
    pub bold: bool,
    pub faint: bool,
    pub italic: bool,
    pub underline: bool,
    pub underline_style: Option<UnderlineStyle>,
    pub strikethrough: bool,
    pub inverse: bool,
    pub blink: bool,
    pub invisible: bool,
}

impl Cell {
    /// Boolean attributes encoded with the protocol-v7 bit assignments.
    pub fn attrs(&self) -> u16 {
        (if self.bold { ATTR_BOLD } else { 0 })
            | (if self.italic { ATTR_ITALIC } else { 0 })
            | (if self.strikethrough { ATTR_STRIKETHROUGH } else { 0 })
            | (if self.inverse { ATTR_INVERSE } else { 0 })
            | (if self.faint { ATTR_FAINT } else { 0 })
            | (if self.invisible { ATTR_INVISIBLE } else { 0 })
            | (if self.blink { ATTR_BLINK } else { 0 })
    }
}

/// A maximal adjacent same-style span ready for protocol-v7 serialization.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct StyledRun {
    pub text: String,
    pub fg: Option<Rgb>,
    pub bg: Option<Rgb>,
    pub attrs: u16,
    pub underline: Option<UnderlineStyle>,
    /// Grid columns covered when Unicode width alone is ambiguous.
    pub width_hint: Option<u16>,
}

/// Convert styled cell rows into maximal protocol-v7 runs.
///
/// Blank narrow cells become spaces. A wide lead contributes its grapheme
/// once and its immediately following spacer contributes only a grid column,
/// so no empty-text spacer run is emitted. An orphan spacer is represented as
/// a space to keep every returned run drawable and width-accounted.
pub fn rows_to_runs<R: AsRef<[Cell]>>(rows: &[R]) -> Vec<Vec<StyledRun>> {
    rows.iter().map(|row| row_to_runs(row.as_ref())).collect()
}

/// One viewport row of a [`RenderFrame`]. A row that did not change since the
/// render state's previous frame is the same allocation in both frames.
pub type RenderRow = Arc<[Cell]>;

/// An immutable terminal frame whose damage can be read by any number of
/// consumers.
#[derive(Debug, Clone)]
pub struct RenderFrame {
    pub seq: u64,
    pub dirty: Dirty,
    pub size: (u16, u16),
    pub cursor: Option<CursorInfo>,
    pub cursor_visual: (CursorShape, bool),
    pub cursor_color: Option<Rgb>,
    pub default_colors: (Rgb, Rgb),
    pub dirty_rows: Vec<u16>,
    pub kitty_graphics: Arc<KittyGraphicsSnapshot>,
    pub kitty_graphics_delta: Arc<KittyGraphicsFrameDelta>,
    rows: Arc<[RenderRow]>,
}

/// Shared change metadata computed once when a terminal graphics snapshot is
/// produced, then reused by every render attachment.
#[derive(Debug, Clone, Default)]
pub struct KittyGraphicsFrameDelta {
    pub snapshot_id: u64,
    pub previous_snapshot_id: Option<u64>,
    pub image_revision: u64,
    pub placement_revision: u64,
    pub image_generations: Arc<[(u32, u64)]>,
    pub changed_image_ids: Arc<[u32]>,
    pub removed_image_ids: Arc<[u32]>,
}

fn image_generation_delta(previous: &[(u32, u64)], next: &[(u32, u64)]) -> (Vec<u32>, Vec<u32>) {
    let mut changed = Vec::new();
    let mut removed = Vec::new();
    let (mut previous_index, mut next_index) = (0, 0);
    while previous_index < previous.len() || next_index < next.len() {
        match (previous.get(previous_index), next.get(next_index)) {
            (Some(&(previous_id, previous_generation)), Some(&(next_id, next_generation))) => {
                if previous_id < next_id {
                    removed.push(previous_id);
                    previous_index = previous_index.saturating_add(1);
                } else if next_id < previous_id {
                    changed.push(next_id);
                    next_index = next_index.saturating_add(1);
                } else {
                    if previous_generation != next_generation {
                        changed.push(next_id);
                    }
                    previous_index = previous_index.saturating_add(1);
                    next_index = next_index.saturating_add(1);
                }
            }
            (Some(&(previous_id, _)), None) => {
                removed.push(previous_id);
                previous_index = previous_index.saturating_add(1);
            }
            (None, Some(&(next_id, _))) => {
                changed.push(next_id);
                next_index = next_index.saturating_add(1);
            }
            (None, None) => break,
        }
    }
    (changed, removed)
}

impl RenderFrame {
    /// All viewport rows in this immutable snapshot.
    pub fn styled_rows(&self) -> &[RenderRow] {
        &self.rows
    }

    /// One viewport row from this immutable snapshot.
    pub fn styled_row(&self, row: u16) -> Option<&[Cell]> {
        self.rows.get(usize::from(row)).map(|cells| &**cells)
    }

    /// Assemble all snapshot rows into protocol-v7 runs.
    pub fn runs(&self) -> Vec<Vec<StyledRun>> {
        rows_to_runs(&self.rows)
    }

    /// Assemble one snapshot row into protocol-v7 runs.
    pub fn row_runs(&self, row: u16) -> Option<Vec<StyledRun>> {
        self.styled_row(row).map(row_to_runs)
    }
}

/// Snapshot of everything needed to draw one frame of a terminal.
///
/// Update it while holding exclusive access to the [`Terminal`]; reading
/// afterwards no longer touches the terminal, so pty IO can continue
/// concurrently.
pub struct RenderState {
    raw: sys::GhosttyRenderState,
    rows: sys::GhosttyRenderStateRowIterator,
    cells: sys::GhosttyRenderStateRowCells,
    row_buf: Vec<Cell>,
    grapheme_buf: Vec<u32>,
    palette: [Rgb; 256],
    default_palette: [Rgb; 256],
    palette_valid: bool,
    palette_gen: u64,
    default_palette_gen: u64,
    kitty_graphics: Arc<KittyGraphicsSnapshot>,
    kitty_graphics_delta: Arc<KittyGraphicsFrameDelta>,
    kitty_pixel_cache: HashMap<u64, Arc<[u8]>>,
    kitty_terminal_instance_id: Option<u64>,
    next_frame_seq: u64,
    /// The rows of the last frame [`Self::build_frame`] built, reused by the
    /// next frame for every row that is not dirty (see [`FrameRowCache`]).
    frame_rows: FrameRowCache,
}

unsafe impl Send for RenderState {}

impl RenderState {
    pub fn new() -> Result<Self> {
        let mut raw: sys::GhosttyRenderState = ptr::null_mut();
        check(unsafe { sys::ghostty_render_state_new(ptr::null(), &mut raw) })?;
        let mut rows: sys::GhosttyRenderStateRowIterator = ptr::null_mut();
        if let Err(e) =
            check(unsafe { sys::ghostty_render_state_row_iterator_new(ptr::null(), &mut rows) })
        {
            unsafe { sys::ghostty_render_state_free(raw) };
            return Err(e);
        }
        let mut cells: sys::GhosttyRenderStateRowCells = ptr::null_mut();
        if let Err(e) =
            check(unsafe { sys::ghostty_render_state_row_cells_new(ptr::null(), &mut cells) })
        {
            unsafe {
                sys::ghostty_render_state_row_iterator_free(rows);
                sys::ghostty_render_state_free(raw);
            }
            return Err(e);
        }
        Ok(RenderState {
            raw,
            rows,
            cells,
            row_buf: Vec::new(),
            grapheme_buf: Vec::new(),
            palette: [Rgb::default(); 256],
            default_palette: [Rgb::default(); 256],
            palette_valid: false,
            palette_gen: 0,
            default_palette_gen: 0,
            kitty_graphics: Arc::new(KittyGraphicsSnapshot::default()),
            kitty_graphics_delta: Arc::new(KittyGraphicsFrameDelta::default()),
            kitty_pixel_cache: HashMap::new(),
            kitty_terminal_instance_id: None,
            next_frame_seq: 0,
            frame_rows: FrameRowCache::default(),
        })
    }

    /// Snapshot the terminal's viewport into this render state.
    pub fn update(&mut self, terminal: &mut Terminal) -> Result<()> {
        let terminal_instance_id = terminal.instance_id();
        let same_terminal = self.kitty_terminal_instance_id == Some(terminal_instance_id);
        if !same_terminal {
            self.frame_rows.invalidate();
        }
        // A failed update may leave rows rebuilt but not reported as dirty.
        if let Err(error) =
            check(unsafe { sys::ghostty_render_state_update(self.raw, terminal.raw()) })
        {
            self.frame_rows.invalidate();
            return Err(error);
        }
        let default_palette_gen = terminal.default_palette_gen();
        let default_palette_changed =
            !same_terminal || self.default_palette_gen != default_palette_gen;
        if default_palette_changed {
            self.default_palette =
                terminal_palette(terminal.raw(), sys::GHOSTTY_TERMINAL_DATA_COLOR_PALETTE_DEFAULT)?;
            self.default_palette_gen = default_palette_gen;
        }
        // libghostty marks Terminal.Dirty.palette on any palette mutation,
        // which forces a full redraw (`Dirty::Full`). Skip the 768-byte
        // palette copy on clean and partial frames for the same terminal.
        if !self.palette_valid || default_palette_changed || self.dirty() == Dirty::Full {
            let next_palette =
                terminal_palette(terminal.raw(), sys::GHOSTTY_TERMINAL_DATA_COLOR_PALETTE)?;
            if !self.palette_valid || next_palette != self.palette {
                self.palette = next_palette;
                self.palette_gen = self.palette_gen.wrapping_add(1);
                self.palette_valid = true;
            }
        }
        if let Some(graphics) =
            kitty::snapshot_for_render(terminal, &mut self.kitty_pixel_cache, !same_terminal)?
        {
            let image_generations = graphics
                .images
                .iter()
                .map(|image| (image.id, image.generation))
                .collect::<Vec<_>>();
            let (changed_image_ids, removed_image_ids) = if same_terminal {
                image_generation_delta(
                    &self.kitty_graphics_delta.image_generations,
                    &image_generations,
                )
            } else {
                let (_, removed) = image_generation_delta(
                    &self.kitty_graphics_delta.image_generations,
                    &image_generations,
                );
                (image_generations.iter().map(|(id, _)| *id).collect(), removed)
            };
            let image_changed = !changed_image_ids.is_empty() || !removed_image_ids.is_empty();
            let placement_changed =
                !same_terminal || self.kitty_graphics.placements != graphics.placements;
            let snapshot_id = self.kitty_graphics_delta.snapshot_id.wrapping_add(1).max(1);
            self.kitty_graphics_delta = Arc::new(KittyGraphicsFrameDelta {
                snapshot_id,
                previous_snapshot_id: same_terminal
                    .then_some(self.kitty_graphics_delta.snapshot_id),
                image_revision: if image_changed {
                    self.kitty_graphics_delta.image_revision.wrapping_add(1)
                } else {
                    self.kitty_graphics_delta.image_revision
                },
                placement_revision: if placement_changed {
                    self.kitty_graphics_delta.placement_revision.wrapping_add(1)
                } else {
                    self.kitty_graphics_delta.placement_revision
                },
                image_generations: image_generations.into(),
                changed_image_ids: changed_image_ids.into(),
                removed_image_ids: removed_image_ids.into(),
            });
            self.kitty_graphics = Arc::new(graphics);
        }
        self.kitty_terminal_instance_id = Some(terminal_instance_id);
        Ok(())
    }

    /// Snapshot all Kitty images while sharing this renderer's immutable pixel
    /// cache with its live frames.
    pub fn snapshot_kitty_graphics(
        &mut self,
        terminal: &Terminal,
        include_unplaced: bool,
    ) -> Result<Arc<KittyGraphicsSnapshot>> {
        Ok(Arc::new(kitty::snapshot(terminal, &mut self.kitty_pixel_cache, include_unplaced)?))
    }

    /// Release renderer-owned Kitty pixels after the process owner lowers a
    /// terminal's native storage share. The next update rebuilds only images
    /// that survived libghostty's eviction.
    pub fn clear_kitty_graphics_cache(&mut self) {
        self.kitty_graphics = Arc::new(KittyGraphicsSnapshot::default());
        self.kitty_pixel_cache.clear();
        self.kitty_terminal_instance_id = None;
    }

    fn get<T: Default>(&self, data: sys::GhosttyRenderStateData) -> Result<T> {
        let mut out = T::default();
        check(unsafe {
            sys::ghostty_render_state_get(self.raw, data, &mut out as *mut T as *mut c_void)
        })?;
        Ok(out)
    }

    pub fn dirty(&self) -> Dirty {
        match self.get::<sys::GhosttyRenderStateDirty>(sys::GHOSTTY_RENDER_STATE_DATA_DIRTY) {
            Ok(sys::GHOSTTY_RENDER_STATE_DIRTY_PARTIAL) => Dirty::Partial,
            Ok(sys::GHOSTTY_RENDER_STATE_DIRTY_FULL) => Dirty::Full,
            _ => Dirty::Clean,
        }
    }

    /// Reset the global dirty flag after drawing a frame.
    pub fn set_clean(&mut self) {
        // The caller may consume the row flags next (walk_rows): the next
        // frame cannot know which rows changed.
        self.frame_rows.invalidate();
        self.clear_dirty();
    }

    fn clear_dirty(&mut self) {
        let value = sys::GHOSTTY_RENDER_STATE_DIRTY_FALSE;
        unsafe {
            sys::ghostty_render_state_set(
                self.raw,
                sys::GHOSTTY_RENDER_STATE_OPT_DIRTY,
                &value as *const _ as *const c_void,
            );
        }
    }

    /// Viewport size as (cols, rows).
    pub fn size(&self) -> (u16, u16) {
        let cols = self.get::<u16>(sys::GHOSTTY_RENDER_STATE_DATA_COLS).unwrap_or(0);
        let rows = self.get::<u16>(sys::GHOSTTY_RENDER_STATE_DATA_ROWS).unwrap_or(0);
        (cols, rows)
    }

    /// Default background and foreground for this frame.
    pub fn default_colors(&self) -> (Rgb, Rgb) {
        let bg = self
            .get::<sys::GhosttyColorRgb>(sys::GHOSTTY_RENDER_STATE_DATA_COLOR_BACKGROUND)
            .map(Rgb::from)
            .unwrap_or_default();
        let fg = self
            .get::<sys::GhosttyColorRgb>(sys::GHOSTTY_RENDER_STATE_DATA_COLOR_FOREGROUND)
            .map(Rgb::from)
            .unwrap_or(Rgb { r: 255, g: 255, b: 255 });
        (bg, fg)
    }

    /// Current palette entry for this frame, including OSC 4 overrides.
    pub fn palette_color(&self, idx: u8) -> Rgb {
        self.palette.get(usize::from(idx)).copied().unwrap_or_default()
    }

    /// Whether this frame's palette entry differs from the terminal default.
    pub fn palette_overridden(&self, idx: u8) -> bool {
        let idx = usize::from(idx);
        self.palette.get(idx) != self.default_palette.get(idx)
    }

    /// Read both cursor position and visual style in one bulk FFI call,
    /// falling back to the per-field getters if unavailable.
    fn cursor_snapshot(&self) -> Result<(Option<CursorInfo>, (CursorShape, bool))> {
        let mut raw = sys::GhosttyRenderStateCursor {
            size: size_of::<sys::GhosttyRenderStateCursor>(),
            ..Default::default()
        };
        let res = unsafe {
            sys::ghostty_render_state_get(
                self.raw,
                sys::GHOSTTY_RENDER_STATE_DATA_CURSOR,
                (&mut raw as *mut sys::GhosttyRenderStateCursor).cast(),
            )
        };
        if res == sys::GHOSTTY_SUCCESS {
            let shape = cursor_shape_from(raw.visual_style);
            let visual = (shape, raw.blinking);
            let info = (raw.visible && raw.viewport_has_value).then_some(CursorInfo {
                x: raw.viewport_x,
                y: raw.viewport_y,
                shape,
                blinking: raw.blinking,
            });
            return Ok((info, visual));
        }
        let visual = self.cursor_visual()?;
        let info = self.cursor();
        Ok((info, visual))
    }

    /// Cursor state, or `None` when the cursor is invisible or outside the
    /// viewport (e.g. scrolled back).
    pub fn cursor(&self) -> Option<CursorInfo> {
        self.cursor_snapshot().ok().and_then(|(info, _)| info)
    }

    /// Current cursor shape and blink mode, even when the cursor is hidden
    /// or outside the viewport.
    pub fn cursor_visual(&self) -> Result<(CursorShape, bool)> {
        let shape =
            cursor_shape_from(self.get::<sys::GhosttyCursorStyle>(
                sys::GHOSTTY_RENDER_STATE_DATA_CURSOR_VISUAL_STYLE,
            )?);
        let blinking: bool = self.get(sys::GHOSTTY_RENDER_STATE_DATA_CURSOR_BLINKING)?;
        Ok((shape, blinking))
    }

    /// Effective explicit OSC 12 cursor color, if one is set.
    pub fn cursor_color(&self) -> Option<Rgb> {
        let has_value: bool =
            self.get(sys::GHOSTTY_RENDER_STATE_DATA_COLOR_CURSOR_HAS_VALUE).ok()?;
        if !has_value {
            return None;
        }
        self.get::<sys::GhosttyColorRgb>(sys::GHOSTTY_RENDER_STATE_DATA_COLOR_CURSOR)
            .ok()
            .map(Rgb::from)
    }

    /// Consume the current damage once and return a shareable immutable frame.
    ///
    /// Both the global dirty state and every per-row dirty flag are cleared
    /// only after the frame has captured them. Any number of local or remote
    /// renderers can then read the returned frame without touching this state.
    pub fn build_frame(&mut self) -> Result<RenderFrame> {
        let dirty = self.dirty();
        let size = self.size();
        let (cursor, cursor_visual) = self.cursor_snapshot()?;
        let cursor_color = self.cursor_color();
        let default_colors = self.default_colors();
        let mut dirty_rows = Vec::new();

        let rows = render_cells::build_frame_rows(
            self.raw,
            &mut self.rows,
            self.cells,
            &mut self.row_buf,
            &mut self.grapheme_buf,
            &self.palette,
            self.palette_gen,
            dirty,
            size,
            default_colors,
            &mut self.frame_rows,
            &mut dirty_rows,
            render_cells::read_row_fallback,
        )?;

        if dirty == Dirty::Full {
            dirty_rows.clear();
            let count = u16::try_from(rows.len()).unwrap_or(u16::MAX);
            dirty_rows.extend(0..count);
        }
        self.clear_dirty();

        self.next_frame_seq = self.next_frame_seq.wrapping_add(1);
        Ok(RenderFrame {
            seq: self.next_frame_seq,
            dirty,
            size,
            cursor,
            cursor_visual,
            cursor_color,
            default_colors,
            dirty_rows,
            kitty_graphics: self.kitty_graphics.clone(),
            kitty_graphics_delta: self.kitty_graphics_delta.clone(),
            rows,
        })
    }

    /// Walk every row of the snapshot top to bottom. The callback receives
    /// the row index, the row's dirty flag, and its cells. Row dirty flags
    /// are cleared as part of the walk.
    pub fn walk_rows(&mut self, mut f: impl FnMut(usize, bool, &[Cell])) -> Result<()> {
        // The next frame cannot tell which rows this walk saw dirty.
        self.frame_rows.invalidate();
        self.walk_rows_reusing(|_| false, |row, dirty, cells| f(row, dirty, cells.unwrap_or(&[])))
    }

    /// [`Self::walk_rows`] that skips reading the cells of a clean row for
    /// which `keep(row)` is true: the callback gets `None` for it.
    fn walk_rows_reusing(
        &mut self,
        keep: impl Fn(usize) -> bool,
        mut f: impl FnMut(usize, bool, Option<&[Cell]>),
    ) -> Result<()> {
        render_cells::bind_row_iterator(self.raw, &mut self.rows)?;

        let mut row_index = 0usize;
        while unsafe { sys::ghostty_render_state_row_iterator_next(self.rows) } {
            let mut dirty = false;
            unsafe {
                sys::ghostty_render_state_row_get(
                    self.rows,
                    sys::GHOSTTY_RENDER_STATE_ROW_DATA_DIRTY,
                    &mut dirty as *mut _ as *mut c_void,
                );
            }

            if !dirty && keep(row_index) {
                f(row_index, false, None);
                row_index = row_index.saturating_add(1);
                continue;
            }

            if !render_cells::read_row_fast_into(
                self.rows,
                self.cells,
                &mut self.row_buf,
                &mut self.grapheme_buf,
                &self.palette,
            )? {
                render_cells::read_row_fallback(
                    &mut self.row_buf,
                    &mut self.grapheme_buf,
                    self.rows,
                    self.cells,
                )?;
            }

            if dirty {
                render_cells::clear_current_row_dirty(self.rows);
            }

            f(row_index, dirty, Some(&self.row_buf));
            row_index = row_index.saturating_add(1);
        }
        Ok(())
    }

    /// Convenience: the viewport rendered as plain text lines (used by
    /// tests and debugging, not by the TUI hot path).
    pub fn text_lines(&mut self) -> Result<Vec<String>> {
        let mut lines = Vec::new();
        self.walk_rows(|_, _, cells| {
            let mut line = String::new();
            for cell in cells {
                if cell.text.is_empty() {
                    line.push(' ');
                } else {
                    line.push_str(&cell.text);
                }
            }
            lines.push(line.trim_end().to_string());
        })?;
        Ok(lines)
    }
}

pub(crate) fn fill_cell(
    cells: sys::GhosttyRenderStateRowCells,
    cell: &mut Cell,
    grapheme_buf: &mut Vec<u32>,
) {
    cell.text.clear();

    let mut raw = sys::GhosttyCell::default();
    let raw_ok = unsafe {
        sys::ghostty_render_state_row_cells_get(
            cells,
            sys::GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_RAW,
            &mut raw as *mut _ as *mut c_void,
        )
    } == sys::GHOSTTY_SUCCESS;
    cell.width = if raw_ok { cell_width(raw) } else { CellWidth::Narrow };

    let mut grapheme_len: u32 = 0;
    unsafe {
        sys::ghostty_render_state_row_cells_get(
            cells,
            sys::GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_GRAPHEMES_LEN,
            &mut grapheme_len as *mut _ as *mut c_void,
        );
    }
    if grapheme_len > 0 {
        grapheme_buf.clear();
        grapheme_buf.resize(usize::try_from(grapheme_len).unwrap_or(0), 0);
        // The 1.0 ABI takes a GhosttyCodepointBuffer {ptr, cap, len} for this
        // kind, not a bare uint32_t array: handing it the array made the
        // library read codepoints as the destination pointer (SIGSEGV, or
        // blank cells when the write landed somewhere harmless).
        let mut out = sys::GhosttyCodepointBuffer {
            ptr: grapheme_buf.as_mut_ptr(),
            cap: grapheme_buf.len(),
            len: 0,
        };
        let result = unsafe {
            sys::ghostty_render_state_row_cells_get(
                cells,
                sys::GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_GRAPHEMES_BUF,
                &mut out as *mut _ as *mut c_void,
            )
        };
        if result == sys::GHOSTTY_SUCCESS {
            grapheme_buf.truncate(out.len.min(grapheme_buf.len()));
            for &cp in grapheme_buf.iter() {
                cell.text.push(char::from_u32(cp).unwrap_or('\u{FFFD}'));
            }
        }
    }

    let mut style = sys::GhosttyStyle::default();
    let style_ok = unsafe {
        sys::ghostty_render_state_row_cells_get(
            cells,
            sys::GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_STYLE,
            &mut style as *mut _ as *mut c_void,
        )
    } == sys::GHOSTTY_SUCCESS;
    if style_ok {
        apply_style(cell, raw, &style);
    } else {
        let text = std::mem::take(&mut cell.text);
        let width = cell.width;
        *cell = Cell { text, width, ..Cell::default() };
    }

    cell.resolved_fg = render_cell_color(cells, sys::GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_FG_COLOR);
    cell.resolved_bg = render_cell_color(cells, sys::GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_BG_COLOR);
}

pub(crate) fn terminal_palette(
    terminal: sys::GhosttyTerminal,
    data: sys::GhosttyTerminalData,
) -> Result<[Rgb; 256]> {
    let mut palette = [sys::GhosttyColorRgb::default(); 256];
    check(unsafe {
        sys::ghostty_terminal_get(terminal, data, palette.as_mut_ptr() as *mut c_void)
    })?;
    Ok(palette.map(Rgb::from))
}

pub(crate) fn read_grid_ref_cell(
    grid_ref: &sys::GhosttyGridRef,
    palette: &[Rgb; 256],
    grapheme_buf: &mut Vec<u32>,
) -> Result<Cell> {
    let mut raw = sys::GhosttyCell::default();
    check(unsafe { sys::ghostty_grid_ref_cell(grid_ref, &mut raw) })?;

    let mut style = sys::GhosttyStyle::default();
    check(unsafe { sys::ghostty_grid_ref_style(grid_ref, &mut style) })?;

    let mut grapheme_len = 0usize;
    let query =
        unsafe { sys::ghostty_grid_ref_graphemes(grid_ref, ptr::null_mut(), 0, &mut grapheme_len) };
    if query != sys::GHOSTTY_SUCCESS && query != sys::GHOSTTY_OUT_OF_SPACE {
        check(query)?;
    }

    let mut cell = Cell { width: cell_width(raw), ..Cell::default() };
    if grapheme_len > 0 {
        grapheme_buf.clear();
        grapheme_buf.resize(grapheme_len, 0);
        check(unsafe {
            sys::ghostty_grid_ref_graphemes(
                grid_ref,
                grapheme_buf.as_mut_ptr(),
                grapheme_buf.len(),
                &mut grapheme_len,
            )
        })?;
        for &cp in grapheme_buf.iter().take(grapheme_len) {
            cell.text.push(char::from_u32(cp).unwrap_or('\u{FFFD}'));
        }
    }

    apply_style(&mut cell, raw, &style);
    cell.resolved_fg = resolve_color_spec(cell.fg, palette);
    cell.resolved_bg = resolve_color_spec(cell.bg, palette);
    Ok(cell)
}

/// The style half of a [`Cell`], converted once per page style.
#[derive(Clone, Copy, Default, PartialEq, Eq)]
pub(crate) struct CachedStyle {
    pub(crate) bold: bool,
    pub(crate) faint: bool,
    pub(crate) italic: bool,
    pub(crate) underline_style: Option<UnderlineStyle>,
    pub(crate) strikethrough: bool,
    pub(crate) inverse: bool,
    pub(crate) blink: bool,
    pub(crate) invisible: bool,
    pub(crate) fg: ColorSpec,
    pub(crate) style_bg: ColorSpec,
    pub(crate) resolved_fg: Option<Rgb>,
    pub(crate) resolved_style_bg: Option<Rgb>,
}

const GRID_PAGE_STYLE_SLOTS: usize = 32;

/// Reads many cells of one terminal snapshot with fewer FFI calls than
/// [`read_grid_ref_cell`] per cell.
///
/// Each cell costs one `ghostty_grid_ref_cell`, then decodes content tag,
/// width, codepoint, style id, and inline background colors in-process from
/// the packed 64-bit `GhosttyCell` via [`CellBitLayout`] (falling back to
/// `ghostty_cell_get_multi` if the manifest is absent). A page style is
/// fetched once per `(page, style_id)` and cached in a direct-mapped stack
/// cache for the active page backed by a `HashMap` across pages; `style_id == 0`
/// is always the default style and needs no FFI call. Grapheme clusters take
/// their extra call only when the content tag says the cell has one. The output
/// is identical to [`read_grid_ref_cell`] (the oracle tests in
/// `styled_history_tests.rs` hold it to that).
pub(crate) struct GridCellReader<'a> {
    palette: &'a [Rgb; 256],
    layout: Option<&'static CellBitLayout>,
    grapheme_buf: Vec<u32>,
    styles: HashMap<(usize, sys::GhosttyStyleId), CachedStyle>,
    active_node: usize,
    last_style_id: sys::GhosttyStyleId,
    last_style: CachedStyle,
    page_slot_ids: [sys::GhosttyStyleId; GRID_PAGE_STYLE_SLOTS],
    page_slot_styles: [MaybeUninit<CachedStyle>; GRID_PAGE_STYLE_SLOTS],
}

impl<'a> GridCellReader<'a> {
    pub(crate) fn new(palette: &'a [Rgb; 256]) -> Self {
        Self {
            palette,
            layout: CellBitLayout::get(),
            grapheme_buf: Vec::new(),
            styles: HashMap::new(),
            active_node: 0,
            last_style_id: 0,
            last_style: CachedStyle::default(),
            page_slot_ids: [0; GRID_PAGE_STYLE_SLOTS],
            page_slot_styles: [MaybeUninit::uninit(); GRID_PAGE_STYLE_SLOTS],
        }
    }

    pub(crate) fn read(&mut self, grid_ref: &sys::GhosttyGridRef) -> Result<Cell> {
        self.read_with_raw(grid_ref).map(|(cell, _)| cell)
    }

    pub(crate) fn read_with_raw(
        &mut self,
        grid_ref: &sys::GhosttyGridRef,
    ) -> Result<(Cell, sys::GhosttyCell)> {
        let mut raw = sys::GhosttyCell::default();
        check(unsafe { sys::ghostty_grid_ref_cell(grid_ref, &mut raw) })?;

        if let Some(layout) = self.layout {
            if layout.is_blank_zero(raw) {
                return Ok((Cell::default(), raw));
            }
            let decoded = layout.decode(raw);
            if decoded.style_id == 0 && decoded.tag == sys::GHOSTTY_CELL_CONTENT_CODEPOINT {
                let text = if decoded.codepoint == 0 {
                    String::new()
                } else {
                    single_codepoint_string(decoded.codepoint)
                };
                return Ok((Cell { text, width: decoded.wide, ..Cell::default() }, raw));
            }
            let style = if decoded.style_id == 0 {
                CachedStyle::default()
            } else {
                self.style(grid_ref, decoded.style_id)?
            };
            let mut cell = Cell {
                width: decoded.wide,
                fg: style.fg,
                resolved_fg: style.resolved_fg,
                bold: style.bold,
                faint: style.faint,
                italic: style.italic,
                underline: style.underline_style.is_some(),
                underline_style: style.underline_style,
                strikethrough: style.strikethrough,
                inverse: style.inverse,
                blink: style.blink,
                invisible: style.invisible,
                ..Cell::default()
            };
            if decoded.tag == sys::GHOSTTY_CELL_CONTENT_CODEPOINT {
                if decoded.codepoint != 0 {
                    cell.text = single_codepoint_string(decoded.codepoint);
                }
                cell.bg = style.style_bg;
                cell.resolved_bg = style.resolved_style_bg;
            } else if decoded.tag == sys::GHOSTTY_CELL_CONTENT_CODEPOINT_GRAPHEME {
                if decoded.codepoint != 0 {
                    read_graphemes(grid_ref, &mut self.grapheme_buf, &mut cell.text)?;
                }
                cell.bg = style.style_bg;
                cell.resolved_bg = style.resolved_style_bg;
            } else if decoded.tag == sys::GHOSTTY_CELL_CONTENT_BG_COLOR_PALETTE {
                cell.bg = ColorSpec::Palette(decoded.bg_palette);
                cell.resolved_bg = resolve_color_spec(cell.bg, self.palette);
            } else if decoded.tag == sys::GHOSTTY_CELL_CONTENT_BG_COLOR_RGB {
                cell.bg = ColorSpec::Rgb(decoded.bg_rgb);
                cell.resolved_bg = Some(decoded.bg_rgb);
            } else {
                cell.bg = style.style_bg;
                cell.resolved_bg = style.resolved_style_bg;
            }
            return Ok((cell, raw));
        }

        let cell = self.read_via_multi(grid_ref, raw)?;
        Ok((cell, raw))
    }

    #[cold]
    fn read_via_multi(
        &mut self,
        grid_ref: &sys::GhosttyGridRef,
        raw: sys::GhosttyCell,
    ) -> Result<Cell> {
        let mut tag: sys::GhosttyCellContentTag = sys::GHOSTTY_CELL_CONTENT_CODEPOINT;
        let mut wide: sys::GhosttyCellWide = sys::GHOSTTY_CELL_WIDE_NARROW;
        let mut codepoint: u32 = 0;
        let mut style_id: sys::GhosttyStyleId = 0;
        let keys = [
            sys::GHOSTTY_CELL_DATA_CONTENT_TAG,
            sys::GHOSTTY_CELL_DATA_WIDE,
            sys::GHOSTTY_CELL_DATA_CODEPOINT,
            sys::GHOSTTY_CELL_DATA_STYLE_ID,
        ];
        let mut values: [*mut c_void; 4] = [
            (&mut tag as *mut sys::GhosttyCellContentTag).cast(),
            (&mut wide as *mut sys::GhosttyCellWide).cast(),
            (&mut codepoint as *mut u32).cast(),
            (&mut style_id as *mut sys::GhosttyStyleId).cast(),
        ];
        let mut written = 0usize;
        let multi = unsafe {
            sys::ghostty_cell_get_multi(
                raw,
                keys.len(),
                keys.as_ptr(),
                values.as_mut_ptr(),
                &mut written,
            )
        };
        if multi != sys::GHOSTTY_SUCCESS {
            return read_grid_ref_cell(grid_ref, self.palette, &mut self.grapheme_buf);
        }

        let style =
            if style_id == 0 { CachedStyle::default() } else { self.style(grid_ref, style_id)? };
        let mut cell = Cell {
            width: cell_width_from(wide),
            fg: style.fg,
            resolved_fg: style.resolved_fg,
            bold: style.bold,
            faint: style.faint,
            italic: style.italic,
            underline: style.underline_style.is_some(),
            underline_style: style.underline_style,
            strikethrough: style.strikethrough,
            inverse: style.inverse,
            blink: style.blink,
            invisible: style.invisible,
            ..Cell::default()
        };

        match tag {
            sys::GHOSTTY_CELL_CONTENT_CODEPOINT if codepoint != 0 => {
                cell.text = single_codepoint_string(codepoint);
            }
            sys::GHOSTTY_CELL_CONTENT_CODEPOINT_GRAPHEME if codepoint != 0 => {
                read_graphemes(grid_ref, &mut self.grapheme_buf, &mut cell.text)?;
            }
            _ => {}
        }
        match tag {
            sys::GHOSTTY_CELL_CONTENT_BG_COLOR_PALETTE | sys::GHOSTTY_CELL_CONTENT_BG_COLOR_RGB => {
                cell.bg = raw_cell_bg_spec(raw).unwrap_or(style.style_bg);
                cell.resolved_bg = resolve_color_spec(cell.bg, self.palette);
            }
            _ => {
                cell.bg = style.style_bg;
                cell.resolved_bg = style.resolved_style_bg;
            }
        }
        Ok(cell)
    }

    #[inline]
    fn style(
        &mut self,
        grid_ref: &sys::GhosttyGridRef,
        style_id: sys::GhosttyStyleId,
    ) -> Result<CachedStyle> {
        let node = grid_ref.node as usize;
        if node == self.active_node {
            if self.last_style_id == style_id {
                return Ok(self.last_style);
            }
            let slot = usize::from(style_id) & (GRID_PAGE_STYLE_SLOTS.saturating_sub(1));
            if self.page_slot_ids.get(slot).copied() == Some(style_id) {
                // SAFETY: `page_slot_ids[slot] == style_id` (`!= 0`) is only
                // written after initializing `page_slot_styles[slot]`.
                if let Some(cached) = self.page_slot_styles.get(slot) {
                    let style = unsafe { cached.assume_init() };
                    self.last_style_id = style_id;
                    self.last_style = style;
                    return Ok(style);
                }
            }
        } else {
            self.active_node = node;
            self.last_style_id = 0;
            self.page_slot_ids = [0; GRID_PAGE_STYLE_SLOTS];
        }
        let key = (node, style_id);
        let style = match self.styles.get(&key) {
            Some(style) => *style,
            None => {
                #[cfg(test)]
                GRID_STYLE_FETCHES.with(|fetches| fetches.set(fetches.get().saturating_add(1)));
                let mut raw_style = sys::GhosttyStyle::default();
                check(unsafe { sys::ghostty_grid_ref_style(grid_ref, &mut raw_style) })?;
                let style = cached_style(&raw_style, self.palette);
                self.styles.insert(key, style);
                style
            }
        };
        let slot = usize::from(style_id) & (GRID_PAGE_STYLE_SLOTS.saturating_sub(1));
        if let Some(id_slot) = self.page_slot_ids.get_mut(slot) {
            *id_slot = style_id;
        }
        if let Some(style_slot) = self.page_slot_styles.get_mut(slot) {
            style_slot.write(style);
        }
        self.last_style_id = style_id;
        self.last_style = style;
        Ok(style)
    }
}

#[cfg(test)]
thread_local! {
    /// Tests: page styles [`GridCellReader`] fetched over FFI.
    pub(crate) static GRID_STYLE_FETCHES: std::cell::Cell<u64> = const { std::cell::Cell::new(0) };
}

pub(crate) fn cached_style(style: &sys::GhosttyStyle, palette: &[Rgb; 256]) -> CachedStyle {
    let flags: u16 = style.flags;
    let fg = style_color_spec(style.fg_color);
    let style_bg = style_color_spec(style.bg_color);
    CachedStyle {
        bold: flags & STYLE_FLAG_BOLD != 0,
        faint: flags & STYLE_FLAG_FAINT != 0,
        italic: flags & STYLE_FLAG_ITALIC != 0,
        underline_style: underline_style(
            ((flags & STYLE_UNDERLINE_MASK) >> STYLE_UNDERLINE_SHIFT).into(),
        ),
        strikethrough: flags & STYLE_FLAG_STRIKETHROUGH != 0,
        inverse: flags & STYLE_FLAG_INVERSE != 0,
        blink: flags & STYLE_FLAG_BLINK != 0,
        invisible: flags & STYLE_FLAG_INVISIBLE != 0,
        fg,
        style_bg,
        resolved_fg: resolve_color_spec(fg, palette),
        resolved_style_bg: resolve_color_spec(style_bg, palette),
    }
}

#[inline]
fn single_codepoint_string(codepoint: u32) -> String {
    if codepoint < 0x80 {
        let mut s = String::with_capacity(1);
        s.push(char::from(codepoint.to_le_bytes()[0]));
        return s;
    }
    let ch = char::from_u32(codepoint).unwrap_or(char::REPLACEMENT_CHARACTER);
    let mut s = String::with_capacity(ch.len_utf8());
    s.push(ch);
    s
}

#[inline]
fn cursor_shape_from(raw: sys::GhosttyCursorStyle) -> CursorShape {
    match raw {
        sys::GHOSTTY_CURSOR_STYLE_BAR => CursorShape::Bar,
        sys::GHOSTTY_CURSOR_STYLE_UNDERLINE => CursorShape::Underline,
        sys::GHOSTTY_CURSOR_STYLE_BLOCK_HOLLOW => CursorShape::BlockHollow,
        _ => CursorShape::Block,
    }
}

/// Appends the cell's grapheme cluster (base codepoint plus extras) to
/// `text`, using a stack buffer so common clusters take one FFI call.
#[cold]
pub(crate) fn read_graphemes(
    grid_ref: &sys::GhosttyGridRef,
    grapheme_buf: &mut Vec<u32>,
    text: &mut String,
) -> Result<()> {
    let mut stack = [0u32; 8];
    let mut grapheme_len = 0usize;
    let query = unsafe {
        sys::ghostty_grid_ref_graphemes(
            grid_ref,
            stack.as_mut_ptr(),
            stack.len(),
            &mut grapheme_len,
        )
    };
    if query == sys::GHOSTTY_SUCCESS {
        for &cp in stack.iter().take(grapheme_len.min(stack.len())) {
            text.push(char::from_u32(cp).unwrap_or('\u{FFFD}'));
        }
        return Ok(());
    }
    if query != sys::GHOSTTY_OUT_OF_SPACE {
        check(query)?;
        return Ok(());
    }
    if grapheme_len > 0 {
        grapheme_buf.clear();
        grapheme_buf.resize(grapheme_len, 0);
        check(unsafe {
            sys::ghostty_grid_ref_graphemes(
                grid_ref,
                grapheme_buf.as_mut_ptr(),
                grapheme_buf.len(),
                &mut grapheme_len,
            )
        })?;
        for &cp in grapheme_buf.iter().take(grapheme_len) {
            text.push(char::from_u32(cp).unwrap_or('\u{FFFD}'));
        }
    }
    Ok(())
}

fn style_color_spec(color: sys::GhosttyStyleColor) -> ColorSpec {
    // libghostty-vt 1.0 stores the tag in one byte; bindgen types the
    // constants as i32 or u32 by target, so compare as i64.
    match i64::from(color.tag) {
        tag if tag == i64::from(sys::GHOSTTY_STYLE_COLOR_PALETTE) => {
            ColorSpec::Palette(unsafe { color.value.palette })
        }
        tag if tag == i64::from(sys::GHOSTTY_STYLE_COLOR_RGB) => {
            ColorSpec::Rgb(Rgb::from(unsafe { color.value.rgb }))
        }
        _ => ColorSpec::Default,
    }
}

fn raw_cell_bg_spec(raw: sys::GhosttyCell) -> Option<ColorSpec> {
    let mut tag = sys::GHOSTTY_CELL_CONTENT_CODEPOINT;
    let tag_ok = unsafe {
        sys::ghostty_cell_get(
            raw,
            sys::GHOSTTY_CELL_DATA_CONTENT_TAG,
            &mut tag as *mut _ as *mut c_void,
        )
    } == sys::GHOSTTY_SUCCESS;
    if !tag_ok {
        return None;
    }

    match tag {
        sys::GHOSTTY_CELL_CONTENT_BG_COLOR_PALETTE => {
            let mut idx = 0;
            let color_ok = unsafe {
                sys::ghostty_cell_get(
                    raw,
                    sys::GHOSTTY_CELL_DATA_COLOR_PALETTE,
                    &mut idx as *mut _ as *mut c_void,
                )
            } == sys::GHOSTTY_SUCCESS;
            color_ok.then_some(ColorSpec::Palette(idx))
        }
        sys::GHOSTTY_CELL_CONTENT_BG_COLOR_RGB => {
            let mut rgb = sys::GhosttyColorRgb::default();
            let color_ok = unsafe {
                sys::ghostty_cell_get(
                    raw,
                    sys::GHOSTTY_CELL_DATA_COLOR_RGB,
                    &mut rgb as *mut _ as *mut c_void,
                )
            } == sys::GHOSTTY_SUCCESS;
            color_ok.then_some(ColorSpec::Rgb(Rgb::from(rgb)))
        }
        _ => None,
    }
}

pub(crate) fn cell_width(raw: sys::GhosttyCell) -> CellWidth {
    let mut wide = sys::GHOSTTY_CELL_WIDE_NARROW;
    let result = unsafe {
        sys::ghostty_cell_get(raw, sys::GHOSTTY_CELL_DATA_WIDE, &mut wide as *mut _ as *mut c_void)
    };
    if result != sys::GHOSTTY_SUCCESS {
        return CellWidth::Narrow;
    }
    cell_width_from(wide)
}

pub(crate) fn cell_width_from(wide: sys::GhosttyCellWide) -> CellWidth {
    match wide {
        sys::GHOSTTY_CELL_WIDE_WIDE => CellWidth::Wide,
        sys::GHOSTTY_CELL_WIDE_SPACER_TAIL => CellWidth::SpacerTail,
        sys::GHOSTTY_CELL_WIDE_SPACER_HEAD => CellWidth::SpacerHead,
        _ => CellWidth::Narrow,
    }
}

fn underline_style(value: i32) -> Option<UnderlineStyle> {
    // bindgen types these constants as i32 or u32 depending on the target, so
    // compare as i64 (lossless for both, and never a same-type cast).
    let value = i64::from(value);
    [
        (sys::GHOSTTY_SGR_UNDERLINE_SINGLE as i64, UnderlineStyle::Single),
        (sys::GHOSTTY_SGR_UNDERLINE_DOUBLE as i64, UnderlineStyle::Double),
        (sys::GHOSTTY_SGR_UNDERLINE_CURLY as i64, UnderlineStyle::Curly),
        (sys::GHOSTTY_SGR_UNDERLINE_DOTTED as i64, UnderlineStyle::Dotted),
        (sys::GHOSTTY_SGR_UNDERLINE_DASHED as i64, UnderlineStyle::Dashed),
    ]
    .into_iter()
    .find_map(|(raw, style)| (raw == value).then_some(style))
}

// GhosttyStyleFlags bits (libghostty-vt 1.0 style.h). The header defines
// them as casting macros, which bindgen does not translate.
const STYLE_FLAG_BOLD: u16 = 1 << 0;
const STYLE_FLAG_ITALIC: u16 = 1 << 1;
const STYLE_FLAG_FAINT: u16 = 1 << 2;
const STYLE_FLAG_BLINK: u16 = 1 << 3;
const STYLE_FLAG_INVERSE: u16 = 1 << 4;
const STYLE_FLAG_INVISIBLE: u16 = 1 << 5;
const STYLE_FLAG_STRIKETHROUGH: u16 = 1 << 6;
const STYLE_UNDERLINE_SHIFT: u16 = 8;
const STYLE_UNDERLINE_MASK: u16 = 0x7 << STYLE_UNDERLINE_SHIFT;

fn apply_style(cell: &mut Cell, raw: sys::GhosttyCell, style: &sys::GhosttyStyle) {
    let flags: u16 = style.flags;
    cell.bold = flags & STYLE_FLAG_BOLD != 0;
    cell.faint = flags & STYLE_FLAG_FAINT != 0;
    cell.italic = flags & STYLE_FLAG_ITALIC != 0;
    cell.underline_style =
        underline_style(((flags & STYLE_UNDERLINE_MASK) >> STYLE_UNDERLINE_SHIFT).into());
    cell.underline = cell.underline_style.is_some();
    cell.strikethrough = flags & STYLE_FLAG_STRIKETHROUGH != 0;
    cell.inverse = flags & STYLE_FLAG_INVERSE != 0;
    cell.blink = flags & STYLE_FLAG_BLINK != 0;
    cell.invisible = flags & STYLE_FLAG_INVISIBLE != 0;
    cell.fg = style_color_spec(style.fg_color);
    cell.bg = raw_cell_bg_spec(raw).unwrap_or_else(|| style_color_spec(style.bg_color));
}

fn render_cell_color(
    cells: sys::GhosttyRenderStateRowCells,
    data: sys::GhosttyRenderStateRowCellsData,
) -> Option<Rgb> {
    let mut rgb = sys::GhosttyColorRgb::default();
    let result = unsafe {
        sys::ghostty_render_state_row_cells_get(cells, data, &mut rgb as *mut _ as *mut c_void)
    };
    (result == sys::GHOSTTY_SUCCESS).then(|| Rgb::from(rgb))
}

pub(crate) fn resolve_color_spec(spec: ColorSpec, palette: &[Rgb; 256]) -> Option<Rgb> {
    match spec {
        ColorSpec::Default => None,
        ColorSpec::Palette(index) => palette.get(usize::from(index)).copied(),
        ColorSpec::Rgb(rgb) => Some(rgb),
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
struct RunKey {
    fg: Option<Rgb>,
    bg: Option<Rgb>,
    attrs: u16,
    underline: Option<UnderlineStyle>,
}

impl RunKey {
    #[inline]
    fn from_cell(cell: &Cell) -> Self {
        Self {
            fg: cell.resolved_fg,
            bg: cell.resolved_bg,
            attrs: cell.attrs(),
            underline: cell.underline_style,
        }
    }
}

fn row_to_runs(row: &[Cell]) -> Vec<StyledRun> {
    let mut runs: Vec<StyledRun> = Vec::new();
    let mut index = 0usize;
    let mut previous_was_wide = false;

    while let Some(first) = row.get(index) {
        if first.width == CellWidth::SpacerTail && previous_was_wide {
            previous_was_wide = false;
            index = index.saturating_add(1);
            continue;
        }

        let key = RunKey::from_cell(first);
        let mut end = index.saturating_add(1);
        let mut byte_len = if first.text.is_empty() { 1 } else { first.text.len() };
        let mut columns: u16 = 1;
        let mut ambiguous_width = first.width != CellWidth::Narrow;
        let mut run_prev_wide = first.width == CellWidth::Wide;

        while let Some(cell) = row.get(end) {
            if cell.width == CellWidth::SpacerTail && run_prev_wide {
                columns = columns.saturating_add(1);
                ambiguous_width = true;
                run_prev_wide = false;
                end = end.saturating_add(1);
                continue;
            }
            if RunKey::from_cell(cell) != key {
                break;
            }
            byte_len =
                byte_len.saturating_add(if cell.text.is_empty() { 1 } else { cell.text.len() });
            columns = columns.saturating_add(1);
            ambiguous_width |= cell.width != CellWidth::Narrow;
            run_prev_wide = cell.width == CellWidth::Wide;
            end = end.saturating_add(1);
        }

        let mut text = String::with_capacity(byte_len);
        let mut fill_prev_wide = false;
        if let Some(slice) = row.get(index..end) {
            for cell in slice {
                if cell.width == CellWidth::SpacerTail && fill_prev_wide {
                    fill_prev_wide = false;
                    continue;
                }
                if cell.text.is_empty() {
                    text.push(' ');
                } else {
                    text.push_str(&cell.text);
                }
                fill_prev_wide = cell.width == CellWidth::Wide;
            }
        }

        runs.push(StyledRun {
            text,
            fg: key.fg,
            bg: key.bg,
            attrs: key.attrs,
            underline: key.underline,
            width_hint: ambiguous_width.then_some(columns),
        });
        previous_was_wide = run_prev_wide;
        index = end;
    }

    runs
}

impl Drop for RenderState {
    fn drop(&mut self) {
        unsafe {
            sys::ghostty_render_state_row_cells_free(self.cells);
            sys::ghostty_render_state_row_iterator_free(self.rows);
            sys::ghostty_render_state_free(self.raw);
        }
    }
}
