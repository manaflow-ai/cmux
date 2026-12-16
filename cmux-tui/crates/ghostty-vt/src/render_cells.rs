//! Fast row decoding for [`RenderState`](crate::RenderState).
//!
//! Reads a dirty row's packed `GhosttyCell` slice once via
//! `GHOSTTY_RENDER_STATE_ROW_DATA_CELLS_RAW`, decodes every cell's tag, width,
//! codepoint, style id, and inline background color using the bit layout
//! published by `ghostty_type_json()`, caches `GhosttyStyle` per `style_id`
//! across the row (every cell in a row belongs to one Ghostty page), and
//! resolves palette colors directly against `RenderState::palette`.
//!
//! If the linked library omits the manifest descriptor or bulk view, callers
//! transparently fall back to the per-cell FFI reader.

use std::ffi::{CStr, c_void};
use std::slice;
use std::sync::OnceLock;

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
        let mask = if width == 64 { u64::MAX } else { (1u64 << width) - 1 };
        Some(Self { shift: u32::try_from(lsb).ok()?, mask })
    }

    #[inline(always)]
    fn extract(self, raw: u64) -> u64 {
        (raw >> self.shift) & self.mask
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
    pub(crate) fn decode(&self, raw: sys::GhosttyCell) -> DecodedCell {
        let tag = self.content_tag.extract(raw) as sys::GhosttyCellContentTag;
        let wide_raw = self.wide.extract(raw) as sys::GhosttyCellWide;
        let style_id = self.style_id.extract(raw) as sys::GhosttyStyleId;
        let codepoint = if tag == sys::GHOSTTY_CELL_CONTENT_CODEPOINT {
            self.codepoint.extract(raw) as u32
        } else if tag == sys::GHOSTTY_CELL_CONTENT_CODEPOINT_GRAPHEME {
            self.grapheme_codepoint.extract(raw) as u32
        } else {
            0
        };
        let bg_palette = if tag == sys::GHOSTTY_CELL_CONTENT_BG_COLOR_PALETTE {
            self.bg_palette_index.extract(raw) as u8
        } else {
            0
        };
        let bg_rgb = if tag == sys::GHOSTTY_CELL_CONTENT_BG_COLOR_RGB {
            Rgb {
                r: self.bg_rgb_r.extract(raw) as u8,
                g: self.bg_rgb_g.extract(raw) as u8,
                b: self.bg_rgb_b.extract(raw) as u8,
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

    Some(CellBitLayout {
        content_tag,
        codepoint,
        grapheme_codepoint,
        bg_palette_index,
        bg_rgb_r,
        bg_rgb_g,
        bg_rgb_b,
        style_id,
        wide,
    })
}

fn parse_bitfield(obj: &str, base_lsb: u64) -> Option<BitField> {
    let lsb = base_lsb.checked_add(json_u64_field(obj, "lsb")?)?;
    let width = json_u64_field(obj, "width")?;
    BitField::new(lsb, width)
}

/// Direct-mapped stack cache of styles fetched for the current row.
/// `style_id == 0` is always the default style and is never stored here,
/// so `0` cleanly represents an empty slot.
const STYLE_CACHE_SLOTS: usize = 32;

struct RowStyleCache {
    ids: [sys::GhosttyStyleId; STYLE_CACHE_SLOTS],
    styles: [CachedStyle; STYLE_CACHE_SLOTS],
}

impl RowStyleCache {
    #[inline]
    fn new() -> Self {
        Self { ids: [0; STYLE_CACHE_SLOTS], styles: [CachedStyle::default(); STYLE_CACHE_SLOTS] }
    }

    #[inline]
    fn lookup(
        &mut self,
        style_id: sys::GhosttyStyleId,
        col: u16,
        rows: sys::GhosttyRenderStateRowIterator,
        cells: sys::GhosttyRenderStateRowCells,
        cells_bound: &mut bool,
        palette: &[Rgb; 256],
    ) -> Option<CachedStyle> {
        let slot = usize::from(style_id) & (STYLE_CACHE_SLOTS - 1);
        if self.ids.get(slot).copied() == Some(style_id) {
            return self.styles.get(slot).copied();
        }
        bind_row_cells(rows, cells, cells_bound)?;
        if unsafe { sys::ghostty_render_state_row_cells_select(cells, col) } != sys::GHOSTTY_SUCCESS
        {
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
        let style = cached_style(&raw_style, palette);
        if let Some(id_slot) = self.ids.get_mut(slot) {
            *id_slot = style_id;
        }
        if let Some(val_slot) = self.styles.get_mut(slot) {
            *val_slot = style;
        }
        Some(style)
    }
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

/// Reads the current row into an owned `Vec<Cell>` using `GHOSTTY_RENDER_STATE_ROW_DATA_CELLS_RAW`
/// and `CellBitLayout`. Returns `Ok(None)` when the bulk view or layout is unavailable so the
/// caller can fall back to the per-cell reader.
pub(crate) fn read_row_fast_owned(
    rows: sys::GhosttyRenderStateRowIterator,
    cells: sys::GhosttyRenderStateRowCells,
    grapheme_buf: &mut Vec<u32>,
    palette: &[Rgb; 256],
) -> Result<Option<Vec<Cell>>> {
    let Some(layout) = CellBitLayout::get() else {
        return Ok(None);
    };
    let Some(raws) = current_row_raw_cells(rows) else {
        return Ok(None);
    };
    let mut out = Vec::with_capacity(raws.len());
    let mut style_cache = RowStyleCache::new();
    let mut cells_bound = false;
    for (col_idx, &raw) in raws.iter().enumerate() {
        let decoded = layout.decode(raw);
        if decoded.style_id == 0 && decoded.tag == sys::GHOSTTY_CELL_CONTENT_CODEPOINT {
            let text = if decoded.codepoint == 0 {
                String::new()
            } else {
                let ch = char::from_u32(decoded.codepoint).unwrap_or(char::REPLACEMENT_CHARACTER);
                let mut s = String::with_capacity(ch.len_utf8());
                s.push(ch);
                s
            };
            out.push(Cell { text, width: decoded.wide, ..Cell::default() });
            continue;
        }
        let mut cell = Cell::default();
        fill_decoded_cell(
            decoded,
            col_idx as u16,
            rows,
            cells,
            &mut cells_bound,
            &mut style_cache,
            grapheme_buf,
            palette,
            &mut cell,
        );
        out.push(cell);
    }
    Ok(Some(out))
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
        fill_decoded_cell(
            layout.decode(raw),
            col_idx as u16,
            rows,
            cells,
            &mut cells_bound,
            &mut style_cache,
            grapheme_buf,
            palette,
            cell,
        );
    }
    Ok(true)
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
    cell: &mut Cell,
) {
    cell.width = decoded.wide;
    if decoded.style_id == 0 {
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
    } else if let Some(style) =
        style_cache.lookup(decoded.style_id, col, rows, cells, cells_bound, palette)
    {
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

    if decoded.tag == sys::GHOSTTY_CELL_CONTENT_CODEPOINT {
        if decoded.codepoint != 0 {
            let ch = char::from_u32(decoded.codepoint).unwrap_or(char::REPLACEMENT_CHARACTER);
            cell.text.push(ch);
        }
    } else if decoded.tag == sys::GHOSTTY_CELL_CONTENT_CODEPOINT_GRAPHEME {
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
    grapheme_buf.resize(grapheme_len as usize, 0);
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

/// Builds the viewport row vector for [`RenderState::build_frame`](crate::RenderState::build_frame),
/// skipping clean rows on idle/partial updates and decoding dirty rows via the bulk cell view.
#[allow(clippy::too_many_arguments)]
pub(crate) fn build_frame_rows(
    raw: sys::GhosttyRenderState,
    rows_iter: &mut sys::GhosttyRenderStateRowIterator,
    cells: sys::GhosttyRenderStateRowCells,
    row_buf: &mut Vec<Cell>,
    grapheme_buf: &mut Vec<u32>,
    palette: &[Rgb; 256],
    dirty: Dirty,
    size: (u16, u16),
    reuse: bool,
    mut previous: Vec<RenderRow>,
    dirty_rows: &mut Vec<u16>,
    read_fallback: impl Fn(
        &mut Vec<Cell>,
        &mut Vec<u32>,
        sys::GhosttyRenderStateRowIterator,
        sys::GhosttyRenderStateRowCells,
    ) -> Result<()>,
) -> Result<Vec<RenderRow>> {
    if dirty == Dirty::Clean && reuse {
        return Ok(previous);
    }
    if dirty == Dirty::Partial && reuse {
        bind_row_iterator(raw, rows_iter)?;
        let mut y: u16 = 0;
        while unsafe { sys::ghostty_render_state_row_iterator_next_dirty(*rows_iter, &mut y) } {
            let shared = if let Some(owned) =
                read_row_fast_owned(*rows_iter, cells, grapheme_buf, palette)?
            {
                RenderRow::from(owned)
            } else {
                read_fallback(row_buf, grapheme_buf, *rows_iter, cells)?;
                RenderRow::from(row_buf.as_slice())
            };
            clear_current_row_dirty(*rows_iter);
            if let Some(slot) = previous.get_mut(usize::from(y)) {
                *slot = shared;
            }
            dirty_rows.push(y);
        }
        return Ok(previous);
    }
    let mut built: Vec<RenderRow> = Vec::with_capacity(usize::from(size.1));
    bind_row_iterator(raw, rows_iter)?;
    let mut row_index = 0usize;
    while unsafe { sys::ghostty_render_state_row_iterator_next(*rows_iter) } {
        let mut row_dirty = false;
        unsafe {
            sys::ghostty_render_state_row_get(
                *rows_iter,
                sys::GHOSTTY_RENDER_STATE_ROW_DATA_DIRTY,
                (&mut row_dirty as *mut bool).cast(),
            );
        }
        let shared = if !row_dirty
            && reuse
            && let Some(kept) = previous.get(row_index)
        {
            kept.clone()
        } else {
            let row = if let Some(owned) =
                read_row_fast_owned(*rows_iter, cells, grapheme_buf, palette)?
            {
                RenderRow::from(owned)
            } else {
                read_fallback(row_buf, grapheme_buf, *rows_iter, cells)?;
                RenderRow::from(row_buf.as_slice())
            };
            if row_dirty {
                clear_current_row_dirty(*rows_iter);
            }
            row
        };
        built.push(shared);
        if row_dirty {
            dirty_rows.push(row_index as u16);
        }
        row_index += 1;
    }
    drop(previous);
    Ok(built)
}

// ---------------------------------------------------------------------------
// Minimal dependency-free JSON object field extractor for `ghostty_type_json()`.
// ---------------------------------------------------------------------------

fn skip_ws(bytes: &[u8], mut i: usize) -> usize {
    while let Some(&b) = bytes.get(i) {
        if matches!(b, b' ' | b'\t' | b'\n' | b'\r') {
            i += 1;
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
    let mut i = start + 1;
    while let Some(&b) = bytes.get(i) {
        if b == b'\\' {
            i += 2;
            continue;
        }
        if b == b'"' {
            return Some((src.get(start + 1..i)?, i + 1));
        }
        i += 1;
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
                    b'{' | b'[' => depth += 1,
                    b'}' | b']' => {
                        depth = depth.checked_sub(1)?;
                        if depth == 0 {
                            return Some(at + 1);
                        }
                    }
                    _ => {}
                }
                at += 1;
            }
            None
        }
        _ => {
            let mut at = i;
            while let Some(&b) = bytes.get(at) {
                if matches!(b, b',' | b'}' | b']' | b' ' | b'\t' | b'\n' | b'\r') {
                    break;
                }
                at += 1;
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
    i += 1;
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
        let val_start = skip_ws(bytes, i + 1);
        let val_end = skip_json_value(obj, val_start)?;
        if field_name == key {
            return obj.get(val_start..val_end);
        }
        i = skip_ws(bytes, val_end);
        match bytes.get(i) {
            Some(&b',') => i += 1,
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
        col += 1;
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
}
