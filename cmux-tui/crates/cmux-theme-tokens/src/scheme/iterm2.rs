//! iTerm2 `.itermcolors` XML property list parser and exporter.

use std::borrow::Cow;
use std::fmt::Write as _;

use super::{Scheme, SchemeError, error, line_of, quantized};
use crate::Rgb;

impl Scheme {
    pub(super) fn to_iterm2(&self) -> String {
        const HEADER: &str = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n\
<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n\
<plist version=\"1.0\">\n\
<dict>\n";
        let mut out = String::with_capacity(6144);
        out.push_str(HEADER);
        let write_body = |out: &mut String, color: Rgb| {
            out.push_str(
                "\t<dict>\n\t\t<key>Alpha Component</key>\n\t\t<real>1</real>\n\t\t<key>Blue Component</key>\n\t\t<real>",
            );
            let _ = write!(out, "{:.6}", color.b);
            out.push_str(
                "</real>\n\t\t<key>Color Space</key>\n\t\t<string>sRGB</string>\n\t\t<key>Green Component</key>\n\t\t<real>",
            );
            let _ = write!(out, "{:.6}", color.g);
            out.push_str("</real>\n\t\t<key>Red Component</key>\n\t\t<real>");
            let _ = write!(out, "{:.6}", color.r);
            out.push_str("</real>\n\t</dict>\n");
        };
        for (i, &color) in self.palette.iter().enumerate() {
            let _ = writeln!(out, "\t<key>Ansi {i} Color</key>");
            write_body(&mut out, color);
        }
        let mut entry = |key: &str, color: Option<Rgb>| {
            let Some(color) = color else { return };
            out.push_str("\t<key>");
            out.push_str(key);
            out.push_str("</key>\n");
            write_body(&mut out, color);
        };
        entry("Background Color", Some(self.background));
        entry("Cursor Color", self.cursor);
        entry("Cursor Text Color", self.cursor_text);
        entry("Foreground Color", Some(self.foreground));
        entry("Selected Text Color", self.selection_foreground);
        entry("Selection Color", self.selection_background);
        out.push_str("</dict>\n</plist>\n");
        out
    }
}

// MARK: iTerm2

/// One XML element or text run of a plist, with its line.
#[derive(Debug, PartialEq)]
enum Token<'a> {
    Open(&'a str),
    Close(&'a str),
    /// `<tag/>`.
    Empty(&'a str),
    Text(&'a str),
}

#[inline]
fn count_newlines(s: &str) -> usize {
    s.bytes().filter(|&b| b == b'\n').count()
}

/// Streaming XML plist reader (zero intermediate `Vec<Token>` allocation).
struct PlistReader<'a> {
    rest: &'a str,
    file: &'a str,
    line: usize,
    pending: Option<(Token<'a>, usize)>,
    peeked: Option<(Token<'a>, usize)>,
}

impl<'a> PlistReader<'a> {
    fn new(text: &'a str, file: &'a str) -> Self {
        Self { rest: text, file, line: 1, pending: None, peeked: None }
    }

    fn peek(&mut self) -> Result<Option<&(Token<'a>, usize)>, SchemeError> {
        if self.peeked.is_none() {
            self.peeked = self.next_raw()?;
        }
        Ok(self.peeked.as_ref())
    }

    fn next(&mut self) -> Result<Option<(Token<'a>, usize)>, SchemeError> {
        if let Some(tok) = self.peeked.take() {
            return Ok(Some(tok));
        }
        self.next_raw()
    }

    fn next_raw(&mut self) -> Result<Option<(Token<'a>, usize)>, SchemeError> {
        if let Some(tok) = self.pending.take() {
            return Ok(Some(tok));
        }
        loop {
            if self.rest.is_empty() {
                return Ok(None);
            }
            let Some(open) = self.rest.find('<') else {
                let run = self.rest.trim();
                let at = self.line;
                self.line = self.line.saturating_add(count_newlines(self.rest));
                self.rest = "";
                if !run.is_empty() {
                    return Ok(Some((Token::Text(run), at)));
                }
                return Ok(None);
            };
            let (run, tail) = self.rest.split_at(open);
            let mut text_tok = None;
            let trimmed_start = run.trim_start();
            if !trimmed_start.is_empty() {
                let skip = run.len().saturating_sub(trimmed_start.len());
                let at = self.line.saturating_add(run.get(..skip).map_or(0, count_newlines));
                text_tok = Some((Token::Text(trimmed_start.trim_end()), at));
            }
            self.line = self.line.saturating_add(count_newlines(run));
            let (end_marker, skip) = if tail.starts_with("<!--") {
                ("-->", true)
            } else if tail.starts_with("<?") || tail.starts_with("<!") {
                (">", true)
            } else {
                (">", false)
            };
            let Some(close) = tail.find(end_marker) else {
                return Err(error(self.file, self.line, "unterminated tag"));
            };
            let end = close.saturating_add(end_marker.len());
            let (tag, after) = tail.split_at(end);
            let tag_line = self.line;
            self.line = self.line.saturating_add(count_newlines(tag));
            self.rest = after;
            let tag_tok = if skip {
                None
            } else {
                let inner = tag.trim_start_matches('<').trim_end_matches('>').trim();
                let token = if let Some(name) = inner.strip_prefix('/') {
                    Token::Close(name.trim())
                } else if let Some(name) = inner.strip_suffix('/') {
                    Token::Empty(name.split_whitespace().next().unwrap_or(""))
                } else {
                    Token::Open(inner.split_whitespace().next().unwrap_or(""))
                };
                Some((token, tag_line))
            };
            match (text_tok, tag_tok) {
                (Some(t), Some(g)) => {
                    self.pending = Some(g);
                    return Ok(Some(t));
                }
                (Some(t), None) => return Ok(Some(t)),
                (None, Some(g)) => return Ok(Some(g)),
                (None, None) => {}
            }
        }
    }
}

/// The value of an iTerm2 color dict: its components.
#[derive(Default)]
struct PlistColor {
    r: Option<f64>,
    g: Option<f64>,
    b: Option<f64>,
}

pub(super) fn parse_iterm_ansi_slot(key: &str) -> Option<usize> {
    let mid = key.strip_prefix("Ansi ")?.strip_suffix(" Color")?;
    Some(match mid {
        "0" => 0,
        "1" => 1,
        "2" => 2,
        "3" => 3,
        "4" => 4,
        "5" => 5,
        "6" => 6,
        "7" => 7,
        "8" => 8,
        "9" => 9,
        "10" => 10,
        "11" => 11,
        "12" => 12,
        "13" => 13,
        "14" => 14,
        "15" => 15,
        _ => return None,
    })
}

pub(super) fn parse_iterm2(text: &str, file: &str) -> Result<Scheme, SchemeError> {
    let mut reader = PlistReader::new(text, file);
    // Find the top-level <dict>.
    loop {
        match reader.next()? {
            Some((Token::Open("dict"), _)) => break,
            Some((Token::Open("plist") | Token::Close("plist"), _)) => {}
            Some((token, line)) => {
                return Err(error(
                    file,
                    line,
                    format!("expected the property list's <dict>, found {token:?}"),
                ));
            }
            None => return Err(error(file, reader.line, "no <dict>")),
        }
    }
    let mut palette_opt: [Option<Rgb>; 16] = [None; 16];
    let mut background: Option<Rgb> = None;
    let mut foreground: Option<Rgb> = None;
    let mut cursor: Option<Rgb> = None;
    let mut cursor_text: Option<Rgb> = None;
    let mut selection_background: Option<Rgb> = None;
    let mut selection_foreground: Option<Rgb> = None;

    fn expect_text<'a>(
        file: &str,
        token: Option<(Token<'a>, usize)>,
        what: &str,
        at: usize,
    ) -> Result<Cow<'a, str>, SchemeError> {
        match token {
            Some((Token::Text(t), _)) => Ok(xml_unescape(t)),
            Some((_, line)) => Err(error(file, line, format!("expected {what}"))),
            None => Err(error(file, at, format!("expected {what}"))),
        }
    }
    loop {
        let (token, line) = match reader.next()? {
            Some((token, line)) => (token, line),
            None => return Err(error(file, reader.line, "unterminated <dict>")),
        };
        match token {
            Token::Close("dict") => break,
            Token::Open("key") => {}
            other => return Err(error(file, line, format!("expected <key>, found {other:?}"))),
        }
        let key = expect_text(file, reader.next()?, "a key name", line)?;
        match reader.next()? {
            Some((Token::Close("key"), _)) => {}
            _ => return Err(error(file, line, "expected </key>")),
        }
        match reader.next()? {
            Some((Token::Open("dict"), dict_line)) => {
                let mut color = PlistColor::default();
                loop {
                    let (token, line) = match reader.next()? {
                        Some((token, line)) => (token, line),
                        None => return Err(error(file, dict_line, "unterminated color <dict>")),
                    };
                    match token {
                        Token::Close("dict") => break,
                        Token::Open("key") => {}
                        other => {
                            return Err(error(
                                file,
                                line,
                                format!("expected <key>, found {other:?}"),
                            ));
                        }
                    }
                    let component = expect_text(file, reader.next()?, "a key name", line)?;
                    if !matches!(reader.next()?, Some((Token::Close("key"), _))) {
                        return Err(error(file, line, "expected </key>"));
                    }
                    let value = match reader.next()? {
                        Some((Token::Open(tag @ ("real" | "integer" | "string")), value_line)) => {
                            let value = match reader.peek()? {
                                Some(&(Token::Text(t), _)) => {
                                    let _ = reader.next()?;
                                    xml_unescape(t)
                                }
                                _ => Cow::Borrowed(""),
                            };
                            if !matches!(reader.next()?, Some((Token::Close(close), _)) if close == tag)
                            {
                                return Err(error(file, value_line, format!("expected </{tag}>")));
                            }
                            Some((value, tag, value_line))
                        }
                        Some((Token::Empty(_), _)) => None,
                        Some((_, line)) => {
                            return Err(error(
                                file,
                                line,
                                format!("unexpected value for {component}"),
                            ));
                        }
                        None => return Err(error(file, line, "unterminated color <dict>")),
                    };
                    let Some((value, tag, value_line)) = value else { continue };
                    if tag == "string" {
                        continue;
                    }
                    let number: f64 = value.trim().parse().map_err(|_| {
                        error(file, value_line, format!("{component} is not a number: {value:?}"))
                    })?;
                    if !(0.0..=1.0).contains(&number) {
                        return Err(error(
                            file,
                            value_line,
                            format!("{component} {number} is outside 0...1"),
                        ));
                    }
                    match component.as_ref() {
                        "Red Component" => color.r = Some(number),
                        "Green Component" => color.g = Some(number),
                        "Blue Component" => color.b = Some(number),
                        _ => {}
                    }
                }
                let (Some(r), Some(g), Some(b)) = (color.r, color.g, color.b) else {
                    return Err(error(
                        file,
                        dict_line,
                        format!("{key} lacks a red, green or blue component"),
                    ));
                };
                let rgb = quantized(Rgb::new(r, g, b, 1.0));
                match key.as_ref() {
                    "Background Color" => {
                        if background.is_none() {
                            background = Some(rgb);
                        }
                    }
                    "Foreground Color" => {
                        if foreground.is_none() {
                            foreground = Some(rgb);
                        }
                    }
                    "Cursor Color" => {
                        if cursor.is_none() {
                            cursor = Some(rgb);
                        }
                    }
                    "Cursor Text Color" => {
                        if cursor_text.is_none() {
                            cursor_text = Some(rgb);
                        }
                    }
                    "Selection Color" => {
                        if selection_background.is_none() {
                            selection_background = Some(rgb);
                        }
                    }
                    "Selected Text Color" => {
                        if selection_foreground.is_none() {
                            selection_foreground = Some(rgb);
                        }
                    }
                    other => {
                        if let Some(slot) = parse_iterm_ansi_slot(other)
                            && let Some(entry) = palette_opt.get_mut(slot)
                            && entry.is_none()
                        {
                            *entry = Some(rgb);
                        }
                    }
                }
            }
            Some((Token::Open(tag), value_line)) => {
                // Another value (a string, a number): skip to its close.
                loop {
                    match reader.next()? {
                        Some((Token::Close(close), _)) if close == tag => break,
                        Some(_) => {}
                        None => {
                            return Err(error(file, value_line, format!("unterminated <{tag}>")));
                        }
                    }
                }
            }
            Some((Token::Empty(_), _)) => {}
            Some((_, line)) => return Err(error(file, line, format!("no value for {key}"))),
            None => return Err(error(file, line, format!("no value for {key}"))),
        }
    }
    let missing_line = || line_of(text, text.len());
    let mut palette = [Rgb::BLACK; 16];
    for (i, (dst, src)) in palette.iter_mut().zip(palette_opt).enumerate() {
        *dst = src.ok_or_else(|| error(file, missing_line(), format!("no Ansi {i} Color")))?;
    }
    Ok(Scheme {
        name: None,
        author: None,
        background: background.ok_or_else(|| error(file, missing_line(), "no Background Color"))?,
        foreground: foreground.ok_or_else(|| error(file, missing_line(), "no Foreground Color"))?,
        cursor,
        cursor_text,
        selection_background,
        selection_foreground,
        palette,
        accent: None,
        base16: None,
    })
}

pub(super) fn xml_unescape(s: &str) -> Cow<'_, str> {
    if !s.as_bytes().contains(&b'&') {
        return Cow::Borrowed(s);
    }
    // Preserves chained entity order (&lt;, &gt;, &quot;, &apos;, then &amp;).
    Cow::Owned(
        s.replace("&lt;", "<")
            .replace("&gt;", ">")
            .replace("&quot;", "\"")
            .replace("&apos;", "'")
            .replace("&amp;", "&"),
    )
}
