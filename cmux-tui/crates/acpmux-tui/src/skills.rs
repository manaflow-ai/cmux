//! Local SKILL.md discovery and explicit skill context for any ACP harness.
use anyhow::Result;
use std::collections::{BTreeMap, HashSet};
use std::fs::{self, File};
use std::io::Read;
use std::path::{Path, PathBuf};

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Skill {
    pub id: String,
    pub name: String,
    pub description: String,
    pub body: String,
    pub path: PathBuf,
}
const MAX_BYTES: u64 = 1_048_576;
impl Skill {
    pub fn discover(cwd: &Path, extra: &[String]) -> Vec<Self> {
        let home = dirs::home_dir().unwrap_or_default();
        discover_with_home(cwd, &home, extra)
    }
}
fn discover_with_home(cwd: &Path, home: &Path, extra: &[String]) -> Vec<Skill> {
    let mut roots = Vec::new();
    for rel in [
        ".claude/skills",
        ".agents/skills",
        ".codex/skills",
        ".config/opencode/skills",
        ".acpmux/skills",
    ] {
        roots.push(home.join(rel));
    }
    let mut ancestors = Vec::new();
    for dir in cwd.ancestors() {
        if dir == home {
            break;
        }
        ancestors.push(dir);
        if dir.join(".git").exists() {
            break;
        }
    }
    ancestors.reverse();
    for dir in ancestors {
        for rel in [
            ".claude/skills",
            ".agents/skills",
            ".codex/skills",
            ".opencode/skills",
            ".acpmux/skills",
        ] {
            roots.push(dir.join(rel));
        }
    }
    for s in extra {
        roots.push(if let Some(p) = s.strip_prefix("~/") { home.join(p) } else { cwd.join(s) });
    }
    let mut found = BTreeMap::new();
    let mut visited = HashSet::new();
    let mut read_buf = Vec::with_capacity(4096);
    for root in roots {
        visited.clear();
        scan_root(&root, 0, &mut visited, &mut found, &mut read_buf);
    }
    found.into_values().collect()
}

fn scan_root(
    root: &Path,
    depth: usize,
    visited: &mut HashSet<PathBuf>,
    found: &mut BTreeMap<String, Skill>,
    read_buf: &mut Vec<u8>,
) {
    if depth > 12 {
        return;
    }
    // Probe with read_dir before canonicalize so non-existent roots incur 1 ENOENT
    // instead of a multi-component readlink walk.
    let Ok(entries) = fs::read_dir(root) else { return };
    let Ok(canonical) = fs::canonicalize(root) else { return };
    if !visited.insert(canonical.clone()) {
        return;
    }
    let mut items: Vec<(std::ffi::OsString, Option<fs::FileType>)> =
        entries.flatten().map(|e| (e.file_name(), e.file_type().ok())).collect();
    items.sort_by(|a, b| a.0.cmp(&b.0));
    for (file_name, ft) in items {
        let path = canonical.join(&file_name);
        let (is_file, is_dir, is_symlink) = match ft {
            Some(t) if t.is_file() => (true, false, false),
            Some(t) if t.is_dir() => (false, true, false),
            Some(t) if t.is_symlink() => match fs::metadata(&path) {
                Ok(m) => (m.is_file(), m.is_dir(), true),
                Err(_) => (false, false, true),
            },
            Some(_) => (false, false, false),
            None => match fs::metadata(&path) {
                Ok(m) => (m.is_file(), m.is_dir(), true),
                Err(_) => (false, false, true),
            },
        };
        if is_file && depth == 0 {
            let Some(name_str) = file_name.to_str() else { continue };
            if name_str == "SKILL.md" {
                continue;
            }
            let Some(stem) = name_str.strip_suffix(".md") else { continue };
            if let Some(s) = parse_skill(&path, stem, !is_symlink, read_buf) {
                found.insert(s.id.clone(), s);
            }
        } else if is_dir {
            let file = path.join("SKILL.md");
            let id = file_name.to_str().unwrap_or("");
            match try_open_skill_in_dir(&file, !is_symlink) {
                SkillFile::Found(f, len, canonical_file) => {
                    if let Some(s) = parse_skill_file(f, len, canonical_file, id, read_buf) {
                        found.insert(s.id.clone(), s);
                    }
                }
                SkillFile::Missing => {
                    scan_root(&path, depth.saturating_add(1), visited, found, read_buf);
                }
                SkillFile::Invalid => {}
            }
        }
    }
}

enum SkillFile {
    Found(File, u64, PathBuf),
    Missing,
    Invalid,
}

#[cfg(unix)]
fn open_nofollow(path: &Path) -> std::io::Result<File> {
    use std::os::unix::fs::OpenOptionsExt;
    fs::OpenOptions::new().read(true).custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK).open(path)
}

#[cfg(unix)]
fn open_nonblock(path: &Path) -> std::io::Result<File> {
    use std::os::unix::fs::OpenOptionsExt;
    fs::OpenOptions::new().read(true).custom_flags(libc::O_NONBLOCK).open(path)
}

fn try_open_skill_in_dir(path: &Path, parent_canonical: bool) -> SkillFile {
    #[cfg(unix)]
    if parent_canonical {
        match open_nofollow(path) {
            Ok(file) => {
                if let Ok(m) = file.metadata()
                    && m.is_file()
                {
                    return SkillFile::Found(file, m.len(), path.to_path_buf());
                }
                return SkillFile::Missing;
            }
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => return SkillFile::Missing,
            Err(e) if e.raw_os_error() == Some(libc::ELOOP) => {
                // SKILL.md itself is a symlink: follow and canonicalize it.
            }
            Err(_) => {
                if !path.is_file() {
                    return SkillFile::Missing;
                }
                return SkillFile::Invalid;
            }
        }
    }
    #[cfg(unix)]
    let open_res = open_nonblock(path);
    #[cfg(not(unix))]
    let open_res = if path.is_file() {
        File::open(path)
    } else {
        return SkillFile::Missing;
    };
    match open_res {
        Ok(file) => {
            let Ok(m) = file.metadata() else {
                return SkillFile::Missing;
            };
            if !m.is_file() {
                return SkillFile::Missing;
            }
            let Ok(canon) = fs::canonicalize(path) else {
                return SkillFile::Invalid;
            };
            SkillFile::Found(file, m.len(), canon)
        }
        Err(_) => SkillFile::Missing,
    }
}

fn valid_skill_id(id: &str) -> bool {
    !id.is_empty()
        && id.bytes().all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.'))
}

fn parse_skill(
    path: &Path,
    id: &str,
    already_canonical: bool,
    read_buf: &mut Vec<u8>,
) -> Option<Skill> {
    if !valid_skill_id(id) {
        return None;
    }
    #[cfg(unix)]
    let file = open_nonblock(path).ok()?;
    #[cfg(not(unix))]
    let file = File::open(path).ok()?;
    let meta = file.metadata().ok()?;
    if !meta.is_file() {
        return None;
    }
    let len = meta.len();
    let canon = if already_canonical { path.to_path_buf() } else { fs::canonicalize(path).ok()? };
    parse_skill_file(file, len, canon, id, read_buf)
}

fn read_bounded(file: &mut File, len: u64, buf: &mut Vec<u8>) -> Option<()> {
    if len > MAX_BYTES {
        return None;
    }
    let target = usize::try_from(len).unwrap_or(0);
    buf.clear();
    // Single-read fast path: size buffer to `len + 1` so one `read(2)` returns the full file
    // without calling `lseek(2)` or `statx(2)` again inside std::io::Read::read_to_end.
    let cap = target
        .saturating_add(1)
        .min(usize::try_from(MAX_BYTES).unwrap_or(usize::MAX).saturating_add(1));
    if buf.capacity() < cap {
        buf.reserve(cap.saturating_sub(buf.len()));
    }
    let mut stack = [0u8; 8192];
    loop {
        let n = file.read(&mut stack).ok()?;
        if n == 0 {
            break;
        }
        if buf.len().saturating_add(n) as u64 > MAX_BYTES {
            return None;
        }
        if let Some(chunk) = stack.get(..n) {
            buf.extend_from_slice(chunk);
        }
        // If we already read at least `target` bytes and the read was short of `stack.len()`,
        // on regular files EOF is reached in a single `read(2)` syscall.
        if n < stack.len() && buf.len() >= target {
            break;
        }
    }
    Some(())
}

fn parse_skill_file(
    mut file: File,
    len: u64,
    canonical_path: PathBuf,
    id: &str,
    read_buf: &mut Vec<u8>,
) -> Option<Skill> {
    if !valid_skill_id(id) {
        return None;
    }
    read_bounded(&mut file, len, read_buf)?;
    let text = std::str::from_utf8(read_buf).ok()?;
    let (name, description, body) = parse_frontmatter(text, id);
    if body.is_empty() {
        return None;
    }
    Some(Skill { id: id.into(), name, description, body, path: canonical_path })
}

fn parse_frontmatter(text: &str, id: &str) -> (String, String, String) {
    let mut name = id.to_owned();
    let mut desc = String::new();
    let mut body = text;
    let mut lines = text.split_inclusive('\n');
    if let Some(first) = lines.next()
        && first.trim() == "---"
    {
        let mut offset = first.len();
        let mut folded = false;
        for line in lines {
            offset = offset.saturating_add(line.len());
            if line.trim() == "---" {
                body = text.get(offset..).unwrap_or_default();
                break;
            }
            let raw = line.trim();
            if let Some(v) = raw.strip_prefix("name:") {
                name = v.trim().trim_matches(['"', '\'']).to_owned();
                folded = false;
            } else if let Some(v) = raw.strip_prefix("description:") {
                let v = v.trim();
                folded = v.starts_with(['>', '|']);
                if !folded {
                    desc = v.trim_matches(['"', '\'']).to_owned();
                }
            } else if folded && line.starts_with([' ', '\t']) {
                if !desc.is_empty() {
                    desc.push(' ');
                }
                desc.push_str(raw);
            } else {
                folded = false;
            }
        }
    }
    (name, desc, body.trim().to_owned())
}

fn references(text: &str, prefix: &str) -> Vec<String> {
    let Some(trigger) = prefix.chars().next() else { return vec![] };
    let mut out: Vec<String> = Vec::new();
    let bytes = text.as_bytes();
    if let Ok(tb) = u8::try_from(u32::from(trigger))
        && tb.is_ascii()
        && text.is_ascii()
    {
        let mut i = 0_usize;
        let mut code = false;
        while let Some(&b) = bytes.get(i) {
            if b == b'`' {
                code = !code;
                i = i.saturating_add(1);
                continue;
            }
            if !code && b == tb {
                let boundary = i == 0
                    || bytes.get(i.saturating_sub(1)).is_some_and(|&p| {
                        p.is_ascii_whitespace() || matches!(p, 0x0b | b'(' | b'[' | b'{')
                    });
                if boundary {
                    let start = i.saturating_add(1);
                    let mut end = start;
                    while bytes.get(end).is_some_and(|&c| {
                        c.is_ascii_alphanumeric() || matches!(c, b'-' | b'_' | b'.')
                    }) {
                        end = end.saturating_add(1);
                    }
                    let id = text.get(start..end).unwrap_or_default().trim_end_matches('.');
                    // Shell variables and path references remain literal.
                    if !id.is_empty()
                        && !id
                            .bytes()
                            .all(|c| c.is_ascii_uppercase() || c == b'_' || c.is_ascii_digit())
                        && bytes.get(end) != Some(&b'/')
                        && !out.iter().any(|existing| existing == id)
                    {
                        out.push(id.to_owned());
                    }
                    i = end;
                    continue;
                }
            }
            i = i.saturating_add(1);
        }
        return out;
    }
    let mut prev: Option<char> = None;
    let mut code = false;
    let mut skip_until = 0_usize;
    for (idx, ch) in text.char_indices() {
        if idx < skip_until {
            continue;
        }
        if ch == '`' {
            code = !code;
            prev = Some(ch);
            continue;
        }
        let boundary = prev.is_none_or(|c| c.is_whitespace() || matches!(c, '(' | '[' | '{'));
        if !code && boundary && ch == trigger {
            let start = idx.saturating_add(ch.len_utf8());
            let mut end = start;
            while bytes
                .get(end)
                .is_some_and(|&b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.'))
            {
                end = end.saturating_add(1);
            }
            let id = text.get(start..end).unwrap_or_default().trim_end_matches('.');
            // Shell variables and path references remain literal.
            if !id.is_empty()
                && !id.bytes().all(|b| b.is_ascii_uppercase() || b == b'_' || b.is_ascii_digit())
                && bytes.get(end) != Some(&b'/')
                && !out.iter().any(|existing| existing == id)
            {
                out.push(id.to_owned());
            }
            prev = if end > start {
                bytes.get(end.saturating_sub(1)).map(|&b| char::from(b))
            } else {
                Some(ch)
            };
            skip_until = end;
        } else {
            prev = Some(ch);
        }
    }
    out
}

/// Preserve the user's compact invocation and attach the selected skill body,
/// origin, and base directory. No shell expansion or skill execution occurs.
pub fn expand(text: &str, skills: &[Skill], prefix: &str) -> Result<String> {
    let ids = references(text, prefix);
    let mut out = text.to_owned();
    for id in ids {
        let Some(s) = skills.iter().find(|s| s.id == id) else { continue };
        let content = fs::read_to_string(&s.path)?;
        anyhow::ensure!(content.len() as u64 <= MAX_BYTES, "Skill {id} is too large");
        let (_, _, body) = parse_frontmatter(&content, &id);
        let base = s.path.parent().unwrap_or_else(|| Path::new("."));
        out.push_str(&format!("\n\n<skill name=\"{}\">\nSource: {}\nBase directory: {}\nResolve relative scripts and references against this base directory.\n\n{}\n</skill>", id, s.path.display(), base.display(), body));
    }
    Ok(out)
}

#[cfg(test)]
mod perf_tests {
    use super::*;

    #[test]
    fn discover_reads_regular_flat_and_nested_skills() {
        let dir = std::env::temp_dir().join(format!("acpmux_tui_skills_{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        let repo = dir.join("repo");
        fs::create_dir_all(repo.join(".git")).unwrap();
        let root = repo.join(".claude/skills");
        fs::create_dir_all(root.join("alpha")).unwrap();
        fs::write(
            root.join("alpha/SKILL.md"),
            "---\nname: Alpha\ndescription: First skill\n---\nRun alpha.\n",
        )
        .unwrap();
        fs::write(root.join("beta.md"), "---\nname: Beta\n---\nRun beta.\n").unwrap();
        #[cfg(unix)]
        {
            let target_dir = dir.join("linked_target");
            fs::create_dir_all(&target_dir).unwrap();
            fs::write(target_dir.join("SKILL.md"), "---\nname: Gamma\n---\nRun gamma.\n").unwrap();
            let _ = std::os::unix::fs::symlink(&target_dir, root.join("gamma"));
        }

        let found = discover_with_home(&repo, &dir.join("empty_home"), &[]);
        let ids: Vec<&str> = found.iter().map(|s| s.id.as_str()).collect();
        assert!(ids.contains(&"alpha"));
        assert!(ids.contains(&"beta"));
        #[cfg(unix)]
        assert!(ids.contains(&"gamma"));
        let _ = fs::remove_dir_all(&dir);
    }

    #[cfg(unix)]
    #[test]
    fn discover_skips_fifo_skill_without_blocking() {
        use std::ffi::CString;
        use std::os::unix::ffi::OsStrExt;
        use std::os::unix::fs::symlink;

        let dir =
            std::env::temp_dir().join(format!("acpmux-tui-skills-fifo-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        let repo = dir.join("repo");
        let skills_root = repo.join(".claude").join("skills");
        let fifo_dir = skills_root.join("fifo-direct");
        let link_dir = skills_root.join("fifo-symlink");
        let ok_dir = skills_root.join("regular-skill");
        fs::create_dir_all(&fifo_dir).unwrap();
        fs::create_dir_all(&link_dir).unwrap();
        fs::create_dir_all(&ok_dir).unwrap();

        let fifo_path = fifo_dir.join("SKILL.md");
        let c_fifo = CString::new(fifo_path.as_os_str().as_bytes()).unwrap();
        assert_eq!(unsafe { libc::mkfifo(c_fifo.as_ptr(), 0o600) }, 0);
        symlink(&fifo_path, link_dir.join("SKILL.md")).unwrap();
        fs::write(ok_dir.join("SKILL.md"), "---\ndescription: works\n---\nbody\n").unwrap();

        let found = discover_with_home(&repo, &dir.join("empty_home"), &[]);
        let ids: Vec<&str> = found.iter().map(|s| s.id.as_str()).collect();
        assert!(ids.contains(&"regular-skill"));
        assert!(!ids.contains(&"fifo-direct"));
        assert!(!ids.contains(&"fifo-symlink"));

        let _ = fs::remove_dir_all(&dir);
    }
}
