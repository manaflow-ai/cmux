//! `cmux welcome`: cmux Classic's welcome screen, updated with cmux NEXT's
//! default keyboard shortcuts read directly from `cmux-action-catalog`.
//!
//! Offline and instant: needs no running daemon or cmux app, and works on
//! every platform.

use std::fmt::Write as _;
use std::io::{self, Write};

use cmux_action_catalog::{Action, CMD, CTRL, OPT, SHIFT, Shortcut};
use serde_json::{Value, json};
use unicode_width::UnicodeWidthStr;

use super::{BIN, OutputMode, wire};
use crate::localization::Catalog;

/// Display column width of the left label column (after the 2-space margin),
/// matching cmux Classic's welcome banner so shortcuts, links, and the logo's
/// right-side text all start at column 22.
const LABEL_COL_WIDTH: usize = 20;

const DOCS_URL: &str = "https://cmux.com/next/docs";
const DISCORD_URL: &str = "https://discord.gg/xsgFEVrWCZ";
const GITHUB_URL: &str = "https://github.com/manaflow-ai/cmux";
const EMAIL_ADDR: &str = "founders@cmux.com";

const CMD_HELP: &str = "cmux --help";
const CMD_SHORTCUTS: &str = "cmux settings keyboard-shortcuts";
const CMD_FEEDBACK: &str = "cmux feedback";

/// The cmux NEXT catalog actions shown in `cmux welcome`, in display order.
/// Every entry is resolved from `cmux_action_catalog` for both its default key
/// binding and its localized title so the banner cannot drift from the app.
pub(crate) const WELCOME_SHORTCUT_ACTIONS: &[&str] = &[
    "newTab",
    "newTab.default",
    "newSurface",
    "palette.newAgentChat",
    "home.openChiefDock",
    "goToWorkspace",
    "commandPalette",
    "toggleSidebar",
    "splitRight",
    "splitDown",
    "renameWorkspace",
    "focusLocation",
    "jumpToUnread",
    "toggleUnread",
];

#[derive(Debug, Clone, PartialEq, Eq)]
struct ShortcutRow {
    action: &'static str,
    keys: String,
    label: String,
}

#[derive(Debug, PartialEq, Eq)]
enum Plan {
    Show,
    Help,
}

struct Palette {
    reset: &'static str,
    bold: &'static str,
    c1: &'static str,
    c2: &'static str,
    c3: &'static str,
    c4: &'static str,
    c5: &'static str,
    c6: &'static str,
    c7: &'static str,
    tagline: &'static str,
    subdued: &'static str,
}

impl Palette {
    const PLAIN: Self = Self {
        reset: "",
        bold: "",
        c1: "",
        c2: "",
        c3: "",
        c4: "",
        c5: "",
        c6: "",
        c7: "",
        tagline: "",
        subdued: "",
    };

    const DARK: Self = Self {
        reset: "\x1b[0m",
        bold: "\x1b[1m",
        c1: "\x1b[38;2;0;212;255m",
        c2: "\x1b[38;2;24;181;250m",
        c3: "\x1b[38;2;48;150;245m",
        c4: "\x1b[38;2;72;119;241m",
        c5: "\x1b[38;2;96;88;239m",
        c6: "\x1b[38;2;110;73;238m",
        c7: "\x1b[38;2;124;58;237m",
        tagline: "\x1b[38;2;130;130;140m",
        subdued: "\x1b[2m",
    };

    const LIGHT: Self =
        Self { tagline: "\x1b[38;2;90;90;98m", subdued: "\x1b[38;2;100;100;108m", ..Self::DARK };

    fn pick(use_color: bool, is_dark: bool) -> &'static Self {
        if !use_color {
            &Self::PLAIN
        } else if is_dark {
            &Self::DARK
        } else {
            &Self::LIGHT
        }
    }
}

/// `cmux welcome …` from the full argv; `None` for any other command.
pub(super) fn run_if_requested(args: &[String]) -> Option<i32> {
    let (global, words) = super::parse_globals(args).ok()?;
    let (scope, rest) = words.split_first()?;
    if scope != "welcome" {
        return None;
    }
    let catalog = crate::localization::catalog();
    Some(match parse(rest, catalog) {
        Ok(Plan::Help) => {
            let mut stdout = io::stdout().lock();
            let _ = stdout.write_all(catalog.welcome.usage.as_bytes());
            let _ = stdout.flush();
            0
        }
        Ok(Plan::Show) => run(global.output, catalog),
        Err(message) => {
            let message = match global.output {
                OutputMode::Quiet | OutputMode::Human => format!("{BIN}: {message}"),
                OutputMode::Json | OutputMode::JsonLines => message,
            };
            wire::print_local_error(
                &json!({
                    "code": "usage.invalid",
                    "message": message,
                    "details": {},
                    "retryable": false,
                }),
                global.output,
                2,
            )
        }
    })
}

fn parse(rest: &[String], catalog: &Catalog) -> Result<Plan, String> {
    let mut after_double_dash = false;
    for word in rest {
        let word = word.as_str();
        if !after_double_dash && word == "--" {
            after_double_dash = true;
            continue;
        }
        if !after_double_dash && matches!(word, "-h" | "--help" | "help") {
            return Ok(Plan::Help);
        }
        return Err(catalog.welcome.unknown_arg.replace("{arg}", word));
    }
    Ok(Plan::Show)
}

fn run(output: OutputMode, catalog: &Catalog) -> i32 {
    match output {
        OutputMode::Quiet => 0,
        OutputMode::Json => {
            let payload = json_payload(catalog);
            if let Ok(text) = serde_json::to_string_pretty(&payload) {
                println!("{text}");
            }
            0
        }
        OutputMode::JsonLines => {
            let payload = json_payload(catalog);
            if let Ok(text) = serde_json::to_string(&payload) {
                println!("{text}");
            }
            0
        }
        OutputMode::Human => {
            let text = render_human(catalog, use_color(), crate::config::is_dark_appearance());
            let mut stdout = io::stdout().lock();
            let _ = stdout.write_all(text.as_bytes());
            let _ = stdout.flush();
            0
        }
    }
}

fn use_color() -> bool {
    if std::env::var_os("NO_COLOR").is_some_and(|value| !value.is_empty()) {
        return false;
    }
    std::env::var_os("TERM").is_none_or(|term| term != "dumb")
}

fn resolve_shortcuts(catalog: &Catalog) -> Vec<ShortcutRow> {
    let locale_index =
        if catalog.is_japanese() { cmux_action_catalog::strings::locale_index("ja") } else { 0 };
    WELCOME_SHORTCUT_ACTIONS
        .iter()
        .filter_map(|&action_id| {
            let action = cmux_action_catalog::find(action_id)?;
            let keys = format_action_shortcut(action)?;
            let label = cmux_action_catalog::strings::resolve(&action.title, locale_index);
            Some(ShortcutRow { action: action.id, keys, label })
        })
        .collect()
}

fn format_action_shortcut(action: &Action) -> Option<String> {
    if let Some(shortcut) = action.default_shortcut {
        return Some(format_shortcut(&shortcut));
    }
    if let Some(chord) = action.default_chord {
        return Some(format!(
            "{} {}",
            format_shortcut(&chord.first),
            format_shortcut(&chord.second)
        ));
    }
    action.shortcut_label.map(str::to_owned)
}

/// Formats a catalog [`Shortcut`] in macOS menu glyph order (`⌃⌥⇧⌘` + key),
/// matching `Shortcut.displayString` in `CmuxNextActions`, except that the
/// terminal tab shortcut uses caret notation in the welcome screen.
fn format_shortcut(shortcut: &Shortcut) -> String {
    if shortcut.modifiers == CTRL && shortcut.key == "`" {
        return "^ + `".to_owned();
    }
    let mut out = String::new();
    if shortcut.modifiers & CTRL != 0 {
        out.push('⌃');
    }
    if shortcut.modifiers & OPT != 0 {
        out.push('⌥');
    }
    if shortcut.modifiers & SHIFT != 0 {
        out.push('⇧');
    }
    if shortcut.modifiers & CMD != 0 {
        out.push('⌘');
    }
    if let Some(ch) = single_char(shortcut.key) {
        let code = ch as u32;
        if (0xF704..=0xF726).contains(&code) {
            let _ = write!(out, "F{}", code.saturating_sub(0xF703));
            return out;
        }
    }
    match shortcut.key {
        "\u{f700}" => out.push('↑'),
        "\u{f701}" => out.push('↓'),
        "\u{f702}" => out.push('←'),
        "\u{f703}" => out.push('→'),
        "\r" => out.push('↩'),
        "\t" => out.push('⇥'),
        "\u{1b}" => out.push('⎋'),
        "\u{8}" | "\u{7f}" => out.push('⌫'),
        "\u{f728}" => out.push('⌦'),
        "\u{f729}" => out.push('↖'),
        "\u{f72b}" => out.push('↘'),
        "\u{f72c}" => out.push('⇞'),
        "\u{f72d}" => out.push('⇟'),
        "\u{f739}" => out.push('⌧'),
        " " => out.push_str("Space"),
        other => out.push_str(&other.to_uppercase()),
    }
    out
}

fn single_char(value: &str) -> Option<char> {
    let mut chars = value.chars();
    let first = chars.next()?;
    chars.next().is_none().then_some(first)
}

fn padded_row(left: &str, right: &str, style: &Palette) -> String {
    let width = UnicodeWidthStr::width(left);
    let pad = LABEL_COL_WIDTH.saturating_sub(width).max(2);
    let (bold, subdued, reset) = (style.bold, style.subdued, style.reset);
    let spaces = " ".repeat(pad);
    format!("  {bold}{left}{reset}{subdued}{spaces}{right}{reset}\n")
}

fn footer_line(template: &str, cmd: &str, style: &Palette) -> String {
    let (before, after) = template.split_once("{cmd}").unwrap_or((template, ""));
    let (bold, subdued, reset) = (style.bold, style.subdued, style.reset);
    format!("  {subdued}{before}{reset}{bold}{cmd}{reset}{subdued}{after}{reset}\n")
}

fn render_human(catalog: &Catalog, use_color: bool, is_dark: bool) -> String {
    let style = Palette::pick(use_color, is_dark);
    let messages = &catalog.welcome;
    let shortcuts = resolve_shortcuts(catalog);

    let mut out = String::with_capacity(2048);
    out.push('\n');
    let _ = writeln!(out, "{}  ::{}", style.c1, style.reset);
    let _ = writeln!(
        out,
        "{}    ::::{}              {}c{}m{}u{}x{}",
        style.c2, style.reset, style.c1, style.c2, style.c3, style.c7, style.reset
    );
    let _ = writeln!(out, "{}      ::::::{}", style.c3, style.reset);
    let _ = writeln!(
        out,
        "{}        ::::::{}        {}{}{}",
        style.c4, style.reset, style.tagline, messages.tagline_1, style.reset
    );
    let _ = writeln!(
        out,
        "{}      ::::::{}          {}{}{}",
        style.c5, style.reset, style.tagline, messages.tagline_2, style.reset
    );
    let _ = writeln!(out, "{}    ::::{}", style.c6, style.reset);
    let _ = writeln!(out, "{}  ::{}", style.c7, style.reset);
    out.push('\n');

    let _ = writeln!(out, "  {}{}{}", style.bold, messages.shortcuts_heading, style.reset);
    for row in &shortcuts {
        out.push_str(&padded_row(&row.keys, &row.label, style));
    }
    out.push('\n');

    out.push_str(&padded_row(messages.docs_label, DOCS_URL, style));
    out.push_str(&padded_row(messages.discord_label, DISCORD_URL, style));
    let github_value = format!("{GITHUB_URL} {}", messages.github_star_note);
    out.push_str(&padded_row(messages.github_label, &github_value, style));
    out.push_str(&padded_row(messages.email_label, EMAIL_ADDR, style));
    out.push('\n');

    out.push_str(&footer_line(messages.run_all_commands, CMD_HELP, style));
    out.push_str(&footer_line(messages.run_edit_shortcuts, CMD_SHORTCUTS, style));
    out.push_str(&footer_line(messages.run_report_bug, CMD_FEEDBACK, style));
    out.push('\n');
    out
}

fn json_payload(catalog: &Catalog) -> Value {
    let messages = &catalog.welcome;
    let shortcuts: Vec<Value> = resolve_shortcuts(catalog)
        .into_iter()
        .map(|row| json!({"action": row.action, "keys": row.keys, "label": row.label}))
        .collect();
    json!({
        "tagline": [messages.tagline_1, messages.tagline_2],
        "shortcuts": shortcuts,
        "links": {
            "docs": DOCS_URL,
            "discord": DISCORD_URL,
            "github": GITHUB_URL,
            "email": EMAIL_ADDR,
        },
        "commands": {
            "help": CMD_HELP,
            "shortcuts": CMD_SHORTCUTS,
            "feedback": CMD_FEEDBACK,
        },
    })
}

#[cfg(test)]
#[path = "welcome_tests.rs"]
mod tests;
