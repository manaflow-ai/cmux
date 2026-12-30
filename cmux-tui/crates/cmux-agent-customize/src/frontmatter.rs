//! The YAML frontmatter of a SKILL.md or a slash command file: the `---` block at the top.
//!
//! Both CLIs read it as YAML, so a `description: >-` block scalar, a quoted value or a value
//! continued on the next lines all count (48 of the 88 skills on Leo's Mac use a block scalar,
//! which a one-line reader turns into the text `>-`).

use yaml_rust::{Yaml, YamlLoader};

/// The string fields of one frontmatter block that cmux shows.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Frontmatter {
    pub name: Option<String>,
    pub description: Option<String>,
    /// Claude Code: `disable-model-invocation: true` keeps the skill out of the model's list.
    pub disable_model_invocation: bool,
    /// A Claude Code subagent's `model` (`sonnet`, `opus`, `inherit`, a full id).
    pub model: Option<String>,
    /// A Claude Code subagent's `color`.
    pub color: Option<String>,
    /// A Claude Code subagent's `tools`: a comma-separated string or a YAML list; empty is every tool.
    pub tools: Vec<String>,
}

/// `text`'s `---` block (without its fences) and what follows its closing line, or `None` when it
/// has none.
fn split(text: &str) -> Option<(&str, &str)> {
    let text = text.strip_prefix('\u{feff}').unwrap_or(text);
    let body = text.strip_prefix("---\n").or_else(|| text.strip_prefix("---\r\n"))?;
    let end = body
        .match_indices("\n---")
        .map(|(at, _)| at)
        .find(|&at| {
            matches!(
                body.get(at.saturating_add(4)..).unwrap_or_default().chars().next(),
                None | Some('\n' | '\r' | ' ' | '\t')
            )
        })
        .or_else(|| body.starts_with("---").then_some(0))?;
    let close = if end == 0 && body.starts_with("---") { 3 } else { end.saturating_add(4) };
    let rest = body.get(close.min(body.len())..).unwrap_or_default();
    let rest = rest.split_once('\n').map_or("", |(_, after)| after);
    Some((body.get(..end)?, rest))
}

/// What follows the frontmatter of `text` (the prompt of a slash command file); all of `text`
/// when it has no `---` block.
pub fn body(text: &str) -> &str {
    split(text).map_or(text, |(_, rest)| rest)
}

/// The frontmatter of `text`, or `None` when it has no `---` block or the block is not a YAML map.
pub fn parse(text: &str) -> Option<Frontmatter> {
    let (block, _) = split(text)?;
    if let Some(fast) = parse_fast(block) {
        return Some(fast);
    }
    parse_yaml(block)
}

fn is_plain_key(key: &str) -> bool {
    !key.is_empty() && key.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
}

/// Whether `val` (already trimmed of leading/trailing ASCII spaces) is an unambiguous single-line
/// plain YAML string scalar whose `yaml_rust` representation is identical to `val`.
fn is_safe_plain_scalar(val: &str) -> bool {
    let Some(&first) = val.as_bytes().first() else {
        return false;
    };
    if matches!(
        first,
        b'-' | b'?'
            | b':'
            | b','
            | b'['
            | b']'
            | b'{'
            | b'}'
            | b'#'
            | b'&'
            | b'*'
            | b'!'
            | b'|'
            | b'>'
            | b'\''
            | b'"'
            | b'%'
            | b'@'
            | b'`'
            | b'~'
            | b'+'
            | b'.'
            | b'0'..=b'9'
    ) {
        return false;
    }
    if val.ends_with(':')
        || val.contains('\t')
        || val.contains(": ")
        || val.contains(" #")
        || matches!(val, "null" | "Null" | "NULL" | "True" | "TRUE" | "False" | "FALSE")
    {
        return false;
    }
    true
}

/// Unquotes a simple single-line `'...'` or `"..."` scalar with no escapes or embedded quotes.
fn parse_simple_quoted(val: &str) -> Option<&str> {
    let bytes = val.as_bytes();
    if bytes.len() < 2 {
        return None;
    }
    let first = *bytes.first()?;
    let last = *bytes.last()?;
    if first != last {
        return None;
    }
    let inner = val.get(1..bytes.len().saturating_sub(1))?;
    match first {
        b'\'' => (!inner.contains('\'') && !inner.contains('\t')).then_some(inner.trim()),
        b'"' => (!inner.contains('"') && !inner.contains('\\') && !inner.contains('\t'))
            .then_some(inner.trim()),
        _ => None,
    }
}

/// Fast path for flat YAML frontmatter maps (plain scalars, simple quoted scalars, `>`/`>-`/`|`/`|-`
/// block scalars, and indented `- item` lists for `tools`). Returns `None` on any construct where
/// `yaml_rust` might behave subtly, delegating to [`parse_yaml`] for exact parity.
fn parse_fast(block: &str) -> Option<Frontmatter> {
    let mut out = Frontmatter::default();
    let mut seen_known: u8 = 0;
    let mut rest = block;

    fn next_line(s: &str) -> Option<(&str, &str)> {
        if s.is_empty() {
            return None;
        }
        match s.split_once('\n') {
            Some((line, tail)) => Some((line.strip_suffix('\r').unwrap_or(line), tail)),
            None => Some((s.strip_suffix('\r').unwrap_or(s), "")),
        }
    }

    fn peek_line(s: &str) -> Option<&str> {
        if s.is_empty() {
            return None;
        }
        let line = match s.split_once('\n') {
            Some((line, _)) => line,
            None => s,
        };
        Some(line.strip_suffix('\r').unwrap_or(line))
    }

    while let Some((line, after)) = next_line(rest) {
        if line.bytes().all(|b| b == b' ') {
            rest = after;
            continue;
        }
        let first_byte = *line.as_bytes().first()?;
        // Comments, indented lines, tabs, or document markers fall back to full YAML.
        if matches!(first_byte, b' ' | b'\t' | b'#')
            || line.starts_with("---")
            || line.starts_with("...")
        {
            return None;
        }

        let (key, after_colon) = line.split_once(':')?;
        if !is_plain_key(key) {
            return None;
        }
        // In YAML, a mapping colon must be followed by EOF or space.
        if !after_colon.is_empty() && !after_colon.starts_with(' ') {
            return None;
        }

        let known_bit: u8 = match key {
            "name" => 1 << 0,
            "description" => 1 << 1,
            "disable-model-invocation" => 1 << 2,
            "model" => 1 << 3,
            "color" => 1 << 4,
            "tools" => 1 << 5,
            _ => 0,
        };
        if known_bit != 0 {
            // Duplicate known key: fall back to yaml_rust's last-write semantics.
            if (seen_known & known_bit) != 0 {
                return None;
            }
            seen_known |= known_bit;
        }

        let val = after_colon.trim_matches(' ');
        if val.contains('\t') {
            return None;
        }

        rest = after;

        // 1. Block scalar: `>`, `>-`, `|`, `|-`.
        if matches!(val, ">" | ">-" | "|" | "|-") {
            let folded = val.starts_with('>');
            let mut indent: Option<usize> = None;
            let mut collected = String::new();
            let mut first_content = true;
            while let Some(next) = peek_line(rest) {
                if next.bytes().all(|b| b == b' ') {
                    if folded {
                        // Blank lines inside folded scalars have subtle YAML folding rules.
                        return None;
                    }
                    let Some((_, tail)) = next_line(rest) else { break };
                    rest = tail;
                    if !first_content {
                        collected.push('\n');
                    }
                    continue;
                }
                if next.starts_with('\t') {
                    return None;
                }
                let spaces = next.bytes().take_while(|&b| b == b' ').count();
                if spaces == 0 {
                    break;
                }
                let base = match indent {
                    Some(b) => b,
                    None => {
                        indent = Some(spaces);
                        spaces
                    }
                };
                if spaces < base {
                    return None;
                }
                if folded && spaces > base {
                    // More-indented lines inside folded scalars preserve newlines.
                    return None;
                }
                let Some((_, tail)) = next_line(rest) else { break };
                rest = tail;
                let content = next.get(base..)?;
                if content.contains('\t') {
                    return None;
                }
                if !first_content {
                    collected.push(if folded { ' ' } else { '\n' });
                }
                collected.push_str(content);
                first_content = false;
            }
            let trimmed = collected.trim();
            if !trimmed.is_empty() && known_bit != 0 {
                let s =
                    if trimmed.len() == collected.len() { collected } else { trimmed.to_owned() };
                assign_scalar(&mut out, key, s);
            }
            continue;
        }

        // 2. Empty value after colon: either null or an indented list for `tools`.
        if val.is_empty() {
            let mut saw_indented = false;
            let mut list_indent: Option<usize> = None;
            while let Some(next) = peek_line(rest) {
                if next.bytes().all(|b| b == b' ') {
                    let Some((_, tail)) = next_line(rest) else { break };
                    rest = tail;
                    continue;
                }
                if next.starts_with('\t') {
                    return None;
                }
                let spaces = next.bytes().take_while(|&b| b == b' ').count();
                if spaces == 0 {
                    break;
                }
                saw_indented = true;
                if key != "tools" {
                    return None;
                }
                match list_indent {
                    Some(b) if b != spaces => return None,
                    None => list_indent = Some(spaces),
                    _ => {}
                }
                let item_part = next.get(spaces..)?;
                let item = item_part.strip_prefix("- ")?;
                let trimmed = item.trim_matches(' ');
                if !is_safe_plain_scalar(trimmed) || matches!(trimmed, "true" | "false") {
                    return None;
                }
                let Some((_, tail)) = next_line(rest) else { break };
                rest = tail;
                let cleaned = trimmed.trim();
                if !cleaned.is_empty() {
                    out.tools.push(cleaned.to_owned());
                }
            }
            if saw_indented && key != "tools" {
                return None;
            }
            continue;
        }

        // 3. Single-line scalar: make sure the next non-blank line is not an indented continuation.
        if let Some(next) = peek_line(rest)
            && !next.bytes().all(|b| b == b' ')
            && matches!(next.as_bytes().first(), Some(b' ' | b'\t'))
        {
            return None;
        }

        let parsed = if let Some(quoted) = parse_simple_quoted(val) {
            quoted
        } else if is_safe_plain_scalar(val) {
            val.trim()
        } else {
            return None;
        };

        if !parsed.is_empty() && known_bit != 0 {
            assign_scalar_str(&mut out, key, parsed);
        }
    }

    Some(out)
}

fn assign_scalar(out: &mut Frontmatter, key: &str, value: String) {
    match key {
        "name" => out.name = Some(value),
        "description" => out.description = Some(value),
        "disable-model-invocation" => out.disable_model_invocation = value == "true",
        "model" => out.model = Some(value),
        "color" => out.color = Some(value),
        "tools" => push_csv_tools(&mut out.tools, &value),
        _ => {}
    }
}

fn assign_scalar_str(out: &mut Frontmatter, key: &str, value: &str) {
    match key {
        "name" => out.name = Some(value.to_owned()),
        "description" => out.description = Some(value.to_owned()),
        "disable-model-invocation" => out.disable_model_invocation = value == "true",
        "model" => out.model = Some(value.to_owned()),
        "color" => out.color = Some(value.to_owned()),
        "tools" => push_csv_tools(&mut out.tools, value),
        _ => {}
    }
}

fn push_csv_tools(out: &mut Vec<String>, text: &str) {
    for part in text.split(',') {
        let trimmed = part.trim();
        if !trimmed.is_empty() {
            out.push(trimmed.to_owned());
        }
    }
}

fn yaml_scalar_to_string(value: Yaml) -> Option<String> {
    let text = match value {
        Yaml::String(text) => {
            let trimmed = text.trim();
            if trimmed.len() == text.len() { text } else { trimmed.to_owned() }
        }
        Yaml::Integer(n) => n.to_string(),
        Yaml::Real(text) => text,
        Yaml::Boolean(b) => b.to_string(),
        _ => return None,
    };
    (!text.is_empty()).then_some(text)
}

fn parse_yaml(block: &str) -> Option<Frontmatter> {
    let docs = YamlLoader::load_from_str(block).ok()?;
    let map = match docs.into_iter().next() {
        Some(Yaml::Hash(map)) => map,
        // An empty block is a map with nothing in it.
        None | Some(Yaml::Null) => return Some(Frontmatter::default()),
        Some(_) => return None,
    };
    let mut out = Frontmatter::default();
    for (key, value) in map {
        let Yaml::String(key) = key else { continue };
        match key.as_str() {
            "name" => out.name = yaml_scalar_to_string(value),
            "description" => out.description = yaml_scalar_to_string(value),
            "disable-model-invocation" => {
                out.disable_model_invocation =
                    yaml_scalar_to_string(value).as_deref() == Some("true");
            }
            "model" => out.model = yaml_scalar_to_string(value),
            "color" => out.color = yaml_scalar_to_string(value),
            "tools" => {
                out.tools.clear();
                match value {
                    Yaml::Array(items) => {
                        for item in items {
                            if let Some(t) = item.as_str() {
                                let trimmed = t.trim();
                                if !trimmed.is_empty() {
                                    out.tools.push(trimmed.to_owned());
                                }
                            }
                        }
                    }
                    other => {
                        if let Some(text) = yaml_scalar_to_string(other) {
                            push_csv_tools(&mut out.tools, &text);
                        }
                    }
                }
            }
            _ => {}
        }
    }
    Some(out)
}

/// `name` and `description`, both present: the one rule cmux's own skills folder keeps.
pub fn name_and_description(text: &str) -> Option<(String, String)> {
    let front = parse(text)?;
    Some((front.name?, front.description?))
}

#[cfg(test)]
#[path = "frontmatter_tests.rs"]
mod tests;
