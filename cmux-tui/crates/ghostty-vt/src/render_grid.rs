//! Grid cell decoding, style conversion, and protocol-v7 run assembly.

use std::collections::HashMap;
use std::ffi::c_void;
use std::mem::MaybeUninit;
use std::ptr;

use ghostty_vt_sys as sys;

use crate::render::{Cell, CellWidth, ColorSpec, CursorShape, StyledRun, UnderlineStyle};
use crate::render_cells::CellBitLayout;
use crate::terminal::Rgb;
use crate::{Result, check};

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
pub(crate) fn cursor_shape_from(raw: sys::GhosttyCursorStyle) -> CursorShape {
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

pub(crate) fn apply_style(cell: &mut Cell, raw: sys::GhosttyCell, style: &sys::GhosttyStyle) {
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

pub(crate) fn render_cell_color(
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

pub(crate) fn row_to_runs(row: &[Cell]) -> Vec<StyledRun> {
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
