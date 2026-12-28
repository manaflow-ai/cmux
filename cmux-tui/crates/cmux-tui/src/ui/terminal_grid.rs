use std::borrow::Cow;
use std::num::NonZeroU16;

use cmux_tui_core::{Rect, SurfaceRenderFrame};
use ghostty_vt::{Cell as VtCell, CellWidth, ColorSpec, CursorInfo, RenderRow, Rgb};
use ratatui::Frame;
use ratatui::buffer::{Buffer, Cell, CellDiffOption, CellWidth as RatatuiCellWidth};
use ratatui::layout::Rect as RatatuiRect;
use ratatui::style::{Color, Modifier, Style};

use crate::config::{ChromeTheme, Theme};
use crate::localization::{Catalog, ForeignViewportMessages, catalog};

const FORCED_WIDTH_ONE: NonZeroU16 = NonZeroU16::MIN;
const FORCED_WIDTH_TWO: NonZeroU16 = match NonZeroU16::new(2) {
    Some(value) => value,
    None => NonZeroU16::MIN,
};

pub fn draw_render_frame(
    frame: &mut Frame,
    rect: Rect,
    render: &SurfaceRenderFrame,
    theme: &Theme,
    chrome: &ChromeTheme,
    selected: impl Fn(u16, u16) -> bool,
) -> Option<(u16, u16)> {
    draw_render_frame_with_catalog(
        frame,
        HorizontalViewport { rect, source_x: 0 },
        render,
        theme,
        chrome,
        catalog(),
        selected,
    )
}

pub fn draw_render_frame_cropped(
    frame: &mut Frame,
    rect: Rect,
    source_x: u16,
    render: &SurfaceRenderFrame,
    theme: &Theme,
    chrome: &ChromeTheme,
    selected: impl Fn(u16, u16) -> bool,
) -> Option<(u16, u16)> {
    draw_render_frame_with_catalog(
        frame,
        HorizontalViewport { rect, source_x },
        render,
        theme,
        chrome,
        catalog(),
        selected,
    )
}

pub(crate) fn draw_render_frame_cropped_optional_selection(
    frame: &mut Frame,
    rect: Rect,
    source_x: u16,
    render: &SurfaceRenderFrame,
    theme: &Theme,
    chrome: &ChromeTheme,
    selected: Option<&impl Fn(u16, u16) -> bool>,
) -> Option<(u16, u16)> {
    draw_render_frame_with_catalog_opt(
        frame,
        HorizontalViewport { rect, source_x },
        render,
        theme,
        chrome,
        catalog(),
        selected,
    )
}

pub(crate) fn rendered_viewport_rect_cropped(
    rect: Rect,
    screen: RatatuiRect,
    render: &SurfaceRenderFrame,
    source_x: u16,
) -> Rect {
    let max_cols = rect.width.min(screen.width.saturating_sub(rect.x));
    let max_rows = rect.height.min(screen.height.saturating_sub(rect.y));
    let (snap_cols, snap_rows) = render.frame.size;
    Rect {
        x: rect.x,
        y: rect.y,
        width: snap_cols.saturating_sub(source_x).min(max_cols),
        height: snap_rows.min(max_rows),
    }
}

#[derive(Debug, Clone, Copy)]
struct HorizontalViewport {
    rect: Rect,
    source_x: u16,
}

fn draw_render_frame_with_catalog(
    frame: &mut Frame,
    viewport: HorizontalViewport,
    render: &SurfaceRenderFrame,
    theme: &Theme,
    chrome: &ChromeTheme,
    catalog: &Catalog,
    selected: impl Fn(u16, u16) -> bool,
) -> Option<(u16, u16)> {
    draw_render_frame_with_catalog_opt(
        frame,
        viewport,
        render,
        theme,
        chrome,
        catalog,
        Some(&selected),
    )
}

#[inline]
fn cell_attr_bits(cell: &VtCell) -> u8 {
    u8::from(cell.bold)
        | (u8::from(cell.faint) << 1)
        | (u8::from(cell.italic) << 2)
        | (u8::from(cell.underline) << 3)
        | (u8::from(cell.strikethrough) << 4)
        | (u8::from(cell.inverse) << 5)
        | (u8::from(cell.blink) << 6)
        | (u8::from(cell.invisible) << 7)
}

#[derive(Clone, Copy, PartialEq, Eq)]
struct StyleKey {
    fg: ColorSpec,
    bg: ColorSpec,
    attrs: u8,
    selected: bool,
}

#[derive(Clone, Copy)]
struct ResolvedStyle {
    fg: Color,
    bg: Color,
    modifier: Modifier,
}

struct StyleCache<'a> {
    colors: &'a PaletteResolver<'a>,
    theme: &'a Theme,
    last_key: StyleKey,
    last_style: ResolvedStyle,
}

impl<'a> StyleCache<'a> {
    #[inline]
    fn new(colors: &'a PaletteResolver<'a>, theme: &'a Theme) -> Self {
        Self {
            colors,
            theme,
            last_key: StyleKey {
                fg: ColorSpec::Default,
                bg: ColorSpec::Default,
                attrs: 0,
                selected: false,
            },
            last_style: ResolvedStyle {
                fg: Color::Reset,
                bg: Color::Reset,
                modifier: Modifier::empty(),
            },
        }
    }

    #[inline]
    fn resolve(&mut self, cell: &VtCell, selected: bool) -> ResolvedStyle {
        let key = StyleKey { fg: cell.fg, bg: cell.bg, attrs: cell_attr_bits(cell), selected };
        if key == self.last_key {
            return self.last_style;
        }
        let resolved = resolve_cell_style(key, self.colors, self.theme);
        self.last_key = key;
        self.last_style = resolved;
        resolved
    }
}

#[inline]
fn resolve_cell_style(
    key: StyleKey,
    colors: &PaletteResolver<'_>,
    theme: &Theme,
) -> ResolvedStyle {
    let mut fg = colors.resolve_fg(key.fg);
    let mut bg = colors.resolve_bg(key.bg);
    let attrs = key.attrs;
    let mut modifier = Modifier::empty();
    if attrs != 0 {
        if attrs & 1 != 0 {
            modifier |= Modifier::BOLD;
        }
        if attrs & (1 << 1) != 0 {
            modifier |= Modifier::DIM;
        }
        if attrs & (1 << 2) != 0 {
            modifier |= Modifier::ITALIC;
        }
        if attrs & (1 << 3) != 0 {
            modifier |= Modifier::UNDERLINED;
        }
        if attrs & (1 << 4) != 0 {
            modifier |= Modifier::CROSSED_OUT;
        }
        if attrs & (1 << 5) != 0 {
            modifier |= Modifier::REVERSED;
        }
        if attrs & (1 << 6) != 0 {
            modifier |= Modifier::SLOW_BLINK;
        }
        if attrs & (1 << 7) != 0 {
            modifier |= Modifier::HIDDEN;
        }
    }
    if key.selected {
        bg = theme.selection_bg;
        if let Some(selection_fg) = theme.selection_fg {
            fg = selection_fg;
        }
        modifier.remove(Modifier::REVERSED);
    }
    ResolvedStyle { fg, bg, modifier }
}

fn draw_render_frame_with_catalog_opt(
    frame: &mut Frame,
    viewport: HorizontalViewport,
    render: &SurfaceRenderFrame,
    theme: &Theme,
    chrome: &ChromeTheme,
    catalog: &Catalog,
    selected: Option<&impl Fn(u16, u16) -> bool>,
) -> Option<(u16, u16)> {
    let HorizontalViewport { rect, source_x } = viewport;
    if rect.width == 0 || rect.height == 0 {
        return None;
    }
    let screen = frame.area();
    if rect.x < screen.x || rect.y < screen.y {
        return None;
    }
    let max_cols = usize::from(rect.width.min(screen.width.saturating_sub(rect.x)));
    let max_rows = usize::from(rect.height.min(screen.height.saturating_sub(rect.y)));
    let (snap_cols, snap_rows) = render.frame.size;
    let live = rendered_viewport_rect_cropped(rect, screen, render, source_x);
    let live_cols = usize::from(live.width);
    let live_rows = usize::from(live.height);
    let colors = PaletteResolver::from_frame(render);
    let mut style_cache = StyleCache::new(&colors, theme);
    let buf = frame.buffer_mut();
    let screen_width = usize::from(screen.width);
    let row_x_offset = usize::from(rect.x.saturating_sub(screen.x));
    let source_start = usize::from(source_x);

    for (row, cells) in render.frame.styled_rows().iter().enumerate().take(live_rows) {
        let Ok(row_u16) = u16::try_from(row) else { break };
        let y = rect.y.saturating_add(row_u16);
        let row_base = usize::from(y.saturating_sub(screen.y))
            .saturating_mul(screen_width)
            .saturating_add(row_x_offset);
        let Some(row_targets) = buf.content.get_mut(row_base..row_base.saturating_add(live_cols))
        else {
            break;
        };
        let available = cells.len().saturating_sub(source_start).min(live_cols);
        let source_end = source_start.saturating_add(available);
        let visible_cells = cells.get(source_start..source_end).unwrap_or_default();

        for (col, (cell, target)) in visible_cells.iter().zip(row_targets.iter_mut()).enumerate() {
            let source_col = source_start.saturating_add(col);
            let is_selected = match selected {
                None => false,
                Some(sel) => match cell.width {
                    CellWidth::Narrow => {
                        u16::try_from(source_col).is_ok_and(|sc| sel(sc, row_u16))
                    }
                    CellWidth::SpacerHead => false,
                    CellWidth::Wide | CellWidth::SpacerTail => {
                        selected_cell(cells, source_col, row_u16, sel)
                    }
                },
            };
            let style = style_cache.resolve(cell, is_selected);
            if cell.width == CellWidth::Narrow {
                apply_narrow_cell(target, &cell.text, style);
            } else {
                let partial = partial_wide_cell(cells, source_start, source_end, source_col);
                apply_non_narrow_cell(target, cell, style, partial);
            }
        }
        if let Some(trailing) = row_targets.get_mut(available..live_cols) {
            for target in trailing {
                *target = Cell::EMPTY;
            }
        }
    }

    if live_cols < max_cols || live_rows < max_rows {
        draw_foreign_viewport(
            buf, rect, max_cols, max_rows, live_cols, live_rows, snap_cols, snap_rows, chrome,
            catalog,
        );
    }

    render.frame.cursor.and_then(|cursor| {
        cropped_cursor_position(cursor, render.frame.styled_rows(), source_x, live_cols, live_rows)
            .map(|(x, y)| (rect.x.saturating_add(x), rect.y.saturating_add(y)))
    })
}

#[inline]
fn apply_narrow_cell(target: &mut Cell, text: &str, style: ResolvedStyle) {
    let bytes = text.as_bytes();
    if bytes.is_empty() || bytes == b" " {
        *target = Cell::EMPTY;
        target.fg = style.fg;
        target.bg = style.bg;
        target.modifier = style.modifier;
        return;
    }
    if let &[byte] = bytes {
        *target = Cell::EMPTY;
        if (0x21..=0x7e).contains(&byte) {
            target.set_symbol(text);
        }
        target.fg = style.fg;
        target.bg = style.bg;
        target.modifier = style.modifier;
        return;
    }
    apply_general_cell(target, text, CellWidth::Narrow, style);
}

#[inline]
fn apply_non_narrow_cell(
    target: &mut Cell,
    cell: &VtCell,
    style: ResolvedStyle,
    partial: bool,
) {
    if partial {
        // A clipped half of a wide grapheme is rendered as a normal blank cell.
        *target = Cell::EMPTY;
        target.fg = style.fg;
        target.bg = style.bg;
        target.modifier = style.modifier;
        return;
    }
    apply_general_cell(target, &cell.text, cell.width, style);
}

fn apply_general_cell(target: &mut Cell, raw_text: &str, width: CellWidth, style: ResolvedStyle) {
    *target = Cell::EMPTY;
    let text = renderable_cell_text(raw_text);
    if text.as_ref() != " " {
        target.set_symbol(&text);
    }
    let (columns, forced) = match width {
        CellWidth::Wide => (2, FORCED_WIDTH_TWO),
        CellWidth::Narrow | CellWidth::SpacerTail | CellWidth::SpacerHead => (1, FORCED_WIDTH_ONE),
    };
    if text.cell_width() != columns {
        target.set_diff_option(CellDiffOption::ForcedWidth(forced));
    }
    target.fg = style.fg;
    target.bg = style.bg;
    target.modifier = style.modifier;
}

/// Return whether a grid cell is selected, treating both columns of a wide
/// grapheme as one selectable unit. Selection ranges are normally normalized
/// to the lead cell, but checking the paired coordinate also keeps rendering
/// correct for callers that still provide a raw spacer-tail endpoint. A
/// wrapped grapheme's spacer head is a non-text continuation cell, so it must
/// never receive independent selection styling.
fn selected_cell(
    cells: &[VtCell],
    source_col: usize,
    row: u16,
    selected: &impl Fn(u16, u16) -> bool,
) -> bool {
    let Some(cell) = cells.get(source_col) else { return false };
    let selected_here = cell.width != CellWidth::SpacerHead
        && u16::try_from(source_col).is_ok_and(|col| selected(col, row));
    if selected_here {
        return true;
    }
    let paired_col = match cell.width {
        CellWidth::Wide
            if cells
                .get(source_col.saturating_add(1))
                .is_some_and(|next| next.width == CellWidth::SpacerTail) =>
        {
            Some(source_col.saturating_add(1))
        }
        CellWidth::SpacerTail
            if source_col > 0
                && cells
                    .get(source_col.saturating_sub(1))
                    .is_some_and(|previous| previous.width == CellWidth::Wide) =>
        {
            Some(source_col.saturating_sub(1))
        }
        CellWidth::Narrow | CellWidth::SpacerHead | CellWidth::Wide | CellWidth::SpacerTail => None,
    };
    paired_col.and_then(|col| u16::try_from(col).ok()).is_some_and(|col| selected(col, row))
}

/// Return a cursor position that is drawable in a horizontally cropped frame.
/// Ghostty can report a cursor on a wide grapheme's trailing spacer. That
/// spacer is not an independent drawable cell, so place the cursor on the
/// grapheme lead before applying crop bounds.
fn cropped_cursor_position(
    cursor: CursorInfo,
    rows: &[RenderRow],
    source_x: u16,
    live_cols: usize,
    live_rows: usize,
) -> Option<(u16, u16)> {
    let mut x = cursor.x;
    let row = rows.get(usize::from(cursor.y))?;
    if x > 0
        && row.get(usize::from(x)).is_some_and(|cell| cell.width == CellWidth::SpacerTail)
        && row
            .get(usize::from(x.saturating_sub(1)))
            .is_some_and(|cell| cell.width == CellWidth::Wide)
    {
        x = x.saturating_sub(1);
    }

    if x < source_x
        || usize::from(x.saturating_sub(source_x)) >= live_cols
        || usize::from(cursor.y) >= live_rows
    {
        return None;
    }

    // A wide lead is drawable only when its trailing spacer is also inside
    // the crop. This matches partial_wide_cell, which blanks split pairs.
    if row.get(usize::from(x)).is_some_and(|cell| cell.width == CellWidth::Wide)
        && (usize::from(x.saturating_sub(source_x)).saturating_add(1) >= live_cols
            || !row
                .get(usize::from(x).saturating_add(1))
                .is_some_and(|cell| cell.width == CellWidth::SpacerTail))
    {
        return None;
    }

    Some((x.saturating_sub(source_x), cursor.y))
}

fn partial_wide_cell(
    cells: &[VtCell],
    source_start: usize,
    source_end: usize,
    source_col: usize,
) -> bool {
    let Some(cell) = cells.get(source_col) else { return false };
    match cell.width {
        CellWidth::Wide => cells
            .get(source_col.saturating_add(1))
            .filter(|_| source_col.saturating_add(1) < source_end)
            .is_none_or(|next| next.width != CellWidth::SpacerTail),
        CellWidth::SpacerTail => {
            source_col == source_start
                || cells
                    .get(source_col.saturating_sub(1))
                    .is_none_or(|previous| previous.width != CellWidth::Wide)
        }
        CellWidth::Narrow | CellWidth::SpacerHead => false,
    }
}

#[allow(clippy::too_many_arguments)]
fn draw_foreign_viewport(
    buf: &mut Buffer,
    rect: Rect,
    max_cols: usize,
    max_rows: usize,
    live_cols: usize,
    live_rows: usize,
    snap_cols: u16,
    snap_rows: u16,
    chrome: &ChromeTheme,
    catalog: &Catalog,
) {
    let dead_style = Style::default().bg(chrome.foreign_viewport_bg).add_modifier(Modifier::DIM);
    let mut dead_cell = Cell::EMPTY;
    dead_cell.set_style(dead_style);
    let screen = buf.area;
    let screen_width = usize::from(screen.width);
    let x_offset = usize::from(rect.x.saturating_sub(screen.x));
    for row in 0..live_rows {
        let Ok(row_u16) = u16::try_from(row) else { break };
        let y = rect.y.saturating_add(row_u16);
        let row_base = usize::from(y.saturating_sub(screen.y))
            .saturating_mul(screen_width)
            .saturating_add(x_offset);
        if let Some(slice) = buf
            .content
            .get_mut(row_base.saturating_add(live_cols)..row_base.saturating_add(max_cols))
        {
            for cell in slice {
                *cell = dead_cell.clone();
            }
        }
    }
    for row in live_rows..max_rows {
        let Ok(row_u16) = u16::try_from(row) else { break };
        let y = rect.y.saturating_add(row_u16);
        let row_base = usize::from(y.saturating_sub(screen.y))
            .saturating_mul(screen_width)
            .saturating_add(x_offset);
        if let Some(slice) = buf.content.get_mut(row_base..row_base.saturating_add(max_cols)) {
            for cell in slice {
                *cell = dead_cell.clone();
            }
        }
    }

    let boundary_style = dead_style.fg(chrome.foreign_viewport_boundary_fg);
    let has_right_band = live_cols < max_cols;
    let has_bottom_band = live_rows < max_rows;
    if has_right_band
        && let Ok(live_cols_u16) = u16::try_from(live_cols)
    {
        let x = rect.x.saturating_add(live_cols_u16);
        for row in 0..live_rows {
            if let Ok(row_u16) = u16::try_from(row)
                && let Some(cell) = buf.cell_mut((x, rect.y.saturating_add(row_u16)))
            {
                cell.set_symbol("│").set_style(boundary_style);
            }
        }
    }
    if has_bottom_band
        && let Ok(live_rows_u16) = u16::try_from(live_rows)
    {
        let y = rect.y.saturating_add(live_rows_u16);
        for col in 0..live_cols {
            if let Ok(col_u16) = u16::try_from(col)
                && let Some(cell) = buf.cell_mut((rect.x.saturating_add(col_u16), y))
            {
                cell.set_symbol("─").set_style(boundary_style);
            }
        }
    }
    if has_right_band
        && has_bottom_band
        && let (Ok(live_cols_u16), Ok(live_rows_u16)) =
            (u16::try_from(live_cols), u16::try_from(live_rows))
        && let Some(cell) =
            buf.cell_mut((rect.x.saturating_add(live_cols_u16), rect.y.saturating_add(live_rows_u16)))
    {
        cell.set_symbol("┘").set_style(boundary_style);
    }

    draw_foreign_size_hint(
        buf,
        rect,
        max_cols,
        max_rows,
        live_cols,
        live_rows,
        has_right_band,
        has_bottom_band,
        &catalog.foreign_viewport,
        snap_cols,
        snap_rows,
        dead_style.fg(chrome.foreign_viewport_hint_fg),
    );
}

#[allow(clippy::too_many_arguments)]
fn draw_foreign_size_hint(
    buf: &mut Buffer,
    rect: Rect,
    max_cols: usize,
    max_rows: usize,
    live_cols: usize,
    live_rows: usize,
    has_right_band: bool,
    has_bottom_band: bool,
    messages: &ForeignViewportMessages,
    snap_cols: u16,
    snap_rows: u16,
    style: Style,
) {
    let hint_width = messages.hint_width(snap_cols, snap_rows);
    let right_width = max_cols.saturating_sub(live_cols);
    let bottom_height = max_rows.saturating_sub(live_rows);

    let placement =
        if has_right_band && (right_width >= hint_width.saturating_add(2) || !has_bottom_band) {
            // Match the native frontend: one-cell padding from the right hairline
            // and, when possible, from the live viewport's top edge.
            let x = live_cols.saturating_add(1);
            let y = usize::from(live_rows > 2);
            let trailing_padding = usize::from(right_width > 2);
            let available = max_cols.saturating_sub(x.saturating_add(trailing_padding));
            if available > 0 && y < live_rows { Some((x, y, available)) } else { None }
        } else if has_bottom_band && bottom_height >= 2 && max_cols >= 3 {
            // If the right band cannot hold the explanation, put it one row below
            // the bottom hairline and end it at the live viewport's bottom-right
            // corner when space allows.
            let available = max_cols.saturating_sub(2);
            let width = hint_width.min(available);
            let x = live_cols.saturating_sub(width.saturating_add(1)).max(1);
            Some((x, live_rows.saturating_add(1), width))
        } else {
            None
        };

    let Some((x, y, width)) = placement else { return };
    let (Ok(x_u16), Ok(y_u16)) = (u16::try_from(x), u16::try_from(y)) else { return };
    let Some(hint) = messages.hint(snap_cols, snap_rows) else { return };
    buf.set_stringn(
        rect.x.saturating_add(x_u16),
        rect.y.saturating_add(y_u16),
        hint.as_str(),
        width,
        style,
    );
}

struct PaletteResolver<'a> {
    colors: &'a [Rgb; 256],
    overridden: &'a [bool; 256],
    default_fg: Rgb,
    default_bg: Rgb,
}

/// The cursor color the inner application authored, or `None` to keep the
/// host terminal's own cursor color.
pub(crate) fn resolved_cursor_color(frame: &SurfaceRenderFrame) -> Option<Rgb> {
    frame.frame.cursor_color
}

impl<'a> PaletteResolver<'a> {
    fn from_frame(frame: &'a SurfaceRenderFrame) -> Self {
        // RenderFrame follows Ghostty's native (background, foreground)
        // ordering; keep the visual roles explicit at this boundary.
        let (default_bg, default_fg) = frame.frame.default_colors;
        Self {
            colors: &frame.palette_colors,
            overridden: &frame.palette_overridden,
            default_fg,
            default_bg,
        }
    }

    #[inline]
    fn resolve(&self, spec: ColorSpec, default: Rgb) -> Color {
        match spec {
            ColorSpec::Default => rgb_color(default),
            ColorSpec::Rgb(rgb) => Color::Rgb(rgb.r, rgb.g, rgb.b),
            ColorSpec::Palette(idx) => {
                let index = usize::from(idx);
                let overridden = self.overridden.get(index).copied().unwrap_or(false);
                let color = self.colors.get(index).copied().unwrap_or(default);
                resolve_palette_color(idx, overridden, color)
            }
        }
    }

    /// The default foreground stays unset (`Color::Reset`) so the host
    /// terminal's own foreground applies.
    #[inline]
    fn resolve_fg(&self, spec: ColorSpec) -> Color {
        match spec {
            ColorSpec::Default => Color::Reset,
            other => self.resolve(other, self.default_fg),
        }
    }

    /// The default background stays unpainted (`Color::Reset`) so the host
    /// terminal's own background shows through, notably over ssh.
    #[inline]
    fn resolve_bg(&self, spec: ColorSpec) -> Color {
        match spec {
            ColorSpec::Default => Color::Reset,
            other => self.resolve(other, self.default_bg),
        }
    }

    #[cfg(test)]
    fn blank_style(&self) -> Style {
        Style::default().fg(Color::Reset).bg(Color::Reset)
    }
}

#[cfg(test)]
fn apply_cell(
    target: &mut Cell,
    cell: &VtCell,
    colors: &PaletteResolver<'_>,
    selected: Option<&Theme>,
) {
    let default_theme = Theme::default();
    let theme = selected.unwrap_or(&default_theme);
    let style = resolve_cell_style(
        StyleKey {
            fg: cell.fg,
            bg: cell.bg,
            attrs: cell_attr_bits(cell),
            selected: selected.is_some(),
        },
        colors,
        theme,
    );
    if cell.width == CellWidth::Narrow {
        apply_narrow_cell(target, &cell.text, style);
    } else {
        apply_general_cell(target, &cell.text, cell.width, style);
    }
}

#[inline]
fn rgb_color(rgb: Rgb) -> Color {
    Color::Rgb(rgb.r, rgb.g, rgb.b)
}

#[inline]
fn resolve_palette_color(idx: u8, overridden: bool, rgb: Rgb) -> Color {
    if overridden {
        return Color::Rgb(rgb.r, rgb.g, rgb.b);
    }
    if let Some(&basic) = BASIC_PALETTE_COLORS.get(usize::from(idx)) {
        return basic;
    }
    Color::Indexed(idx)
}

const BASIC_PALETTE_COLORS: [Color; 16] = [
    Color::Black,
    Color::Red,
    Color::Green,
    Color::Yellow,
    Color::Blue,
    Color::Magenta,
    Color::Cyan,
    Color::Gray,
    Color::DarkGray,
    Color::LightRed,
    Color::LightGreen,
    Color::LightYellow,
    Color::LightBlue,
    Color::LightMagenta,
    Color::LightCyan,
    Color::White,
];

fn renderable_cell_text(text: &str) -> Cow<'_, str> {
    if text.is_empty() {
        return Cow::Borrowed(" ");
    }
    let bytes = text.as_bytes();
    if bytes.is_ascii() {
        if bytes.iter().all(|&b| (0x20..0x7f).contains(&b)) {
            return Cow::Borrowed(text);
        }
        let mut sanitized = String::with_capacity(bytes.len());
        for &b in bytes {
            if (0x20..0x7f).contains(&b) {
                sanitized.push(char::from(b));
            }
        }
        return if sanitized.is_empty() { Cow::Borrowed(" ") } else { Cow::Owned(sanitized) };
    }
    if !text.chars().any(char::is_control) {
        return Cow::Borrowed(text);
    }
    let sanitized = text.chars().filter(|character| !character.is_control()).collect::<String>();
    if sanitized.is_empty() { Cow::Borrowed(" ") } else { Cow::Owned(sanitized) }
}

#[cfg(test)]
#[path = "terminal_grid_tests.rs"]
mod tests;
