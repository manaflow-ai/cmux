//! The spec's `design-tokens.json` (`theme.formulas`, `theme.constants`),
//! compiled into the crate and read once. `ThemeTokens::derive` takes every
//! plain color formula from it, so a changed formula in the json changes the
//! tokens with no code change.
//!
//! A formula's `value` starts with one of these forms (text after the form,
//! such as `: why` or `; with appearance.accent: ...`, is a note):
//! - `= token`: the same color as another formula's token.
//! - `alpha(src, amount)`: `src` at opacity `amount`.
//! - `mix(src, src, amount)`: linear sRGB mix (`Rgb::mixed`).
//!
//! `src` is `bg`, `fg`, `black` or `white`; `amount` is a number,
//! `dark ? a : b` or `background-opacity`. The formulas written as prose
//! (`readable`, `muted`, status colors, `highlightText`, `textSelection`,
//! `accent`) stay in `tokens.rs`. Another form fails loudly: read it, never
//! guess.

use std::collections::HashMap;
use std::sync::OnceLock;

use crate::Rgb;

/// The spec file, relative to this source file (repo root
/// `plans/cmux-next/spec-proposals/visuals/design-tokens.json`).
pub static DESIGN_TOKENS: cmux_embed::PackedStr = cmux_embed::packed_str!(include_str!(
    "../../../../plans/cmux-next/spec-proposals/visuals/design-tokens.json"
));

/// A color source in a formula.
#[derive(Clone, Copy, Debug, PartialEq)]
enum Source {
    Bg,
    Fg,
    Black,
    White,
}

/// A formula amount: fixed, by light/dark, or `background-opacity`.
#[derive(Clone, Copy, Debug, PartialEq)]
enum Amount {
    Fixed(f64),
    Pick { dark: f64, light: f64 },
    Opacity,
}

/// One parsed `theme.formulas.<token>.value`.
#[derive(Clone, Debug, PartialEq)]
enum Formula {
    Same(String),
    Alpha(Source, Amount),
    Mix(Source, Source, Amount),
}

/// A resolved (non-recursive) formula evaluated directly without map lookups.
#[derive(Clone, Copy, Debug, PartialEq)]
enum ResolvedFormula {
    Alpha(Source, Amount),
    Mix(Source, Source, Amount),
}

/// Known spec tokens read by `ThemeTokens::derive`, indexed directly in O(1).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(usize)]
pub(crate) enum SpecToken {
    HoverFill = 0,
    SelectionFill = 1,
    SecondarySelectionFill = 2,
    PressedFill = 3,
    WindowBackground = 4,
    SidebarBackground = 5,
    ContentBackground = 6,
    ChromeBackground = 7,
    ElevatedBackground = 8,
    StripBackground = 9,
    SidebarStep = 10,
    StripStep = 11,
    BadgeFill = 12,
    Separator = 13,
    PaneBorder = 14,
    FocusRing = 15,
    GlassTint = 16,
    Shadow = 17,
}

const SPEC_TOKEN_NAMES: [&str; 18] = [
    "hoverFill",
    "selectionFill",
    "secondarySelectionFill",
    "pressedFill",
    "windowBackground",
    "sidebarBackground",
    "contentBackground",
    "chromeBackground",
    "elevatedBackground",
    "stripBackground",
    "sidebarStep",
    "stripStep",
    "badgeFill",
    "separator",
    "paneBorder",
    "focusRing",
    "glassTint",
    "shadow",
];

/// What a formula is evaluated against.
pub(crate) struct Inputs {
    pub bg: Rgb,
    pub fg: Rgb,
    pub opacity: f64,
    pub is_dark: bool,
}

/// The parsed theme section.
pub(crate) struct Spec {
    resolved: Vec<Option<ResolvedFormula>>,
    index: HashMap<String, usize>,
    known: [Option<ResolvedFormula>; 18],
    pub minimum_text_contrast: f64,
    pub minimum_mark_contrast: f64,
}

/// The compiled-in spec, parsed on first use. The file is part of the
/// crate and the token oracle (`spec/tests.rs`) parses it and derives every
/// reference theme, so a broken file fails the tests; at run time it gives
/// no formulas (clear colors) rather than a crash.
pub(crate) fn spec() -> &'static Spec {
    static SPEC: OnceLock<Spec> = OnceLock::new();
    SPEC.get_or_init(|| {
        Spec::parse(&DESIGN_TOKENS.inflate()).unwrap_or(Spec {
            resolved: Vec::new(),
            index: HashMap::new(),
            known: [None; 18],
            minimum_text_contrast: crate::MINIMUM_TEXT_CONTRAST,
            minimum_mark_contrast: crate::MINIMUM_MARK_CONTRAST,
        })
    })
}

fn resolve_formula(
    formulas: &[(String, Formula)],
    index: &HashMap<String, usize>,
    token: &str,
    depth: usize,
) -> Option<ResolvedFormula> {
    let formula = index.get(token).and_then(|&i| formulas.get(i)).map(|(_, f)| f)?;
    match formula {
        Formula::Same(_) if depth >= 8 => None,
        Formula::Same(other) => resolve_formula(formulas, index, other, depth.saturating_add(1)),
        Formula::Alpha(s, a) => Some(ResolvedFormula::Alpha(*s, *a)),
        Formula::Mix(from, to, a) => Some(ResolvedFormula::Mix(*from, *to, *a)),
    }
}

#[inline]
fn eval_resolved(formula: Option<ResolvedFormula>, inputs: &Inputs) -> Rgb {
    let Some(formula) = formula else {
        return Rgb::default();
    };
    let source = |s: Source| match s {
        Source::Bg => inputs.bg,
        Source::Fg => inputs.fg,
        Source::Black => Rgb::BLACK,
        Source::White => Rgb::WHITE,
    };
    let amount = |a: Amount| match a {
        Amount::Fixed(v) => v,
        Amount::Pick { dark, light } => {
            if inputs.is_dark {
                dark
            } else {
                light
            }
        }
        Amount::Opacity => inputs.opacity,
    };
    match formula {
        ResolvedFormula::Alpha(s, a) => source(s).with_alpha(amount(a)),
        ResolvedFormula::Mix(from, to, a) => source(from).mixed(source(to), amount(a)),
    }
}

impl Spec {
    pub(crate) fn parse(text: &str) -> Result<Spec, String> {
        let doc = json::parse(text)?;
        let theme = doc.get("theme").ok_or("no theme")?;
        let constant = |key: &str| {
            theme
                .get("constants")
                .and_then(|c| c.get(key))
                .and_then(|c| c.get("value"))
                .and_then(json::Value::as_f64)
                .ok_or_else(|| format!("no theme.constants.{key}.value"))
        };
        let Some(json::Value::Object(entries)) = theme.get("formulas") else {
            return Err("no theme.formulas object".into());
        };
        let mut formulas = Vec::with_capacity(entries.len());
        for (token, entry) in entries {
            let value = entry
                .get("value")
                .and_then(json::Value::as_str)
                .ok_or_else(|| format!("theme.formulas.{token}.value is not a string"))?;
            // Prose formulas are read by name in tokens.rs, not here.
            if let Some(formula) = parse_formula(value) {
                formulas.push((token.clone(), formula));
            }
        }
        let mut index = HashMap::with_capacity(formulas.len());
        for (i, (name, _)) in formulas.iter().enumerate() {
            index.entry(name.clone()).or_insert(i);
        }
        let resolved: Vec<Option<ResolvedFormula>> =
            formulas.iter().map(|(name, _)| resolve_formula(&formulas, &index, name, 0)).collect();
        let mut known = [None; 18];
        for (slot, name) in known.iter_mut().zip(SPEC_TOKEN_NAMES) {
            *slot = index.get(name).and_then(|&i| resolved.get(i).copied().flatten());
        }
        Ok(Spec {
            resolved,
            index,
            known,
            minimum_text_contrast: constant("minimumTextContrast")?,
            minimum_mark_contrast: constant("minimumMarkContrast")?,
        })
    }

    /// O(1) direct lookup for known chrome tokens without hashing.
    #[inline]
    pub(crate) fn token(&self, token: SpecToken, inputs: &Inputs) -> Rgb {
        let formula = self.known.get(token as usize).copied().flatten();
        eval_resolved(formula, inputs)
    }

    /// `theme.formulas.<token>` for `inputs`; clear when the spec has no
    /// such formula in a form this crate reads (the oracle test catches it).
    #[allow(dead_code)]
    pub(crate) fn color(&self, token: &str, inputs: &Inputs) -> Rgb {
        let formula = self.index.get(token).and_then(|&i| self.resolved.get(i).copied().flatten());
        eval_resolved(formula, inputs)
    }
}

/// The leading formula of a `value`, or `None` when it is prose.
fn parse_formula(value: &str) -> Option<Formula> {
    let value = value.trim();
    if let Some(rest) = value.strip_prefix('=') {
        let name: String =
            rest.trim_start().chars().take_while(char::is_ascii_alphanumeric).collect();
        return (!name.is_empty()).then_some(Formula::Same(name));
    }
    let (op, rest) = value.split_once('(')?;
    let (args_str, _) = rest.split_once(')')?;
    let mut parts = args_str.split(',').map(str::trim);
    let a0 = parts.next()?;
    let a1 = parts.next()?;
    let a2 = parts.next();
    if parts.next().is_some() {
        return None;
    }
    match (op, a2) {
        ("alpha", None) => Some(Formula::Alpha(parse_source(a0)?, parse_amount(a1)?)),
        ("mix", Some(amount)) => {
            Some(Formula::Mix(parse_source(a0)?, parse_source(a1)?, parse_amount(amount)?))
        }
        _ => None,
    }
}

fn parse_source(s: &str) -> Option<Source> {
    match s {
        "bg" => Some(Source::Bg),
        "fg" => Some(Source::Fg),
        "black" => Some(Source::Black),
        "white" => Some(Source::White),
        _ => None,
    }
}

fn parse_amount(s: &str) -> Option<Amount> {
    if s == "background-opacity" {
        return Some(Amount::Opacity);
    }
    if let Some(pick) = s.strip_prefix("dark ?") {
        let (dark, light) = pick.split_once(':')?;
        return Some(Amount::Pick {
            dark: dark.trim().parse().ok()?,
            light: light.trim().parse().ok()?,
        });
    }
    s.parse().ok().map(Amount::Fixed)
}

/// A small JSON reader (the crate has no dependencies). Strict enough for
/// the spec file; numbers are `f64`.
pub(crate) mod json {
    use crate::rgb::hex_nibble;

    // Bool and Array payloads are read only by the token oracle test.
    #[allow(dead_code)]
    #[derive(Clone, Debug, PartialEq)]
    pub enum Value {
        Null,
        Bool(bool),
        Number(f64),
        String(String),
        Array(Vec<Value>),
        /// Keys in file order.
        Object(Vec<(String, Value)>),
    }

    impl Value {
        pub fn get(&self, key: &str) -> Option<&Value> {
            match self {
                Value::Object(entries) => entries.iter().find(|(k, _)| k == key).map(|(_, v)| v),
                _ => None,
            }
        }

        pub fn as_str(&self) -> Option<&str> {
            if let Value::String(s) = self { Some(s) } else { None }
        }

        pub fn as_f64(&self) -> Option<f64> {
            if let Value::Number(n) = self { Some(*n) } else { None }
        }

        #[cfg(test)]
        pub fn as_array(&self) -> Option<&[Value]> {
            if let Value::Array(items) = self { Some(items) } else { None }
        }

        #[cfg(test)]
        pub fn as_bool(&self) -> Option<bool> {
            if let Value::Bool(b) = self { Some(*b) } else { None }
        }
    }

    pub fn parse(text: &str) -> Result<Value, String> {
        let mut p = Parser { s: text.as_bytes(), i: 0 };
        let v = p.value()?;
        p.ws();
        if p.i != p.s.len() {
            return Err(p.err("trailing text"));
        }
        Ok(v)
    }

    struct Parser<'a> {
        s: &'a [u8],
        i: usize,
    }

    impl Parser<'_> {
        fn err(&self, what: &str) -> String {
            format!("{what} at byte {}", self.i)
        }

        #[inline]
        fn ws(&mut self) {
            if let Some(rest) = self.s.get(self.i..) {
                let adv = rest.iter().position(|b| !b.is_ascii_whitespace()).unwrap_or(rest.len());
                self.i = self.i.saturating_add(adv);
            }
        }

        #[inline]
        fn eat_byte(&mut self, b: u8) -> bool {
            if self.s.get(self.i) == Some(&b) {
                self.i = self.i.saturating_add(1);
                true
            } else {
                false
            }
        }

        #[inline]
        fn eat(&mut self, lit: &[u8]) -> bool {
            if self.s.get(self.i..).is_some_and(|rest| rest.starts_with(lit)) {
                self.i = self.i.saturating_add(lit.len());
                true
            } else {
                false
            }
        }

        fn value(&mut self) -> Result<Value, String> {
            self.ws();
            let next = self.s.get(self.i).copied();
            match next {
                Some(b'{') => self.object(),
                Some(b'[') => self.array(),
                Some(b'"') => self.string().map(Value::String),
                Some(b't') if self.eat(b"true") => Ok(Value::Bool(true)),
                Some(b'f') if self.eat(b"false") => Ok(Value::Bool(false)),
                Some(b'n') if self.eat(b"null") => Ok(Value::Null),
                Some(b'-' | b'0'..=b'9') => self.number(),
                _ => Err(self.err("unexpected character")),
            }
        }

        fn object(&mut self) -> Result<Value, String> {
            self.i = self.i.saturating_add(1);
            let mut entries = Vec::new();
            self.ws();
            if self.eat_byte(b'}') {
                return Ok(Value::Object(entries));
            }
            loop {
                self.ws();
                if self.s.get(self.i) != Some(&b'"') {
                    return Err(self.err("expected a key"));
                }
                let key = self.string()?;
                self.ws();
                if !self.eat_byte(b':') {
                    return Err(self.err("expected ':'"));
                }
                entries.push((key, self.value()?));
                self.ws();
                if self.eat_byte(b',') {
                    continue;
                }
                if self.eat_byte(b'}') {
                    return Ok(Value::Object(entries));
                }
                return Err(self.err("expected ',' or '}'"));
            }
        }

        fn array(&mut self) -> Result<Value, String> {
            self.i = self.i.saturating_add(1);
            let mut items = Vec::new();
            self.ws();
            if self.eat_byte(b']') {
                return Ok(Value::Array(items));
            }
            loop {
                items.push(self.value()?);
                self.ws();
                if self.eat_byte(b',') {
                    continue;
                }
                if self.eat_byte(b']') {
                    return Ok(Value::Array(items));
                }
                return Err(self.err("expected ',' or ']'"));
            }
        }

        fn string(&mut self) -> Result<String, String> {
            self.i = self.i.saturating_add(1);
            // Fast path: most JSON strings have no escape sequences.
            let first_start = self.i;
            let rest = self.s.get(first_start..).unwrap_or_default();
            let rel = rest.iter().position(|&b| b == b'"' || b == b'\\');
            let cursor = match rel {
                Some(offset) if rest.get(offset) == Some(&b'"') => {
                    let end = first_start.saturating_add(offset);
                    let slice =
                        self.s.get(first_start..end).ok_or_else(|| self.err("bad UTF-8"))?;
                    let text = std::str::from_utf8(slice).map_err(|_| self.err("bad UTF-8"))?;
                    self.i = end.saturating_add(1);
                    return Ok(text.to_owned());
                }
                Some(offset) => first_start.saturating_add(offset),
                None => first_start.saturating_add(rest.len()),
            };
            let prefix = self.s.get(first_start..cursor).ok_or_else(|| self.err("bad UTF-8"))?;
            let prefix_str = std::str::from_utf8(prefix).map_err(|_| self.err("bad UTF-8"))?;
            let mut out = String::with_capacity(prefix_str.len().saturating_add(16));
            out.push_str(prefix_str);
            self.i = cursor;
            loop {
                match self.s.get(self.i) {
                    Some(b'"') => {
                        self.i = self.i.saturating_add(1);
                        return Ok(out);
                    }
                    Some(b'\\') => {
                        self.i = self.i.saturating_add(1);
                        let c = *self.s.get(self.i).ok_or_else(|| self.err("bad escape"))?;
                        self.i = self.i.saturating_add(1);
                        match c {
                            b'"' => out.push('"'),
                            b'\\' => out.push('\\'),
                            b'/' => out.push('/'),
                            b'b' => out.push('\u{8}'),
                            b'f' => out.push('\u{c}'),
                            b'n' => out.push('\n'),
                            b'r' => out.push('\r'),
                            b't' => out.push('\t'),
                            b'u' => {
                                let unit = self.hex4()?;
                                let code = if (0xD800..0xDC00).contains(&unit) && self.eat(b"\\u") {
                                    let low = self.hex4()?;
                                    0x10000u32
                                        .saturating_add(unit.saturating_sub(0xD800) << 10)
                                        .saturating_add(low.saturating_sub(0xDC00))
                                } else {
                                    unit
                                };
                                out.push(char::from_u32(code).unwrap_or('\u{FFFD}'));
                            }
                            _ => return Err(self.err("bad escape")),
                        }
                    }
                    _ => return Err(self.err("unterminated string")),
                }
                let start = self.i;
                while let Some(&b) = self.s.get(self.i) {
                    if b == b'"' || b == b'\\' {
                        break;
                    }
                    self.i = self.i.saturating_add(1);
                }
                let chunk = self.s.get(start..self.i).ok_or_else(|| self.err("bad UTF-8"))?;
                out.push_str(std::str::from_utf8(chunk).map_err(|_| self.err("bad UTF-8"))?);
            }
        }

        fn hex4(&mut self) -> Result<u32, String> {
            let end = self.i.saturating_add(4);
            let digits = self.s.get(self.i..end).ok_or_else(|| self.err("bad \\u"))?;
            let [b0, b1, b2, b3] = *digits else {
                return Err(self.err("bad \\u"));
            };
            let n0 = hex_nibble(b0).ok_or_else(|| self.err("bad \\u"))?;
            let n1 = hex_nibble(b1).ok_or_else(|| self.err("bad \\u"))?;
            let n2 = hex_nibble(b2).ok_or_else(|| self.err("bad \\u"))?;
            let n3 = hex_nibble(b3).ok_or_else(|| self.err("bad \\u"))?;
            self.i = end;
            Ok((u32::from(n0) << 12) | (u32::from(n1) << 8) | (u32::from(n2) << 4) | u32::from(n3))
        }

        fn number(&mut self) -> Result<Value, String> {
            let start = self.i;
            while self
                .s
                .get(self.i)
                .is_some_and(|b| matches!(b, b'-' | b'+' | b'.' | b'e' | b'E' | b'0'..=b'9'))
            {
                self.i = self.i.saturating_add(1);
            }
            let slice = self.s.get(start..self.i).ok_or_else(|| self.err("bad number"))?;
            std::str::from_utf8(slice)
                .ok()
                .and_then(|n| n.parse().ok())
                .map(Value::Number)
                .ok_or_else(|| self.err("bad number"))
        }
    }
}

#[cfg(test)]
mod tests;
