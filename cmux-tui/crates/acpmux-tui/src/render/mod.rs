//! Drawing, in cmux's chrome: no boxes around panes, one vertical rule on
//! the sidebar, a status bar with an active chip, bordered dialogs with
//! `[ Cancel esc ]  [ OK ⏎ ]` buttons, and the shared scrollbar.

use super::dialog::{self, DialogRow, DialogSpec};
use super::scroll::draw_thumb;
use super::theme::Chrome;
use super::{App, ButtonAction, Focus, NewForm, Overlay, POLICIES, Picker, Toggle};
use acpmux::transcript::{Item, Transcript};
use ratatui::buffer::Buffer;
use ratatui::layout::Rect;
use ratatui::style::{Modifier, Style};
use ratatui::text::{Line, Span};
use ratatui::widgets::Paragraph;
use serde_json::Value;
use unicode_width::UnicodeWidthStr;

mod cache;
mod composer;
mod dialogs;
mod question;
mod sidebar;
mod status;
mod transcript;
mod transcript_footer;
mod transcript_rows;
pub(crate) use cache::TranscriptCache;
use transcript_footer::{capacity_row, working_row};
pub use transcript_rows::transcript_rows;
use transcript_rows::transcript_rows_range;

use composer::draw_composer;
pub(crate) use composer::policy_label;
use dialogs::{
    draw_add_host, draw_confirm, draw_directory, draw_help, draw_new_session, draw_permission_card,
    draw_picker,
};
use sidebar::draw_sidebar;
use status::draw_status;
use transcript::draw_transcript;

pub const SIDEBAR_WIDTH: u16 = 32;
/// Columns before the composer text: the `❯ ` prompt, matching Claude Code.
pub const COMPOSER_INDENT: u16 = 2;
/// Columns always left for the transcript, as cmux leaves for panes.
pub const MIN_MAIN_WIDTH: u16 = 40;
/// Widest conversation column, in cells; a wider pane centers it, as the
/// Codex app does with its 860px column.
pub const COLUMN_WIDTH: u16 = 124;

/// One rendered transcript row with the absolute index it belongs to, so
/// selection and scrolling stay stable while text streams in.
#[derive(Clone)]
pub struct Row {
    pub line: Line<'static>,
    /// Plain text of the row, used for copy.
    pub text: String,
    /// Index of the transcript item this row belongs to.
    pub item: usize,
    /// The collapsible this row belongs to; a click on it toggles.
    pub toggle: Option<Toggle>,
}

#[inline]
pub(crate) fn sat_u16(n: usize) -> u16 {
    u16::try_from(n).unwrap_or(u16::MAX)
}

#[inline]
pub(crate) fn clamp_delta(current: usize, delta: isize, len: usize) -> usize {
    let max = isize::try_from(len.saturating_sub(1)).unwrap_or(0);
    let cur = isize::try_from(current).unwrap_or(0);
    usize::try_from(cur.saturating_add(delta).clamp(0, max)).unwrap_or(0)
}

#[inline]
pub(super) fn str_width(s: &str) -> usize {
    if s.bytes().all(|b| (0x20..=0x7e).contains(&b)) { s.len() } else { s.width() }
}

#[inline]
fn char_width(ch: char) -> usize {
    if (' '..='~').contains(&ch) {
        1
    } else {
        unicode_width::UnicodeWidthChar::width(ch).unwrap_or(0)
    }
}

fn cached_home_dir() -> Option<&'static std::path::Path> {
    static HOME: std::sync::OnceLock<Option<std::path::PathBuf>> = std::sync::OnceLock::new();
    HOME.get_or_init(dirs::home_dir).as_deref()
}

fn cached_home_trimmed() -> &'static str {
    static HOME_STR: std::sync::OnceLock<String> = std::sync::OnceLock::new();
    HOME_STR
        .get_or_init(|| {
            cached_home_dir()
                .map(|h| h.to_string_lossy().trim_end_matches('/').to_owned())
                .unwrap_or_default()
        })
        .as_str()
}

/// Fast zero-alloc ASCII case-insensitive substring check.
/// `lower_needle` must already be lowercase ASCII.
#[inline]
pub(crate) fn contains_ascii_icase(haystack: &str, lower_needle: &str) -> bool {
    let hb = haystack.as_bytes();
    let nb = lower_needle.as_bytes();
    let Some((&first_lo, rest_needle)) = nb.split_first() else {
        return true;
    };
    if hb.len() < nb.len() {
        return false;
    }
    let first_hi = first_lo.to_ascii_uppercase();
    let limit = hb.len() - nb.len();
    let mut i = 0;
    if first_lo == first_hi {
        while i <= limit {
            if let Some(&b) = hb.get(i)
                && b == first_lo
                && hb.get(i + 1..i + nb.len()).is_some_and(|s| s.eq_ignore_ascii_case(rest_needle))
            {
                return true;
            }
            i += 1;
        }
    } else {
        while i <= limit {
            if let Some(&b) = hb.get(i)
                && (b == first_lo || b == first_hi)
                && hb.get(i + 1..i + nb.len()).is_some_and(|s| s.eq_ignore_ascii_case(rest_needle))
            {
                return true;
            }
            i += 1;
        }
    }
    false
}

/// Case-insensitive substring check matching `haystack.to_lowercase().contains(lower_needle)`,
/// using a zero-alloc ASCII fast path when both strings are ASCII.
#[inline]
pub(crate) fn contains_ignore_case(haystack: &str, lower_needle: &str) -> bool {
    if lower_needle.is_empty() {
        return true;
    }
    if lower_needle.is_ascii() && haystack.is_ascii() {
        contains_ascii_icase(haystack, lower_needle)
    } else {
        haystack.to_lowercase().contains(lower_needle)
    }
}

pub fn truncate(s: &str, max: usize) -> String {
    if str_width(s) <= max {
        return s.to_owned();
    }
    let mut end = 0usize;
    let mut w = 0usize;
    for (idx, ch) in s.char_indices() {
        let cw = char_width(ch);
        if w.saturating_add(cw).saturating_add(1) > max {
            break;
        }
        end = idx.saturating_add(ch.len_utf8());
        w = w.saturating_add(cw);
    }
    let mut out = String::with_capacity(end.saturating_add(3));
    if let Some(head) = s.get(..end) {
        out.push_str(head);
    }
    out.push('…');
    out
}

pub fn shorten_path(p: &str) -> String {
    if let Some(h) = cached_home_dir()
        && let Ok(rest) = std::path::Path::new(p).strip_prefix(h)
    {
        return format!("~/{}", rest.display());
    }
    p.to_owned()
}

pub fn fill(buf: &mut Buffer, area: Rect, style: Style) {
    for y in area.y..area.bottom() {
        for x in area.x..area.right() {
            if let Some(c) = buf.cell_mut((x, y)) {
                c.reset();
                c.set_symbol(" ").set_style(style);
            }
        }
    }
}

pub fn border(buf: &mut Buffer, r: Rect, style: Style) {
    if r.width < 2 || r.height < 2 {
        return;
    }
    let (x0, y0, x1, y1) = (r.x, r.y, r.right().saturating_sub(1), r.bottom().saturating_sub(1));
    let put = |buf: &mut Buffer, x: u16, y: u16, s: &str| {
        if let Some(c) = buf.cell_mut((x, y)) {
            c.set_symbol(s).set_style(style);
        }
    };
    for x in x0.saturating_add(1)..x1 {
        put(buf, x, y0, "─");
        put(buf, x, y1, "─");
    }
    for y in y0.saturating_add(1)..y1 {
        put(buf, x0, y, "│");
        put(buf, x1, y, "│");
    }
    put(buf, x0, y0, "╭");
    put(buf, x1, y0, "╮");
    put(buf, x0, y1, "╰");
    put(buf, x1, y1, "╯");
}

pub fn centered(area: Rect, w: u16, h: u16) -> Rect {
    let w = w.min(area.width.saturating_sub(2)).max(10);
    let h = h.min(area.height.saturating_sub(2)).max(3);
    Rect {
        x: area.x.saturating_add(area.width.saturating_sub(w) / 2),
        y: area.y.saturating_add(area.height.saturating_sub(h) / 3),
        width: w,
        height: h,
    }
}

// ------------------------------------------------------------ wrapping

fn wrap(text: &str, width: usize, style: Style, prefix: &str, item: usize, out: &mut Vec<Row>) {
    let width = width.max(8);
    let pad = " ".repeat(prefix.width());
    for raw in text.split('\n') {
        let mut line = String::new();
        let mut line_w = 0usize;
        let mut first = true;
        let flush =
            |line: &mut String, line_w: &mut usize, first: &mut bool, out: &mut Vec<Row>| {
                let p = if *first { prefix } else { pad.as_str() };
                let mut full = String::with_capacity(p.len().saturating_add(line.len()));
                full.push_str(p);
                full.push_str(line);
                out.push(Row {
                    line: Line::from(vec![
                        Span::raw(p.to_owned()),
                        Span::styled(std::mem::take(line), style),
                    ]),
                    text: full,
                    item,
                    toggle: None,
                });
                *line_w = 0;
                *first = false;
            };
        for mut word in raw.split(' ') {
            let mut ww = str_width(word);
            let candidate =
                if line.is_empty() { ww } else { line_w.saturating_add(1).saturating_add(ww) };
            if candidate > width && !line.is_empty() {
                flush(&mut line, &mut line_w, &mut first, out);
            }
            while ww > width {
                let mut split_at = 0usize;
                let mut w = 0usize;
                for (idx, ch) in word.char_indices() {
                    let cw = char_width(ch);
                    if w.saturating_add(cw) > width {
                        break;
                    }
                    split_at = idx.saturating_add(ch.len_utf8());
                    w = w.saturating_add(cw);
                }
                if split_at == 0 {
                    // Single wide char wider than `width`: advance by one char to guarantee progress.
                    if let Some(ch) = word.chars().next() {
                        split_at = ch.len_utf8();
                    } else {
                        break;
                    }
                }
                let head = word.get(..split_at).unwrap_or_default();
                let mut h = head.to_owned();
                let mut hw = w;
                flush(&mut h, &mut hw, &mut first, out);
                word = word.get(split_at..).unwrap_or_default();
                ww = str_width(word);
            }
            if !line.is_empty() {
                line.push(' ');
                line_w = line_w.saturating_add(1);
            }
            line.push_str(word);
            line_w = line_w.saturating_add(ww);
        }
        flush(&mut line, &mut line_w, &mut first, out);
    }
}

fn plain(text: &str, style: Style, item: usize, out: &mut Vec<Row>) {
    out.push(Row {
        line: Line::from(Span::styled(text.to_owned(), style)),
        text: text.to_owned(),
        item,
        toggle: None,
    });
}

/// Lifecycle chatter (process stopped, resumed, renamed, model set…) is
/// hidden unless `show_system`; real failures always show.
pub fn is_system_noise(item: &Item) -> bool {
    match item {
        Item::Status { text } => {
            !(text.starts_with("agent exited unexpectedly") || text.starts_with("resume failed"))
        }
        Item::Stderr { .. } => true,
        Item::Error { text } => text == "agent process closed",
        _ => false,
    }
}

/// The project label for a directory: its last segment, or `~` for a home
/// directory (local or a peer's), so a session started in $HOME does not
/// read as a project named after the user.
pub fn project_label(cwd: &str) -> String {
    let home = cached_home_trimmed();
    let trimmed = cwd.trim_end_matches('/');
    if !home.is_empty() && trimmed == home {
        return "~".into();
    }
    let mut parts = trimmed.split('/').filter(|p| !p.is_empty());
    if let (Some("Users" | "home"), Some(_), None) = (parts.next(), parts.next(), parts.next()) {
        return "~".into();
    }
    std::path::Path::new(trimmed)
        .file_name()
        .map(|f| f.to_string_lossy().into_owned())
        .filter(|p| !p.is_empty())
        .unwrap_or_else(|| shorten_path(cwd))
}

/// What a session is called in the sidebar and header: its title (the
/// first prompt) when its name was generated (`codex`, `codex-3`), else
/// the name the user gave it.
pub fn session_title(s: &Value) -> String {
    let name = s.get("name").and_then(Value::as_str).unwrap_or("?");
    let harness = s.get("harness").and_then(Value::as_str).unwrap_or("");
    let bare = name.rsplit('/').next().unwrap_or(name);
    let auto = !harness.is_empty()
        && (bare == harness
            || bare
                .strip_prefix(harness)
                .and_then(|r| r.strip_prefix('-'))
                .map(|n| !n.is_empty() && n.chars().all(|c| c.is_ascii_digit()))
                .unwrap_or(false));
    match s.get("title").and_then(Value::as_str).filter(|t| !t.trim().is_empty()) {
        Some(t) if auto => t.to_owned(),
        _ => name.to_owned(),
    }
}

/// Tool titles as the Codex app shows them: verbs kept, absolute paths cut
/// to their last two segments, shell commands left alone.
pub fn shorten_tool_title(title: &str) -> String {
    let mut joined = String::with_capacity(title.len());
    for (idx, word) in title.split(' ').enumerate() {
        if idx > 0 {
            joined.push(' ');
        }
        let w = word.trim_matches(['\'', '"', '`', ',']);
        let is_path = w.starts_with('/') || w.starts_with("~/") || w.starts_with("./");
        if is_path && w.bytes().filter(|&b| b == b'/').count() >= 2 {
            let base = w.rsplit('/').next().unwrap_or(w);
            joined.push_str(if base.is_empty() { w } else { base });
        } else {
            joined.push_str(w);
        }
    }
    // "Read file X" reads better as "Read X".
    for (from, to) in [("Read file ", "Read "), ("Write file ", "Write "), ("Edit file ", "Edit ")]
    {
        if let Some(pos) = joined.find(from) {
            let end = pos.saturating_add(from.len());
            joined.replace_range(pos..end, to);
        }
    }
    joined
}

/// "just now", "5m ago", "3h ago", "2d ago".
pub fn age_label(ms: u64) -> String {
    let s = ms / 1000;
    if s < 60 {
        "just now".into()
    } else if s < 3600 {
        format!("{}m ago", s / 60)
    } else if s < 86_400 {
        format!("{}h ago", s / 3600)
    } else {
        format!("{}d ago", s / 86_400)
    }
}

/// "1m 7s", "12s", "1h 2m".
/// A model id as the chip shows it: a trailing date stamp (`-20251001`)
/// is dropped, as the Codex app shows "6 Astra", not the full id.
pub fn model_label(model: &str) -> String {
    match model.rsplit_once('-') {
        Some((head, tail))
            if tail.len() == 8 && tail.chars().all(|c| c.is_ascii_digit()) && !head.is_empty() =>
        {
            head.to_owned()
        }
        _ => model.to_owned(),
    }
}

/// An effort level as the chip shows it, Codex-app style: `xhigh` reads
/// "Extra high", the rest are capitalized; unknown values pass through.
pub fn effort_label(effort: &str) -> String {
    match effort {
        "xhigh" | "x-high" | "extra_high" | "extra-high" => "Extra high".to_owned(),
        "ultra" => "Ultra".to_owned(),
        "max" => "Max".to_owned(),
        "high" => "High".to_owned(),
        "medium" => "Medium".to_owned(),
        "low" => "Low".to_owned(),
        "minimal" => "Minimal".to_owned(),
        "none" => "None".to_owned(),
        other => other.to_owned(),
    }
}

pub fn duration_label(ms: u64) -> String {
    let s = ms / 1000;
    if s < 60 {
        format!("{s}s")
    } else if s < 3600 {
        format!("{}m {}s", s / 60, s % 60)
    } else {
        format!("{}h {}m", s / 3600, (s % 3600) / 60)
    }
}

pub fn now_ms() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| u64::try_from(d.as_millis()).unwrap_or(u64::MAX))
        .unwrap_or(0)
}

/// "Today 10:13 PM", "Yesterday 9:02 AM", or "Sep 12, 9:02 AM", in local time.
pub fn when_label(ms: u64) -> String {
    #[cfg(unix)]
    unsafe {
        let mut tm: libc::tm = std::mem::zeroed();
        let mut now_tm: libc::tm = std::mem::zeroed();
        let t = libc::time_t::try_from(ms / 1000).unwrap_or(libc::time_t::MAX);
        let n = libc::time_t::try_from(now_ms() / 1000).unwrap_or(libc::time_t::MAX);
        libc::localtime_r(&t, &mut tm);
        libc::localtime_r(&n, &mut now_tm);
        let (h24, m) = (tm.tm_hour, tm.tm_min);
        let ampm = if h24 >= 12 { "PM" } else { "AM" };
        let h12 = match h24 % 12 {
            0 => 12,
            h => h,
        };
        let clock = format!("{h12}:{m:02} {ampm}");
        let same_year = tm.tm_year == now_tm.tm_year;
        if same_year && tm.tm_yday == now_tm.tm_yday {
            return format!("Today {clock}");
        }
        if same_year && tm.tm_yday.saturating_add(1) == now_tm.tm_yday {
            return format!("Yesterday {clock}");
        }
        let months =
            ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"];
        let mon =
            usize::try_from(tm.tm_mon).ok().and_then(|m| months.get(m)).copied().unwrap_or("?");
        format!("{mon} {}, {clock}", tm.tm_mday)
    }
    #[cfg(not(unix))]
    {
        let _ = ms;
        String::new()
    }
}

/// The left gutter every transcript row shares.
pub const GUTTER: &str = "  ";

/// A one-line collapsible header in the gutter style.
fn header_row(
    text: &str,
    color: ratatui::style::Color,
    item: usize,
    toggle: Toggle,
    out: &mut Vec<Row>,
) {
    let text = text.to_owned();
    out.push(Row {
        line: Line::from(Span::styled(text.clone(), Style::default().fg(color))),
        text,
        item,
        toggle: Some(toggle),
    });
}

// ------------------------------------------------------------- frames

pub fn draw(f: &mut ratatui::Frame, app: &mut App) {
    let area = f.area();
    let c = app.chrome;
    app.buttons.clear();
    app.perm_rows.clear();
    app.link_cells.clear();
    app.cursor_pos = None;
    app.dialog_rect = Rect::default();
    if area.height < 6 || area.width < 20 {
        app.areas = super::Areas::default();
        return;
    }
    let status_y = area.bottom().saturating_sub(1);
    let body =
        Rect { x: area.x, y: area.y, width: area.width, height: area.height.saturating_sub(1) };
    let sidebar_w = if app.sidebar_hidden {
        0
    } else {
        app.sidebar_width
            .unwrap_or(SIDEBAR_WIDTH)
            .min(body.width.saturating_sub(MIN_MAIN_WIDTH))
            .max(16)
    };
    let sidebar = Rect { x: body.x, y: body.y, width: sidebar_w, height: body.height };
    let main = Rect {
        x: body.x.saturating_add(sidebar_w),
        y: body.y,
        width: body.width.saturating_sub(sidebar_w),
        height: body.height,
    };
    let col_w = main.width.min(COLUMN_WIDTH);
    let col_x = main.x.saturating_add(main.width.saturating_sub(col_w) / 2);
    // The composer box: one column of margin, a border and a space each side.
    let editor_w = col_w.saturating_sub(6) as usize;
    // Top rule, the text (1-6 rows), bottom rule, controls row.
    let max_rows = app.composer_max_rows.min(main.height / 2).max(1);
    // Top rule, the text, bottom rule, controls row.
    let input_h = sat_u16(app.editor().rows_at(editor_w).max(1))
        .min(max_rows)
        .saturating_add(3)
        .saturating_add(u16::from(!app.prompt_images().is_empty()));
    let composer =
        Rect { x: col_x, y: main.bottom().saturating_sub(input_h), width: col_w, height: input_h };
    // A pending permission docks as a card above the composer, Codex-app
    // style, instead of covering the conversation.
    let pending = app.selected_id().and_then(|id| app.transcripts.get(&id)).and_then(|t| {
        // Per-frame work (cmux-view-rows frame_work): `live_permission` reads items from the
        // newest until a pending one while the turn is open; with none pending, every item
        // (#46143 review P1-F1). A closed turn reads none.
        #[cfg(test)]
        if t.status.is_empty() || matches!(t.status.as_str(), "running" | "waiting") {
            cmux_view_rows::frame_work::walked(
                t.items
                    .iter()
                    .rev()
                    .position(|i| matches!(i, Item::Permission { decided: None, .. }))
                    .map_or(t.items.len(), |n| n + 1),
            );
        }
        match crate::live_permission(t) {
            Some(Item::Permission { title, options, .. }) => Some((title.clone(), options.clone())),
            _ => None,
        }
    });
    // A question being answered docks its answer flow there instead.
    let flow = app.live_answering().cloned();
    let card_h: u16 = match (&pending, &flow) {
        (Some(_), _) if main.height <= input_h.saturating_add(8) => 0,
        (Some(_), Some(flow)) => question::card_height(flow, col_w.saturating_sub(2))
            .min(main.height.saturating_sub(input_h).saturating_sub(4)),
        // The whole command or tool title, wrapped (cmux#49116), above the option chips.
        (Some((title, _)), None) => 4u16
            .saturating_add(sat_u16(
                question::wrap_text(title, question::text_width(col_w.saturating_sub(2)))
                    .len()
                    .max(1),
            ))
            .min(main.height.saturating_sub(input_h).saturating_sub(4)),
        (None, _) => 0,
    };
    let card = Rect {
        x: col_x.saturating_add(1),
        y: composer.y.saturating_sub(card_h),
        width: col_w.saturating_sub(2),
        height: card_h,
    };
    let transcript = Rect {
        x: main.x,
        y: main.y,
        width: main.width,
        height: main.height.saturating_sub(input_h).saturating_sub(card_h),
    };
    app.areas.column = Rect { x: col_x, y: transcript.y, width: col_w, height: transcript.height };
    app.areas.sidebar = sidebar;
    app.areas.sidebar_rule = if sidebar_w == 0 {
        Rect::default()
    } else {
        Rect {
            x: sidebar.right().saturating_sub(1),
            y: sidebar.y,
            width: 1,
            height: sidebar.height,
        }
    };
    app.areas.transcript = transcript;
    app.areas.composer = composer;
    app.areas.status = Rect { x: area.x, y: status_y, width: area.width, height: 1 };

    if sidebar_w > 0 {
        draw_sidebar(f, sidebar, app);
    } else {
        app.sidebar_rows.clear();
    }
    draw_transcript(f, transcript, app);
    draw_composer(f, composer, app);
    draw_status(f, app.areas.status, app);
    let chips = std::mem::take(&mut app.host_chips);
    for (r, key) in chips {
        let action = match key.as_deref() {
            Some("+") => ButtonAction::AddHost,
            other => ButtonAction::HostFilter(other.map(str::to_owned)),
        };
        app.buttons.push((r, action));
    }
    if let (Some((title, options)), true) = (pending, card_h > 0) {
        match &flow {
            Some(flow) => question::draw_question_card(f, card, flow, app),
            None => draw_permission_card(f, card, &title, &options, app),
        }
    }
    let hover = app.hover;
    let kind: u8 = match &app.overlay {
        Overlay::None => 0,
        Overlay::Help => 1,
        Overlay::NewSession(_) => 2,
        Overlay::Picker(_) => 3,
        Overlay::Confirm { .. } => 4,
        Overlay::AddHost { .. } => 5,
        Overlay::Directory { .. } => 6,
        Overlay::Menu(_) => 7,
    };
    if kind != app.last_overlay {
        app.dialog = dialog::DialogState::default();
        app.last_overlay = kind;
    }
    // Modal hit targets replace the background; clicks cannot activate covered chips.
    if !matches!(app.overlay, Overlay::None) {
        app.buttons.clear();
        app.perm_rows.clear();
    }
    match std::mem::replace(&mut app.overlay, Overlay::None) {
        Overlay::None => {}
        Overlay::Menu(mut m) => {
            super::menu::draw(f.buffer_mut(), area, &c, hover, &mut m);
            app.dialog_rect = m.rect;
            app.overlay = Overlay::Menu(m);
        }
        Overlay::Help => {
            draw_help(f, area, app);
            app.overlay = Overlay::Help;
        }
        Overlay::NewSession(form) => {
            draw_new_session(f, area, &form, app, hover);
            app.overlay = Overlay::NewSession(form);
        }
        Overlay::Picker(mut p) => {
            draw_picker(f, area, &mut p, app);
            app.overlay = Overlay::Picker(p);
        }
        Overlay::Confirm { title, action } => {
            draw_confirm(f, area, &title, app, hover);
            app.overlay = Overlay::Confirm { title, action };
        }
        Overlay::AddHost { text } => {
            draw_add_host(f, area, &text, app, hover);
            app.overlay = Overlay::AddHost { text };
        }
        Overlay::Directory { text } => {
            draw_directory(f, area, &text, app, hover);
            app.overlay = Overlay::Directory { text };
        }
    }
    // Codex app: hovering a sidebar row shows a card with the full title,
    // the directory, the harness and model, and how long ago it moved.
    if matches!(app.overlay, Overlay::None)
        && app.sidebar_drag.is_none()
        && let Some((row, idx)) = app.hover.and_then(|(hx, hy)| {
            app.sidebar_rows
                .iter()
                .find(|(r, _)| hx >= r.x && hx < r.right() && hy >= r.y && hy < r.bottom())
                .cloned()
        })
    {
        let ndrafts = app.drafts.len();
        if idx >= ndrafts
            && let Some(s) = app.sessions.get(idx.saturating_sub(ndrafts)).cloned()
        {
            let title = session_title(&s);
            let name = s.get("name").and_then(Value::as_str).unwrap_or("").to_owned();
            let cwd = s.get("cwd").and_then(Value::as_str).unwrap_or("").to_owned();
            let harness = s.get("harness").and_then(Value::as_str).unwrap_or("").to_owned();
            let model = s.get("model").and_then(Value::as_str).unwrap_or("").to_owned();
            let age = s
                .get("updatedAt")
                .and_then(Value::as_u64)
                .map(|t| age_label(now_ms().saturating_sub(t)))
                .unwrap_or_default();
            let line1 = if title == name { title.clone() } else { format!("{title}  ·  {name}") };
            // The project, then the path only when it is short enough to help.
            let short = shorten_path(&cwd);
            let mut line2 = format!("▢ {}", project_label(&cwd));
            if short.width() <= 40 && short != project_label(&cwd) {
                line2.push_str(&format!("  {short}"));
            }
            if !harness.is_empty() {
                line2.push_str(&format!("  ·  {}", crate::agent_names::display_name(&harness)));
            }
            if !model.is_empty() && model != "default" {
                line2.push_str(&format!(" · {model}"));
            }
            if !age.is_empty() {
                line2.push_str(&format!("  ·  {age}"));
            }
            let w = sat_u16(line1.width().max(line2.width()))
                .saturating_add(4)
                .min(main.width.saturating_sub(4))
                .clamp(12, 72);
            let x = sidebar.right().saturating_add(1);
            let y = row.y.min(area.y.saturating_add(area.height.saturating_sub(5)));
            let r = Rect { x, y, width: w, height: 4 };
            let buf = f.buffer_mut();
            fill(buf, r, c.prompt());
            composer::rounded_border(buf, r, c.prompt_border());
            let inner = usize::from(w.saturating_sub(4));
            buf.set_stringn(
                r.x.saturating_add(2),
                r.y.saturating_add(1),
                truncate(&line1, inner),
                inner,
                c.prompt().add_modifier(Modifier::BOLD),
            );
            buf.set_stringn(
                r.x.saturating_add(2),
                r.y.saturating_add(2),
                truncate(&line2, inner),
                inner,
                c.prompt().fg(c.status_dim_fg),
            );
            app.link_cells.retain(|l| {
                !(l.y >= r.y
                    && l.y < r.bottom()
                    && l.x < r.right()
                    && l.x.saturating_add(sat_u16(l.text.width())) > r.x)
            });
        }
    }
    // Hyperlink metadata belongs only to visible transcript cells. Drop
    // links covered by a dialog, menu or toast before the backend diffs them.
    if !matches!(app.overlay, Overlay::None) {
        let d = app.dialog_rect;
        let covered = |x: u16, y: u16, w: u16| {
            y >= d.y && y < d.bottom() && x < d.right() && x.saturating_add(w) > d.x
        };
        app.link_cells.retain(|l| !covered(l.x, l.y, sat_u16(l.text.width())));
    }
    if let Some((text, _)) = &app.toast {
        let label = format!(" {text} ");
        let w = sat_u16(label.width()).min(transcript.width);
        let r = Rect {
            x: transcript.x.saturating_add(transcript.width.saturating_sub(w.saturating_add(1))),
            y: transcript.y.saturating_add(transcript.height.saturating_sub(2)),
            width: w,
            height: 1,
        };
        f.buffer_mut().set_stringn(r.x, r.y, &label, w as usize, c.toast());
        app.link_cells.retain(|l| {
            !(l.y == r.y && l.x < r.right() && l.x.saturating_add(sat_u16(l.text.width())) > r.x)
        });
    }
}

fn status_fg(c: &Chrome, status: &str) -> Style {
    match status {
        "running" => Style::default().fg(c.warn_fg),
        "waiting" => Style::default().fg(c.attention_fg).add_modifier(Modifier::BOLD),
        "ready" => Style::default().fg(c.ok_fg),
        "disconnected" | "closed" | "unreachable" => Style::default().fg(c.error_fg),
        _ => c.dim(),
    }
}

/// Selection over transcript rows, stored by absolute row index so it
/// survives streaming and scrolling.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Selection {
    pub session: String,
    pub anchor: (usize, usize),
    pub head: (usize, usize),
    pub mode: SelectMode,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SelectMode {
    Cell,
    Word,
    Line,
}

impl Selection {
    pub fn range(&self) -> ((usize, usize), (usize, usize)) {
        if self.anchor <= self.head { (self.anchor, self.head) } else { (self.head, self.anchor) }
    }
    /// Columns [c0, c1) selected on row `row`, or None. Only the useful
    /// part of a row is ever selected: the gutter, role markers and
    /// trailing padding are left out (see `content_bounds`).
    pub fn cols_on_row(&self, row: usize, line: &str) -> Option<(usize, usize)> {
        let ((r0, c0), (r1, c1)) = self.range();
        if row < r0 || row > r1 {
            return None;
        }
        let (lo, hi) = content_bounds(line);
        let start = if row == r0 { c0.max(lo) } else { lo };
        let end = if row == r1 { c1.min(hi) } else { hi };
        if end > start {
            Some((start, end))
        } else if row != r0 && row != r1 {
            Some((0, 0))
        } else {
            None
        }
    }
    pub fn text(&self, rows: &[String]) -> String {
        let ((r0, _), (r1, _)) = self.range();
        let mut out = Vec::new();
        for (r, line) in rows.iter().enumerate().take(r1.saturating_add(1)).skip(r0) {
            let chars: Vec<char> = line.chars().collect();
            let piece = match self.cols_on_row(r, line) {
                Some((s, e)) if e > s => chars
                    .get(s.min(chars.len())..e.min(chars.len()))
                    .unwrap_or_default()
                    .iter()
                    .collect::<String>(),
                _ => String::new(),
            };
            out.push(piece.trim_end().to_owned());
        }
        out.join("\n")
    }
}

/// The useful span of a transcript row, in char columns: after the gutter
/// and any role or structure marker (`›`, `•`, `»`, `▸`, `▾`, `⏳`), and
/// before trailing padding.
pub fn content_bounds(line: &str) -> (usize, usize) {
    let chars: Vec<char> = line.chars().collect();
    let mut lo = 0usize;
    while lo < chars.len() && chars.get(lo) == Some(&' ') {
        lo = lo.saturating_add(1);
    }
    if lo < chars.len()
        && matches!(
            chars.get(lo).copied().unwrap_or_default(),
            '›' | '•'
                | '»'
                | '▸'
                | '▾'
                | '⏳'
                | '❯'
                | '≡'
                | '✎'
                | '$'
                | '⌕'
                | '↓'
                | '…'
                | '⇄'
                | '?'
                | '✓'
                | '✗'
                | '–'
        )
    {
        lo = lo.saturating_add(1);
        while lo < chars.len() && chars.get(lo) == Some(&' ') {
            lo = lo.saturating_add(1);
        }
        // A second marker, e.g. the outcome bullet after the collapse arrow.
        if lo < chars.len()
            && matches!(chars.get(lo), Some('•' | '✓' | '✗'))
            && chars.get(lo.saturating_add(1)) == Some(&' ')
        {
            lo = lo.saturating_add(2);
        }
    }
    let mut hi = chars.len();
    while hi > lo && chars.get(hi.saturating_sub(1)) == Some(&' ') {
        hi = hi.saturating_sub(1);
    }
    // A trailing toggle glyph ("  ›", "  ▾") is chrome, not content.
    if hi >= lo.saturating_add(3)
        && matches!(chars.get(hi.saturating_sub(1)), Some('›' | '▾'))
        && chars.get(hi.saturating_sub(2)) == Some(&' ')
    {
        hi = hi.saturating_sub(1);
        while hi > lo && chars.get(hi.saturating_sub(1)) == Some(&' ') {
            hi = hi.saturating_sub(1);
        }
    }
    (lo, hi)
}

pub fn word_bounds(line: &str, col: usize) -> (usize, usize) {
    let chars: Vec<char> = line.chars().collect();
    if chars.is_empty() {
        return (0, 0);
    }
    let col = col.min(chars.len().saturating_sub(1));
    let is_word = |c: char| c.is_alphanumeric() || matches!(c, '_' | '-' | '.' | '/' | ':' | '~');
    let Some(&ch) = chars.get(col) else { return (0, 0) };
    let target = is_word(ch);
    let mut s = col;
    while let Some(prev) = s.checked_sub(1) {
        if chars.get(prev).is_none_or(|&ch| is_word(ch) != target) {
            break;
        }
        s = prev;
    }
    let mut e = col.saturating_add(1);
    while e < chars.len() && chars.get(e).is_some_and(|&ch| is_word(ch) == target) {
        e = e.saturating_add(1);
    }
    (s, e)
}
