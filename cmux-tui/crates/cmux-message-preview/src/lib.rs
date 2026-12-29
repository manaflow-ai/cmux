//! A message's Markdown as the one line a preview shows: the daemon's Home
//! rows (`cmux-conversation` `preview_of`) and the Chief's push banner
//! (`cmux-mobile-host` `notify`).
//!
//! A preview never shows syntax. Emphasis, code and heading markers go; a link
//! shows its label; a pipe table is named by its column titles ("Table: Before
//! / After"); a picture (`![alt](source)`) is left out of the words and listed
//! in [`MessagePreview::images`]; a message of pictures alone says how many.
//! Code keeps its text. White space folds to single spaces.
//!
//! This is the Rust port of CmuxHomeCore's `MessagePreview` (Swift), which the
//! Mac and iPhone apps use. Both are held to one case file,
//! `Packages/Shared/CmuxHomeCore/Tests/CmuxHomeCoreTests/MessagePreviewCases.json`,
//! so the daemon, the push and the apps say the same words.
//!
//! ```
//! use cmux_message_preview::{MessagePreview, Words};
//! let preview = MessagePreview::new("| | Before | After |\n|---|---|---|\n| Light | ![b](b.png) | ![a](a.png) |");
//! assert_eq!(preview.text(&Words::english()), "Table: Before / After");
//! assert_eq!(preview.images[0].source, "b.png");
//! ```

pub mod home_table;
mod lines;
mod parse;

/// A picture the message names: `![alt](source)`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Image {
    /// The alt text, as written.
    pub alt: String,
    /// The source as written (a path, a URL, `cmux-attachment:<hash>`), without angle brackets.
    pub source: String,
}

/// A pipe table the message holds.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Table {
    /// The column titles that have words, in order (a matrix's empty corner is left out).
    pub columns: Vec<String>,
    /// How many body rows it has.
    pub rows: usize,
}

/// The words a preview says for what has no words of its own, in the reader's
/// language. `{}` in `table` and `images` is replaced.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Words {
    /// A table with titled columns, given the titles joined by " / ": `Table: {}`.
    pub table: String,
    /// A table whose columns have no titles: `Table`.
    pub untitled_table: String,
    /// One picture alone: `Image`.
    pub image: String,
    /// Several pictures alone, given how many: `{} images`.
    pub images: String,
}

impl Words {
    /// The English words (the apps' `home.preview.*` strings).
    pub fn english() -> Self {
        Self {
            table: "Table: {}".into(),
            untitled_table: "Table".into(),
            image: "Image".into(),
            images: "{} images".into(),
        }
    }

    /// The Japanese words (the apps' `home.preview.*` strings).
    pub fn japanese() -> Self {
        Self {
            table: "表: {}".into(),
            untitled_table: "表".into(),
            image: "画像".into(),
            images: "画像 {} 枚".into(),
        }
    }

    /// The words of a POSIX locale (`ja_JP.UTF-8`): Japanese for `ja`, else English,
    /// as cmux-tui picks its own catalog.
    pub fn for_locale(locale: &str) -> Self {
        if locale.as_bytes().get(..2).is_some_and(|head| head.eq_ignore_ascii_case(b"ja")) {
            Self::japanese()
        } else {
            Self::english()
        }
    }
}

impl Default for Words {
    /// English, as the apps fall back to it.
    fn default() -> Self {
        Self::english()
    }
}

/// One piece of the message, in order.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum Piece {
    /// Text already folded and trimmed by the parser.
    Words(String),
    Table(Table),
}

/// The preview of one message's Markdown.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct MessagePreview {
    pieces: Vec<Piece>,
    /// Every picture the message names, in order, the ones in table cells included.
    pub images: Vec<Image>,
}

impl MessagePreview {
    /// The preview of `markdown`, in one pass over it.
    pub fn new(markdown: &str) -> Self {
        let (pieces, images) = parse::parse(markdown);
        Self { pieces, images }
    }

    /// Every pipe table the message holds, in order.
    pub fn tables(&self) -> impl Iterator<Item = &Table> {
        self.pieces.iter().filter_map(|piece| match piece {
            Piece::Table(table) => Some(table),
            Piece::Words(_) => None,
        })
    }

    /// The preview as one line: its words, each table by its titles, and when
    /// it has no words, its pictures' count. Empty for a message with nothing
    /// to show.
    pub fn text(&self, words: &Words) -> String {
        format_pieces_text(&self.pieces, self.images.len(), words)
    }
}

pub(crate) fn format_pieces_text(pieces: &[Piece], image_count: usize, words: &Words) -> String {
    // The parser stores nonempty, already folded word pieces. Most previews have
    // just one, so return it directly without collecting, joining and folding again.
    if let [Piece::Words(text)] = pieces {
        return text.clone();
    }
    let mut cap = 0usize;
    for piece in pieces {
        match piece {
            Piece::Words(w) => cap = cap.saturating_add(w.len()).saturating_add(1),
            Piece::Table(t) if t.columns.is_empty() => {
                cap = cap.saturating_add(words.untitled_table.len()).saturating_add(1);
            }
            Piece::Table(t) => {
                cap = cap.saturating_add(words.table.len()).saturating_add(1);
                for c in &t.columns {
                    cap = cap.saturating_add(c.len()).saturating_add(3);
                }
            }
        }
    }
    let mut line = String::with_capacity(cap);
    for piece in pieces {
        match piece {
            Piece::Words(w) => {
                if !w.is_empty() {
                    if !line.is_empty() {
                        line.push(' ');
                    }
                    line.push_str(w);
                }
            }
            Piece::Table(t) if t.columns.is_empty() => {
                append_folded(&mut line, &words.untitled_table);
            }
            Piece::Table(t) => {
                let mut fw = FoldWriter::new(&mut line);
                let mut first = true;
                for seg in words.table.split("{}") {
                    if !first {
                        for (idx, col) in t.columns.iter().enumerate() {
                            if idx > 0 {
                                fw.push_str(" / ");
                            }
                            fw.push_str(col);
                        }
                    }
                    first = false;
                    fw.push_str(seg);
                }
            }
        }
    }
    if !line.is_empty() || image_count == 0 {
        return line;
    }
    format_images_count(image_count, words)
}

pub(crate) fn format_images_count(image_count: usize, words: &Words) -> String {
    if image_count == 0 {
        String::new()
    } else if image_count == 1 {
        words.image.clone()
    } else {
        replace_usize_placeholder(&words.images, image_count)
    }
}

fn replace_usize_placeholder(template: &str, value: usize) -> String {
    let mut buf = [0u8; 20];
    let num = format_usize_stack(value, &mut buf);
    let mut out = String::with_capacity(template.len().saturating_add(num.len()));
    let mut first = true;
    for seg in template.split("{}") {
        if !first {
            out.push_str(num);
        }
        first = false;
        out.push_str(seg);
    }
    out
}

#[inline]
pub(crate) fn format_usize_stack(mut value: usize, buf: &mut [u8; 20]) -> &str {
    let mut pos = buf.len();
    loop {
        pos = pos.saturating_sub(1);
        let digit = u8::try_from(value.wrapping_rem(10)).unwrap_or(0);
        if let Some(slot) = buf.get_mut(pos) {
            *slot = b'0'.saturating_add(digit);
        }
        value = value.wrapping_div(10);
        if value == 0 {
            break;
        }
    }
    buf.get(pos..).and_then(|s| std::str::from_utf8(s).ok()).unwrap_or("0")
}

/// A message's Markdown as its lines of words, in order: each line's preview, a
/// pipe table as one line ("Table: Before / After"), a code block's lines as
/// written (without the fences), empty lines left out. For a push's last lines
/// (`cmux-mobile-host` `notify`), where one line of the whole message is too little.
///
/// ```
/// use cmux_message_preview::{Words, lines};
/// let md = "**Done.** See [PR 12](https://x/12).\n| A | B |\n|---|---|\n| 1 | 2 |";
/// assert_eq!(lines(md, &Words::english()), ["Done. See PR 12.", "Table: A / B"]);
/// ```
pub fn lines(markdown: &str, words: &Words) -> Vec<String> {
    lines::lines(markdown, words)
}

/// `s` with every run of white space as one space, trimmed.
pub(crate) fn folded(s: &str) -> String {
    if s.is_empty() {
        return String::new();
    }
    let mut out = String::with_capacity(s.len());
    append_folded(&mut out, s);
    out
}

/// Streaming whitespace folder across contiguous chunks (equivalent to folding
/// the concatenated string once, without materializing it).
pub(crate) struct FoldWriter<'a> {
    out: &'a mut String,
    space: bool,
}

impl<'a> FoldWriter<'a> {
    #[inline]
    pub(crate) fn new(out: &'a mut String) -> Self {
        let space = !out.is_empty();
        Self { out, space }
    }

    #[inline]
    pub(crate) fn push_char(&mut self, ch: char) {
        if ch.is_whitespace() {
            self.space = !self.out.is_empty();
        } else {
            if self.space {
                self.out.push(' ');
            }
            self.space = false;
            self.out.push(ch);
        }
    }

    #[inline]
    pub(crate) fn push_str(&mut self, s: &str) {
        if s.is_empty() {
            return;
        }
        let bytes = s.as_bytes();
        let mut i = 0usize;
        while let Some(&b) = bytes.get(i) {
            if b >= 0x80 {
                if let Some(rest) = s.get(i..) {
                    for ch in rest.chars() {
                        self.push_char(ch);
                    }
                }
                return;
            }
            if matches!(b, b' ' | b'\t'..=b'\r') {
                self.space = !self.out.is_empty();
                i = i.saturating_add(1);
                continue;
            }
            let start = i;
            i = i.saturating_add(1);
            while let Some(&nb) = bytes.get(i) {
                if nb >= 0x80 || matches!(nb, b' ' | b'\t'..=b'\r') {
                    break;
                }
                i = i.saturating_add(1);
            }
            if self.space {
                self.out.push(' ');
            }
            self.space = false;
            if let Some(chunk) = s.get(start..i) {
                self.out.push_str(chunk);
            }
        }
    }
}

/// Append trimmed, folded text, separated from any existing text by one space.
#[inline]
pub(crate) fn append_folded(out: &mut String, s: &str) {
    FoldWriter::new(out).push_str(s);
}

#[cfg(test)]
mod tests;
