//! Single-pass zero-DOM JSON byte parser for `wallpaper.json`.
//!
//! Parses valid manifests directly into [`Manifest`] without constructing an
//! intermediate `serde_json::Value` tree or formatting JSON pointers on the
//! happy path. Returns `None` on any syntax error, duplicate object key, or
//! validation error so [`Manifest::parse`] falls back to the DOM validator for
//! byte-exact `ManifestError` diagnostics and precedence.

use std::borrow::Cow;
use std::collections::BTreeMap;

use crate::{
    DEFAULT_IDLE_AFTER_S, MAX_PARAMS, MAX_VARIANTS, MIN_IDLE_AFTER_S, Manifest, Param, Still,
    Variant, is_hex_color, is_param_name, is_relative_path, is_slug, validate_string_text,
};

struct Scanner<'a> {
    bytes: &'a [u8],
    text: &'a str,
    pos: usize,
}

impl<'a> Scanner<'a> {
    fn new(text: &'a str) -> Self {
        Self { bytes: text.as_bytes(), text, pos: 0 }
    }

    #[inline]
    fn skip_ws(&mut self) {
        if let Some(tail) = self.bytes.get(self.pos..) {
            let mut n = 0usize;
            for &b in tail {
                if matches!(b, b' ' | b'\t' | b'\n' | b'\r') {
                    n = n.saturating_add(1);
                } else {
                    break;
                }
            }
            self.pos = self.pos.saturating_add(n);
        }
    }

    fn peek(&self) -> Option<u8> {
        self.bytes.get(self.pos).copied()
    }

    fn consume(&mut self, expected: u8) -> bool {
        if self.peek() == Some(expected) {
            self.pos = self.pos.saturating_add(1);
            true
        } else {
            false
        }
    }

    #[inline]
    fn read_str(&mut self) -> Option<Cow<'a, str>> {
        if !self.consume(b'"') {
            return None;
        }
        let start = self.pos;
        let tail = self.bytes.get(start..)?;
        for (offset, &b) in tail.iter().enumerate() {
            if b == b'"' {
                let end = start.saturating_add(offset);
                let slice = self.text.get(start..end)?;
                self.pos = end.saturating_add(1);
                return Some(Cow::Borrowed(slice));
            }
            if b == b'\\' {
                self.pos = start.saturating_add(offset);
                return self.read_escaped_str(start);
            }
            if b < 0x20 {
                return None;
            }
        }
        None
    }

    fn read_escaped_str(&mut self, start: usize) -> Option<Cow<'a, str>> {
        let prefix = self.text.get(start..self.pos)?;
        let mut out = String::with_capacity(prefix.len().saturating_add(16));
        out.push_str(prefix);
        let mut chunk_start = self.pos;
        while let Some(&b) = self.bytes.get(self.pos) {
            if b == b'"' {
                out.push_str(self.text.get(chunk_start..self.pos)?);
                self.pos = self.pos.saturating_add(1);
                return Some(Cow::Owned(out));
            }
            if b == b'\\' {
                out.push_str(self.text.get(chunk_start..self.pos)?);
                self.pos = self.pos.saturating_add(1);
                let esc = *self.bytes.get(self.pos)?;
                self.pos = self.pos.saturating_add(1);
                match esc {
                    b'"' => out.push('"'),
                    b'\\' => out.push('\\'),
                    b'/' => out.push('/'),
                    b'b' => out.push('\u{0008}'),
                    b'f' => out.push('\u{000C}'),
                    b'n' => out.push('\n'),
                    b'r' => out.push('\r'),
                    b't' => out.push('\t'),
                    b'u' => {
                        let code = self.read_hex4()?;
                        if (0xD800..=0xDBFF).contains(&code) {
                            if !self.consume(b'\\') || !self.consume(b'u') {
                                return None;
                            }
                            let low = self.read_hex4()?;
                            if !(0xDC00..=0xDFFF).contains(&low) {
                                return None;
                            }
                            let combined = 0x10000u32
                                .saturating_add(u32::from(code).saturating_sub(0xD800) << 10)
                                .saturating_add(u32::from(low).saturating_sub(0xDC00));
                            out.push(char::from_u32(combined)?);
                        } else {
                            out.push(char::from_u32(u32::from(code))?);
                        }
                    }
                    _ => return None,
                }
                chunk_start = self.pos;
                continue;
            }
            if b < 0x20 {
                return None;
            }
            self.pos = self.pos.saturating_add(1);
        }
        None
    }

    fn read_hex4(&mut self) -> Option<u16> {
        let mut val: u16 = 0;
        for _ in 0..4 {
            let b = *self.bytes.get(self.pos)?;
            self.pos = self.pos.saturating_add(1);
            let digit = match b {
                b'0'..=b'9' => b.saturating_sub(b'0'),
                b'a'..=b'f' => b.saturating_sub(b'a').saturating_add(10),
                b'A'..=b'F' => b.saturating_sub(b'A').saturating_add(10),
                _ => return None,
            };
            val = (val << 4) | u16::from(digit);
        }
        Some(val)
    }

    fn read_bool(&mut self) -> Option<bool> {
        if self.bytes.get(self.pos..self.pos.saturating_add(4)) == Some(b"true") {
            self.pos = self.pos.saturating_add(4);
            Some(true)
        } else if self.bytes.get(self.pos..self.pos.saturating_add(5)) == Some(b"false") {
            self.pos = self.pos.saturating_add(5);
            Some(false)
        } else {
            None
        }
    }

    /// Reads a JSON non-negative integer (rejecting fractional or exponent notation,
    /// matching `serde_json::Value::as_u64`).
    fn read_u64_strict(&mut self) -> Option<u64> {
        let start = self.pos;
        let first = *self.bytes.get(self.pos)?;
        if first == b'0' {
            self.pos = self.pos.saturating_add(1);
            if matches!(self.peek(), Some(b'0'..=b'9' | b'.' | b'e' | b'E')) {
                return None;
            }
            return Some(0);
        }
        if !first.is_ascii_digit() {
            return None;
        }
        let mut val: u64 = 0;
        while let Some(&b) = self.bytes.get(self.pos) {
            if b.is_ascii_digit() {
                val = val.checked_mul(10)?.checked_add(u64::from(b.saturating_sub(b'0')))?;
                self.pos = self.pos.saturating_add(1);
            } else {
                break;
            }
        }
        if self.pos == start || matches!(self.peek(), Some(b'.' | b'e' | b'E')) {
            return None;
        }
        Some(val)
    }

    fn read_f64(&mut self) -> Option<f64> {
        let start = self.pos;
        if self.peek() == Some(b'-') {
            self.pos = self.pos.saturating_add(1);
        }
        let int_first = *self.bytes.get(self.pos)?;
        if int_first == b'0' {
            self.pos = self.pos.saturating_add(1);
            if self.peek().is_some_and(|b| b.is_ascii_digit()) {
                return None;
            }
        } else if matches!(int_first, b'1'..=b'9') {
            self.pos = self.pos.saturating_add(1);
            while self.peek().is_some_and(|b| b.is_ascii_digit()) {
                self.pos = self.pos.saturating_add(1);
            }
        } else {
            return None;
        }
        let mut is_float = false;
        if self.peek() == Some(b'.') {
            is_float = true;
            self.pos = self.pos.saturating_add(1);
            let frac_start = self.pos;
            while self.peek().is_some_and(|b| b.is_ascii_digit()) {
                self.pos = self.pos.saturating_add(1);
            }
            if self.pos == frac_start {
                return None;
            }
        }
        if matches!(self.peek(), Some(b'e' | b'E')) {
            is_float = true;
            self.pos = self.pos.saturating_add(1);
            if matches!(self.peek(), Some(b'+' | b'-')) {
                self.pos = self.pos.saturating_add(1);
            }
            let exp_start = self.pos;
            while self.peek().is_some_and(|b| b.is_ascii_digit()) {
                self.pos = self.pos.saturating_add(1);
            }
            if self.pos == exp_start {
                return None;
            }
        }
        let slice = self.text.get(start..self.pos)?;
        if !is_float && slice.len() <= 15 {
            // Exact integer within f64's 53-bit significand: avoid full strtod.
            let neg = slice.as_bytes().first() == Some(&b'-');
            let digits = if neg { slice.get(1..)? } else { slice };
            let mut acc: u64 = 0;
            for &b in digits.as_bytes() {
                acc = acc.saturating_mul(10).saturating_add(u64::from(b.saturating_sub(b'0')));
            }
            #[allow(
                clippy::cast_precision_loss,
                reason = "up to 15 decimal digits (< 10^15 < 2^53) are exact in f64"
            )]
            let f = acc as f64;
            return Some(if neg { -f } else { f });
        }
        let n = slice.parse::<f64>().ok()?;
        n.is_finite().then_some(n)
    }

    fn read_checked_f32(&mut self, min: f64, max: f64) -> Option<f32> {
        let n = self.read_f64()?;
        validate_f32(n, min, max)
    }

    fn read_still(&mut self) -> Option<Still> {
        self.skip_ws();
        if !self.consume(b'{') {
            return None;
        }
        let mut seen: u8 = 0;
        let mut time: Option<f32> = None;
        let mut pointer: Option<[f32; 2]> = None;

        self.skip_ws();
        if !self.consume(b'}') {
            loop {
                self.skip_ws();
                let key = self.read_str()?;
                self.skip_ws();
                if !self.consume(b':') {
                    return None;
                }
                self.skip_ws();
                match key.as_ref() {
                    "time" => {
                        if seen & 1 != 0 {
                            return None;
                        }
                        seen |= 1;
                        time = Some(self.read_checked_f32(0.0, 1.0e6)?);
                    }
                    "pointer" => {
                        if seen & 2 != 0 {
                            return None;
                        }
                        seen |= 2;
                        if !self.consume(b'[') {
                            return None;
                        }
                        self.skip_ws();
                        let x = self.read_checked_f32(0.0, 1.0)?;
                        self.skip_ws();
                        if !self.consume(b',') {
                            return None;
                        }
                        self.skip_ws();
                        let y = self.read_checked_f32(0.0, 1.0)?;
                        self.skip_ws();
                        if !self.consume(b']') {
                            return None;
                        }
                        pointer = Some([x, y]);
                    }
                    _ => return None,
                }
                self.skip_ws();
                if self.consume(b',') {
                    continue;
                }
                if self.consume(b'}') {
                    break;
                }
                return None;
            }
        }

        Some(Still { time: time?, pointer: pointer? })
    }

    fn read_params(&mut self) -> Option<Vec<Param>> {
        self.skip_ws();
        if !self.consume(b'[') {
            return None;
        }
        let mut out: Vec<Param> = Vec::new();
        self.skip_ws();
        if self.consume(b']') {
            return Some(out);
        }
        loop {
            if out.len() >= MAX_PARAMS {
                return None;
            }
            self.skip_ws();
            if !self.consume(b'{') {
                return None;
            }
            let mut seen: u8 = 0;
            let mut name: Option<Cow<'a, str>> = None;
            let mut title: Option<Cow<'a, str>> = None;
            let mut min_raw: Option<f64> = None;
            let mut max_raw: Option<f64> = None;
            let mut default_raw: Option<f64> = None;

            self.skip_ws();
            if !self.consume(b'}') {
                loop {
                    self.skip_ws();
                    let key = self.read_str()?;
                    self.skip_ws();
                    if !self.consume(b':') {
                        return None;
                    }
                    self.skip_ws();
                    match key.as_ref() {
                        "name" => {
                            if seen & 1 != 0 {
                                return None;
                            }
                            seen |= 1;
                            let s = self.read_str()?;
                            if !is_param_name(&s) {
                                return None;
                            }
                            name = Some(s);
                        }
                        "title" => {
                            if seen & 2 != 0 {
                                return None;
                            }
                            seen |= 2;
                            let s = self.read_str()?;
                            if !validate_string_text(&s, 60) {
                                return None;
                            }
                            title = Some(s);
                        }
                        "default" => {
                            if seen & 4 != 0 {
                                return None;
                            }
                            seen |= 4;
                            default_raw = Some(self.read_f64()?);
                        }
                        "min" => {
                            if seen & 8 != 0 {
                                return None;
                            }
                            seen |= 8;
                            min_raw = Some(self.read_f64()?);
                        }
                        "max" => {
                            if seen & 16 != 0 {
                                return None;
                            }
                            seen |= 16;
                            max_raw = Some(self.read_f64()?);
                        }
                        _ => return None,
                    }
                    self.skip_ws();
                    if self.consume(b',') {
                        continue;
                    }
                    if self.consume(b'}') {
                        break;
                    }
                    return None;
                }
            }

            let name = name?;
            if out.iter().any(|p| p.name == name.as_ref()) {
                return None;
            }
            let wide = f64::from(f32::MAX);
            let min = validate_f32(min_raw?, -wide, wide)?;
            let max = validate_f32(max_raw?, f64::from(min), wide)?;
            let default = validate_f32(default_raw?, f64::from(min), f64::from(max))?;
            out.push(Param {
                name: name.into_owned(),
                title: title.map(Cow::into_owned),
                default,
                min,
                max,
            });

            self.skip_ws();
            if self.consume(b',') {
                continue;
            }
            if self.consume(b']') {
                break;
            }
            return None;
        }
        Some(out)
    }

    fn read_raw_variants(&mut self) -> Option<Vec<RawVariant<'a>>> {
        self.skip_ws();
        if !self.consume(b'[') {
            return None;
        }
        let mut out: Vec<RawVariant<'a>> = Vec::new();
        self.skip_ws();
        if self.consume(b']') {
            return Some(out);
        }
        loop {
            if out.len() >= MAX_VARIANTS {
                return None;
            }
            self.skip_ws();
            if !self.consume(b'{') {
                return None;
            }
            let mut seen: u8 = 0;
            let mut name: Option<Cow<'a, str>> = None;
            let mut accent: Option<Cow<'a, str>> = None;
            let mut params: Vec<(Cow<'a, str>, f64)> = Vec::new();
            let mut themes: Vec<String> = Vec::new();
            let mut still: Option<Still> = None;

            self.skip_ws();
            if !self.consume(b'}') {
                loop {
                    self.skip_ws();
                    let key = self.read_str()?;
                    self.skip_ws();
                    if !self.consume(b':') {
                        return None;
                    }
                    self.skip_ws();
                    match key.as_ref() {
                        "name" => {
                            if seen & 1 != 0 {
                                return None;
                            }
                            seen |= 1;
                            let s = self.read_str()?;
                            if !validate_string_text(&s, 60) {
                                return None;
                            }
                            name = Some(s);
                        }
                        "accent" => {
                            if seen & 2 != 0 {
                                return None;
                            }
                            seen |= 2;
                            let s = self.read_str()?;
                            if !is_hex_color(&s) {
                                return None;
                            }
                            accent = Some(s);
                        }
                        "params" => {
                            if seen & 4 != 0 {
                                return None;
                            }
                            seen |= 4;
                            if !self.consume(b'{') {
                                return None;
                            }
                            self.skip_ws();
                            if !self.consume(b'}') {
                                loop {
                                    self.skip_ws();
                                    let pkey = self.read_str()?;
                                    if params.iter().any(|(k, _)| k.as_ref() == pkey.as_ref()) {
                                        return None;
                                    }
                                    self.skip_ws();
                                    if !self.consume(b':') {
                                        return None;
                                    }
                                    self.skip_ws();
                                    let val = self.read_f64()?;
                                    params.push((pkey, val));
                                    self.skip_ws();
                                    if self.consume(b',') {
                                        continue;
                                    }
                                    if self.consume(b'}') {
                                        break;
                                    }
                                    return None;
                                }
                            }
                        }
                        "themes" => {
                            if seen & 8 != 0 {
                                return None;
                            }
                            seen |= 8;
                            if !self.consume(b'[') {
                                return None;
                            }
                            self.skip_ws();
                            if self.consume(b']') {
                                return None;
                            }
                            loop {
                                self.skip_ws();
                                let theme = self.read_str()?;
                                let theme_str = match theme.as_ref() {
                                    "dark" => "dark",
                                    "light" => "light",
                                    _ => return None,
                                };
                                if themes.iter().any(|t| t == theme_str) {
                                    return None;
                                }
                                themes.push(theme_str.to_owned());
                                self.skip_ws();
                                if self.consume(b',') {
                                    continue;
                                }
                                if self.consume(b']') {
                                    break;
                                }
                                return None;
                            }
                        }
                        "still" => {
                            if seen & 16 != 0 {
                                return None;
                            }
                            seen |= 16;
                            still = Some(self.read_still()?);
                        }
                        _ => return None,
                    }
                    self.skip_ws();
                    if self.consume(b',') {
                        continue;
                    }
                    if self.consume(b'}') {
                        break;
                    }
                    return None;
                }
            }

            let name = name?;
            if out.iter().any(|v| v.name.as_ref() == name.as_ref()) {
                return None;
            }
            out.push(RawVariant { name, accent, params, themes, still });

            self.skip_ws();
            if self.consume(b',') {
                continue;
            }
            if self.consume(b']') {
                break;
            }
            return None;
        }
        Some(out)
    }
}

struct RawVariant<'a> {
    name: Cow<'a, str>,
    accent: Option<Cow<'a, str>>,
    params: Vec<(Cow<'a, str>, f64)>,
    themes: Vec<String>,
    still: Option<Still>,
}

fn validate_f32(n: f64, min: f64, max: f64) -> Option<f32> {
    #[allow(
        clippy::cast_possible_truncation,
        reason = "values are stored as f32; an n past the f32 range rounds to infinity and fails the check below"
    )]
    let stored = n as f32;
    let at_f32 = f64::from(stored);
    if !n.is_finite() || !stored.is_finite() || at_f32 < min || at_f32 > max {
        return None;
    }
    Some(stored)
}

pub(crate) fn try_parse(json: &[u8]) -> Option<Manifest> {
    let text = std::str::from_utf8(json).ok()?;
    let mut s = Scanner::new(text);
    s.skip_ws();
    if !s.consume(b'{') {
        return None;
    }

    let mut seen: u16 = 0;
    let mut id: Option<Cow<'_, str>> = None;
    let mut name: Option<Cow<'_, str>> = None;
    let mut description: Option<Cow<'_, str>> = None;
    let mut shader: Option<Cow<'_, str>> = None;
    let mut scene: Option<Cow<'_, str>> = None;
    let mut lottie: Option<Cow<'_, str>> = None;
    let mut pack: Option<Cow<'_, str>> = None;
    let mut fps: Option<u32> = None;
    let mut scale: Option<f32> = None;
    let mut interactive: Option<bool> = None;
    let mut agents: bool = false;
    let mut idle_after: f32 = DEFAULT_IDLE_AFTER_S;
    let mut params: Vec<Param> = Vec::new();
    let mut still: Option<Still> = None;
    let mut raw_variants: Option<Vec<RawVariant<'_>>> = None;

    s.skip_ws();
    if !s.consume(b'}') {
        loop {
            s.skip_ws();
            let key = s.read_str()?;
            s.skip_ws();
            if !s.consume(b':') {
                return None;
            }
            s.skip_ws();
            let bit: u16 = match key.as_ref() {
                "id" => 1 << 0,
                "name" => 1 << 1,
                "description" => 1 << 2,
                "shader" => 1 << 3,
                "scene" => 1 << 4,
                "lottie" => 1 << 5,
                "pack" => 1 << 6,
                "fps" => 1 << 7,
                "scale" => 1 << 8,
                "interactive" => 1 << 9,
                "agents" => 1 << 10,
                "idle_after" => 1 << 11,
                "params" => 1 << 12,
                "still" => 1 << 13,
                "variants" => 1 << 14,
                _ => return None,
            };
            if seen & bit != 0 {
                return None;
            }
            seen |= bit;

            match key.as_ref() {
                "id" => {
                    let v = s.read_str()?;
                    if !is_slug(&v) {
                        return None;
                    }
                    id = Some(v);
                }
                "name" => {
                    let v = s.read_str()?;
                    if !validate_string_text(&v, 60) {
                        return None;
                    }
                    name = Some(v);
                }
                "description" => {
                    let v = s.read_str()?;
                    if !validate_string_text(&v, 300) {
                        return None;
                    }
                    description = Some(v);
                }
                "shader" => {
                    let v = s.read_str()?;
                    if !is_relative_path(&v) || !v.ends_with(".wgsl") {
                        return None;
                    }
                    shader = Some(v);
                }
                "scene" => {
                    let v = s.read_str()?;
                    if !is_relative_path(&v) || !v.ends_with(".json") {
                        return None;
                    }
                    scene = Some(v);
                }
                "lottie" => {
                    let v = s.read_str()?;
                    if !is_relative_path(&v) || !v.ends_with(".json") {
                        return None;
                    }
                    lottie = Some(v);
                }
                "pack" => {
                    let v = s.read_str()?;
                    if !validate_string_text(&v, 40) {
                        return None;
                    }
                    pack = Some(v);
                }
                "fps" => {
                    let n = s.read_u64_strict()?;
                    if !(1..=60).contains(&n) {
                        return None;
                    }
                    fps = Some(u32::try_from(n).ok()?);
                }
                "scale" => {
                    scale = Some(s.read_checked_f32(0.25, 1.0)?);
                }
                "interactive" => {
                    interactive = Some(s.read_bool()?);
                }
                "agents" => {
                    agents = s.read_bool()?;
                }
                "idle_after" => {
                    idle_after = s.read_checked_f32(
                        f64::from(MIN_IDLE_AFTER_S),
                        f64::from(DEFAULT_IDLE_AFTER_S),
                    )?;
                }
                "params" => {
                    params = s.read_params()?;
                }
                "still" => {
                    still = Some(s.read_still()?);
                }
                "variants" => {
                    raw_variants = Some(s.read_raw_variants()?);
                }
                _ => return None,
            }

            s.skip_ws();
            if s.consume(b',') {
                continue;
            }
            if s.consume(b'}') {
                break;
            }
            return None;
        }
    }

    s.skip_ws();
    if s.pos != s.bytes.len() {
        return None;
    }

    let source_count = usize::from(shader.is_some())
        .saturating_add(usize::from(scene.is_some()))
        .saturating_add(usize::from(lottie.is_some()));
    if source_count != 1 {
        return None;
    }

    let variants = match raw_variants {
        None => Vec::new(),
        Some(raw_list) => {
            let mut out = Vec::with_capacity(raw_list.len());
            for rv in raw_list {
                let mut values = BTreeMap::new();
                for (pkey, val) in rv.params {
                    let param = params.iter().find(|p| p.name == pkey.as_ref())?;
                    let n = validate_f32(val, f64::from(param.min), f64::from(param.max))?;
                    values.insert(pkey.into_owned(), n);
                }
                out.push(Variant {
                    name: rv.name.into_owned(),
                    accent: rv.accent.map(Cow::into_owned),
                    params: values,
                    themes: rv.themes,
                    still: rv.still,
                });
            }
            out
        }
    };

    Some(Manifest {
        id: id?.into_owned(),
        name: name?.into_owned(),
        description: description?.into_owned(),
        shader: shader.map(Cow::into_owned).unwrap_or_default(),
        scene: scene.map(Cow::into_owned),
        lottie: lottie.map(Cow::into_owned),
        pack: pack.map(Cow::into_owned),
        fps: fps?,
        scale: scale?,
        interactive: interactive?,
        agents,
        idle_after,
        params,
        still: still?,
        variants,
    })
}
