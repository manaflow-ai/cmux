//! `wallpaper.json` (plans/cmux-next/live-wallpapers.md, "The manifest").
//!
//! Strict: an unknown key is an error, so a misspelt key never silently falls
//! back. Every error names the value it is about with a JSON pointer.

// The crash ratchet keeps this crate at zero production panics
// (plans/cmux-next/crash-elimination.md section 6), as in cmux-wallpaper.
#![cfg_attr(
    not(test),
    deny(
        clippy::unwrap_used,
        clippy::expect_used,
        clippy::panic,
        clippy::unreachable,
        clippy::todo,
        clippy::unimplemented,
        clippy::exit,
        clippy::indexing_slicing
    )
)]

mod fast_parse;

#[cfg(test)]
use serde_json::json;
use serde_json::{Map, Number, Value};
use std::collections::BTreeMap;
use std::fmt;

/// The largest WGSL shader program accepted (`program::MAX_SOURCE_BYTES` in
/// `cmux-wallpaper`, available here without the `naga` shader compiler).
pub const MAX_SOURCE_BYTES: usize = 64 * 1024;

/// At most this many params (two `vec4<f32>` in `Frame.params`).
pub const MAX_PARAMS: usize = 8;
/// At most this many variants.
pub const MAX_VARIANTS: usize = 16;
/// The longest id.
pub const MAX_ID_LEN: usize = 48;
/// The largest `wallpaper.json` read.
pub const MAX_MANIFEST_BYTES: usize = 16 * 1024;
/// `idle_after` when the manifest has none: the scheduler's `IDLE_AFTER_S`.
pub const DEFAULT_IDLE_AFTER_S: f32 = 20.0;
/// The shortest `idle_after`.
pub const MIN_IDLE_AFTER_S: f32 = 1.0;

/// One float the program reads from `frame.params` (in manifest order).
#[derive(Clone, Debug, PartialEq)]
pub struct Param {
    pub name: String,
    pub title: Option<String>,
    pub default: f32,
    pub min: f32,
    pub max: f32,
}

/// The time and pointer a still uses when the caller gives none.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Still {
    /// Seconds since shown.
    pub time: f32,
    /// Fractions of the size, top left origin.
    pub pointer: [f32; 2],
}

/// A named look: an accent, param values, and the themes it is shown in.
#[derive(Clone, Debug, PartialEq)]
pub struct Variant {
    pub name: String,
    /// `#RRGGBB`, sRGB.
    pub accent: Option<String>,
    /// Param name to value; every name is a declared param, every value in its range.
    pub params: BTreeMap<String, f32>,
    /// `"dark"` and/or `"light"`; empty means both.
    pub themes: Vec<String>,
    /// This variant's own still; none means the manifest's.
    pub still: Option<Still>,
}

/// A checked `wallpaper.json`.
#[derive(Clone, Debug, PartialEq)]
pub struct Manifest {
    pub id: String,
    pub name: String,
    pub description: String,
    /// The program, relative to the wallpaper's folder; empty for a scene
    /// (`scene` or `lottie` is set instead: plans/cmux-next/motion-scenes.md).
    pub shader: String,
    /// A motion scene (`scene.json`), drawn by the first-party scene engine.
    pub scene: Option<String>,
    /// A Lottie file, translated to a scene when the wallpaper loads.
    pub lottie: Option<String>,
    /// The pack it belongs to in the picker ("Blueprint Gradient"), if any.
    pub pack: Option<String>,
    /// The program's own frame cap, 1..=60.
    pub fps: u32,
    /// The backing scale it renders at, 0.25..=1.
    pub scale: f32,
    /// Whether pointer motion wakes it.
    pub interactive: bool,
    /// Whether agent activity wakes it (`agents`, default false): the program
    /// reads `Frame.activity`.
    pub agents: bool,
    /// Seconds of nothing before it holds (`idle_after`, 1..=20, default 20):
    /// a wallpaper with no motion of its own holds soon after the pointer stops.
    pub idle_after: f32,
    pub params: Vec<Param>,
    pub still: Still,
    pub variants: Vec<Variant>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ManifestErrorKind {
    /// Not JSON, or larger than [`MAX_MANIFEST_BYTES`].
    NotJson,
    /// A required key is absent.
    Missing,
    /// A key the spec does not define.
    UnknownKey,
    /// The value has the wrong JSON type.
    WrongType,
    /// A number outside its range, or an array or string of the wrong length.
    OutOfRange,
    /// A string that does not have the required form (id slug, path, color).
    BadFormat,
    /// A name used twice.
    Duplicate,
}

/// Why a manifest was refused, at `pointer` (RFC 6901, `""` is the document).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ManifestError {
    pub kind: ManifestErrorKind,
    pub pointer: String,
    pub message: String,
}

impl fmt::Display for ManifestError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        if self.pointer.is_empty() {
            write!(f, "{}", self.message)
        } else {
            write!(f, "{}: {}", self.pointer, self.message)
        }
    }
}

impl std::error::Error for ManifestError {}

#[doc(hidden)]
pub fn err(
    kind: ManifestErrorKind,
    pointer: impl Into<String>,
    message: impl Into<String>,
) -> ManifestError {
    ManifestError { kind, pointer: pointer.into(), message: message.into() }
}

#[doc(hidden)]
pub type Result<T> = std::result::Result<T, ManifestError>;

#[doc(hidden)]
pub fn escape(key: &str) -> String {
    if !key.as_bytes().iter().any(|&b| b == b'~' || b == b'/') {
        return key.to_owned();
    }
    let mut out = String::with_capacity(key.len().saturating_add(4));
    let mut chunk_start = 0;
    for (i, &b) in key.as_bytes().iter().enumerate() {
        let replacement = match b {
            b'~' => "~0",
            b'/' => "~1",
            _ => continue,
        };
        if let Some(chunk) = key.get(chunk_start..i) {
            out.push_str(chunk);
        }
        out.push_str(replacement);
        chunk_start = i.saturating_add(1);
    }
    if let Some(tail) = key.get(chunk_start..) {
        out.push_str(tail);
    }
    out
}

#[doc(hidden)]
pub fn object<'a>(v: &'a Value, at: &str) -> Result<&'a Map<String, Value>> {
    v.as_object().ok_or_else(|| err(ManifestErrorKind::WrongType, at, "must be an object"))
}

fn object_lazy(v: &Value, at: impl FnOnce() -> String) -> Result<&Map<String, Value>> {
    v.as_object().ok_or_else(|| err(ManifestErrorKind::WrongType, at(), "must be an object"))
}

#[doc(hidden)]
pub fn only_keys(o: &Map<String, Value>, at: &str, allowed: &[&str]) -> Result<()> {
    match o.keys().find(|k| !allowed.contains(&k.as_str())) {
        Some(k) => Err(err(
            ManifestErrorKind::UnknownKey,
            format!("{at}/{}", escape(k)),
            format!("unknown key {k:?}"),
        )),
        None => Ok(()),
    }
}

fn only_keys_lazy(
    o: &Map<String, Value>,
    at: impl FnOnce() -> String,
    allowed: &[&str],
) -> Result<()> {
    match o.keys().find(|k| !allowed.contains(&k.as_str())) {
        Some(k) => Err(err(
            ManifestErrorKind::UnknownKey,
            format!("{}/{}", at(), escape(k)),
            format!("unknown key {k:?}"),
        )),
        None => Ok(()),
    }
}

#[doc(hidden)]
pub fn required<'a>(o: &'a Map<String, Value>, at: &str, key: &str) -> Result<&'a Value> {
    o.get(key).ok_or_else(|| err(ManifestErrorKind::Missing, at, format!("{key} is required")))
}

fn required_lazy<'a>(
    o: &'a Map<String, Value>,
    at: impl FnOnce() -> String,
    key: &str,
) -> Result<&'a Value> {
    o.get(key).ok_or_else(|| err(ManifestErrorKind::Missing, at(), format!("{key} is required")))
}

pub(crate) fn validate_string_text(s: &str, max_chars: usize) -> bool {
    if s.is_ascii() {
        let len = s.len();
        len > 0 && len <= max_chars && !s.as_bytes().iter().any(u8::is_ascii_control)
    } else {
        let mut count = 0usize;
        for c in s.chars() {
            if c.is_control() {
                return false;
            }
            count = count.saturating_add(1);
            if count > max_chars {
                return false;
            }
        }
        count > 0
    }
}

fn string_lazy(v: &Value, at: impl FnOnce() -> String, max_chars: usize) -> Result<String> {
    let Some(s) = v.as_str() else {
        return Err(err(ManifestErrorKind::WrongType, at(), "must be a string"));
    };
    if s.is_ascii() {
        let len = s.len();
        if len == 0 || len > max_chars {
            return Err(err(
                ManifestErrorKind::OutOfRange,
                at(),
                format!("must be 1 to {max_chars} characters"),
            ));
        }
        if s.as_bytes().iter().any(u8::is_ascii_control) {
            return Err(err(
                ManifestErrorKind::BadFormat,
                at(),
                "must not contain control characters",
            ));
        }
        return Ok(s.to_owned());
    }
    let mut n = 0usize;
    let mut has_control = false;
    for c in s.chars() {
        n = n.saturating_add(1);
        if n > max_chars {
            break;
        }
        has_control |= c.is_control();
    }
    if n == 0 || n > max_chars {
        return Err(err(
            ManifestErrorKind::OutOfRange,
            at(),
            format!("must be 1 to {max_chars} characters"),
        ));
    }
    if has_control {
        return Err(err(ManifestErrorKind::BadFormat, at(), "must not contain control characters"));
    }
    Ok(s.to_owned())
}

#[doc(hidden)]
pub fn string(v: &Value, at: &str, max_chars: usize) -> Result<String> {
    string_lazy(v, || at.to_owned(), max_chars)
}

fn number_lazy(v: &Value, at: impl FnOnce() -> String, min: f64, max: f64) -> Result<f32> {
    let Some(n) = v.as_f64() else {
        return Err(err(ManifestErrorKind::WrongType, at(), "must be a number"));
    };
    // Compare at the precision the value is stored in: a param's `min` of 0.1 is kept as
    // 0.1f32 (0.10000000149...), so a `default` or variant value of 0.1 must compare as
    // 0.1f32 too, or a valid endpoint reads as out of range.
    #[allow(
        clippy::cast_possible_truncation,
        reason = "values are stored as f32; an n past the f32 range rounds to infinity and fails the check below"
    )]
    let stored = n as f32;
    let at_f32 = f64::from(stored);
    if !n.is_finite() || !stored.is_finite() || at_f32 < min || at_f32 > max {
        return Err(err(
            ManifestErrorKind::OutOfRange,
            at(),
            format!("must be within {min} to {max}"),
        ));
    }
    Ok(stored)
}

#[doc(hidden)]
pub fn number(v: &Value, at: &str, min: f64, max: f64) -> Result<f32> {
    number_lazy(v, || at.to_owned(), min, max)
}

pub(crate) fn is_slug(s: &str) -> bool {
    let bytes = s.as_bytes();
    let Some(&first) = bytes.first() else {
        return false;
    };
    if bytes.len() > MAX_ID_LEN || !first.is_ascii_lowercase() {
        return false;
    }
    let mut prev_dash = false;
    for &b in bytes.get(1..).unwrap_or_default() {
        if b == b'-' {
            if prev_dash {
                return false;
            }
            prev_dash = true;
        } else if b.is_ascii_lowercase() || b.is_ascii_digit() {
            prev_dash = false;
        } else {
            return false;
        }
    }
    !prev_dash
}

pub(crate) fn is_param_name(s: &str) -> bool {
    let bytes = s.as_bytes();
    bytes.len() <= 32
        && bytes.first().is_some_and(u8::is_ascii_lowercase)
        && bytes
            .get(1..)
            .unwrap_or_default()
            .iter()
            .all(|b| b.is_ascii_alphanumeric() || *b == b'_')
}

/// A relative path inside the folder: no leading `/`, no `..`, no backslash.
#[doc(hidden)]
pub fn is_relative_path(s: &str) -> bool {
    let bytes = s.as_bytes();
    if bytes.is_empty() || bytes.len() > 256 || bytes.first() == Some(&b'/') {
        return false;
    }
    let mut seg_start = 0usize;
    for (i, &b) in bytes.iter().enumerate() {
        if b == b'/' {
            let seg = bytes.get(seg_start..i).unwrap_or_default();
            if seg.is_empty() || seg == b"." || seg == b".." {
                return false;
            }
            seg_start = i.saturating_add(1);
        } else if !(b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'-' | b'@')) {
            return false;
        }
    }
    let tail = bytes.get(seg_start..).unwrap_or_default();
    !tail.is_empty() && tail != b"." && tail != b".."
}

pub(crate) fn is_hex_color(s: &str) -> bool {
    let bytes = s.as_bytes();
    bytes.len() == 7
        && bytes.first() == Some(&b'#')
        && bytes.get(1..).unwrap_or_default().iter().all(u8::is_ascii_hexdigit)
}

#[inline]
fn f32_to_value(v: f32) -> Value {
    Number::from_f64(f64::from(v)).map_or(Value::Null, Value::Number)
}

#[inline]
fn still_to_value(s: Still) -> Value {
    let mut m = Map::new();
    m.insert("time".to_owned(), f32_to_value(s.time));
    m.insert(
        "pointer".to_owned(),
        Value::Array(vec![f32_to_value(s.pointer[0]), f32_to_value(s.pointer[1])]),
    );
    Value::Object(m)
}

impl Manifest {
    /// Parses and checks `wallpaper.json`'s bytes.
    pub fn parse(json: &[u8]) -> Result<Self> {
        if json.len() > MAX_MANIFEST_BYTES {
            return Err(err(
                ManifestErrorKind::NotJson,
                "",
                format!("wallpaper.json is larger than {} KiB", MAX_MANIFEST_BYTES / 1024),
            ));
        }
        if let Some(manifest) = fast_parse::try_parse(json) {
            return Ok(manifest);
        }
        let v: Value = serde_json::from_slice(json)
            .map_err(|e| err(ManifestErrorKind::NotJson, "", format!("not JSON: {e}")))?;
        Self::from_value(&v)
    }

    /// Checks a parsed `wallpaper.json`.
    pub fn from_value(v: &Value) -> Result<Self> {
        let o = object(v, "")?;
        only_keys(
            o,
            "",
            &[
                "id",
                "name",
                "description",
                "shader",
                "scene",
                "lottie",
                "pack",
                "fps",
                "scale",
                "interactive",
                "agents",
                "idle_after",
                "params",
                "still",
                "variants",
            ],
        )?;
        let id_v = required(o, "", "id")?;
        let id = id_v
            .as_str()
            .ok_or_else(|| err(ManifestErrorKind::WrongType, "/id", "must be a string"))?;
        if !is_slug(id) {
            return Err(err(
                ManifestErrorKind::BadFormat,
                "/id",
                format!(
                    "{id:?} is not a slug: lowercase letters, digits and single dashes, starting with a letter, at most {MAX_ID_LEN}"
                ),
            ));
        }
        let name = string(required(o, "", "name")?, "/name", 60)?;
        let description = string(required(o, "", "description")?, "/description", 300)?;
        let source_path = |key: &str, at: &str, ext: &str| -> Result<Option<String>> {
            let Some(v) = o.get(key) else { return Ok(None) };
            let path = v
                .as_str()
                .ok_or_else(|| err(ManifestErrorKind::WrongType, at, "must be a string"))?;
            if !is_relative_path(path) || !path.ends_with(ext) {
                return Err(err(
                    ManifestErrorKind::BadFormat,
                    at,
                    format!("{path:?} must be a {ext} file inside the wallpaper's folder"),
                ));
            }
            Ok(Some(path.to_owned()))
        };
        let shader = source_path("shader", "/shader", ".wgsl")?;
        let scene = source_path("scene", "/scene", ".json")?;
        let lottie = source_path("lottie", "/lottie", ".json")?;
        match usize::from(shader.is_some())
            .saturating_add(usize::from(scene.is_some()))
            .saturating_add(usize::from(lottie.is_some()))
        {
            0 => {
                return Err(err(
                    ManifestErrorKind::Missing,
                    "",
                    "shader is required (or scene, or lottie)",
                ));
            }
            1 => {}
            _ => {
                return Err(err(
                    ManifestErrorKind::Duplicate,
                    "",
                    "name only one of shader, scene and lottie",
                ));
            }
        }
        let pack = match o.get("pack") {
            None => None,
            Some(p) => Some(string(p, "/pack", 40)?),
        };
        let fps_v = required(o, "", "fps")?;
        let fps = fps_v
            .as_u64()
            .ok_or_else(|| err(ManifestErrorKind::WrongType, "/fps", "must be a whole number"))?;
        if !(1..=60).contains(&fps) {
            return Err(err(ManifestErrorKind::OutOfRange, "/fps", "must be within 1 to 60"));
        }
        let scale = number(required(o, "", "scale")?, "/scale", 0.25, 1.0)?;
        let interactive = required(o, "", "interactive")?.as_bool().ok_or_else(|| {
            err(ManifestErrorKind::WrongType, "/interactive", "must be true or false")
        })?;
        let agents = match o.get("agents") {
            None => false,
            Some(a) => a.as_bool().ok_or_else(|| {
                err(ManifestErrorKind::WrongType, "/agents", "must be true or false")
            })?,
        };
        let idle_after = match o.get("idle_after") {
            None => DEFAULT_IDLE_AFTER_S,
            Some(n) => number(
                n,
                "/idle_after",
                f64::from(MIN_IDLE_AFTER_S),
                f64::from(DEFAULT_IDLE_AFTER_S),
            )?,
        };
        let params = match o.get("params") {
            None => Vec::new(),
            Some(p) => parse_params(p)?,
        };
        let still = parse_still_lazy(required(o, "", "still")?, || "/still".to_owned())?;
        let variants = match o.get("variants") {
            None => Vec::new(),
            Some(p) => parse_variants(p, &params)?,
        };
        Ok(Self {
            id: id.to_owned(),
            name,
            description,
            shader: shader.unwrap_or_default(),
            scene,
            lottie,
            pack,
            fps: u32::try_from(fps).unwrap_or(30),
            scale,
            interactive,
            agents,
            idle_after,
            params,
            still,
            variants,
        })
    }

    /// The params' values in manifest order, padded with 0 to 8: the default,
    /// or the override of the same name. An unknown name is ignored; a value
    /// is clamped to the param's range.
    pub fn param_values(&self, overrides: &BTreeMap<String, f32>) -> [f32; MAX_PARAMS] {
        let mut out = [0.0; MAX_PARAMS];
        for (slot, p) in out.iter_mut().zip(&self.params) {
            let v = overrides.get(&p.name).copied().filter(|v| v.is_finite()).unwrap_or(p.default);
            *slot = v.clamp(p.min, p.max);
        }
        out
    }

    /// The manifest as JSON with every optional key filled in: the shape the
    /// app reads (`cmux_wallpaper_validate_manifest`).
    pub fn to_json(&self) -> Value {
        let mut o = self.to_json_common();
        // Only the source that applies, and no null: the parser refuses both.
        let (src_key, src_val) = match (&self.scene, &self.lottie) {
            (Some(s), _) => ("scene", s.as_str()),
            (None, Some(l)) => ("lottie", l.as_str()),
            (None, None) => ("shader", self.shader.as_str()),
        };
        o.insert(src_key.to_owned(), Value::String(src_val.to_owned()));
        if let Some(p) = &self.pack {
            o.insert("pack".to_owned(), Value::String(p.clone()));
        }
        Value::Object(o)
    }

    fn to_json_common(&self) -> Map<String, Value> {
        let mut o = Map::new();
        o.insert("id".to_owned(), Value::String(self.id.clone()));
        o.insert("name".to_owned(), Value::String(self.name.clone()));
        o.insert("description".to_owned(), Value::String(self.description.clone()));
        o.insert("fps".to_owned(), Value::Number(Number::from(self.fps)));
        o.insert("scale".to_owned(), f32_to_value(self.scale));
        o.insert("interactive".to_owned(), Value::Bool(self.interactive));
        o.insert("agents".to_owned(), Value::Bool(self.agents));
        o.insert("idle_after".to_owned(), f32_to_value(self.idle_after));

        let mut params = Vec::with_capacity(self.params.len());
        for p in &self.params {
            let mut pm = Map::new();
            pm.insert("name".to_owned(), Value::String(p.name.clone()));
            pm.insert(
                "title".to_owned(),
                Value::String(p.title.as_deref().unwrap_or(&p.name).to_owned()),
            );
            pm.insert("default".to_owned(), f32_to_value(p.default));
            pm.insert("min".to_owned(), f32_to_value(p.min));
            pm.insert("max".to_owned(), f32_to_value(p.max));
            params.push(Value::Object(pm));
        }
        o.insert("params".to_owned(), Value::Array(params));
        o.insert("still".to_owned(), still_to_value(self.still));

        let mut variants = Vec::with_capacity(self.variants.len());
        for v in &self.variants {
            let mut out = Map::new();
            out.insert("name".to_owned(), Value::String(v.name.clone()));
            let mut vp = Map::new();
            for (k, &val) in &v.params {
                vp.insert(k.clone(), f32_to_value(val));
            }
            out.insert("params".to_owned(), Value::Object(vp));
            let themes = if v.themes.is_empty() {
                vec![Value::String("dark".to_owned()), Value::String("light".to_owned())]
            } else {
                v.themes.iter().map(|t| Value::String(t.clone())).collect()
            };
            out.insert("themes".to_owned(), Value::Array(themes));
            // An absent key, not null: the parser refuses null.
            if let Some(a) = &v.accent {
                out.insert("accent".to_owned(), Value::String(a.clone()));
            }
            if let Some(s) = v.still {
                out.insert("still".to_owned(), still_to_value(s));
            }
            variants.push(Value::Object(out));
        }
        o.insert("variants".to_owned(), Value::Array(variants));
        o
    }
}

fn parse_params(v: &Value) -> Result<Vec<Param>> {
    let items = v
        .as_array()
        .ok_or_else(|| err(ManifestErrorKind::WrongType, "/params", "must be an array"))?;
    if items.len() > MAX_PARAMS {
        return Err(err(
            ManifestErrorKind::OutOfRange,
            "/params",
            format!("at most {MAX_PARAMS} params"),
        ));
    }
    let mut out: Vec<Param> = Vec::with_capacity(items.len());
    for (i, item) in items.iter().enumerate() {
        let o = object_lazy(item, || format!("/params/{i}"))?;
        only_keys_lazy(o, || format!("/params/{i}"), &["name", "title", "default", "min", "max"])?;
        let name =
            required_lazy(o, || format!("/params/{i}"), "name")?.as_str().ok_or_else(|| {
                err(ManifestErrorKind::WrongType, format!("/params/{i}/name"), "must be a string")
            })?;
        if !is_param_name(name) {
            return Err(err(
                ManifestErrorKind::BadFormat,
                format!("/params/{i}/name"),
                format!(
                    "{name:?} must start with a lowercase letter and use letters, digits and _ (at most 32)"
                ),
            ));
        }
        if out.iter().any(|p| p.name == name) {
            return Err(err(
                ManifestErrorKind::Duplicate,
                format!("/params/{i}/name"),
                format!("{name} is declared twice"),
            ));
        }
        let title = match o.get("title") {
            None => None,
            Some(t) => Some(string_lazy(t, || format!("/params/{i}/title"), 60)?),
        };
        let wide = f64::from(f32::MAX);
        let min = number_lazy(
            required_lazy(o, || format!("/params/{i}"), "min")?,
            || format!("/params/{i}/min"),
            -wide,
            wide,
        )?;
        let max = number_lazy(
            required_lazy(o, || format!("/params/{i}"), "max")?,
            || format!("/params/{i}/max"),
            f64::from(min),
            wide,
        )?;
        let default = number_lazy(
            required_lazy(o, || format!("/params/{i}"), "default")?,
            || format!("/params/{i}/default"),
            f64::from(min),
            f64::from(max),
        )?;
        out.push(Param { name: name.to_owned(), title, default, min, max });
    }
    Ok(out)
}

fn parse_still_lazy(v: &Value, at: impl Fn() -> String) -> Result<Still> {
    let o = object_lazy(v, &at)?;
    only_keys_lazy(o, &at, &["time", "pointer"])?;
    let time =
        number_lazy(required_lazy(o, &at, "time")?, || format!("{}/time", at()), 0.0, 1.0e6)?;
    let p = required_lazy(o, &at, "pointer")?.as_array().ok_or_else(|| {
        err(ManifestErrorKind::WrongType, format!("{}/pointer", at()), "must be [x, y]")
    })?;
    let [x, y] = p.as_slice() else {
        return Err(err(
            ManifestErrorKind::OutOfRange,
            format!("{}/pointer", at()),
            "must be [x, y]",
        ));
    };
    let x = number_lazy(x, || format!("{}/pointer/0", at()), 0.0, 1.0)?;
    let y = number_lazy(y, || format!("{}/pointer/1", at()), 0.0, 1.0)?;
    Ok(Still { time, pointer: [x, y] })
}

fn parse_variants(v: &Value, params: &[Param]) -> Result<Vec<Variant>> {
    let items = v
        .as_array()
        .ok_or_else(|| err(ManifestErrorKind::WrongType, "/variants", "must be an array"))?;
    if items.len() > MAX_VARIANTS {
        return Err(err(
            ManifestErrorKind::OutOfRange,
            "/variants",
            format!("at most {MAX_VARIANTS} variants"),
        ));
    }
    let mut out: Vec<Variant> = Vec::with_capacity(items.len());
    for (i, item) in items.iter().enumerate() {
        let o = object_lazy(item, || format!("/variants/{i}"))?;
        only_keys_lazy(
            o,
            || format!("/variants/{i}"),
            &["name", "accent", "params", "themes", "still"],
        )?;
        let name = string_lazy(
            required_lazy(o, || format!("/variants/{i}"), "name")?,
            || format!("/variants/{i}/name"),
            60,
        )?;
        if out.iter().any(|v| v.name == name) {
            return Err(err(
                ManifestErrorKind::Duplicate,
                format!("/variants/{i}/name"),
                format!("{name} is declared twice"),
            ));
        }
        let accent = match o.get("accent") {
            None => None,
            Some(a) => {
                let s = a.as_str().filter(|s| is_hex_color(s)).ok_or_else(|| {
                    err(
                        ManifestErrorKind::BadFormat,
                        format!("/variants/{i}/accent"),
                        "must be #RRGGBB",
                    )
                })?;
                Some(s.to_owned())
            }
        };
        let mut values = BTreeMap::new();
        if let Some(p) = o.get("params") {
            for (key, value) in object_lazy(p, || format!("/variants/{i}/params"))? {
                let Some(param) = params.iter().find(|p| &p.name == key) else {
                    return Err(err(
                        ManifestErrorKind::UnknownKey,
                        format!("/variants/{i}/params/{}", escape(key)),
                        format!("{key} is not a declared param"),
                    ));
                };
                let n = number_lazy(
                    value,
                    || format!("/variants/{i}/params/{}", escape(key)),
                    f64::from(param.min),
                    f64::from(param.max),
                )?;
                values.insert(key.clone(), n);
            }
        }
        let mut themes: Vec<String> = Vec::new();
        if let Some(t) = o.get("themes") {
            let list = t.as_array().ok_or_else(|| {
                err(
                    ManifestErrorKind::WrongType,
                    format!("/variants/{i}/themes"),
                    "must be an array",
                )
            })?;
            if list.is_empty() {
                return Err(err(
                    ManifestErrorKind::OutOfRange,
                    format!("/variants/{i}/themes"),
                    "must name dark, light or both",
                ));
            }
            themes.reserve(list.len());
            for (j, theme) in list.iter().enumerate() {
                let theme =
                    theme.as_str().filter(|s| matches!(*s, "dark" | "light")).ok_or_else(|| {
                        err(
                            ManifestErrorKind::BadFormat,
                            format!("/variants/{i}/themes/{j}"),
                            "must be \"dark\" or \"light\"",
                        )
                    })?;
                if themes.iter().any(|t| t == theme) {
                    return Err(err(
                        ManifestErrorKind::Duplicate,
                        format!("/variants/{i}/themes/{j}"),
                        format!("{theme} is listed twice"),
                    ));
                }
                themes.push(theme.to_owned());
            }
        }
        let still = match o.get("still") {
            None => None,
            Some(s) => Some(parse_still_lazy(s, || format!("/variants/{i}/still"))?),
        };
        out.push(Variant { name, accent, params: values, themes, still });
    }
    Ok(out)
}

#[cfg(test)]
#[path = "manifest_tests.rs"]
mod tests;
