//! Everything a [`Terminal`] keeps, as one string, so two terminals fed the same bytes by
//! different paths compare whole (the differential tests and fuzz targets in `fuzz/`).

use super::{Style, Terminal};

/// The parser's whole state: grids, history, cursors, modes, interned styles, graphemes and
/// links, pending sequence and UTF-8 bytes.
pub fn fingerprint(t: &Terminal) -> String {
    let styles: Vec<Style> = (0..512).map(|id| t.styles.get(id)).collect();
    let graphemes: Vec<&str> = (0..256).map(|id| t.graphemes.get(id)).collect();
    let links: Vec<&str> = (0..64).map(|id| t.links.get(id)).collect();
    format!(
        "{:?}",
        (
            (t.cols, t.rows, &t.primary, &t.alt, t.alt_active, &t.history),
            (t.history_dropped, t.history_pushed, t.cursor, t.primary_cursor, t.saved),
            (t.scroll_top, t.scroll_bottom, t.autowrap, t.origin, t.insert, t.newline_mode),
            (t.cursor_visible, t.charsets, t.shift_out, t.last_printed, styles, graphemes, links),
            (&t.modes, t.keypad_application, &t.cursor_shape, &t.kitty_flags, &t.title),
            (&t.passthrough, &t.replies, t.alt_mode, &t.held, t.reset_needed, t.screen_cleared),
            (t.prompt_seen, t.semantic, t.semantic_clear_eol, t.state, &t.seq),
            (t.utf8, t.utf8_len, t.utf8_need),
        )
    )
}
