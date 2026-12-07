//! New-terminal working directory sanitization, Ghostty config parsing (`working-directory`
//! and `*-inherit-working-directory`), and safe `$HOME` fallback (never macOS LaunchServices `/`).

use crate::osc::parse_osc7_cwd;
use std::path::{Path, PathBuf};

/// Kind of terminal creation for Ghostty's `*-inherit-working-directory` settings.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SpawnCwdKind {
    Window,
    Tab,
    Split,
}

/// Parsed value of Ghostty's `working-directory` setting.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum GhosttyWorkingDir {
    Home,
    Inherit,
    Path(String),
}

/// Subset of Ghostty's config relevant to choosing a new terminal's starting folder.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct GhosttyWorkingDirConfig {
    pub working_directory: Option<GhosttyWorkingDir>,
    pub window_inherit: bool,
    pub tab_inherit: bool,
    pub split_inherit: bool,
}

impl Default for GhosttyWorkingDirConfig {
    fn default() -> Self {
        Self {
            working_directory: None,
            window_inherit: true,
            tab_inherit: true,
            split_inherit: true,
        }
    }
}

impl GhosttyWorkingDirConfig {
    pub fn inherits(&self, kind: SpawnCwdKind) -> bool {
        match kind {
            SpawnCwdKind::Window => self.window_inherit,
            SpawnCwdKind::Tab => self.tab_inherit,
            SpawnCwdKind::Split => self.split_inherit,
        }
    }

    /// Resolve Ghostty's configured `working-directory` against `home`, returning a verified
    /// existing directory path (or `None` when unset / `inherit` / missing on disk).
    pub fn configured_start_dir(&self, home: &str) -> Option<String> {
        match self.working_directory.as_ref()? {
            GhosttyWorkingDir::Inherit => None,
            GhosttyWorkingDir::Home => sanitize_existing_dir(home),
            GhosttyWorkingDir::Path(raw) => {
                let expanded = expand_tilde(raw, home);
                sanitize_existing_dir(&expanded)
            }
        }
    }
}

/// Resolve the user's home directory, avoiding macOS LaunchServices' `/` current_dir.
pub fn default_home_cwd() -> String {
    if let Some(home) = env_non_empty("HOME").and_then(|p| sanitize_existing_dir(&p)) {
        return home;
    }
    if let Some(home) = env_non_empty("USERPROFILE").and_then(|p| sanitize_existing_dir(&p)) {
        return home;
    }
    if let Ok(cur) = std::env::current_dir()
        && let Some(s) = cur.to_str()
        && s != "/"
        && !s.is_empty()
        && cur.is_dir()
    {
        return s.to_string();
    }
    "/tmp".to_string()
}

/// Decode `kitty-shell-cwd://`, `file://`, or `~` and verify the path is an existing directory.
pub fn sanitize_cwd_candidate(raw: &str) -> Option<String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() || trimmed.contains('\0') {
        return None;
    }
    if let Some(decoded) = parse_osc7_cwd(trimmed) {
        return sanitize_existing_dir(&decoded);
    }
    if trimmed == "~" || trimmed.starts_with("~/") {
        let home = default_home_cwd();
        let expanded = expand_tilde(trimmed, &home);
        return sanitize_existing_dir(&expanded);
    }
    sanitize_existing_dir(trimmed)
}

/// Read Ghostty's `working-directory` and `*-inherit-working-directory` keys from standard
/// config paths in Ghostty's load order (later files and later lines override earlier ones).
pub fn read_ghostty_working_dir_config() -> GhosttyWorkingDirConfig {
    let mut cfg = GhosttyWorkingDirConfig::default();
    for path in ghostty_config_paths() {
        apply_ghostty_config_file(&path, &mut cfg, 0);
    }
    cfg
}

/// Parse Ghostty working-directory keys from raw config text into `cfg`.
pub fn parse_ghostty_working_dir_text(text: &str, cfg: &mut GhosttyWorkingDirConfig) {
    for raw_line in text.lines() {
        let line = raw_line.trim();
        if line.is_empty() || line.starts_with('#') {
            continue;
        }
        let Some((k, v)) = line.split_once('=') else {
            continue;
        };
        let key = k.trim();
        let mut val = v.trim();
        if val.len() >= 2 && val.starts_with('"') && val.ends_with('"') {
            val = &val[1..val.len() - 1];
        }
        match key {
            "working-directory" => {
                cfg.working_directory = match val {
                    "" => None,
                    "home" => Some(GhosttyWorkingDir::Home),
                    "inherit" => Some(GhosttyWorkingDir::Inherit),
                    other => Some(GhosttyWorkingDir::Path(other.to_string())),
                };
            }
            "window-inherit-working-directory" => {
                if let Some(b) = parse_bool(val) {
                    cfg.window_inherit = b;
                }
            }
            "tab-inherit-working-directory" => {
                if let Some(b) = parse_bool(val) {
                    cfg.tab_inherit = b;
                }
            }
            "split-inherit-working-directory" => {
                if let Some(b) = parse_bool(val) {
                    cfg.split_inherit = b;
                }
            }
            _ => {}
        }
    }
}

fn apply_ghostty_config_file(path: &Path, cfg: &mut GhosttyWorkingDirConfig, depth: u8) {
    if depth > 4 {
        return;
    }
    let Ok(text) = std::fs::read_to_string(path) else {
        return;
    };
    let parent = path.parent();
    for raw_line in text.lines() {
        let line = raw_line.trim();
        if line.is_empty() || line.starts_with('#') {
            continue;
        }
        let Some((k, v)) = line.split_once('=') else {
            continue;
        };
        let key = k.trim();
        let mut val = v.trim();
        if val.len() >= 2 && val.starts_with('"') && val.ends_with('"') {
            val = &val[1..val.len() - 1];
        }
        if key == "config-file" {
            let include = val.strip_prefix('?').unwrap_or(val).trim();
            if include.is_empty() {
                continue;
            }
            let home = default_home_cwd();
            let expanded = expand_tilde(include, &home);
            let target = if Path::new(&expanded).is_absolute() {
                PathBuf::from(expanded)
            } else if let Some(dir) = parent {
                dir.join(expanded)
            } else {
                PathBuf::from(expanded)
            };
            apply_ghostty_config_file(&target, cfg, depth + 1);
            continue;
        }
        parse_ghostty_working_dir_text(line, cfg);
    }
}

fn ghostty_config_paths() -> Vec<PathBuf> {
    let mut paths = Vec::new();
    let xdg_base = env_non_empty("XDG_CONFIG_HOME")
        .map(PathBuf::from)
        .or_else(|| env_non_empty("HOME").map(|h| PathBuf::from(h).join(".config")));
    if let Some(base) = xdg_base {
        paths.push(base.join("ghostty").join("config"));
        paths.push(base.join("ghostty").join("config.ghostty"));
    }
    #[cfg(target_os = "macos")]
    if let Some(home) = env_non_empty("HOME") {
        let app_sup = PathBuf::from(home)
            .join("Library")
            .join("Application Support")
            .join("com.mitchellh.ghostty");
        paths.push(app_sup.join("config"));
        paths.push(app_sup.join("config.ghostty"));
    }
    paths
}

fn parse_bool(val: &str) -> Option<bool> {
    match val.to_ascii_lowercase().as_str() {
        "true" | "1" | "yes" => Some(true),
        "false" | "0" | "no" => Some(false),
        _ => None,
    }
}

fn expand_tilde(path: &str, home: &str) -> String {
    if path == "~" {
        home.to_string()
    } else if let Some(rest) = path.strip_prefix("~/") {
        Path::new(home).join(rest).display().to_string()
    } else {
        path.to_string()
    }
}

fn sanitize_existing_dir(path: &str) -> Option<String> {
    let p = Path::new(path);
    if !p.is_absolute() || !p.is_dir() {
        return None;
    }
    Some(path.to_string())
}

fn env_non_empty(key: &str) -> Option<String> {
    std::env::var(key).ok().filter(|s| !s.trim().is_empty())
}
