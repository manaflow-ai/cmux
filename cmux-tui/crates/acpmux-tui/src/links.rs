//! Links in transcript rows: URLs and file paths become OSC 8 hyperlinks
//! (Cmd-click in Ghostty, iTerm2, kitty, WezTerm, tmux ≥ 3.4) and open on
//! Ctrl-click or Alt-click inside acpmux, which also understands
//! `path:line` and opens it in `$ACPMUX_EDITOR` when set.

use std::path::{Path, PathBuf};

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Link {
    /// Column range in the row, in display cells.
    pub start: usize,
    pub end: usize,
    /// The URL, or the path as written (may carry `:line`).
    pub target: String,
}

fn is_url_start(s: &str) -> bool {
    s.starts_with("http://")
        || s.starts_with("https://")
        || s.starts_with("file://")
        || s.starts_with("ssh://")
}

fn is_known_source_ext(ext: &str) -> bool {
    matches!(
        ext,
        "rs" | "ts"
            | "tsx"
            | "js"
            | "jsx"
            | "py"
            | "go"
            | "md"
            | "json"
            | "toml"
            | "yaml"
            | "yml"
            | "css"
            | "sh"
            | "swift"
            | "c"
            | "h"
            | "cpp"
            | "hpp"
            | "java"
            | "kt"
            | "rb"
            | "sql"
            | "txt"
            | "lock"
            | "mjs"
            | "cjs"
    ) || html_extension(ext)
}

/// Does this token read as a file path? Absolute, home, relative with a
/// slash, or a bare `name.ext` with a known source extension.
fn looks_like_path(tok: &str) -> bool {
    let core = tok.split(':').next().unwrap_or(tok);
    if core.len() < 2 {
        return false;
    }
    if core.starts_with('/')
        || core.starts_with("~/")
        || core.starts_with("./")
        || core.starts_with("../")
    {
        return core.len() > 1 && !core.ends_with('/');
    }
    if let Some((_, last)) = core.rsplit_once('/') {
        if core.contains("//") {
            return false;
        }
        // `and/or` and `3/4` are words; `src/main.rs` and `a/b/c` are paths.
        let has_ext = last.contains('.') && !last.starts_with('.');
        let has_three_segs =
            has_ext || core.bytes().filter(|&b| b == b'/').take(2).count() >= 2;
        if !has_three_segs {
            return false;
        }
        if core.is_ascii() {
            let mut has_alpha = false;
            for &b in core.as_bytes() {
                if b.is_ascii_alphabetic() {
                    has_alpha = true;
                } else if !(b.is_ascii_digit()
                    || matches!(b, b'/' | b'.' | b'_' | b'-' | b'+' | b'@'))
                {
                    return false;
                }
            }
            return has_alpha;
        }
        let has_alpha = core.chars().any(|c| c.is_alphabetic());
        return has_alpha
            && core
                .chars()
                .all(|c| c.is_alphanumeric() || matches!(c, '/' | '.' | '_' | '-' | '+' | '@'));
    }
    if let Some(ext) = Path::new(core).extension().and_then(|e| e.to_str()) {
        return is_known_source_ext(ext)
            && if core.is_ascii() {
                core.bytes()
                    .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'-'))
            } else {
                core.chars().all(|c| c.is_alphanumeric() || matches!(c, '.' | '_' | '-'))
            };
    }
    false
}

/// Trim punctuation that a sentence leaves stuck to a token.
fn trim_token(tok: &str) -> &str {
    let t = tok.trim_end_matches(['.', ',', ';', ':', ')', ']', '}', '"', '\'', '>', '`']);

    (t.trim_start_matches(['(', '[', '{', '"', '\'', '<', '`'])) as _
}

/// Every URL contains `://` (hence `/`) and every file path contains `/` or `.`.
#[inline]
fn may_be_link(t: &str) -> bool {
    t.as_bytes().iter().any(|&b| b == b'/' || b == b'.')
}

/// Find links in one row of text. Columns count display cells.
pub fn find(text: &str) -> Vec<Link> {
    let mut out = Vec::new();
    let bytes = text.as_bytes();
    if bytes.iter().all(|&b| (0x20..=0x7E).contains(&b)) {
        // Printable ASCII: every byte has width 1 and only `b' '` is whitespace.
        let mut i = 0_usize;
        while i < bytes.len() {
            while bytes.get(i) == Some(&b' ') {
                i = i.saturating_add(1);
            }
            if i >= bytes.len() {
                break;
            }
            let start = i;
            while bytes.get(i).is_some_and(|&b| b != b' ') {
                i = i.saturating_add(1);
            }
            let tok = text.get(start..i).unwrap_or_default();
            if !may_be_link(tok) {
                continue;
            }
            let trimmed_start = tok.trim_start_matches(['(', '[', '{', '"', '\'', '<', '`']);
            let lead = tok.len().saturating_sub(trimmed_start.len());
            let t = trimmed_start
                .trim_end_matches(['.', ',', ';', ':', ')', ']', '}', '"', '\'', '>', '`']);
            if !t.is_empty() && may_be_link(t) && (is_url_start(t) || looks_like_path(t)) {
                let s = start.saturating_add(lead);
                out.push(Link {
                    start: s,
                    end: s.saturating_add(t.len()),
                    target: t.to_owned(),
                });
            }
        }
        return out;
    }
    let mut col = 0_usize;
    let mut start_col = 0_usize;
    let mut tok_start: Option<usize> = None;
    let flush = |tok: &str, start_col: usize, out: &mut Vec<Link>| {
        if tok.is_empty() || !may_be_link(tok) {
            return;
        }
        let trimmed_start = tok.trim_start_matches(['(', '[', '{', '"', '\'', '<', '`']);
        let lead = tok.len().saturating_sub(trimmed_start.len());
        let t = trim_token(tok);
        if !t.is_empty() && may_be_link(t) && (is_url_start(t) || looks_like_path(t)) {
            let lead_cols =
                unicode_width::UnicodeWidthStr::width(tok.get(..lead).unwrap_or_default());
            let w = unicode_width::UnicodeWidthStr::width(t);
            out.push(Link {
                start: start_col.saturating_add(lead_cols),
                end: start_col.saturating_add(lead_cols).saturating_add(w),
                target: t.to_owned(),
            });
        }
    };
    for (idx, ch) in text.char_indices() {
        let w = unicode_width::UnicodeWidthChar::width(ch).unwrap_or(0);
        if ch.is_whitespace() {
            if let Some(ts) = tok_start.take() {
                flush(text.get(ts..idx).unwrap_or_default(), start_col, &mut out);
            }
            col = col.saturating_add(w);
            continue;
        }
        if tok_start.is_none() {
            tok_start = Some(idx);
            start_col = col;
        }
        col = col.saturating_add(w);
    }
    if let Some(ts) = tok_start {
        flush(text.get(ts..).unwrap_or_default(), start_col, &mut out);
    }
    out
}

/// Split `path:line[:col]` into the path and the line.
pub fn split_line(target: &str) -> (&str, Option<u32>) {
    if is_url_start(target) {
        return (target, None);
    }
    let Some((rest, last)) = target.rsplit_once(':') else { return (target, None) };
    if let Ok(n) = last.parse::<u32>() {
        // `path:12:5` → try once more for the line.
        let mut inner = rest.rsplitn(2, ':');
        let l2 = inner.next().unwrap_or(rest);
        if let (Ok(line), Some(p)) = (l2.parse::<u32>(), inner.next()) {
            return (p, Some(line));
        }
        return (rest, Some(n));
    }
    (target, None)
}

/// Absolute path for a path token, relative to the session's directory.
pub fn resolve(path: &str, cwd: &str) -> PathBuf {
    if let Some(rest) = path.strip_prefix("~/") {
        return dirs::home_dir().unwrap_or_default().join(rest);
    }
    let p = Path::new(path);
    if p.is_absolute() {
        return p.to_path_buf();
    }
    Path::new(cwd).join(p)
}

/// The OSC 8 target: the URL itself, or a `file://` URL for a path.
pub fn href(target: &str, cwd: &str) -> String {
    if is_url_start(target) {
        return target.to_owned();
    }
    let (path, _) = split_line(target);
    format!("file://{}", resolve(path, cwd).display())
}

/// A run of cells drawn this frame that should carry a hyperlink.
#[derive(Debug, Clone)]
pub struct LinkCell {
    pub x: u16,
    pub y: u16,
    pub text: String,
    pub href: String,
}

fn html_extension(ext: &str) -> bool {
    ["html", "htm", "xhtml"].iter().any(|known| ext.eq_ignore_ascii_case(known))
}

/// Match the terminal's Cmd-click route for local HTML. Keep positions in the
/// editor and leave URLs carrying a query or fragment intact for the opener.
fn html_preview(target: &str, cwd: &str, cli: &Path) -> Option<std::process::Command> {
    if !cli.is_absolute() {
        return None;
    }
    let path = if is_url_start(target) {
        let url = url::Url::parse(target).ok()?;
        if url.scheme() != "file"
            || url.has_host()
            || url.query().is_some()
            || url.fragment().is_some()
        {
            return None;
        }
        url.to_file_path().ok()?
    } else {
        let (path, line) = split_line(target);
        if line.is_some() {
            return None;
        }
        resolve(path, cwd)
    };
    if !path.is_absolute() || !html_extension(path.extension()?.to_str()?) {
        return None;
    }
    let mut cmd = std::process::Command::new(cli);
    cmd.args(["open", "--focus", "--"]).arg(path);
    Some(cmd)
}

#[cfg(test)]
#[path = "links_tests.rs"]
mod tests;

/// In cmux, render local HTML in the app. Otherwise use the system opener
/// for URLs and `$ACPMUX_EDITOR` or the system opener for paths.
pub fn open(scope: &cmux_scope::Scope, target: &str, cwd: &str) -> String {
    use std::process::Stdio;
    if let Some(cli) = std::env::var_os("CMUX_TUI_CLI")
        && let Some(mut cmd) = html_preview(target, cwd, Path::new(&cli))
    {
        cmd.stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::null());
        // Keep the app socket off the event loop. If the bundled CLI has
        // gone away, fall back to the same handler as a standalone session.
        let status = format!("opening {target} in cmux");
        let (target, cwd) = (target.to_owned(), cwd.to_owned());
        scope.spawn_until_cancelled("open HTML in cmux", async move {
            let mut cmd = tokio::process::Command::from(cmd);
            if cmd.kill_on_drop(true).status().await.is_err() {
                open_default(&target, &cwd);
            }
        });
        return status;
    }
    open_default(target, cwd)
}

fn open_default(target: &str, cwd: &str) -> String {
    let opener = if cfg!(target_os = "macos") { "open" } else { "xdg-open" };
    if is_url_start(target) {
        let _ = std::process::Command::new(opener).arg(target).spawn();
        return format!("opened {target}");
    }
    let (path, line) = split_line(target);
    let abs = resolve(path, cwd);
    if let Ok(editor) = std::env::var("ACPMUX_EDITOR").or_else(|_| std::env::var("VISUAL")) {
        let mut parts = editor.split_whitespace();
        if let Some(bin) = parts.next() {
            let mut cmd = std::process::Command::new(bin);
            cmd.args(parts);
            let base = bin.rsplit('/').next().unwrap_or(bin);
            match (base, line) {
                ("code" | "code-insiders" | "cursor" | "windsurf", Some(l)) => {
                    cmd.arg("-g").arg(format!("{}:{l}", abs.display()));
                }
                ("zed", Some(l)) | ("subl", Some(l)) | ("hx", Some(l)) => {
                    cmd.arg(format!("{}:{l}", abs.display()));
                }
                ("vim" | "nvim" | "vi" | "emacs" | "nano", Some(l)) => {
                    cmd.arg(format!("+{l}")).arg(&abs);
                }
                _ => {
                    cmd.arg(&abs);
                }
            }
            let _ = cmd.spawn();
            return format!("opened {} in {base}", abs.display());
        }
    }
    let _ = std::process::Command::new(opener).arg(&abs).spawn();
    format!("opened {}", abs.display())
}
