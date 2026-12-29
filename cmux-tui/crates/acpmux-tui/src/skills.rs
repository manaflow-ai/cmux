//! Local SKILL.md discovery and explicit skill context for any ACP harness.
use anyhow::Result;
use std::collections::{BTreeMap, HashSet};
use std::fs;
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
    for root in roots {
        scan_root(&root, 0, &mut HashSet::new(), &mut found);
    }
    found.into_values().collect()
}
fn scan_root(
    root: &Path,
    depth: usize,
    visited: &mut HashSet<PathBuf>,
    found: &mut BTreeMap<String, Skill>,
) {
    if depth > 12 {
        return;
    }
    let Ok(canonical) = fs::canonicalize(root) else { return };
    if !visited.insert(canonical) {
        return;
    }
    let Ok(entries) = fs::read_dir(root) else { return };
    let mut paths: Vec<_> = entries.flatten().map(|e| e.path()).collect();
    paths.sort();
    for path in paths {
        if path.is_file()
            && depth == 0
            && path.extension().and_then(|e| e.to_str()) == Some("md")
            && path.file_name().and_then(|n| n.to_str()) != Some("SKILL.md")
        {
            if let Some(s) =
                parse_skill(&path, path.file_stem().and_then(|n| n.to_str()).unwrap_or(""))
            {
                found.insert(s.id.clone(), s);
            }
        } else if path.is_dir() {
            let file = path.join("SKILL.md");
            if file.is_file() {
                if let Some(s) =
                    parse_skill(&file, path.file_name().and_then(|n| n.to_str()).unwrap_or(""))
                {
                    found.insert(s.id.clone(), s);
                }
            } else {
                scan_root(&path, depth + 1, visited, found);
            }
        }
    }
}
fn parse_skill(path: &Path, id: &str) -> Option<Skill> {
    if id.is_empty()
        || !id.chars().all(|c| c.is_ascii_alphanumeric() || matches!(c, '-' | '_' | '.'))
    {
        return None;
    }
    if fs::metadata(path).ok()?.len() > MAX_BYTES {
        return None;
    }
    let text = fs::read_to_string(path).ok()?;
    let (name, description, body) = parse_frontmatter(&text, id);
    if body.is_empty() {
        return None;
    }
    Some(Skill { id: id.into(), name, description, body, path: fs::canonicalize(path).ok()? })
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
            offset += line.len();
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
    if trigger.is_ascii() && text.is_ascii() {
        let tb = trigger as u8;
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
                && !id
                    .bytes()
                    .all(|b| b.is_ascii_uppercase() || b == b'_' || b.is_ascii_digit())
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
        let base = s.path.parent().unwrap_or_else(|| std::path::Path::new("."));
        out.push_str(&format!("\n\n<skill name=\"{}\">\nSource: {}\nBase directory: {}\nResolve relative scripts and references against this base directory.\n\n{}\n</skill>", id, s.path.display(), base.display(), body));
    }
    Ok(out)
}
