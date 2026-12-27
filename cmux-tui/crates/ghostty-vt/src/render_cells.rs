//! Fast row decoding for [`RenderState`](crate::RenderState).
//!
//! Reads a dirty row's packed `GhosttyCell` slice once via
//! `GHOSTTY_RENDER_STATE_ROW_DATA_CELLS_RAW`, decodes every cell's tag, width,
//! codepoint, style id, and inline background color using the bit layout
//! published by `ghostty_type_json()`, caches `GhosttyStyle` per `style_id`
//! across the row (every cell in a row belongs to one Ghostty page), and
//! resolves palette colors directly against `RenderState::palette`.
//!
//! On full-frame updates with unchanged size, default colors, and palette
//! (notably scrolling), rows whose `GhosttyRenderStateRowId`, packed raw cells,
//! and referenced styles match a row from the previous frame reuse that
//! previous frame's `Arc<[Cell]>` without decoding cells or allocating strings.
//!
//! If the linked library omits the manifest descriptor or bulk view, callers
//! transparently fall back to the per-cell FFI reader.

use std::ffi::{CStr, c_void};
use std::mem::MaybeUninit;
use std::slice;
use std::sync::{Arc, OnceLock};

use ghostty_vt_sys as sys;

use crate::render::{
    CachedStyle, Cell, CellWidth, ColorSpec, Dirty, RenderRow, cached_style, cell_width_from,
    fill_cell, resolve_color_spec,
};
use crate::terminal::Rgb;
use crate::{Result, check};

/// One packed bitfield within a 64-bit `GhosttyCell`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct BitField {
    shift: u32,
    mask: u64,
}

impl BitField {
    fn new(lsb: u64, width: u64) -> Option<Self> {
        if width == 0 || width > 64 || lsb.saturating_add(width) > 64 {
            return None;
        }
        let mask = if width == 64 { u64::MAX } else { (1u64 << width).saturating_sub(1) };
        Some(Self { shift: u32::try_from(lsb).ok()?, mask })
    }

    #[inline(always)]
    fn extract(self, raw: u64) -> u64 {
        (raw >> self.shift) & self.mask
    }

    #[inline(always)]
    fn extract_u8(self, raw: u64) -> u8 {
        self.extract(raw).to_le_bytes()[0]
    }

    #[inline(always)]
    fn extract_u16(self, raw: u64) -> u16 {
        let bytes = self.extract(raw).to_le_bytes();
        u16::from_le_bytes([bytes[0], bytes[1]])
    }

    #[inline(always)]
    fn extract_u32(self, raw: u64) -> u32 {
        let bytes = self.extract(raw).to_le_bytes();
        u32::from_le_bytes([bytes[0], bytes[1], bytes[2], bytes[3]])
    }
}

/// Authoritative bit layout of `GhosttyCell` (`u64`) parsed once from
/// `ghostty_type_json()`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct CellBitLayout {
    content_tag: BitField,
    codepoint: BitField,
    grapheme_codepoint: BitField,
    bg_palette_index: BitField,
    bg_rgb_r: BitField,
    bg_rgb_g: BitField,
    bg_rgb_b: BitField,
    style_id: BitField,
    wide: BitField,
    zero_is_blank: bool,
}

#[derive(Debug, Clone, Copy)]
pub(crate) struct DecodedCell {
    pub(crate) tag: sys::GhosttyCellContentTag,
    pub(crate) wide: CellWidth,
    pub(crate) style_id: sys::GhosttyStyleId,
    pub(crate) codepoint: u32,
    pub(crate) bg_palette: u8,
    pub(crate) bg_rgb: Rgb,
}

static CELL_LAYOUT: OnceLock<Option<CellBitLayout>> = OnceLock::new();

impl CellBitLayout {
    /// Parses the `GhosttyCell` layout from `ghostty_type_json()` once per process.
    pub(crate) fn get() -> Option<&'static Self> {
        CELL_LAYOUT.get_or_init(parse_runtime_layout).as_ref()
    }

    #[inline(always)]
    pub(crate) fn is_blank_zero(&self, raw: sys::GhosttyCell) -> bool {
        self.zero_is_blank && raw == 0
    }

    #[inline(always)]
    pub(crate) fn decode(&self, raw: sys::GhosttyCell) -> DecodedCell {
        let tag = sys::GhosttyCellContentTag::try_from(self.content_tag.extract(raw))
            .unwrap_or(sys::GHOSTTY_CELL_CONTENT_CODEPOINT);
        let wide_raw = sys::GhosttyCellWide::try_from(self.wide.extract(raw))
            .unwrap_or(sys::GHOSTTY_CELL_WIDE_NARROW);
        let style_id = self.style_id.extract_u16(raw);
        let codepoint = if tag == sys::GHOSTTY_CELL_CONTENT_CODEPOINT {
            self.codepoint.extract_u32(raw)
        } else if tag == sys::GHOSTTY_CELL_CONTENT_CODEPOINT_GRAPHEME {
            self.grapheme_codepoint.extract_u32(raw)
        } else {
            0
        };
        let bg_palette = if tag == sys::GHOSTTY_CELL_CONTENT_BG_COLOR_PALETTE {
            self.bg_palette_index.extract_u8(raw)
        } else {
            0
        };
        let bg_rgb = if tag == sys::GHOSTTY_CELL_CONTENT_BG_COLOR_RGB {
            Rgb {
                r: self.bg_rgb_r.extract_u8(raw),
                g: self.bg_rgb_g.extract_u8(raw),
                b: self.bg_rgb_b.extract_u8(raw),
            }
        } else {
            Rgb::default()
        };
        DecodedCell {
            tag,
            wide: cell_width_from(wide_raw),
            style_id,
            codepoint,
            bg_palette,
            bg_rgb,
        }
    }
}

fn parse_runtime_layout() -> Option<CellBitLayout> {
    let ptr = unsafe { sys::ghostty_type_json() };
    if ptr.is_null() {
        return None;
    }
    let json = unsafe { CStr::from_ptr(ptr) }.to_str().ok()?;
    parse_cell_layout_json(json)
}

pub(crate) fn parse_cell_layout_json(json: &str) -> Option<CellBitLayout> {
    let types = json_object_field(json, "types")?;
    let cell = json_object_field(types, "GhosttyCell")?;
    if json_string_field(cell, "underlying")? != "u64" {
        return None;
    }
    let bits = json_object_field(cell, "bits")?;
    let content_tag = parse_bitfield(json_object_field(bits, "content_tag")?, 0)?;
    let style_id = parse_bitfield(json_object_field(bits, "style_id")?, 0)?;
    let wide = parse_bitfield(json_object_field(bits, "wide")?, 0)?;

    let content = json_object_field(bits, "content")?;
    let content_lsb = json_u64_field(content, "lsb")?;
    let arms = json_object_field(content, "arms")?;

    let cp_arm = json_object_field(arms, "CODEPOINT")?;
    let cp_bits = json_object_field(cp_arm, "bits")?;
    let codepoint = parse_bitfield(json_object_field(cp_bits, "codepoint")?, content_lsb)?;

    let gr_arm = json_object_field(arms, "CODEPOINT_GRAPHEME")?;
    let gr_bits = json_object_field(gr_arm, "bits")?;
    let grapheme_codepoint = parse_bitfield(json_object_field(gr_bits, "codepoint")?, content_lsb)?;

    let pal_arm = json_object_field(arms, "BG_COLOR_PALETTE")?;
    let pal_bits = json_object_field(pal_arm, "bits")?;
    let bg_palette_index = parse_bitfield(json_object_field(pal_bits, "index")?, content_lsb)?;

    let rgb_arm = json_object_field(arms, "BG_COLOR_RGB")?;
    let rgb_bits = json_object_field(rgb_arm, "bits")?;
    let bg_rgb_r = parse_bitfield(json_object_field(rgb_bits, "r")?, content_lsb)?;
    let bg_rgb_g = parse_bitfield(json_object_field(rgb_bits, "g")?, content_lsb)?;
    let bg_rgb_b = parse_bitfield(json_object_field(rgb_bits, "b")?, content_lsb)?;

    let mut layout = CellBitLayout {
        content_tag,
        codepoint,
        grapheme_codepoint,
        bg_palette_index,
        bg_rgb_r,
        bg_rgb_g,
        bg_rgb_b,
        style_id,
        wide,
        zero_is_blank: false,
    };
    let zero = layout.decode(0);
    layout.zero_is_blank = zero.tag == sys::GHOSTTY_CELL_CONTENT_CODEPOINT
        && zero.codepoint == 0
        && zero.style_id == 0
        && zero.wide == CellWidth::Narrow;
    Some(layout)
}

fn parse_bitfield(obj: &str, base_lsb: u64) -> Option<BitField> {
    let lsb = base_lsb.checked_add(json_u64_field(obj, "lsb")?)?;
    let width = json_u64_field(obj, "width")?;
    BitField::new(lsb, width)
}

/// Inline style summary per cached row for sound scroll-reuse verification.
const INLINE_ROW_STYLES: usize = 4;

#[derive(Clone, Copy, Default)]
pub(crate) struct CachedRowMeta {
    has_grapheme: bool,
    overflow: bool,
    style_count: u8,
    styles: [(sys::GhosttyStyleId, u16, CachedStyle); INLINE_ROW_STYLES],
}

impl CachedRowMeta {
    #[inline]
    fn record_style(&mut self, style_id: sys::GhosttyStyleId, col: u16, style: CachedStyle) {
        if self.overflow {
            return;
        }
        let count = usize::from(self.style_count);
        if let Some(existing) = self.styles.get(..count)
            && existing.iter().any(|(id, _, _)| *id == style_id)
        {
            return;
        }
        if let Some(slot) = self.styles.get_mut(count) {
            *slot = (style_id, col, style);
            self.style_count = self.style_count.saturating_add(1);
        } else {
            self.overflow = true;
        }
    }

    #[inline]
    fn can_reuse(&self) -> bool {
        !self.has_grapheme && !self.overflow
    }

    #[inline]
    fn styles(&self) -> &[(sys::GhosttyStyleId, u16, CachedStyle)] {
        let count = usize::from(self.style_count).min(INLINE_ROW_STYLES);
        self.styles.get(..count).unwrap_or(&[])
    }
}

/// The previous frame's rows and what they were built under.
///
/// libghostty's contract (`RenderState.Row`, render.zig): a row of a render
/// state that is not dirty after an update holds the same contents at the
/// same index as after that render state's previous update. A moved viewport,
/// a resize, a screen switch, a palette change or any terminal-wide damage
/// rebuilds every row and reports [`Dirty::Full`].
///
/// On [`Dirty::Full`] updates whose dimensions, default colors, and palette
/// match the previous frame (notably scrolling), each row's opaque
/// `GhosttyRenderStateRowId`, packed raw cells, and referenced page styles are
/// verified against the previous frame so shifted rows reuse their `Arc<[Cell]>`
/// allocation without re-decoding cells or allocating strings.
///
/// Anything else that clears row dirty flags without building a frame
/// ([`RenderState::walk_rows`](crate::RenderState::walk_rows),
/// [`RenderState::set_clean`](crate::RenderState::set_clean)) or a failed update
/// drops the cache, and the next frame reads every row.
#[derive(Default)]
pub(crate) struct FrameRowCache {
    rows: Vec<RenderRow>,
    row_ids: Vec<[u64; 2]>,
    raw_cells: Vec<sys::GhosttyCell>,
    row_meta: Vec<CachedRowMeta>,
    prev_rows: Vec<RenderRow>,
    prev_row_ids: Vec<[u64; 2]>,
    prev_raw_cells: Vec<sys::GhosttyCell>,
    prev_row_meta: Vec<CachedRowMeta>,
    last_frame_rows: Option<Arc<[RenderRow]>>,
    valid: bool,
    size: (u16, u16),
    default_colors: (Rgb, Rgb),
    palette_gen: u64,
}

impl FrameRowCache {
    /// Whether the cached rows were built under the same dimensions, default
    /// colors, and palette generation.
    #[inline]
    pub(crate) fn same_visual_env(
        &self,
        size: (u16, u16),
        default_colors: (Rgb, Rgb),
        palette_gen: u64,
    ) -> bool {
        self.valid
            && self.size == size
            && self.rows.len() == usize::from(size.1)
            && self.default_colors == default_colors
            && self.palette_gen == palette_gen
    }

    pub(crate) fn invalidate(&mut self) {
        self.valid = false;
        self.rows.clear();
        self.row_ids.clear();
        self.raw_cells.clear();
        self.row_meta.clear();
        self.last_frame_rows = None;
    }

    #[inline]
    fn raw_stride(&self, cols: usize) -> bool {
        cols > 0
            && self.prev_row_ids.len() == self.prev_rows.len()
            && self.prev_row_meta.len() == self.prev_rows.len()
            && self.prev_raw_cells.len() == self.prev_rows.len().saturating_mul(cols)
    }

    #[inline]
    fn prev_raw_slice(&self, row: usize, cols: usize) -> Option<&[sys::GhosttyCell]> {
        let start = row.checked_mul(cols)?;
        let end = start.checked_add(cols)?;
        self.prev_raw_cells.get(start..end)
    }

    fn commit(
        &mut self,
        size: (u16, u16),
        default_colors: (Rgb, Rgb),
        palette_gen: u64,
    ) -> Arc<[RenderRow]> {
        let shared = Arc::<[RenderRow]>::from(self.rows.as_slice());
        self.last_frame_rows = Some(Arc::clone(&shared));
        self.size = size;
        self.default_colors = default_colors;
        self.palette_gen = palette_gen;
        self.valid = true;
        shared
    }
}

/// Direct-mapped stack cache of styles fetched for the current row.
/// `style_id == 0` is always the default style and is never stored here,
/// so `0` cleanly represents an empty slot.
const STYLE_CACHE_SLOTS: usize = 32;

struct RowStyleCache {
    last_id: sys::GhosttyStyleId,
    last_style: CachedStyle,
    ids: [sys::GhosttyStyleId; STYLE_CACHE_SLOTS],
    styles: [MaybeUninit<CachedStyle>; STYLE_CACHE_SLOTS],
}

impl RowStyleCache {
    #[inline]
    fn new() -> Self {
        Self {
            last_id: 0,
            last_style: CachedStyle::default(),
            ids: [0; STYLE_CACHE_SLOTS],
            styles: [MaybeUninit::uninit(); STYLE_CACHE_SLOTS],
        }
    }

    #[allow(clippy::too_many_arguments)]
    #[inline]
    fn lookup(
        &mut self,
        style_id: sys::GhosttyStyleId,
        col: u16,
        rows: sys::GhosttyRenderStateRowIterator,
        cells: sys::GhosttyRenderStateRowCells,
        cells_bound: &mut bool,
        palette: &[Rgb; 256],
        meta: Option<&mut CachedRowMeta>,
    ) -> Option<CachedStyle> {
        if self.last_id == style_id {
            return Some(self.last_style);
        }
        let slot = usize::from(style_id) & (STYLE_CACHE_SLOTS.saturating_sub(1));
        if self.ids.get(slot).copied() == Some(style_id) {
            // SAFETY: `self.ids[slot] == style_id` (`!= 0`) is only set after
            // initializing `self.styles[slot]`.
            let style = unsafe { self.styles.get(slot)?.assume_init() };
            self.last_id = style_id;
            self.last_style = style;
            return Some(style);
        }
        let style = read_row_cell_style(rows, cells, cells_bound, col, palette)?;
        if let Some(id_slot) = self.ids.get_mut(slot) {
            *id_slot = style_id;
        }
        if let Some(val_slot) = self.styles.get_mut(slot) {
            val_slot.write(style);
        }
        self.last_id = style_id;
        self.last_style = style;
        if let Some(meta) = meta {
            meta.record_style(style_id, col, style);
        }
        Some(style)
    }
}

#[inline]
fn read_row_cell_style(
    rows: sys::GhosttyRenderStateRowIterator,
    cells: sys::GhosttyRenderStateRowCells,
    cells_bound: &mut bool,
    col: u16,
    palette: &[Rgb; 256],
) -> Option<CachedStyle> {
    bind_row_cells(rows, cells, cells_bound)?;
    if unsafe { sys::ghostty_render_state_row_cells_select(cells, col) } != sys::GHOSTTY_SUCCESS {
        return None;
    }
    let mut raw_style = sys::GhosttyStyle::default();
    if unsafe {
        sys::ghostty_render_state_row_cells_get(
            cells,
            sys::GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_STYLE,
            (&mut raw_style as *mut sys::GhosttyStyle).cast(),
        )
    } != sys::GHOSTTY_SUCCESS
    {
        return None;
    }
    Some(cached_style(&raw_style, palette))
}

#[inline]
fn bind_row_cells(
    rows: sys::GhosttyRenderStateRowIterator,
    cells: sys::GhosttyRenderStateRowCells,
    cells_bound: &mut bool,
) -> Option<()> {
    if *cells_bound {
        return Some(());
    }
    let mut handle = cells;
    let res = unsafe {
        sys::ghostty_render_state_row_get(
            rows,
            sys::GHOSTTY_RENDER_STATE_ROW_DATA_CELLS,
            (&mut handle as *mut sys::GhosttyRenderStateRowCells).cast(),
        )
    };
    if res == sys::GHOSTTY_SUCCESS {
        *cells_bound = true;
        Some(())
    } else {
        None
    }
}

#[inline]
fn current_row_id(rows: sys::GhosttyRenderStateRowIterator) -> [u64; 2] {
    let mut id = sys::GhosttyRenderStateRowId { bits: [0, 0] };
    let res = unsafe {
        sys::ghostty_render_state_row_get(
            rows,
            sys::GHOSTTY_RENDER_STATE_ROW_DATA_ID,
            (&mut id as *mut sys::GhosttyRenderStateRowId).cast(),
        )
    };
    if res == sys::GHOSTTY_SUCCESS { id.bits } else { [0, 0] }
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

/// Decodes a bulk raw cell slice directly into a `RenderRow` (`Arc<[Cell]>`)
/// with a single allocation (no intermediate `Vec<Cell>`), also capturing the
/// row's inline style/grapheme metadata for future scroll reuse.
fn decode_raw_cells_to_arc(
    layout: &CellBitLayout,
    raws: &[sys::GhosttyCell],
    rows: sys::GhosttyRenderStateRowIterator,
    cells: sys::GhosttyRenderStateRowCells,
    grapheme_buf: &mut Vec<u32>,
    palette: &[Rgb; 256],
) -> (RenderRow, CachedRowMeta) {
    let mut style_cache = RowStyleCache::new();
    let mut cells_bound = false;
    let mut meta = CachedRowMeta::default();
    let row: RenderRow = Arc::from_iter(raws.iter().enumerate().map(|(col_idx, &raw)| {
        if layout.is_blank_zero(raw) {
            return Cell::default();
        }
        let decoded = layout.decode(raw);
        if decoded.style_id == 0 && decoded.tag == sys::GHOSTTY_CELL_CONTENT_CODEPOINT {
            let text = if decoded.codepoint == 0 {
                String::new()
            } else {
                single_codepoint_string(decoded.codepoint)
            };
            return Cell { text, width: decoded.wide, ..Cell::default() };
        }
        let col = u16::try_from(col_idx).unwrap_or(u16::MAX);
        let mut cell = Cell::default();
        fill_decoded_cell(
            decoded,
            col,
            rows,
            cells,
            &mut cells_bound,
            &mut style_cache,
            grapheme_buf,
            palette,
            Some(&mut meta),
            &mut cell,
        );
        cell
    }));
    (row, meta)
}

/// Reads the current row into reusable `row_buf` using the bulk view and layout.
/// Returns `Ok(false)` when the bulk view or layout is unavailable.
pub(crate) fn read_row_fast_into(
    rows: sys::GhosttyRenderStateRowIterator,
    cells: sys::GhosttyRenderStateRowCells,
    row_buf: &mut Vec<Cell>,
    grapheme_buf: &mut Vec<u32>,
    palette: &[Rgb; 256],
) -> Result<bool> {
    let Some(layout) = CellBitLayout::get() else {
        return Ok(false);
    };
    let Some(raws) = current_row_raw_cells(rows) else {
        return Ok(false);
    };
    if row_buf.len() < raws.len() {
        row_buf.resize_with(raws.len(), Cell::default);
    } else {
        row_buf.truncate(raws.len());
    }
    let mut style_cache = RowStyleCache::new();
    let mut cells_bound = false;
    for (col_idx, (&raw, cell)) in raws.iter().zip(row_buf.iter_mut()).enumerate() {
        cell.text.clear();
        if layout.is_blank_zero(raw) {
            clear_cell_style(cell);
            cell.width = CellWidth::Narrow;
            continue;
        }
        fill_decoded_cell(
            layout.decode(raw),
            u16::try_from(col_idx).unwrap_or(u16::MAX),
            rows,
            cells,
            &mut cells_bound,
            &mut style_cache,
            grapheme_buf,
            palette,
            None,
            cell,
        );
    }
    Ok(true)
}

#[inline]
fn clear_cell_style(cell: &mut Cell) {
    cell.bold = false;
    cell.faint = false;
    cell.italic = false;
    cell.underline = false;
    cell.underline_style = None;
    cell.strikethrough = false;
    cell.inverse = false;
    cell.blink = false;
    cell.invisible = false;
    cell.fg = ColorSpec::Default;
    cell.resolved_fg = None;
    cell.bg = ColorSpec::Default;
    cell.resolved_bg = None;
}

#[inline]
fn current_row_raw_cells<'a>(
    rows: sys::GhosttyRenderStateRowIterator,
) -> Option<&'a [sys::GhosttyCell]> {
    let mut view = sys::GhosttyCellsView { ptr: std::ptr::null(), len: 0 };
    let res = unsafe {
        sys::ghostty_render_state_row_get(
            rows,
            sys::GHOSTTY_RENDER_STATE_ROW_DATA_CELLS_RAW,
            (&mut view as *mut sys::GhosttyCellsView).cast(),
        )
    };
    if res != sys::GHOSTTY_SUCCESS {
        return None;
    }
    if view.len == 0 {
        return Some(&[]);
    }
    if view.ptr.is_null() {
        return None;
    }
    // SAFETY: libghostty-vt guarantees `view.ptr` points to `view.len` valid
    // `GhosttyCell` elements for the lifetime of the current render-state snapshot.
    Some(unsafe { slice::from_raw_parts(view.ptr, view.len) })
}

#[allow(clippy::too_many_arguments)]
#[inline]
fn fill_decoded_cell(
    decoded: DecodedCell,
    col: u16,
    rows: sys::GhosttyRenderStateRowIterator,
    cells: sys::GhosttyRenderStateRowCells,
    cells_bound: &mut bool,
    style_cache: &mut RowStyleCache,
    grapheme_buf: &mut Vec<u32>,
    palette: &[Rgb; 256],
    meta: Option<&mut CachedRowMeta>,
    cell: &mut Cell,
) {
    cell.width = decoded.wide;
    let mut meta = meta;
    if decoded.style_id == 0 {
        clear_cell_style(cell);
    } else if let Some(style) = style_cache.lookup(
        decoded.style_id,
        col,
        rows,
        cells,
        cells_bound,
        palette,
        meta.as_deref_mut(),
    ) {
        cell.bold = style.bold;
        cell.faint = style.faint;
        cell.italic = style.italic;
        cell.underline_style = style.underline_style;
        cell.underline = style.underline_style.is_some();
        cell.strikethrough = style.strikethrough;
        cell.inverse = style.inverse;
        cell.blink = style.blink;
        cell.invisible = style.invisible;
        cell.fg = style.fg;
        cell.resolved_fg = style.resolved_fg;
        cell.bg = style.style_bg;
        cell.resolved_bg = style.resolved_style_bg;
    } else {
        clear_cell_style(cell);
    }

    if decoded.tag == sys::GHOSTTY_CELL_CONTENT_CODEPOINT {
        if decoded.codepoint != 0 {
            if cell.text.capacity() == 0 {
                cell.text = single_codepoint_string(decoded.codepoint);
            } else {
                let ch = char::from_u32(decoded.codepoint).unwrap_or(char::REPLACEMENT_CHARACTER);
                cell.text.push(ch);
            }
        }
    } else if decoded.tag == sys::GHOSTTY_CELL_CONTENT_CODEPOINT_GRAPHEME {
        if let Some(meta) = meta {
            meta.has_grapheme = true;
        }
        read_render_cell_grapheme(col, rows, cells, cells_bound, grapheme_buf, &mut cell.text);
    } else if decoded.tag == sys::GHOSTTY_CELL_CONTENT_BG_COLOR_PALETTE {
        cell.bg = ColorSpec::Palette(decoded.bg_palette);
        cell.resolved_bg = resolve_color_spec(cell.bg, palette);
    } else if decoded.tag == sys::GHOSTTY_CELL_CONTENT_BG_COLOR_RGB {
        cell.bg = ColorSpec::Rgb(decoded.bg_rgb);
        cell.resolved_bg = Some(decoded.bg_rgb);
    }
}

#[cold]
fn read_render_cell_grapheme(
    col: u16,
    rows: sys::GhosttyRenderStateRowIterator,
    cells: sys::GhosttyRenderStateRowCells,
    cells_bound: &mut bool,
    grapheme_buf: &mut Vec<u32>,
    text: &mut String,
) {
    if bind_row_cells(rows, cells, cells_bound).is_none() {
        return;
    }
    if unsafe { sys::ghostty_render_state_row_cells_select(cells, col) } != sys::GHOSTTY_SUCCESS {
        return;
    }
    let mut stack = [0u8; 64];
    let mut buf = sys::GhosttyBuffer { ptr: stack.as_mut_ptr(), cap: stack.len(), len: 0 };
    let utf8_res = unsafe {
        sys::ghostty_render_state_row_cells_get(
            cells,
            sys::GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_GRAPHEMES_UTF8,
            (&mut buf as *mut sys::GhosttyBuffer).cast(),
        )
    };
    if utf8_res == sys::GHOSTTY_SUCCESS
        && let Some(bytes) = stack.get(..buf.len)
        && let Ok(s) = std::str::from_utf8(bytes)
    {
        text.push_str(s);
        return;
    }
    let mut grapheme_len: u32 = 0;
    if unsafe {
        sys::ghostty_render_state_row_cells_get(
            cells,
            sys::GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_GRAPHEMES_LEN,
            (&mut grapheme_len as *mut u32).cast(),
        )
    } != sys::GHOSTTY_SUCCESS
        || grapheme_len == 0
    {
        return;
    }
    grapheme_buf.clear();
    grapheme_buf.resize(usize::try_from(grapheme_len).unwrap_or(0), 0);
    let mut out = sys::GhosttyCodepointBuffer {
        ptr: grapheme_buf.as_mut_ptr(),
        cap: grapheme_buf.len(),
        len: 0,
    };
    let res = unsafe {
        sys::ghostty_render_state_row_cells_get(
            cells,
            sys::GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_GRAPHEMES_BUF,
            (&mut out as *mut sys::GhosttyCodepointBuffer).cast(),
        )
    };
    if res == sys::GHOSTTY_SUCCESS {
        grapheme_buf.truncate(out.len.min(grapheme_buf.len()));
        for &cp in grapheme_buf.iter() {
            text.push(char::from_u32(cp).unwrap_or(char::REPLACEMENT_CHARACTER));
        }
    }
}

/// Clears the current row's dirty flag in the render-state iterator.
#[inline]
pub(crate) fn clear_current_row_dirty(rows: sys::GhosttyRenderStateRowIterator) {
    let clean = false;
    unsafe {
        sys::ghostty_render_state_row_set(
            rows,
            sys::GHOSTTY_RENDER_STATE_ROW_OPT_DIRTY,
            (&clean as *const bool).cast(),
        );
    }
}

/// Starts iterating the render state's rows.
#[inline]
pub(crate) fn bind_row_iterator(
    raw: sys::GhosttyRenderState,
    rows: &mut sys::GhosttyRenderStateRowIterator,
) -> Result<()> {
    check(unsafe {
        sys::ghostty_render_state_get(
            raw,
            sys::GHOSTTY_RENDER_STATE_DATA_ROW_ITERATOR,
            (rows as *mut sys::GhosttyRenderStateRowIterator).cast::<c_void>(),
        )
    })
}

#[inline]
fn find_prev_row_by_id(
    prev_ids: &[[u64; 2]],
    target: [u64; 2],
    row_index: usize,
    shift_hint: isize,
) -> Option<usize> {
    if target == [0, 0] {
        return None;
    }
    if let Some(hint) = row_index.checked_add_signed(shift_hint)
        && prev_ids.get(hint) == Some(&target)
    {
        return Some(hint);
    }
    for candidate in [row_index.checked_add(1), Some(row_index), row_index.checked_sub(1)] {
        if let Some(idx) = candidate
            && prev_ids.get(idx) == Some(&target)
        {
            return Some(idx);
        }
    }
    prev_ids.iter().position(|id| *id == target)
}

#[inline]
fn verify_row_styles(
    meta: &CachedRowMeta,
    rows: sys::GhosttyRenderStateRowIterator,
    cells: sys::GhosttyRenderStateRowCells,
    palette: &[Rgb; 256],
) -> bool {
    let styles = meta.styles();
    if styles.is_empty() {
        return true;
    }
    let mut cells_bound = false;
    for &(_style_id, sample_col, expected) in styles {
        let Some(actual) = read_row_cell_style(rows, cells, &mut cells_bound, sample_col, palette)
        else {
            return false;
        };
        if actual != expected {
            return false;
        }
    }
    true
}

/// Builds the viewport row slice for [`RenderState::build_frame`](crate::RenderState::build_frame),
/// skipping clean rows on idle/partial updates, reusing shifted rows by identity
/// and raw-cell/style verification on full-frame scrolls, and decoding remaining
/// dirty rows directly into `Arc<[Cell]>`.
#[allow(clippy::too_many_arguments)]
pub(crate) fn build_frame_rows(
    raw: sys::GhosttyRenderState,
    rows_iter: &mut sys::GhosttyRenderStateRowIterator,
    cells: sys::GhosttyRenderStateRowCells,
    row_buf: &mut Vec<Cell>,
    grapheme_buf: &mut Vec<u32>,
    palette: &[Rgb; 256],
    palette_gen: u64,
    dirty: Dirty,
    size: (u16, u16),
    default_colors: (Rgb, Rgb),
    cache: &mut FrameRowCache,
    dirty_rows: &mut Vec<u16>,
    read_fallback: impl Fn(
        &mut Vec<Cell>,
        &mut Vec<u32>,
        sys::GhosttyRenderStateRowIterator,
        sys::GhosttyRenderStateRowCells,
    ) -> Result<()>,
) -> Result<Arc<[RenderRow]>> {
    let same_env = cache.same_visual_env(size, default_colors, palette_gen);
    let reuse = dirty != Dirty::Full && same_env;

    if dirty == Dirty::Clean
        && reuse
        && let Some(shared) = &cache.last_frame_rows
    {
        return Ok(Arc::clone(shared));
    }

    let cols = usize::from(size.0);
    let layout = CellBitLayout::get();

    if dirty == Dirty::Partial && reuse {
        bind_row_iterator(raw, rows_iter)?;
        let mut y: u16 = 0;
        let has_raw_stride = cols > 0
            && cache.row_ids.len() == cache.rows.len()
            && cache.row_meta.len() == cache.rows.len()
            && cache.raw_cells.len() == cache.rows.len().saturating_mul(cols);
        while unsafe { sys::ghostty_render_state_row_iterator_next_dirty(*rows_iter, &mut y) } {
            let row_idx = usize::from(y);
            let row_id = current_row_id(*rows_iter);
            let raws = current_row_raw_cells(*rows_iter);
            let (shared, mut meta) = match (layout, raws) {
                (Some(layout), Some(raws)) => {
                    decode_raw_cells_to_arc(layout, raws, *rows_iter, cells, grapheme_buf, palette)
                }
                _ => {
                    read_fallback(row_buf, grapheme_buf, *rows_iter, cells)?;
                    (
                        RenderRow::from(row_buf.as_slice()),
                        CachedRowMeta { overflow: true, ..CachedRowMeta::default() },
                    )
                }
            };
            clear_current_row_dirty(*rows_iter);
            if let Some(slot) = cache.rows.get_mut(row_idx) {
                *slot = shared;
            }
            if has_raw_stride {
                if let Some(id_slot) = cache.row_ids.get_mut(row_idx) {
                    *id_slot = row_id;
                }
                let start = row_idx.saturating_mul(cols);
                let end = start.saturating_add(cols);
                match (raws, cache.raw_cells.get_mut(start..end)) {
                    (Some(raws), Some(dst)) if raws.len() == cols => {
                        dst.copy_from_slice(raws);
                    }
                    _ => {
                        meta.overflow = true;
                    }
                }
                if let Some(meta_slot) = cache.row_meta.get_mut(row_idx) {
                    *meta_slot = meta;
                }
            }
            dirty_rows.push(y);
        }
        return Ok(cache.commit(size, default_colors, palette_gen));
    }

    // Move previous frame's cache vectors into scratch buffers (preserving
    // heap capacity across frames) and invalidate until this frame finishes.
    cache.valid = false;
    cache.last_frame_rows = None;
    std::mem::swap(&mut cache.rows, &mut cache.prev_rows);
    std::mem::swap(&mut cache.row_ids, &mut cache.prev_row_ids);
    std::mem::swap(&mut cache.raw_cells, &mut cache.prev_raw_cells);
    std::mem::swap(&mut cache.row_meta, &mut cache.prev_row_meta);
    cache.rows.clear();
    cache.row_ids.clear();
    cache.raw_cells.clear();
    cache.row_meta.clear();

    let expected_rows = usize::from(size.1);
    cache.rows.reserve(expected_rows);
    cache.row_ids.reserve(expected_rows);
    cache.row_meta.reserve(expected_rows);
    let can_scroll_reuse = same_env && layout.is_some() && cache.raw_stride(cols);
    if cols > 0 {
        cache.raw_cells.reserve(expected_rows.saturating_mul(cols));
    }

    bind_row_iterator(raw, rows_iter)?;
    let mut row_index = 0usize;
    let mut shift_hint: isize = 1;
    while unsafe { sys::ghostty_render_state_row_iterator_next(*rows_iter) } {
        let mut row_dirty = false;
        unsafe {
            sys::ghostty_render_state_row_get(
                *rows_iter,
                sys::GHOSTTY_RENDER_STATE_ROW_DATA_DIRTY,
                (&mut row_dirty as *mut bool).cast(),
            );
        }
        let row_id = current_row_id(*rows_iter);
        let raws = current_row_raw_cells(*rows_iter);

        let (shared, mut meta) = if !row_dirty
            && reuse
            && let Some(kept) = cache.prev_rows.get(row_index)
        {
            let kept_meta = cache
                .prev_row_meta
                .get(row_index)
                .copied()
                .unwrap_or(CachedRowMeta { overflow: true, ..CachedRowMeta::default() });
            (Arc::clone(kept), kept_meta)
        } else if can_scroll_reuse
            && let Some(raws) = raws
            && raws.len() == cols
            && let Some(src_y) =
                find_prev_row_by_id(&cache.prev_row_ids, row_id, row_index, shift_hint)
            && let Some(prev_meta) = cache.prev_row_meta.get(src_y).copied()
            && prev_meta.can_reuse()
            && cache.prev_raw_slice(src_y, cols) == Some(raws)
            && verify_row_styles(&prev_meta, *rows_iter, cells, palette)
            && let Some(kept) = cache.prev_rows.get(src_y)
        {
            if let (Ok(src_i), Ok(dst_i)) = (isize::try_from(src_y), isize::try_from(row_index)) {
                shift_hint = src_i.saturating_sub(dst_i);
            }
            if row_dirty {
                clear_current_row_dirty(*rows_iter);
            }
            (Arc::clone(kept), prev_meta)
        } else {
            let decoded = match (layout, raws) {
                (Some(layout), Some(raws)) => {
                    decode_raw_cells_to_arc(layout, raws, *rows_iter, cells, grapheme_buf, palette)
                }
                _ => {
                    read_fallback(row_buf, grapheme_buf, *rows_iter, cells)?;
                    (
                        RenderRow::from(row_buf.as_slice()),
                        CachedRowMeta { overflow: true, ..CachedRowMeta::default() },
                    )
                }
            };
            if row_dirty {
                clear_current_row_dirty(*rows_iter);
            }
            decoded
        };

        cache.rows.push(shared);
        cache.row_ids.push(row_id);
        if cols > 0 {
            if let Some(raws) = raws
                && raws.len() == cols
            {
                cache.raw_cells.extend_from_slice(raws);
            } else {
                meta.overflow = true;
                cache.raw_cells.resize(cache.raw_cells.len().saturating_add(cols), 0);
            }
        }
        cache.row_meta.push(meta);

        if row_dirty && let Ok(row_u16) = u16::try_from(row_index) {
            dirty_rows.push(row_u16);
        }
        row_index = row_index.saturating_add(1);
    }

    cache.prev_rows.clear();
    Ok(cache.commit(size, default_colors, palette_gen))
}

// ---------------------------------------------------------------------------
// Minimal dependency-free JSON object field extractor for `ghostty_type_json()`.
// ---------------------------------------------------------------------------

fn skip_ws(bytes: &[u8], mut i: usize) -> usize {
    while let Some(&b) = bytes.get(i) {
        if matches!(b, b' ' | b'\t' | b'\n' | b'\r') {
            i = i.saturating_add(1);
        } else {
            break;
        }
    }
    i
}

fn parse_json_string(src: &str, start: usize) -> Option<(&str, usize)> {
    let bytes = src.as_bytes();
    if bytes.get(start) != Some(&b'"') {
        return None;
    }
    let body_start = start.checked_add(1)?;
    let mut i = body_start;
    while let Some(&b) = bytes.get(i) {
        if b == b'\\' {
            i = i.checked_add(2)?;
            continue;
        }
        if b == b'"' {
            return Some((src.get(body_start..i)?, i.checked_add(1)?));
        }
        i = i.checked_add(1)?;
    }
    None
}

fn skip_json_value(src: &str, start: usize) -> Option<usize> {
    let bytes = src.as_bytes();
    let i = skip_ws(bytes, start);
    let &first = bytes.get(i)?;
    match first {
        b'"' => parse_json_string(src, i).map(|(_, end)| end),
        b'{' | b'[' => {
            let mut depth = 0usize;
            let mut at = i;
            while let Some(&b) = bytes.get(at) {
                match b {
                    b'"' => {
                        at = parse_json_string(src, at)?.1;
                        continue;
                    }
                    b'{' | b'[' => depth = depth.checked_add(1)?,
                    b'}' | b']' => {
                        depth = depth.checked_sub(1)?;
                        if depth == 0 {
                            return at.checked_add(1);
                        }
                    }
                    _ => {}
                }
                at = at.checked_add(1)?;
            }
            None
        }
        _ => {
            let mut at = i;
            while let Some(&b) = bytes.get(at) {
                if matches!(b, b',' | b'}' | b']' | b' ' | b'\t' | b'\n' | b'\r') {
                    break;
                }
                at = at.saturating_add(1);
            }
            (at > i).then_some(at)
        }
    }
}

fn json_raw_field<'a>(obj: &'a str, key: &str) -> Option<&'a str> {
    let bytes = obj.as_bytes();
    let mut i = skip_ws(bytes, 0);
    if bytes.get(i) != Some(&b'{') {
        return None;
    }
    i = i.checked_add(1)?;
    loop {
        i = skip_ws(bytes, i);
        if bytes.get(i) == Some(&b'}') {
            return None;
        }
        let (field_name, after_key) = parse_json_string(obj, i)?;
        i = skip_ws(bytes, after_key);
        if bytes.get(i) != Some(&b':') {
            return None;
        }
        let val_start = skip_ws(bytes, i.checked_add(1)?);
        let val_end = skip_json_value(obj, val_start)?;
        if field_name == key {
            return obj.get(val_start..val_end);
        }
        i = skip_ws(bytes, val_end);
        match bytes.get(i) {
            Some(&b',') => i = i.checked_add(1)?,
            Some(&b'}') => return None,
            _ => return None,
        }
    }
}

fn json_object_field<'a>(obj: &'a str, key: &str) -> Option<&'a str> {
    let raw = json_raw_field(obj, key)?;
    raw.starts_with('{').then_some(raw)
}

fn json_string_field<'a>(obj: &'a str, key: &str) -> Option<&'a str> {
    let raw = json_raw_field(obj, key)?;
    parse_json_string(raw, 0).map(|(s, _)| s)
}

fn json_u64_field(obj: &str, key: &str) -> Option<u64> {
    json_raw_field(obj, key)?.parse::<u64>().ok()
}

#[cold]
pub(crate) fn read_row_fallback(
    row_buf: &mut Vec<Cell>,
    grapheme_buf: &mut Vec<u32>,
    rows: sys::GhosttyRenderStateRowIterator,
    mut cells: sys::GhosttyRenderStateRowCells,
) -> Result<()> {
    check(unsafe {
        sys::ghostty_render_state_row_get(
            rows,
            sys::GHOSTTY_RENDER_STATE_ROW_DATA_CELLS,
            &mut cells as *mut _ as *mut c_void,
        )
    })?;
    let mut col = 0usize;
    while unsafe { sys::ghostty_render_state_row_cells_next(cells) } {
        if row_buf.len() <= col {
            row_buf.push(Cell::default());
        }
        if let Some(cell) = row_buf.get_mut(col) {
            fill_cell(cells, cell, grapheme_buf);
        }
        col = col.saturating_add(1);
    }
    row_buf.truncate(col);
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::render::RenderState;
    use crate::{Callbacks, Terminal};

    #[test]
    fn runtime_cell_layout_parses_from_type_json() {
        assert!(CellBitLayout::get().is_some(), "ghostty_type_json() should describe GhosttyCell");
    }

    #[test]
    fn bulk_row_decoder_matches_per_cell_fallback_across_all_cell_kinds() {
        let mut term = Terminal::new(40, 12, 100, Callbacks::default()).unwrap();
        term.vt_write(b"\x1b]4;196;rgb:12/34/56\x07");
        term.vt_write(b"Hello, world!\r\n");
        term.vt_write(
            b"\x1b[1;2;3;4;5;7;8;9;38;5;196;48;2;10;20;30mA\x1b[4:2mB\x1b[4:3mC\x1b[4:4mD\x1b[4:5mE\x1b[0m\r\n",
        );
        term.vt_write("日本語 e\u{0301} 👨\u{200d}👩\u{200d}👧\u{200d}👦 ".as_bytes());
        term.vt_write(&[b'x'; 19]);
        term.vt_write("漢\r\n".as_bytes());
        term.vt_write(b"\x1b[48;5;196m\x1b[K\r\n\x1b[48;2;44;55;66m\x1b[K\r\n");
        for i in 0..40u8 {
            let seq = format!("\x1b[38;2;{};{};{}m#", i * 5, 255 - i * 5, i * 3);
            term.vt_write(seq.as_bytes());
        }
        term.vt_write(b"\x1b[0m");

        let mut fast_state = RenderState::new().unwrap();
        fast_state.update(&mut term).unwrap();
        let fast_frame = fast_state.build_frame().unwrap();

        let mut oracle_raw: sys::GhosttyRenderState = std::ptr::null_mut();
        check(unsafe { sys::ghostty_render_state_new(std::ptr::null(), &mut oracle_raw) }).unwrap();
        check(unsafe { sys::ghostty_render_state_update(oracle_raw, term.raw()) }).unwrap();
        let mut raw_rows: sys::GhosttyRenderStateRowIterator = std::ptr::null_mut();
        check(unsafe {
            sys::ghostty_render_state_row_iterator_new(std::ptr::null(), &mut raw_rows)
        })
        .unwrap();
        let mut raw_cells: sys::GhosttyRenderStateRowCells = std::ptr::null_mut();
        check(unsafe { sys::ghostty_render_state_row_cells_new(std::ptr::null(), &mut raw_cells) })
            .unwrap();

        let mut oracle_rows = Vec::new();
        let mut row_buf = Vec::new();
        let mut grapheme_buf = Vec::new();
        bind_row_iterator(oracle_raw, &mut raw_rows).unwrap();
        while unsafe { sys::ghostty_render_state_row_iterator_next(raw_rows) } {
            read_row_fallback(&mut row_buf, &mut grapheme_buf, raw_rows, raw_cells).unwrap();
            oracle_rows.push(row_buf.clone());
        }
        unsafe {
            sys::ghostty_render_state_row_cells_free(raw_cells);
            sys::ghostty_render_state_row_iterator_free(raw_rows);
            sys::ghostty_render_state_free(oracle_raw);
        }

        assert_eq!(fast_frame.styled_rows().len(), oracle_rows.len());
        for (y, (got, expected)) in
            fast_frame.styled_rows().iter().zip(oracle_rows.iter()).enumerate()
        {
            assert_eq!(got.as_ref(), expected.as_slice(), "row {y} diverged from per-cell oracle");
        }

        let mut walk_state = RenderState::new().unwrap();
        walk_state.update(&mut term).unwrap();
        let mut walked_rows = Vec::new();
        walk_state
            .walk_rows(|_, _, cells| {
                walked_rows.push(cells.to_vec());
            })
            .unwrap();
        assert_eq!(walked_rows, oracle_rows);
    }

    #[test]
    fn scroll_reuses_unchanged_shifted_rows_by_identity() {
        let mut term = Terminal::new(30, 6, 100, Callbacks::default()).unwrap();
        for i in 0..8 {
            term.vt_write(format!("\x1b[32mline {i}\x1b[0m\r\n").as_bytes());
        }
        let mut state = RenderState::new().unwrap();
        state.update(&mut term).unwrap();
        let before = state.build_frame().unwrap();

        term.vt_write(b"\x1b[6;1H\r\n\x1b[32mline 8\x1b[0m");
        state.update(&mut term).unwrap();
        let after = state.build_frame().unwrap();

        assert_eq!(after.dirty, Dirty::Full);
        assert_eq!(after.dirty_rows.len(), 6);
        for y in 0..5 {
            assert!(
                Arc::ptr_eq(&after.styled_rows()[y], &before.styled_rows()[y + 1]),
                "shifted row {y} should reuse previous frame row {}",
                y + 1
            );
        }
        assert!(!Arc::ptr_eq(&after.styled_rows()[5], &before.styled_rows()[5]));
    }
}
