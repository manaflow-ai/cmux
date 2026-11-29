//! The person's own setup on their spare (hq RFD 0210, "warmed with the person's setup"): the
//! agent instructions, skills, subagents and commands they keep in their home, and their git
//! identity, written onto their own unclaimed Cloud spare by the same warm exec that warms its
//! agents ([`crate::spare_shapes::warm_home_command`]), before those agents start. Leo,
//! 2026-11-25: "we have a warmed machine that has whtaever we need? whatever model/models?
//! depending on whta the user already set up?".
//!
//! The files go Mac to the person's own machine in the exec's command (the platform's guest exec
//! logs and keeps no body), never into the platform's storage. Only the allowlist in [`FILES`] and
//! [`DIRS`] goes, as the AutoCloud laptop reader names them (`cmux-migrate` `sources/laptop.rs`
//! `AGENT_SETTINGS`), less the two files the machine image owns its own copy of
//! (`~/.claude/settings.json`, `~/.codex/config.toml`: hooks, the model plane, MCP servers that
//! can hold a token). A file is left out when it is not UTF-8, is over [`MAX_FILE_BYTES`], has a
//! secret-looking name or holds a token-looking string ([`looks_secret`]); `.gitconfig` goes
//! without its `[credential]` sections. A file already on the machine is never overwritten, so a
//! person's edits there stay. Off with `ACPMUX_SPARE_PERSONAL=0`, like the shapes.

use std::path::Path;

/// Single files, home-relative.
pub const FILES: &[&str] = &[".claude/CLAUDE.md", ".codex/AGENTS.md", ".gitconfig"];
/// Folders whose files go (one level of subfolders, as skills keep `NAME/SKILL.md`).
pub const DIRS: &[&str] = &[".claude/skills", ".claude/agents", ".claude/commands"];
/// One file at most.
pub const MAX_FILE_BYTES: u64 = 64 * 1024;
/// All files together at most; the rest are left out.
pub const MAX_TOTAL_BYTES: usize = 256 * 1024;
/// Files at most.
pub const MAX_FILES: usize = 200;
/// Where `~/` lands on the machine.
const MACHINE_HOME: &str = "/home/cmux";

/// One file to write: its home-relative path and its text.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SetupFile {
    pub path: String,
    pub text: String,
}

/// A string a token or key would contain.
pub fn looks_secret(text: &str) -> bool {
    const MARKS: &[&str] = &[
        "sk-ant-",
        "sk-proj-",
        "ghp_",
        "gho_",
        "ghs_",
        "github_pat_",
        "xoxb-",
        "xoxp-",
        "AKIA",
        "-----BEGIN",
        "glpat-",
    ];
    MARKS.iter().any(|m| text.contains(m)) || has_url_credential(text)
}

/// A URL carrying a user and password (`https://user:TOKEN@host`, as a `.gitconfig` `insteadOf`
/// rewrite holds one): the text between `://` and the next `/` or space has a `:` before an `@`.
fn has_url_credential(text: &str) -> bool {
    text.match_indices("://").any(|(i, _)| {
        let rest = &text[i + 3..];
        let end =
            rest.find(|c: char| c == '/' || c.is_whitespace() || c == '"').unwrap_or(rest.len());
        let authority = &rest[..end];
        authority.rfind('@').is_some_and(|at| authority[..at].contains(':'))
    })
}

fn secret_name(rel: &str) -> bool {
    let name = rel.rsplit('/').next().unwrap_or(rel).to_ascii_lowercase();
    name.starts_with(".env")
        || name.contains("credential")
        || name.contains("secret")
        || name.contains("token")
        || name == "auth.json"
        || name == ".netrc"
}

/// `.gitconfig` text without its `[credential ...]` sections (a Mac's keychain helper does not
/// run on Linux, and a store holds tokens).
pub fn without_credentials(config: &str) -> String {
    let mut out = String::new();
    let mut skip = false;
    for line in config.lines() {
        let t = line.trim_start();
        if let Some(section) = t.strip_prefix('[') {
            skip = section.trim_start().to_ascii_lowercase().starts_with("credential");
        }
        if !skip {
            out.push_str(line);
            out.push('\n');
        }
    }
    out
}

fn read_text(path: &Path) -> Option<String> {
    let meta = std::fs::symlink_metadata(path).ok()?;
    if !meta.is_file() || meta.len() > MAX_FILE_BYTES {
        return None;
    }
    String::from_utf8(std::fs::read(path).ok()?).ok()
}

fn listed(home: &Path) -> Vec<String> {
    let mut rels: Vec<String> = FILES.iter().map(|s| (*s).to_owned()).collect();
    for dir in DIRS {
        let Ok(top) = std::fs::read_dir(home.join(dir)) else { continue };
        let mut found = Vec::new();
        for entry in top.flatten() {
            let name = entry.file_name().to_string_lossy().into_owned();
            if name.starts_with('.') {
                continue;
            }
            let Ok(kind) = entry.file_type() else { continue };
            if kind.is_file() {
                found.push(format!("{dir}/{name}"));
            } else if kind.is_dir()
                && let Ok(sub) = std::fs::read_dir(entry.path())
            {
                for inner in sub.flatten() {
                    let n = inner.file_name().to_string_lossy().into_owned();
                    if !n.starts_with('.') && inner.file_type().is_ok_and(|k| k.is_file()) {
                        found.push(format!("{dir}/{name}/{n}"));
                    }
                }
            }
        }
        found.sort();
        rels.extend(found);
    }
    rels
}

/// A path the machine's shell line takes unquoted-safe after [`quote`]: no `..`, no control.
fn path_ok(rel: &str) -> bool {
    !rel.split('/').any(|p| p.is_empty() || p == "..") && !rel.chars().any(char::is_control)
}

/// The files of `home` to write on the spare (none when the switch is off).
pub fn read(home: &Path, switch: Option<&str>) -> Vec<SetupFile> {
    if !crate::spare_shapes::enabled(switch) {
        return Vec::new();
    }
    let mut out = Vec::new();
    let mut total = 0usize;
    for rel in listed(home) {
        if out.len() >= MAX_FILES || !path_ok(&rel) || secret_name(&rel) {
            continue;
        }
        let Some(mut text) = read_text(&home.join(&rel)) else { continue };
        if rel == ".gitconfig" {
            text = without_credentials(&text);
        }
        if text.trim().is_empty() || looks_secret(&text) || total + text.len() > MAX_TOTAL_BYTES {
            continue;
        }
        total += text.len();
        out.push(SetupFile { path: rel, text });
    }
    out
}

fn quote(s: &str) -> String {
    format!("'{}'", s.replace('\'', "'\\''"))
}

fn base64(bytes: &[u8]) -> String {
    const T: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut out = String::with_capacity(bytes.len().div_ceil(3) * 4);
    for chunk in bytes.chunks(3) {
        let b = [chunk[0], *chunk.get(1).unwrap_or(&0), *chunk.get(2).unwrap_or(&0)];
        let n = (u32::from(b[0]) << 16) | (u32::from(b[1]) << 8) | u32::from(b[2]);
        for i in 0..4 {
            if i <= chunk.len() {
                out.push(T[((n >> (18 - 6 * i)) & 63) as usize] as char);
            } else {
                out.push('=');
            }
        }
    }
    out
}

/// The shell lines that write `files` under the machine's home, each only when missing, run as
/// whoever runs them (the warm command runs them as the work user). Empty for no files.
pub fn write_lines(files: &[SetupFile]) -> String {
    files
        .iter()
        .map(|f| {
            let path = quote(&format!("{MACHINE_HOME}/{}", f.path));
            format!(
                "p={path}; [ -e \"$p\" ] || {{ mkdir -p \"$(dirname \"$p\")\" && printf %s {} | base64 -d > \"$p\"; }}; ",
                base64(f.text.as_bytes())
            )
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_url_with_a_password_is_secret_and_a_plain_one_is_not() {
        assert!(looks_secret(
            "[url \"https://me:abc123@github.com/\"]\n\tinsteadOf = https://github.com/"
        ));
        assert!(!looks_secret("[url \"git@github.com:\"]\n\tinsteadOf = https://github.com/"));
        assert!(!looks_secret("see https://example.com/a@b and ssh://git@host/x"));
    }

    fn home(tag: &str) -> std::path::PathBuf {
        let dir = std::env::temp_dir().join(format!("spare-setup-{tag}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    fn put(home: &Path, rel: &str, text: &str) {
        let p = home.join(rel);
        std::fs::create_dir_all(p.parent().unwrap()).unwrap();
        std::fs::write(p, text).unwrap();
    }

    #[test]
    fn the_persons_instructions_skills_and_git_identity_go_and_secrets_stay() {
        let h = home("carry");
        put(&h, ".claude/CLAUDE.md", "Use tabs.\n");
        put(&h, ".claude/skills/deploy/SKILL.md", "# deploy\n");
        put(&h, ".claude/agents/review.md", "reviewer\n");
        put(&h, ".claude/commands/leak.md", "token sk-ant-abc\n");
        put(&h, ".claude/skills/.hidden", "x");
        put(&h, ".claude/settings.json", "{}");
        put(&h, ".codex/config.toml", "[mcp_servers.x]\n");
        put(
            &h,
            ".gitconfig",
            "[user]\n\tname = A\n[credential]\n\thelper = osxkeychain\n[alias]\n\tst = status\n",
        );
        let got = read(&h, None);
        let paths: Vec<&str> = got.iter().map(|f| f.path.as_str()).collect();
        assert_eq!(
            paths,
            [
                ".claude/CLAUDE.md",
                ".gitconfig",
                ".claude/skills/deploy/SKILL.md",
                ".claude/agents/review.md"
            ]
        );
        let git = &got[1].text;
        assert!(git.contains("name = A") && git.contains("st = status"), "{git}");
        assert!(!git.contains("osxkeychain"), "{git}");
        assert!(read(&h, Some("0")).is_empty());
        std::fs::remove_dir_all(&h).unwrap();
    }

    #[test]
    fn a_big_file_and_the_total_cap_leave_files_out() {
        let h = home("cap");
        put(&h, ".claude/CLAUDE.md", &"x".repeat(usize::try_from(MAX_FILE_BYTES).unwrap() + 1));
        for i in 0..6 {
            put(&h, &format!(".claude/agents/a{i}.md"), &"y".repeat(60 * 1024));
        }
        let got = read(&h, None);
        assert!(got.iter().all(|f| f.path != ".claude/CLAUDE.md"));
        assert_eq!(got.len(), 4, "256 KiB holds four 60 KiB files");
        std::fs::remove_dir_all(&h).unwrap();
    }

    #[test]
    fn the_lines_write_only_missing_files_and_decode_to_the_text() {
        let lines = write_lines(&[SetupFile { path: "a b/it's.md".into(), text: "hé\n".into() }]);
        assert!(lines.starts_with("p='/home/cmux/a b/it'\\''s.md'; [ -e \"$p\" ] ||"), "{lines}");
        assert!(lines.contains(&format!("printf %s {} | base64 -d", base64("hé\n".as_bytes()))));
        assert_eq!(base64(b"hello"), "aGVsbG8=");
        assert_eq!(base64(b"hi"), "aGk=");
        assert_eq!(base64(b"abc"), "YWJj");
        assert!(write_lines(&[]).is_empty());
        assert!(!path_ok("../x") && !path_ok("a//b") && path_ok(".claude/CLAUDE.md"));
    }

    #[test]
    #[cfg(unix)]
    fn the_lines_run_in_sh_write_a_missing_file_and_keep_an_existing_one() {
        let dir = home("sh");
        let files = [SetupFile { path: "n/new.md".into(), text: "new\n".into() }];
        let lines = write_lines(&files).replace(MACHINE_HOME, dir.to_str().unwrap());
        put(&dir, "kept.md", "mine\n");
        let keep = write_lines(&[SetupFile { path: "kept.md".into(), text: "theirs\n".into() }])
            .replace(MACHINE_HOME, dir.to_str().unwrap());
        let ok = std::process::Command::new("sh")
            .arg("-c")
            .arg(format!("{lines}{keep}true"))
            .status()
            .unwrap();
        assert!(ok.success());
        assert_eq!(std::fs::read_to_string(dir.join("n/new.md")).unwrap(), "new\n");
        assert_eq!(std::fs::read_to_string(dir.join("kept.md")).unwrap(), "mine\n");
        std::fs::remove_dir_all(&dir).unwrap();
    }
}
