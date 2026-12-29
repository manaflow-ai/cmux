//! Reads the Ghostty config the way libghostty does, for the colors only:
//! default files per platform, `config-file` includes, `theme = ` (with
//! `light:`/`dark:` pairs) looked up in Ghostty's theme directories, and the
//! user's explicit colors on top of the theme.

use std::collections::HashSet;
use std::path::{Path, PathBuf};

use crate::rgb::parse_hex_u32;
use crate::{Rgb, ThemeInput, colors::parse_color};

/// Which variant of a `light:X,dark:Y` theme pair applies.
#[repr(C)]
#[derive(Clone, Copy, Debug, PartialEq, Eq, Default)]
pub enum Appearance {
    Light,
    #[default]
    Dark,
}

/// The environment values the lookup depends on, so tests pass fixed ones.
#[derive(Clone, Debug, Default)]
pub struct Env {
    pub home: Option<PathBuf>,
    pub xdg_config_home: Option<PathBuf>,
    /// Windows: `%LOCALAPPDATA%` (Ghostty's config home there).
    pub local_app_data: Option<PathBuf>,
    pub ghostty_resources_dir: Option<PathBuf>,
    pub xdg_data_dirs: Option<String>,
    /// The running executable's directory (finds an app bundle's themes).
    pub exe_dir: Option<PathBuf>,
    /// `CMUX2_TEST_GHOSTTY_CONFIG`: load exactly this file instead of the
    /// default files (the terminal honors the same variable).
    pub only_file: Option<PathBuf>,
    /// A `theme` spec in effect before the user's files, like cmux-next's
    /// `GhosttyRuntime.loadThemeDefault` (the user's own `theme`, even an
    /// empty one, replaces it). The app sets it from
    /// [`Env::default_theme_spec`] and loads the same line into the terminal.
    pub default_theme: Option<String>,
    /// A `theme` spec loaded after the user's files and their includes, like
    /// cmux-next's `GhosttyRuntime.themeOverride` (cmux.json
    /// `appearance.theme`) and `themeConfig(named:)` (a space, workspace or
    /// terminal theme): it replaces the files' `theme`, and colors the files
    /// set explicitly still win. Set it with [`Env::with_theme_override`];
    /// [`load`] ignores, with a diagnostic, a value that
    /// [`theme_override_value`] refuses.
    pub theme_override: Option<String>,
}

/// cmux-next's default terminal theme (`GhosttyRuntime+DefaultTheme.swift`):
/// Ghostty's bundled "Apple System Colors" in dark mode and "Apple System
/// Colors Light" in light mode, instead of Ghostty's own default.
pub const DEFAULT_DARK_THEME: &str = "Apple System Colors";
pub const DEFAULT_LIGHT_THEME: &str = "Apple System Colors Light";

fn non_empty_path(var: &str) -> Option<PathBuf> {
    std::env::var_os(var).filter(|v| !v.is_empty()).map(PathBuf::from)
}

impl Env {
    /// The process environment.
    pub fn current() -> Self {
        Env {
            home: non_empty_path("HOME").or_else(|| non_empty_path("USERPROFILE")),
            xdg_config_home: non_empty_path("XDG_CONFIG_HOME"),
            local_app_data: non_empty_path("LOCALAPPDATA"),
            ghostty_resources_dir: non_empty_path("GHOSTTY_RESOURCES_DIR"),
            xdg_data_dirs: std::env::var("XDG_DATA_DIRS").ok().filter(|v| !v.is_empty()),
            exe_dir: std::env::current_exe().ok().and_then(|p| p.parent().map(Path::to_path_buf)),
            only_file: non_empty_path("CMUX2_TEST_GHOSTTY_CONFIG"),
            default_theme: None,
            theme_override: None,
        }
    }

    /// This environment with `spec` (a theme name, an absolute theme path or
    /// a `light:A,dark:B` pair) loaded over the user's config (see
    /// [`Env::theme_override`]). None when `spec` could inject another
    /// config line ([`theme_override_value`]); cmux-next then builds no
    /// config and the level inherits.
    pub fn with_theme_override(self, spec: &str) -> Option<Self> {
        let value = theme_override_value(spec)?.to_owned();
        Some(Env { theme_override: Some(value), ..self })
    }

    /// cmux-next's default theme as a Ghostty `theme` value with absolute
    /// paths (the first theme directory that has the file), so the terminal
    /// and the chrome read the same file: `light:<Light>,dark:<Dark>`, or
    /// only the dark file when `follows_appearance` is false (a terminal
    /// that cannot switch its color scheme). None when a file is missing:
    /// then both fall back to Ghostty's default.
    pub fn default_theme_spec(&self, follows_appearance: bool) -> Option<String> {
        let dirs = self.theme_dirs();
        let find = |name: &str| dirs.iter().map(|d| d.join(name)).find(|p| p.is_file());
        let dark = find(DEFAULT_DARK_THEME)?;
        if !follows_appearance {
            return Some(dark.to_string_lossy().into_owned());
        }
        let light = find(DEFAULT_LIGHT_THEME)?;
        Some(format!("light:{},dark:{}", light.to_string_lossy(), dark.to_string_lossy()))
    }

    /// The user's own themes folder, `<config home>/ghostty/themes` (the
    /// first of [`Env::theme_dirs`]), where imported themes are written.
    pub fn user_theme_dir(&self) -> Option<PathBuf> {
        self.config_home().map(|home| home.join("ghostty/themes"))
    }

    /// Whether `dir` is one of the user's own theme folders (the config
    /// home's, or on macOS Ghostty's Application Support folder), not a
    /// folder of shipped themes.
    pub fn is_user_theme_dir(&self, dir: &Path) -> bool {
        self.user_theme_dir().as_deref() == Some(dir)
            || self.mac_app_support().map(|d| d.join("themes")).as_deref() == Some(dir)
    }

    /// Ghostty's config home: `$XDG_CONFIG_HOME`, else `%LOCALAPPDATA%` on
    /// Windows, else `~/.config`.
    fn config_home(&self) -> Option<PathBuf> {
        if let Some(dir) = &self.xdg_config_home {
            return Some(dir.clone());
        }
        if cfg!(windows)
            && let Some(dir) = &self.local_app_data
        {
            return Some(dir.clone());
        }
        self.home.as_ref().map(|h| h.join(".config"))
    }

    fn mac_app_support(&self) -> Option<PathBuf> {
        if !cfg!(target_os = "macos") {
            return None;
        }
        self.home.as_ref().map(|h| h.join("Library/Application Support/com.mitchellh.ghostty"))
    }

    /// The files libghostty's `ghostty_config_load_default_files` reads, in
    /// order (later files win): `<config home>/ghostty/config` and
    /// `config.ghostty`, then on macOS the same two in
    /// `~/Library/Application Support/com.mitchellh.ghostty`. With
    /// `only_file`, just that file.
    pub fn config_files(&self) -> Vec<PathBuf> {
        if let Some(only) = &self.only_file {
            return vec![only.clone()];
        }
        let mut files = Vec::with_capacity(4);
        for dir in [self.config_home().map(|d| d.join("ghostty")), self.mac_app_support()]
            .into_iter()
            .flatten()
        {
            files.push(dir.join("config"));
            files.push(dir.join("config.ghostty"));
        }
        files
    }

    /// Directories searched for a theme name, most preferred first. Starts
    /// like libghostty (user themes, then `GHOSTTY_RESOURCES_DIR`), then the
    /// app bundle's own copy and Ghostty's install locations, so the chrome
    /// finds the theme even before the app sets `GHOSTTY_RESOURCES_DIR`.
    pub fn theme_dirs(&self) -> Vec<PathBuf> {
        let mut dirs = Vec::with_capacity(8);
        if let Some(home) = self.config_home() {
            dirs.push(home.join("ghostty/themes"));
        }
        if let Some(dir) = self.mac_app_support() {
            dirs.push(dir.join("themes"));
        }
        if let Some(res) = &self.ghostty_resources_dir {
            dirs.push(res.join("themes"));
        }
        if let Some(exe) = &self.exe_dir {
            // macOS bundle (Contents/MacOS -> Contents/Resources) and a
            // portable layout (share/ghostty beside the binary).
            dirs.push(exe.join("../Resources/ghostty/themes"));
            dirs.push(exe.join("share/ghostty/themes"));
        }
        if cfg!(target_os = "macos") {
            dirs.push(PathBuf::from("/Applications/Ghostty.app/Contents/Resources/ghostty/themes"));
        }
        if !cfg!(windows) {
            let data = self.xdg_data_dirs.as_deref().unwrap_or("/usr/local/share:/usr/share");
            for d in data.split(':').filter(|d| !d.is_empty()) {
                dirs.push(Path::new(d).join("ghostty/themes"));
            }
        }
        dirs
    }

    fn expand(&self, raw: &str, base: Option<&Path>) -> PathBuf {
        if let Some(rest) = raw.strip_prefix("~/")
            && let Some(home) = &self.home
        {
            return home.join(rest);
        }
        let p = PathBuf::from(raw);
        match base {
            Some(base) if p.is_relative() => base.join(p),
            _ => p,
        }
    }
}

/// What was read, and the colors it gives.
#[derive(Clone, Debug)]
pub struct Loaded {
    pub input: ThemeInput,
    /// The theme name in effect for the appearance, if any.
    pub theme: Option<String>,
    /// The theme file that was applied.
    pub theme_file: Option<PathBuf>,
    /// Every config file that was read, in order.
    pub files: Vec<PathBuf>,
    /// Files whose creation, change or removal changes the result (see
    /// [`Loaded::watch_paths`]).
    watch: Vec<PathBuf>,
    /// Problems worth logging (missing theme, bad color, missing include).
    pub diagnostics: Vec<String>,
}

impl Loaded {
    /// The files to watch for live reload: every default config file
    /// (present or not, so creating one is noticed), every include, the
    /// theme file (or, for an unresolved name, each place it could appear),
    /// plus symlink targets. Watch their parent directories (editors save by
    /// rename) and reload when an event names one of these paths.
    pub fn watch_paths(&self) -> &[PathBuf] {
        &self.watch
    }
}

struct Entry {
    key: String,
    value: String,
    file_idx: usize,
    line: usize,
}

fn for_each_entry(text: &str, mut f: impl FnMut(usize, &str, &str)) {
    for (i, line) in text.lines().enumerate() {
        let line = line.trim();
        if line.is_empty() || line.starts_with('#') {
            continue;
        }
        let (key, value) = match line.split_once('=') {
            Some((k, v)) => (k.trim(), v.trim()),
            None => (line, ""),
        };
        let value = value.strip_prefix('"').and_then(|v| v.strip_suffix('"')).unwrap_or(value);
        f(i.saturating_add(1), key, value);
    }
}

/// The comment key cmux writes a theme's own accent under (Swift
/// `ThemeFileColors.accentKey`).
pub const THEME_ACCENT_KEY: &str = "cmux-accent";

/// A theme file's own accent: its last `# cmux-accent = #rrggbb` line (a
/// comment to Ghostty; `#` optional before the six hex digits), as Swift
/// `ThemeFileColors` reads it. `load` puts it in `ThemeInput::accent_color`;
/// the app's `<theme>/accent` edit replaces it.
pub fn theme_file_accent(text: &str) -> Option<Rgb> {
    let mut accent = None;
    for raw in text.lines() {
        let trimmed = raw.trim();
        let first = trimmed.as_bytes().first().copied();
        if !matches!(first, Some(b'#' | 0xEF)) {
            continue;
        }
        let owned;
        let line = if trimmed.contains('\u{FEFF}') {
            owned = trimmed.replace('\u{FEFF}', "");
            owned.as_str()
        } else {
            trimmed
        };
        let Some(body) = line.strip_prefix('#') else { continue };
        let Some((key, value)) = body.split_once('=') else { continue };
        if key.trim() != THEME_ACCENT_KEY {
            continue;
        }
        let value = value.trim();
        let digits = value.strip_prefix('#').unwrap_or(value);
        if digits.len() == 6
            && let Some(hex) = parse_hex_u32(digits.as_bytes())
        {
            accent = Some(Rgb::hex(hex));
        }
    }
    accent
}

/// Longest theme override cmux-next accepts.
pub const THEME_OVERRIDE_MAX_CHARS: usize = 200;

/// A theme override as the `theme = <value>` line cmux-next writes
/// (`GhosttyRuntime.themeOverrideLine`): `value` without surrounding spaces
/// and tabs, or None when that is empty, longer than
/// [`THEME_OVERRIDE_MAX_CHARS`], or holds a character that could end the
/// line or start another key (a control or format character, `#`, `=`,
/// `"`).
pub fn theme_override_value(value: &str) -> Option<&str> {
    let value = value.trim_matches(is_horizontal_space);
    if value.is_empty() {
        return None;
    }
    if value.is_ascii() {
        if value.len() > THEME_OVERRIDE_MAX_CHARS {
            return None;
        }
        let ok = value.bytes().all(|b| !b.is_ascii_control() && !matches!(b, b'#' | b'=' | b'"'));
        return ok.then_some(value);
    }
    let mut count = 0usize;
    for c in value.chars() {
        count = count.saturating_add(1);
        if count > THEME_OVERRIDE_MAX_CHARS
            || is_control_or_format(c)
            || matches!(c, '#' | '=' | '"')
        {
            return None;
        }
    }
    Some(value)
}

/// Foundation's `CharacterSet.whitespaces`: tab and the space separators
/// (Unicode Zs).
#[inline]
fn is_horizontal_space(c: char) -> bool {
    if c.is_ascii() {
        matches!(c, ' ' | '\t')
    } else {
        c.is_whitespace() && !c.is_control() && !matches!(c, '\u{2028}' | '\u{2029}')
    }
}

/// Foundation's `CharacterSet.controlCharacters`: Unicode Cc and Cf.
#[inline]
fn is_control_or_format(c: char) -> bool {
    if c.is_ascii() {
        return c.is_ascii_control();
    }
    if c.is_control() {
        return true;
    }
    const FORMAT: &[(u32, u32)] = &[
        (0x00AD, 0x00AD),
        (0x0600, 0x0605),
        (0x061C, 0x061C),
        (0x06DD, 0x06DD),
        (0x070F, 0x070F),
        (0x0890, 0x0891),
        (0x08E2, 0x08E2),
        (0x180E, 0x180E),
        (0x200B, 0x200F),
        (0x202A, 0x202E),
        (0x2060, 0x2064),
        (0x2066, 0x206F),
        (0xFEFF, 0xFEFF),
        (0xFFF9, 0xFFFB),
        (0x110BD, 0x110BD),
        (0x110CD, 0x110CD),
        (0x13430, 0x1343F),
        (0x1BCA0, 0x1BCA3),
        (0x1D173, 0x1D17A),
        (0xE0001, 0xE0001),
        (0xE0020, 0xE007F),
    ];
    let n = u32::from(c);
    FORMAT.iter().any(|&(lo, hi)| (lo..=hi).contains(&n))
}

/// The theme name for `appearance` from a `theme` value: `Name`, or
/// `light:A,dark:B` (either order; a missing side uses the other).
pub fn theme_for(value: &str, appearance: Appearance) -> Option<String> {
    let value = value.trim();
    if value.is_empty() {
        return None;
    }
    let (mut light, mut dark, mut plain) = (None, None, None);
    for part in value.split(',') {
        let part = part.trim();
        if let Some(n) = part.strip_prefix("light:") {
            light = Some(n.trim());
        } else if let Some(n) = part.strip_prefix("dark:") {
            dark = Some(n.trim());
        } else if !part.is_empty() {
            plain = Some(part);
        }
    }
    if light.is_none() && dark.is_none() {
        // A plain name may contain a comma-free name only; keep it whole.
        return Some(plain.unwrap_or(value).to_owned());
    }
    let chosen = match appearance {
        Appearance::Light => light.or(dark),
        Appearance::Dark => dark.or(light),
    };
    chosen.map(str::to_owned)
}

/// Loads the colors for `appearance` from the config `env` points at.
pub fn load(env: &Env, appearance: Appearance) -> Loaded {
    let mut diagnostics = Vec::new();
    let mut watch = Vec::new();
    let mut files = Vec::new();
    let mut entries: Vec<Entry> = Vec::new();
    let mut seen = HashSet::new();
    // config-file includes load after every default file, in the order they
    // appear; an include's own includes go to the back of the queue.
    let mut pending: Vec<(PathBuf, bool)> = Vec::new();

    let mut read = |path: &Path,
                    optional: bool,
                    entries: &mut Vec<Entry>,
                    pending: &mut Vec<(PathBuf, bool)>,
                    diagnostics: &mut Vec<String>| {
        let key = std::fs::canonicalize(path).unwrap_or_else(|_| path.to_path_buf());
        if !seen.insert(key) {
            return;
        }
        let Ok(text) = std::fs::read_to_string(path) else {
            if !optional {
                diagnostics.push(format!("config-file {} not found", path.display()));
            }
            return;
        };
        let file_idx = files.len();
        files.push(path.to_path_buf());
        let base = path.parent();
        for_each_entry(&text, |line, key, value| {
            if key == "config-file" {
                if value.is_empty() {
                    return;
                }
                let (raw, opt) = match value.strip_prefix('?') {
                    Some(r) => (r.trim(), true),
                    None => (value, false),
                };
                let raw = raw.strip_prefix('"').and_then(|v| v.strip_suffix('"')).unwrap_or(raw);
                pending.push((env.expand(raw, base), opt));
            } else {
                entries.push(Entry {
                    key: key.to_owned(),
                    value: value.to_owned(),
                    file_idx,
                    line,
                });
            }
        });
    };

    for path in env.config_files() {
        watch.push(path.clone());
        read(&path, true, &mut entries, &mut pending, &mut diagnostics);
    }
    let mut next = 0usize;
    while let Some((path, optional)) = pending.get(next).cloned() {
        next = next.saturating_add(1);
        watch.push(path.clone());
        read(&path, optional, &mut entries, &mut pending, &mut diagnostics);
    }

    // The theme: an override loaded after the files wins; else the last
    // `theme` in the files (an empty value resets it); else the app's
    // default (cmux-next: Apple System Colors).
    let theme_override = env.theme_override.as_deref().and_then(|raw| {
        let value = theme_override_value(raw);
        if value.is_none() {
            diagnostics.push(format!("theme override {raw:?} ignored: not one config value"));
        }
        value
    });
    let theme_value = theme_override
        .or_else(|| entries.iter().rev().find(|e| e.key == "theme").map(|e| e.value.as_str()))
        .or(env.default_theme.as_deref())
        .unwrap_or("");
    let theme = theme_for(theme_value, appearance);
    let mut input = ThemeInput::GHOSTTY_DEFAULT;
    let mut theme_file = None;
    if let Some(name) = &theme {
        let candidates: Vec<PathBuf> = if Path::new(name).is_absolute() {
            vec![PathBuf::from(name)]
        } else if name.contains('/') || name.contains('\\') {
            diagnostics.push(format!("theme {name:?}: a theme path must be absolute"));
            Vec::new()
        } else {
            env.theme_dirs().into_iter().map(|d| d.join(name)).collect()
        };
        match candidates.iter().find(|p| p.is_file()) {
            Some(path) => {
                watch.push(path.clone());
                theme_file = Some(path.clone());
                let text = std::fs::read_to_string(path).unwrap_or_default();
                input.accent_color = theme_file_accent(&text);
                for_each_entry(&text, |line, key, value| {
                    if key != "theme" && key != "config-file" {
                        apply_fields(&mut input, path, line, key, value, &mut diagnostics);
                    }
                });
            }
            None => {
                watch.extend(candidates);
                diagnostics.push(format!("theme {name:?} not found"));
            }
        }
    }
    // The user's own colors win over the theme's, wherever they appear.
    for e in &entries {
        if e.key != "theme" {
            let file = files.get(e.file_idx).map_or_else(|| Path::new(""), PathBuf::as_path);
            apply_fields(&mut input, file, e.line, &e.key, &e.value, &mut diagnostics);
        }
    }

    // Symlinked configs (dotfile repos): watch the target too.
    let targets: Vec<PathBuf> =
        watch.iter().filter_map(|p| std::fs::canonicalize(p).ok().filter(|c| c != p)).collect();
    watch.extend(targets);
    let mut unique = HashSet::with_capacity(watch.len());
    watch.retain(|p| unique.insert(p.clone()));

    Loaded { input, theme, theme_file, files, watch, diagnostics }
}

fn apply_fields(
    input: &mut ThemeInput,
    file: &Path,
    line: usize,
    key: &str,
    value: &str,
    diagnostics: &mut Vec<String>,
) {
    let default = ThemeInput::GHOSTTY_DEFAULT;
    let bad = |diagnostics: &mut Vec<String>| {
        diagnostics.push(format!("{}:{}: invalid {key} {value:?}", file.display(), line));
    };
    let color = |diagnostics: &mut Vec<String>| -> Option<Rgb> {
        let c = parse_color(value);
        if c.is_none() {
            bad(diagnostics);
        }
        c
    };
    match key {
        "background" if value.is_empty() => input.background = default.background,
        "background" => input.background = color(diagnostics).unwrap_or(input.background),
        "foreground" if value.is_empty() => input.foreground = default.foreground,
        "foreground" => input.foreground = color(diagnostics).unwrap_or(input.foreground),
        "palette" if value.is_empty() => input.palette = default.palette,
        "palette" => {
            let Some((index, val)) = value.split_once('=') else { return bad(diagnostics) };
            let (Ok(index), Some(c)) = (index.trim().parse::<usize>(), parse_color(val)) else {
                return bad(diagnostics);
            };
            if let Some(slot) = input.palette.get_mut(index) {
                *slot = c;
            }
        }
        "cursor-color" => {
            // Only a plain color (Swift GhosttyRuntime+Theme `color`):
            // `cell-foreground` / `cell-background` follow the cell.
            input.cursor = if value.is_empty() || value.starts_with("cell-") {
                None
            } else {
                color(diagnostics)
            };
        }
        "selection-background" | "selection-foreground" => {
            // `cell-foreground` / `cell-background` follow the cell: no fixed color.
            let c = if value.is_empty() || value.starts_with("cell-") {
                None
            } else {
                color(diagnostics)
            };
            if key == "selection-background" {
                input.selection_background = c;
            } else {
                input.selection_foreground = c;
            }
        }
        "background-opacity" if value.is_empty() => input.background_opacity = 1.0,
        "background-opacity" => match value.parse::<f64>() {
            Ok(v) => input.background_opacity = v.clamp(0.0, 1.0),
            Err(_) => bad(diagnostics),
        },
        "background-blur" | "background-blur-radius" => {
            input.background_blur = match value {
                "" | "false" => 0,
                "true" => 20,
                "macos-glass-regular" => -1,
                "macos-glass-clear" => -2,
                v => match v.parse::<i32>() {
                    Ok(n) => n.max(0),
                    Err(_) => return bad(diagnostics),
                },
            }
        }
        _ => {}
    }
}
