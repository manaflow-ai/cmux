//! 16-color schemes in the formats other terminals and the ricing world
//! share, read into one [`Scheme`] and written back out (extensibility
//! design 12.4, step 13):
//!
//! - **base16** YAML (`base00: "1d1f21"`, flat or nested under `palette:`
//!   as tinted-theming writes it), with base16-shell's terminal mapping:
//!   background base00, foreground and cursor base05, selection base02,
//!   ANSI 0-7 from base00/08/0B/0A/0D/0E/0C/05 and 8-15 the same with base03
//!   and base07. The 16 base colors are kept, so base16 in, base16 out is
//!   exact; a scheme from another format gets the six base colors the
//!   terminal mapping leaves out (01, 04, 06, 09, 0F) mixed from its own.
//! - **iTerm2** `.itermcolors` (an XML property list of 0...1 components).
//! - **Windows Terminal** scheme JSON (`black` ... `brightWhite`,
//!   `background`, `foreground`, `cursorColor`, `selectionBackground`), the
//!   same shape VS Code's `terminal.ansi*` exports reduce to.
//! - **VS Code** color themes (JSON with comments): the `colors` map's
//!   terminal and editor colors, with `tokenColors` filling the ANSI colors
//!   a theme leaves out (see [`vscode`]).
//! - **Ghostty** theme files, the format cmux's theme files are.
//!
//! Every color is read as opaque 8-bit sRGB, so a scheme written and read
//! back is the same value. A file that does not parse is a [`SchemeError`]
//! naming the file and the line.

use std::borrow::Cow;
use std::fmt::{self, Write as _};
use std::path::PathBuf;

use crate::config::{THEME_ACCENT_KEY, theme_file_accent, theme_override_value};
use crate::rgb::{parse_hex_u32, push_hex6_lower, push_hex6_upper};
use crate::spec::json;
use crate::{Env, Rgb, ThemeInput, parse_color};

mod iterm2;
mod vscode;

/// A 16-color terminal scheme.
#[derive(Clone, Debug, PartialEq)]
pub struct Scheme {
    /// The scheme's own name, when the file has one.
    pub name: Option<String>,
    /// The scheme's author, when the file has one.
    pub author: Option<String>,
    pub background: Rgb,
    pub foreground: Rgb,
    pub cursor: Option<Rgb>,
    pub cursor_text: Option<Rgb>,
    pub selection_background: Option<Rgb>,
    pub selection_foreground: Option<Rgb>,
    /// ANSI 0...15.
    pub palette: [Rgb; 16],
    /// The chrome accent (`# cmux-accent` in a Ghostty theme file).
    pub accent: Option<Rgb>,
    /// base00...base0F, kept from a base16 file so it writes back exactly.
    pub base16: Option<[Rgb; 16]>,
}

/// A scheme file format.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SchemeFormat {
    Base16,
    Iterm2,
    WindowsTerminal,
    /// A VS Code color theme (JSON with comments).
    VsCode,
    Ghostty,
}

impl SchemeFormat {
    /// Every format, in the order `cmux theme` lists them.
    pub const ALL: [SchemeFormat; 5] = [
        SchemeFormat::Ghostty,
        SchemeFormat::Base16,
        SchemeFormat::Iterm2,
        SchemeFormat::WindowsTerminal,
        SchemeFormat::VsCode,
    ];

    /// The format's name on the CLI and the wire.
    pub fn name(self) -> &'static str {
        match self {
            SchemeFormat::Base16 => "base16",
            SchemeFormat::Iterm2 => "iterm2",
            SchemeFormat::WindowsTerminal => "windows-terminal",
            SchemeFormat::VsCode => "vscode",
            SchemeFormat::Ghostty => "ghostty",
        }
    }

    /// The format a name (or a common alias) names.
    pub fn from_name(name: &str) -> Option<SchemeFormat> {
        let t = name.trim();
        if t.eq_ignore_ascii_case("base16")
            || t.eq_ignore_ascii_case("base16-yaml")
            || t.eq_ignore_ascii_case("tinted")
            || t.eq_ignore_ascii_case("yaml")
            || t.eq_ignore_ascii_case("yml")
        {
            Some(SchemeFormat::Base16)
        } else if t.eq_ignore_ascii_case("iterm2")
            || t.eq_ignore_ascii_case("iterm")
            || t.eq_ignore_ascii_case("itermcolors")
        {
            Some(SchemeFormat::Iterm2)
        } else if t.eq_ignore_ascii_case("windows-terminal")
            || t.eq_ignore_ascii_case("wt")
            || t.eq_ignore_ascii_case("json")
            || t.eq_ignore_ascii_case("windowsterminal")
        {
            Some(SchemeFormat::WindowsTerminal)
        } else if t.eq_ignore_ascii_case("vscode")
            || t.eq_ignore_ascii_case("vs-code")
            || t.eq_ignore_ascii_case("code")
            || t.eq_ignore_ascii_case("vscode-theme")
            || t.eq_ignore_ascii_case("jsonc")
        {
            Some(SchemeFormat::VsCode)
        } else if t.eq_ignore_ascii_case("ghostty") || t.eq_ignore_ascii_case("conf") {
            Some(SchemeFormat::Ghostty)
        } else {
            None
        }
    }

    /// The usual file extension (empty for Ghostty, whose themes have none).
    pub fn extension(self) -> &'static str {
        match self {
            SchemeFormat::Base16 => "yaml",
            SchemeFormat::Iterm2 => "itermcolors",
            SchemeFormat::WindowsTerminal | SchemeFormat::VsCode => "json",
            SchemeFormat::Ghostty => "",
        }
    }

    /// The format of `text`, from `file`'s extension and then the text: an
    /// XML plist is iTerm2, a JSON object with a `colors` object or
    /// `tokenColors` a VS Code theme, another JSON object Windows Terminal,
    /// `baseXX:` lines base16, anything else a Ghostty theme.
    pub fn detect(file: &str, text: &str) -> SchemeFormat {
        if let Some((_, ext)) = file.rsplit_once('.') {
            if ext.eq_ignore_ascii_case("yaml") || ext.eq_ignore_ascii_case("yml") {
                return SchemeFormat::Base16;
            }
            if ext.eq_ignore_ascii_case("itermcolors") {
                return SchemeFormat::Iterm2;
            }
            if ext.eq_ignore_ascii_case("jsonc") {
                return SchemeFormat::VsCode;
            }
            if ext.eq_ignore_ascii_case("json") {
                return SchemeFormat::json_kind(text);
            }
        }
        let body = text.trim_start_matches('\u{FEFF}').trim_start();
        if body.starts_with("<?xml") || body.starts_with("<plist") || body.starts_with("<!DOCTYPE")
        {
            SchemeFormat::Iterm2
        } else if body.starts_with('{') || body.starts_with("//") || body.starts_with("/*") {
            SchemeFormat::json_kind(text)
        } else if text.lines().any(|line| base16_slot(line.trim()).is_some()) {
            SchemeFormat::Base16
        } else {
            SchemeFormat::Ghostty
        }
    }
}

impl SchemeFormat {
    /// A JSON scheme: a VS Code theme or a Windows Terminal scheme.
    fn json_kind(text: &str) -> SchemeFormat {
        if vscode::looks_like_vscode(text) {
            SchemeFormat::VsCode
        } else {
            SchemeFormat::WindowsTerminal
        }
    }
}

impl fmt::Display for SchemeFormat {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(self.name())
    }
}

/// A scheme file that does not parse: the file, the 1-based line (0 when
/// the problem is the whole file) and what is wrong.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SchemeError {
    pub file: String,
    pub line: usize,
    pub message: String,
}

impl fmt::Display for SchemeError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{}:{}: {}", self.file, self.line, self.message)
    }
}

impl std::error::Error for SchemeError {}

fn error(file: &str, line: usize, message: impl Into<String>) -> SchemeError {
    SchemeError { file: file.to_owned(), line, message: message.into() }
}

/// Opaque 8-bit sRGB, so every format round-trips to the same value.
#[inline]
fn quantized(color: Rgb) -> Rgb {
    Rgb::hex(color.to_hex())
}

/// base16-shell's ANSI slots: ANSI index -> base index.
const BASE16_ANSI: [usize; 16] =
    [0x0, 0x8, 0xB, 0xA, 0xD, 0xE, 0xC, 0x5, 0x3, 0x8, 0xB, 0xA, 0xD, 0xE, 0xC, 0x7];

/// The names of ANSI 0...15 in a Windows Terminal scheme.
const WT_NAMES: [&str; 16] = [
    "black",
    "red",
    "green",
    "yellow",
    "blue",
    "purple",
    "cyan",
    "white",
    "brightBlack",
    "brightRed",
    "brightGreen",
    "brightYellow",
    "brightBlue",
    "brightPurple",
    "brightCyan",
    "brightWhite",
];

/// Most bytes a scheme file may have (the largest shipped themes are a few KB).
pub const MAX_SCHEME_BYTES: usize = 256 * 1024;

impl Scheme {
    /// A scheme from a terminal theme's colors.
    pub fn from_theme_input(input: &ThemeInput) -> Scheme {
        Scheme {
            name: None,
            author: None,
            background: quantized(input.background),
            foreground: quantized(input.foreground),
            cursor: input.cursor.map(quantized),
            cursor_text: None,
            selection_background: input.selection_background.map(quantized),
            selection_foreground: input.selection_foreground.map(quantized),
            palette: input.palette.map(quantized),
            accent: input.accent_color.map(quantized),
            base16: None,
        }
    }

    /// The terminal theme `ThemeTokens::derive` takes (opaque, no blur,
    /// neutral `appearance.accent`; the scheme's accent is the theme's own).
    pub fn theme_input(&self) -> ThemeInput {
        ThemeInput {
            background: self.background,
            foreground: self.foreground,
            palette: self.palette,
            selection_background: self.selection_background,
            selection_foreground: self.selection_foreground,
            cursor: self.cursor,
            accent_color: self.accent,
            ..ThemeInput::GHOSTTY_DEFAULT
        }
    }

    /// Reads `text` as `format`, or the detected format when `None`. `file`
    /// names the file in errors.
    pub fn parse(
        text: &str,
        file: &str,
        format: Option<SchemeFormat>,
    ) -> Result<Scheme, SchemeError> {
        if text.len() > MAX_SCHEME_BYTES {
            return Err(error(file, 0, format!("larger than {MAX_SCHEME_BYTES} bytes")));
        }
        let text = text.strip_prefix('\u{FEFF}').unwrap_or(text);
        if let Some(fmt) = format {
            return match fmt {
                SchemeFormat::Base16 => parse_base16(text, file),
                SchemeFormat::Iterm2 => iterm2::parse_iterm2(text, file),
                SchemeFormat::WindowsTerminal => parse_windows_terminal(text, file),
                SchemeFormat::VsCode => vscode::parse_vscode(text, file),
                SchemeFormat::Ghostty => parse_ghostty(text, file),
            };
        }
        // Auto-detect without parsing JSON twice.
        if let Some((_, ext)) = file.rsplit_once('.') {
            if ext.eq_ignore_ascii_case("yaml") || ext.eq_ignore_ascii_case("yml") {
                return parse_base16(text, file);
            }
            if ext.eq_ignore_ascii_case("itermcolors") {
                return iterm2::parse_iterm2(text, file);
            }
            if ext.eq_ignore_ascii_case("jsonc") {
                return vscode::parse_vscode(text, file);
            }
            if ext.eq_ignore_ascii_case("json") {
                return parse_json_auto(text, file);
            }
        }
        let body = text.trim_start();
        if body.starts_with("<?xml") || body.starts_with("<plist") || body.starts_with("<!DOCTYPE")
        {
            iterm2::parse_iterm2(text, file)
        } else if body.starts_with('{') || body.starts_with("//") || body.starts_with("/*") {
            parse_json_auto(text, file)
        } else if text.lines().any(|line| base16_slot(line.trim()).is_some()) {
            parse_base16(text, file)
        } else {
            parse_ghostty(text, file)
        }
    }

    /// The scheme as a `format` file.
    pub fn export(&self, format: SchemeFormat) -> String {
        match format {
            SchemeFormat::Base16 => self.to_base16(),
            SchemeFormat::Iterm2 => self.to_iterm2(),
            SchemeFormat::WindowsTerminal => self.to_windows_terminal(),
            SchemeFormat::VsCode => self.to_vscode(),
            SchemeFormat::Ghostty => self.to_ghostty(),
        }
    }

    /// base00...base0F: the kept base16 colors, else the terminal mapping
    /// read backward, with the five colors it leaves out mixed in.
    pub fn base16_colors(&self) -> [Rgb; 16] {
        if let Some(base) = self.base16 {
            return base;
        }
        let (bg, fg) = (self.background, self.foreground);
        let ansi = |i: usize| self.palette.get(i).copied().unwrap_or(fg);
        let mix = |a: Rgb, b: Rgb, t: f64| quantized(a.mixed(b, t));
        [
            bg,
            mix(bg, fg, 0.08),
            self.selection_background.unwrap_or_else(|| mix(bg, fg, 0.18)),
            ansi(8),
            mix(bg, fg, 0.7),
            fg,
            mix(fg, ansi(15), 0.5),
            ansi(15),
            ansi(1),
            mix(ansi(1), ansi(3), 0.5),
            ansi(3),
            ansi(2),
            ansi(6),
            ansi(4),
            ansi(5),
            mix(ansi(1), bg, 0.35),
        ]
    }

    fn to_base16(&self) -> String {
        const HEX_UPPER: &[u8; 16] = b"0123456789ABCDEF";
        let mut out = String::with_capacity(420);
        out.push_str("system: \"base16\"\nname: ");
        push_json_string(&mut out, self.name.as_deref().unwrap_or("Untitled"));
        out.push('\n');
        if let Some(author) = &self.author {
            out.push_str("author: ");
            push_json_string(&mut out, author);
            out.push('\n');
        }
        let variant = if self.background.relative_luminance() < self.foreground.relative_luminance()
        {
            "dark"
        } else {
            "light"
        };
        out.push_str("variant: \"");
        out.push_str(variant);
        out.push_str("\"\npalette:\n");
        for (i, &color) in self.base16_colors().iter().enumerate() {
            out.push_str("  base0");
            out.push(char::from(HEX_UPPER.get(i).copied().unwrap_or(b'0')));
            out.push_str(": \"#");
            push_hex6_lower(&mut out, color.to_hex());
            out.push_str("\"\n");
        }
        out
    }

    fn to_ghostty(&self) -> String {
        let mut out = String::with_capacity(512);
        if let Some(name) = &self.name {
            out.push_str("# ");
            push_one_line(&mut out, name);
            out.push('\n');
        }
        let mut line = |key: &str, color: Option<Rgb>| {
            if let Some(color) = color {
                out.push_str(key);
                out.push_str(" = #");
                push_hex6_lower(&mut out, color.to_hex());
                out.push('\n');
            }
        };
        line("background", Some(self.background));
        line("foreground", Some(self.foreground));
        line("cursor-color", self.cursor);
        line("cursor-text", self.cursor_text);
        line("selection-background", self.selection_background);
        line("selection-foreground", self.selection_foreground);
        for (i, &color) in self.palette.iter().enumerate() {
            let _ = write!(out, "palette = {i}=#");
            push_hex6_lower(&mut out, color.to_hex());
            out.push('\n');
        }
        if let Some(accent) = self.accent {
            out.push_str("# ");
            out.push_str(THEME_ACCENT_KEY);
            out.push_str(" = #");
            push_hex6_lower(&mut out, accent.to_hex());
            out.push('\n');
        }
        out
    }

    fn to_windows_terminal(&self) -> String {
        let mut out = String::with_capacity(640);
        out.push_str("{\n    \"name\": ");
        push_json_string(&mut out, self.name.as_deref().unwrap_or("Untitled"));
        let mut color = |key: &str, color: Option<Rgb>| {
            if let Some(color) = color {
                out.push_str(",\n    \"");
                out.push_str(key);
                out.push_str("\": \"#");
                push_hex6_upper(&mut out, color.to_hex());
                out.push('"');
            }
        };
        color("background", Some(self.background));
        color("foreground", Some(self.foreground));
        color("cursorColor", self.cursor);
        color("selectionBackground", self.selection_background);
        for (&name, &ansi) in WT_NAMES.iter().zip(&self.palette) {
            color(name, Some(ansi));
        }
        out.push_str("\n}\n");
        out
    }
}

fn push_one_line(out: &mut String, s: &str) {
    if !s.chars().any(char::is_control) {
        out.push_str(s);
        return;
    }
    for c in s.chars() {
        out.push(if c.is_control() { ' ' } else { c });
    }
}

pub(super) fn push_json_string(out: &mut String, s: &str) {
    out.push('"');
    let mut start = 0usize;
    for (i, c) in s.char_indices() {
        let escaped = match c {
            '"' => Some("\\\""),
            '\\' => Some("\\\\"),
            c if c.is_control() => None,
            _ => continue,
        };
        if let Some(chunk) = s.get(start..i) {
            out.push_str(chunk);
        }
        if let Some(repl) = escaped {
            out.push_str(repl);
        } else {
            let _ = write!(out, "\\u{:04x}", u32::from(c));
        }
        start = i.saturating_add(c.len_utf8());
    }
    if let Some(tail) = s.get(start..) {
        out.push_str(tail);
    }
    out.push('"');
}

// MARK: base16

/// `baseXX` slot and value of a `baseXX: value` line.
fn base16_slot(line: &str) -> Option<(usize, &str)> {
    let rest = line.strip_prefix("base0").or_else(|| line.strip_prefix("BASE0"))?;
    let (digit, value) = rest.split_once(':')?;
    let mut chars = digit.trim_end().chars();
    let slot = chars.next()?.to_digit(16)?;
    if chars.next().is_some() {
        return None;
    }
    Some((usize::try_from(slot).ok()?, value))
}

/// A YAML scalar without quotes and a trailing ` # comment`.
fn yaml_scalar(value: &str) -> &str {
    let value = value.trim();
    if let Some(inner) = value.strip_prefix('"') {
        return inner.split_once('"').map_or(inner, |(v, _)| v);
    }
    if let Some(inner) = value.strip_prefix('\'') {
        return inner.split_once('\'').map_or(inner, |(v, _)| v);
    }
    value.split_once(" #").map_or(value, |(v, _)| v).trim()
}

fn parse_base16(text: &str, file: &str) -> Result<Scheme, SchemeError> {
    let mut base: [Option<Rgb>; 16] = [None; 16];
    let (mut name, mut author) = (None, None);
    let mut last = 0;
    for (index, raw) in text.lines().enumerate() {
        let number = index.saturating_add(1);
        last = number;
        let line = raw.trim();
        if line.is_empty() || line.starts_with('#') || line == "---" || line == "..." {
            continue;
        }
        if let Some((slot, value)) = base16_slot(line) {
            let scalar = yaml_scalar(value);
            let digits = scalar.strip_prefix('#').unwrap_or(scalar);
            let color = (digits.len() == 6)
                .then(|| parse_hex_u32(digits.as_bytes()).map(Rgb::hex))
                .flatten()
                .ok_or_else(|| {
                    error(file, number, format!("base0{slot:X} is not a #rrggbb color: {scalar:?}"))
                })?;
            if let Some(entry) = base.get_mut(slot) {
                *entry = Some(color);
            }
            continue;
        }
        let Some((key, value)) = line.split_once(':') else {
            return Err(error(file, number, format!("not a `key: value` line: {line:?}")));
        };
        let value = yaml_scalar(value);
        match key.trim() {
            "scheme" | "name" if !value.is_empty() => name = Some(value.to_owned()),
            "author" if !value.is_empty() => author = Some(value.to_owned()),
            _ => {}
        }
    }
    let mut colors = [Rgb::BLACK; 16];
    for (slot, (out, color)) in colors.iter_mut().zip(base).enumerate() {
        *out = color.ok_or_else(|| error(file, last, format!("no base0{slot:X} color")))?;
    }
    let at = |i: usize| colors.get(i).copied().unwrap_or(Rgb::BLACK);
    Ok(Scheme {
        name,
        author,
        background: at(0x0),
        foreground: at(0x5),
        cursor: Some(at(0x5)),
        cursor_text: Some(at(0x0)),
        selection_background: Some(at(0x2)),
        selection_foreground: Some(at(0x5)),
        palette: BASE16_ANSI.map(at),
        accent: None,
        base16: Some(colors),
    })
}

// MARK: Ghostty

fn parse_ghostty(text: &str, file: &str) -> Result<Scheme, SchemeError> {
    let default = ThemeInput::GHOSTTY_DEFAULT;
    let mut scheme = Scheme::from_theme_input(&default);
    let mut any = false;
    let mut last = 0;
    let mut name = None;
    for (index, raw) in text.lines().enumerate() {
        let number = index.saturating_add(1);
        last = number;
        let line = raw.trim();
        if let Some(comment) = line.strip_prefix('#') {
            // A leading `# Name` comment names the scheme (as `export` writes it).
            let comment = comment.trim();
            if !any && name.is_none() && !comment.is_empty() && !comment.contains('=') {
                name = Some(comment.split(':').next().unwrap_or(comment).trim().to_owned());
            }
            continue;
        }
        if line.is_empty() {
            continue;
        }
        let (key, value) = match line.split_once('=') {
            Some((k, v)) => (k.trim(), v.trim()),
            None => (line, ""),
        };
        let value = value.strip_prefix('"').and_then(|v| v.strip_suffix('"')).unwrap_or(value);
        let color = |value: &str| {
            parse_color(value)
                .map(quantized)
                .ok_or_else(|| error(file, number, format!("invalid {key} {value:?}")))
        };
        // `cell-foreground` / `cell-background` follow the cell: no fixed color.
        let optional = |value: &str| {
            if value.is_empty() || value.starts_with("cell-") {
                Ok(None)
            } else {
                color(value).map(Some)
            }
        };
        match key {
            "background" => scheme.background = color(value)?,
            "foreground" => scheme.foreground = color(value)?,
            "cursor-color" => scheme.cursor = optional(value)?,
            "cursor-text" => scheme.cursor_text = optional(value)?,
            "selection-background" => scheme.selection_background = optional(value)?,
            "selection-foreground" => scheme.selection_foreground = optional(value)?,
            "palette" => {
                let bad = || error(file, number, format!("invalid palette {value:?}"));
                let (index, entry) = value.split_once('=').ok_or_else(bad)?;
                let index: usize = index.trim().parse().map_err(|_| bad())?;
                let slot = scheme.palette.get_mut(index).ok_or_else(bad)?;
                *slot = color(entry)?;
            }
            _ => continue,
        }
        any = true;
    }
    if !any {
        return Err(error(file, last, "no colors (background, foreground or palette lines)"));
    }
    scheme.name = name;
    scheme.accent = theme_file_accent(text);
    Ok(scheme)
}

// MARK: Windows Terminal & JSON auto-detect

/// The 1-based line of byte `offset` in `text`.
fn line_of(text: &str, offset: usize) -> usize {
    text.get(..offset.min(text.len()))
        .map_or(1, |head| head.bytes().filter(|b| *b == b'\n').count().saturating_add(1))
}

/// The line a JSON key first appears on (for errors about its value).
fn line_of_key(text: &str, key: &str) -> usize {
    let quoted = format!("\"{key}\"");
    text.find(&quoted).map_or(1, |at| line_of(text, at))
}

/// Parses JSON/JSONC once and dispatches to VS Code or Windows Terminal without double-parsing.
fn parse_json_auto(text: &str, file: &str) -> Result<Scheme, SchemeError> {
    let stripped = vscode::strip_jsonc(text);
    let stripped_differs = matches!(stripped, Cow::Owned(_));
    match json::parse(&stripped) {
        Ok(doc) => {
            if vscode::doc_looks_like_vscode(&doc) {
                vscode::parse_vscode_doc(&doc, text, file)
            } else if stripped_differs {
                // Windows Terminal rejects JSONC comments/trailing commas; validate strict JSON.
                parse_windows_terminal(text, file)
            } else {
                parse_windows_terminal_doc(&doc, text, file)
            }
        }
        Err(message) => {
            if !stripped_differs
                || text.contains("\"tokenColors\"")
                || text.contains("\"editor.background\"")
            {
                let at = message
                    .rsplit_once("at byte ")
                    .and_then(|(_, n)| n.trim().parse::<usize>().ok())
                    .unwrap_or(0);
                Err(error(file, line_of(text, at), message))
            } else {
                parse_windows_terminal(text, file)
            }
        }
    }
}

fn parse_windows_terminal(text: &str, file: &str) -> Result<Scheme, SchemeError> {
    let doc = json::parse(text).map_err(|message| {
        let at = message
            .rsplit_once("at byte ")
            .and_then(|(_, n)| n.trim().parse::<usize>().ok())
            .unwrap_or(0);
        error(file, line_of(text, at), message)
    })?;
    parse_windows_terminal_doc(&doc, text, file)
}

fn parse_windows_terminal_doc(
    doc: &json::Value,
    text: &str,
    file: &str,
) -> Result<Scheme, SchemeError> {
    // A `schemes` array (a whole settings.json) gives its first scheme.
    let scheme = match doc.get("schemes") {
        Some(json::Value::Array(items)) => items.first().unwrap_or(&json::Value::Null),
        _ => doc,
    };
    let json::Value::Object(entries) = scheme else {
        return Err(error(file, 1, "not a JSON object"));
    };
    let mut palette_raw: [Option<&json::Value>; 16] = [None; 16];
    let mut name_raw: Option<&json::Value> = None;
    let mut bg_raw: Option<&json::Value> = None;
    let mut fg_raw: Option<&json::Value> = None;
    let mut cursor_raw: Option<&json::Value> = None;
    let mut sel_raw: Option<&json::Value> = None;
    for (k, v) in entries {
        let slot: Option<&mut Option<&json::Value>> = match k.as_str() {
            "name" => Some(&mut name_raw),
            "background" => Some(&mut bg_raw),
            "foreground" => Some(&mut fg_raw),
            "cursorColor" => Some(&mut cursor_raw),
            "selectionBackground" => Some(&mut sel_raw),
            "black" => palette_raw.get_mut(0),
            "red" => palette_raw.get_mut(1),
            "green" => palette_raw.get_mut(2),
            "yellow" => palette_raw.get_mut(3),
            "blue" => palette_raw.get_mut(4),
            "purple" => palette_raw.get_mut(5),
            "cyan" => palette_raw.get_mut(6),
            "white" => palette_raw.get_mut(7),
            "brightBlack" => palette_raw.get_mut(8),
            "brightRed" => palette_raw.get_mut(9),
            "brightGreen" => palette_raw.get_mut(10),
            "brightYellow" => palette_raw.get_mut(11),
            "brightBlue" => palette_raw.get_mut(12),
            "brightPurple" => palette_raw.get_mut(13),
            "brightCyan" => palette_raw.get_mut(14),
            "brightWhite" => palette_raw.get_mut(15),
            _ => None,
        };
        if let Some(entry) = slot
            && entry.is_none()
        {
            *entry = Some(v);
        }
    }
    let color = |key: &str, raw: Option<&json::Value>| -> Result<Option<Rgb>, SchemeError> {
        match raw {
            None | Some(json::Value::Null) => Ok(None),
            Some(json::Value::String(s)) => {
                parse_color(s).map(quantized).map(Some).ok_or_else(|| {
                    error(file, line_of_key(text, key), format!("{key} is not a color: {s:?}"))
                })
            }
            Some(_) => Err(error(file, line_of_key(text, key), format!("{key} is not a string"))),
        }
    };
    let required = |key: &str, raw: Option<&json::Value>| -> Result<Rgb, SchemeError> {
        color(key, raw)?.ok_or_else(|| error(file, 1, format!("no {key} color")))
    };
    let mut palette = [Rgb::BLACK; 16];
    for ((slot, &key), raw) in palette.iter_mut().zip(&WT_NAMES).zip(palette_raw) {
        *slot = required(key, raw)?;
    }
    Ok(Scheme {
        name: name_raw.and_then(json::Value::as_str).map(str::to_owned),
        author: None,
        background: required("background", bg_raw)?,
        foreground: required("foreground", fg_raw)?,
        cursor: color("cursorColor", cursor_raw)?,
        cursor_text: None,
        selection_background: color("selectionBackground", sel_raw)?,
        selection_foreground: None,
        palette,
        accent: None,
        base16: None,
    })
}

// MARK: theme files

/// Whether `name` can be a user theme file's name: one theme name exactly as
/// `theme = NAME` reads it (no `light:`/`dark:` pair, no `,`, `#`, `=`, `"`
/// or control characters; see [`theme_override_value`]), no `/` or `\`, no
/// leading dot, no surrounding spaces, at most 255 bytes (the file-name
/// limit). As Swift `GhosttyThemeFiles.isValidName`.
pub fn is_valid_theme_name(name: &str) -> bool {
    !name.is_empty()
        && name.len() <= 255
        && theme_override_value(name) == Some(name)
        && !name.starts_with('.')
        && !name.contains(['/', '\\', ','])
        && !name.starts_with("light:")
        && !name.starts_with("dark:")
}

/// The file of the installed theme `name`: the first of Ghostty's theme
/// directories ([`Env::theme_dirs`]) that has it, user themes first.
pub fn find_theme_file(env: &Env, name: &str) -> Option<PathBuf> {
    if !is_valid_theme_name(name) {
        return None;
    }
    env.theme_dirs().into_iter().map(|dir| dir.join(name)).find(|path| path.is_file())
}

/// Why a scheme was not installed.
#[derive(Debug)]
pub enum InstallError {
    /// Not one theme name Ghostty and the pickers accept as a file name.
    InvalidName,
    /// A theme cmux or Ghostty ships has this name; a user file would hide it.
    ShippedName(PathBuf),
    /// A user theme has this name and replacing it was not asked for.
    Exists(PathBuf),
    /// No config home (`HOME` and `XDG_CONFIG_HOME` unset).
    NoConfigHome,
    Io(PathBuf, std::io::Error),
}

impl fmt::Display for InstallError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            InstallError::InvalidName => f.write_str(
                "not a theme name (no /, \\, comma, #, =, quote, leading dot or light:/dark: pair)",
            ),
            InstallError::ShippedName(path) => {
                write!(f, "a shipped theme has this name ({})", path.display())
            }
            InstallError::Exists(path) => {
                write!(f, "{} exists (pass replace to overwrite it)", path.display())
            }
            InstallError::NoConfigHome => {
                f.write_str("no config home (HOME and XDG_CONFIG_HOME are unset)")
            }
            InstallError::Io(path, error) => write!(f, "{}: {error}", path.display()),
        }
    }
}

impl std::error::Error for InstallError {}

/// Writes `scheme` as the Ghostty theme file `name` in the user's themes
/// folder (`<config home>/ghostty/themes`, where Ghostty and every cmux
/// picker look), colors only. A shipped theme is never shadowed and a user
/// theme is replaced only when `replace`. Returns the file.
pub fn install_scheme(
    env: &Env,
    name: &str,
    scheme: &Scheme,
    replace: bool,
) -> Result<PathBuf, InstallError> {
    if !is_valid_theme_name(name) {
        return Err(InstallError::InvalidName);
    }
    let user = env.user_theme_dir().ok_or(InstallError::NoConfigHome)?;
    if let Some(shipped) = env
        .theme_dirs()
        .into_iter()
        .filter(|dir| !env.is_user_theme_dir(dir))
        .map(|dir| dir.join(name))
        .find(|p| p.is_file())
    {
        return Err(InstallError::ShippedName(shipped));
    }
    let target = user.join(name);
    if !replace && target.exists() {
        return Err(InstallError::Exists(target));
    }
    std::fs::create_dir_all(&user).map_err(|e| InstallError::Io(user.clone(), e))?;
    let mut named = scheme.clone();
    named.name = Some(name.to_owned());
    // Write beside the target and rename, so Ghostty never reads half a file.
    let partial = user.join(format!(".{name}.cmux-partial"));
    std::fs::write(&partial, named.export(SchemeFormat::Ghostty))
        .and_then(|()| std::fs::rename(&partial, &target))
        .map_err(|e| {
            let _ = std::fs::remove_file(&partial);
            InstallError::Io(target.clone(), e)
        })?;
    Ok(target)
}

#[cfg(test)]
use iterm2::{parse_iterm_ansi_slot, xml_unescape};

#[cfg(test)]
#[path = "scheme_tests.rs"]
mod tests;
