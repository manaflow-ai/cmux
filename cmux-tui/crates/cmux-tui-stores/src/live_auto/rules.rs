//! What a save is, by the rules `scripts/cmux-next/live_apply.py` uses: one
//! copy of them in the watched checkout, which both read. The path rules are
//! `docs/benches/relevance-map.toml`'s `[[live_rule]]` table (live_apply.py
//! reads it through its generated block), in order, the first match deciding;
//! the Swift diff-line rules and the verdict order are
//! `scripts/cmux-next/live-apply-rules.json`. A file's kind is the same verdict
//! `live_apply.py classify` gives it (`no-app`, `web-live`, `strings`,
//! `daemon`, `swift-live`, `rebuild`, `ios-only`); its change class is the
//! first class of `.github/change-classes.json` whose paths match it
//! (fnmatch: `*` also crosses `/`); and a path the app FFI archive is built
//! from (`live_apply.py --ffi-closure`, `cmux_next_route.app_ffi_inputs`)
//! is marked too.

use std::path::Path;

use regex::Regex;
use serde::Deserialize;

/// The Swift line rules and verdict order, relative to the checkout.
pub const RULES_FILE: &str = "scripts/cmux-next/live-apply-rules.json";
/// The relevance map, whose `[[live_rule]]` table is the path rules.
pub const MAP_FILE: &str = "docs/benches/relevance-map.toml";
/// The change classes, relative to the checkout.
pub const CLASSES_FILE: &str = ".github/change-classes.json";

/// `live_apply.py`'s verdicts, heaviest first.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub enum Kind {
    Rebuild,
    SwiftLive,
    Daemon,
    WebLive,
    Strings,
    IosOnly,
    NoApp,
}

impl Kind {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Rebuild => "rebuild",
            Self::SwiftLive => "swift-live",
            Self::Daemon => "daemon",
            Self::WebLive => "web-live",
            Self::Strings => "strings",
            Self::IosOnly => "ios-only",
            Self::NoApp => "no-app",
        }
    }

    fn parse(name: &str) -> Option<Self> {
        Some(match name {
            "rebuild" => Self::Rebuild,
            "swift-live" => Self::SwiftLive,
            "daemon" => Self::Daemon,
            "web-live" => Self::WebLive,
            "strings" => Self::Strings,
            "ios-only" => Self::IosOnly,
            "no-app" => Self::NoApp,
            _ => return None,
        })
    }
}

/// A saved file as git sees it against the checkout's HEAD.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Status {
    Added,
    Modified,
    Deleted,
}

/// One file's verdict: its kind, and why it needs a build when it does.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Verdict {
    pub kind: Kind,
    pub reasons: Vec<String>,
}

#[derive(Deserialize)]
struct RulesFile {
    order: Vec<String>,
    comment: String,
    stored: String,
    func: String,
    type_decl: String,
    static_let: String,
    file_let: String,
    entry: String,
    live_module: String,
    live_package: String,
    swift_module: String,
    case: String,
}

#[derive(Deserialize)]
struct MapFile {
    #[serde(default)]
    live_rule: Vec<LiveRuleEntry>,
}

#[derive(Deserialize)]
struct LiveRuleEntry {
    name: String,
    class: String,
    pattern: String,
    reason: Option<String>,
}

#[derive(Debug)]
enum FastRegex {
    Standard(Regex),
    Split {
        standard: Option<Regex>,
        neg_prefixes: Vec<(String, Regex)>,
        fancy: Option<Box<fancy_regex::Regex>>,
    },
    Fancy(Box<fancy_regex::Regex>),
}

fn is_plain_literal(s: &str) -> bool {
    !s.is_empty()
        && s.bytes().all(|b| {
            !matches!(
                b,
                b'\\'
                    | b'.'
                    | b'+'
                    | b'*'
                    | b'?'
                    | b'('
                    | b')'
                    | b'['
                    | b']'
                    | b'{'
                    | b'}'
                    | b'^'
                    | b'$'
                    | b'|'
            )
        })
}

/// Split a pattern on top-level `|` alternations when it has no top-level
/// inline flag modifiers (like `(?i)` / `(?m)`) that would span branches.
/// Returns `true` when `pattern` may contain a numeric (`\1`..`\9`) or named
/// (`\k<...>`, `(?P=...)`) backreference whose group index would shift if top-level
/// alternation branches were split across separate regexes.
fn has_backreference(pattern: &str) -> bool {
    let bytes = pattern.as_bytes();
    let mut i = 0usize;
    while let Some(&b) = bytes.get(i) {
        if b == b'\\' {
            match bytes.get(i.saturating_add(1)).copied() {
                Some(b'1'..=b'9' | b'k') => return true,
                _ => {
                    i = i.saturating_add(2);
                    continue;
                }
            }
        }
        if b == b'(' && bytes.get(i.saturating_add(1)..i.saturating_add(4)) == Some(b"?P=") {
            return true;
        }
        i = i.saturating_add(1);
    }
    false
}

fn split_top_level_alternations(pattern: &str) -> Option<Vec<&str>> {
    let bytes = pattern.as_bytes();
    let mut parts = Vec::new();
    let mut start = 0usize;
    let mut depth = 0usize;
    let mut class_start: Option<usize> = None;
    let mut i = 0usize;
    while let Some(&b) = bytes.get(i) {
        match b {
            b'\\' => {
                i = i.saturating_add(2);
                continue;
            }
            b'[' if class_start.is_none() => class_start = Some(i),
            b']' if class_start.is_some() => {
                if let Some(cs) = class_start {
                    let is_first = i == cs.saturating_add(1)
                        || (i == cs.saturating_add(2)
                            && bytes.get(cs.saturating_add(1)) == Some(&b'^'));
                    if !is_first {
                        class_start = None;
                    }
                }
            }
            b'(' if class_start.is_none() => {
                if depth == 0 && bytes.get(i.saturating_add(1)) == Some(&b'?') {
                    let next = bytes.get(i.saturating_add(2)).copied();
                    if matches!(next, Some(b'a'..=b'z' | b'A'..=b'Z' | b'-')) {
                        return None;
                    }
                }
                depth = depth.saturating_add(1);
            }
            b')' if class_start.is_none() => {
                depth = depth.checked_sub(1)?;
            }
            b'|' if class_start.is_none() && depth == 0 => {
                parts.push(pattern.get(start..i)?);
                start = i.saturating_add(1);
            }
            _ => {}
        }
        i = i.saturating_add(1);
    }
    if depth != 0 || class_start.is_some() {
        return None;
    }
    parts.push(pattern.get(start..)?);
    Some(parts)
}

/// Lower `^(?!LITERAL)REST` (where `LITERAL` has no regex metacharacters and
/// `REST` compiles as a standard anchored regex) into `(!starts_with, Regex)`.
fn try_lower_neg_prefix(branch: &str) -> Option<(String, Regex)> {
    let after_head = branch.strip_prefix("^(?!")?;
    let (prefix, rest) = after_head.split_once(')')?;
    if !is_plain_literal(prefix) {
        return None;
    }
    let anchored = format!("^(?:{rest})");
    let re = Regex::new(&anchored).ok()?;
    Some((prefix.to_owned(), re))
}

impl FastRegex {
    fn compile(pattern: &str) -> Result<Self, Box<fancy_regex::Error>> {
        let maybe_fancy =
            pattern.contains("(?=") || pattern.contains("(?!") || pattern.contains("(?<");
        if !maybe_fancy && let Ok(re) = Regex::new(pattern) {
            return Ok(Self::Standard(re));
        }
        if !has_backreference(pattern)
            && let Some(branches) = split_top_level_alternations(pattern)
        {
            let mut std_branches = Vec::new();
            let mut neg_prefixes = Vec::new();
            let mut fancy_branches = Vec::new();
            for branch in branches {
                let b_fancy =
                    branch.contains("(?=") || branch.contains("(?!") || branch.contains("(?<");
                if !b_fancy && Regex::new(branch).is_ok() {
                    std_branches.push(branch);
                } else if let Some(lowered) = try_lower_neg_prefix(branch) {
                    neg_prefixes.push(lowered);
                } else {
                    fancy_branches.push(branch);
                }
            }
            if !std_branches.is_empty() || !neg_prefixes.is_empty() {
                let standard = if std_branches.is_empty() {
                    None
                } else {
                    match Regex::new(&std_branches.join("|")) {
                        Ok(re) => Some(re),
                        Err(_) => {
                            return Ok(Self::Fancy(Box::new(fancy_regex::Regex::new(pattern)?)));
                        }
                    }
                };
                let fancy = if fancy_branches.is_empty() {
                    None
                } else {
                    Some(Box::new(fancy_regex::Regex::new(&fancy_branches.join("|"))?))
                };
                return Ok(Self::Split { standard, neg_prefixes, fancy });
            }
        }
        Ok(Self::Fancy(Box::new(fancy_regex::Regex::new(pattern)?)))
    }

    #[inline]
    fn is_match(&self, text: &str) -> bool {
        match self {
            Self::Standard(re) => re.is_match(text),
            Self::Split { standard, neg_prefixes, fancy } => {
                if standard.as_ref().is_some_and(|re| re.is_match(text)) {
                    return true;
                }
                for (prefix, re) in neg_prefixes {
                    if !text.starts_with(prefix.as_str()) && re.is_match(text) {
                        return true;
                    }
                }
                fancy.as_ref().is_some_and(|re| re.is_match(text).unwrap_or(false))
            }
            Self::Fancy(re) => re.is_match(text).unwrap_or(false),
        }
    }
}

/// One `[[live_rule]]`: a path it matches (Python `re.search`, using `regex`
/// when possible and `fancy_regex` for lookarounds) takes its kind, and a
/// rebuild its reason.
#[derive(Debug)]
struct PathRule {
    kind: Kind,
    pattern: FastRegex,
    reason: Option<String>,
}

#[derive(Deserialize)]
struct ClassesFile {
    classes: Vec<ClassEntry>,
}

#[derive(Deserialize)]
struct ClassEntry {
    name: String,
    paths: Vec<String>,
    swap: String,
}

#[derive(Debug)]
enum GlobPattern {
    Exact(String),
    Prefix(String),
    Suffix(String),
    General(String),
}

impl GlobPattern {
    fn compile(pattern: String) -> Self {
        if !pattern.contains(['*', '?']) {
            return Self::Exact(pattern);
        }
        if let Some(prefix) = pattern.strip_suffix('*')
            && !prefix.contains(['*', '?'])
        {
            return Self::Prefix(prefix.to_owned());
        }
        if let Some(suffix) = pattern.strip_prefix('*')
            && !suffix.contains(['*', '?'])
        {
            return Self::Suffix(suffix.to_owned());
        }
        Self::General(pattern)
    }

    #[inline]
    fn is_match(&self, path: &str) -> bool {
        match self {
            Self::Exact(lit) => path == lit,
            Self::Prefix(prefix) => {
                path.strip_prefix(prefix.as_str()).is_some_and(|rest| !rest.contains('\n'))
            }
            Self::Suffix(suffix) => {
                path.strip_suffix(suffix.as_str()).is_some_and(|rest| !rest.contains('\n'))
            }
            Self::General(pat) => fnmatch_matches(pat, path),
        }
    }
}

/// One `.github/change-classes.json` class.
#[derive(Debug)]
pub struct ChangeClass {
    pub name: String,
    pub swap: String,
    paths: Vec<GlobPattern>,
}

/// The paths the app FFI archive is built from: under an input, under no
/// excluded folder (`app_ffi_pin.is_input`).
#[derive(Clone, Debug, Default)]
pub struct FfiClosure {
    pub inputs: Vec<String>,
    pub excluded: Vec<String>,
}

impl FfiClosure {
    pub fn contains(&self, path: &str) -> bool {
        let under = |prefix: &String| {
            let prefix = prefix.trim_end_matches('/');
            path == prefix || path.strip_prefix(prefix).is_some_and(|rest| rest.starts_with('/'))
        };
        self.inputs.iter().any(under) && !self.excluded.iter().any(under)
    }
}

#[derive(Debug)]
pub struct Rules {
    order: Vec<Kind>,
    path_rules: Vec<PathRule>,
    // Swift diff-line rules, anchored at the line's start (Python `re.match`).
    comment: Regex,
    stored: Regex,
    func: Regex,
    type_decl: Regex,
    static_let: Regex,
    file_let: Regex,
    entry: Regex,
    case: Regex,
    live_module: Regex,
    live_package: Regex,
    swift_module: Regex,
    classes: Vec<ChangeClass>,
    pub ffi: FfiClosure,
}

fn compile(name: &str, pattern: &str) -> Result<Regex, String> {
    Regex::new(pattern).map_err(|error| format!("{RULES_FILE} {name}: {error}"))
}

fn anchored(name: &str, pattern: &str) -> Result<Regex, String> {
    compile(name, &format!("^(?:{pattern})"))
}

/// fnmatch as Python's: `*` is any run of non-newline characters (`/` too), `?` one.
fn fnmatch_matches(pattern: &str, text: &str) -> bool {
    if pattern.is_ascii() && text.is_ascii() {
        let p = pattern.as_bytes();
        let t = text.as_bytes();
        let (mut pi, mut ti) = (0usize, 0usize);
        let mut star: Option<(usize, usize)> = None;
        while ti < t.len() {
            let tb = t.get(ti).copied().unwrap_or(0);
            match p.get(pi).copied() {
                Some(b'*') => {
                    star = Some((pi, ti));
                    pi = pi.saturating_add(1);
                }
                Some(b'?') if tb != b'\n' => {
                    pi = pi.saturating_add(1);
                    ti = ti.saturating_add(1);
                }
                Some(pb) if pb == tb => {
                    pi = pi.saturating_add(1);
                    ti = ti.saturating_add(1);
                }
                _ => match star {
                    Some((sp, st)) if t.get(st).copied() != Some(b'\n') => {
                        pi = sp.saturating_add(1);
                        ti = st.saturating_add(1);
                        star = Some((sp, ti));
                    }
                    _ => return false,
                },
            }
        }
        return p.get(pi..).is_none_or(|rest| rest.iter().all(|&b| b == b'*'));
    }
    let p: Vec<char> = pattern.chars().collect();
    let t: Vec<char> = text.chars().collect();
    let (mut pi, mut ti) = (0usize, 0usize);
    let mut star: Option<(usize, usize)> = None;
    while ti < t.len() {
        let tc = t.get(ti).copied().unwrap_or('\0');
        match p.get(pi).copied() {
            Some('*') => {
                star = Some((pi, ti));
                pi = pi.saturating_add(1);
            }
            Some('?') if tc != '\n' => {
                pi = pi.saturating_add(1);
                ti = ti.saturating_add(1);
            }
            Some(pc) if pc == tc => {
                pi = pi.saturating_add(1);
                ti = ti.saturating_add(1);
            }
            _ => match star {
                Some((sp, st)) if t.get(st).copied() != Some('\n') => {
                    pi = sp.saturating_add(1);
                    ti = st.saturating_add(1);
                    star = Some((sp, ti));
                }
                _ => return false,
            },
        }
    }
    p.get(pi..).is_none_or(|rest| rest.iter().all(|&c| c == '*'))
}

fn collapse_whitespace(text: &str) -> std::borrow::Cow<'_, str> {
    if text.is_ascii() {
        let mut prev_space = false;
        let mut clean = true;
        for &b in text.as_bytes() {
            if b == b' ' {
                if prev_space {
                    clean = false;
                    break;
                }
                prev_space = true;
            } else if b.is_ascii_whitespace() || b == 0x0b {
                clean = false;
                break;
            } else {
                prev_space = false;
            }
        }
        if clean {
            return std::borrow::Cow::Borrowed(text);
        }
    }
    let mut out = String::with_capacity(text.len());
    let mut in_ws = false;
    for ch in text.chars() {
        if ch.is_whitespace() {
            if !in_ws {
                out.push(' ');
                in_ws = true;
            }
        } else {
            out.push(ch);
            in_ws = false;
        }
    }
    std::borrow::Cow::Owned(out)
}

impl Rules {
    /// The rules from their files' text. `classes` is optional: a checkout
    /// without change classes still routes, with no class named.
    pub fn parse(
        rules: &str,
        map: &str,
        classes: Option<&str>,
        ffi: FfiClosure,
    ) -> Result<Self, String> {
        let file: RulesFile =
            serde_json::from_str(rules).map_err(|error| format!("{RULES_FILE}: {error}"))?;
        let map: MapFile = toml::from_str(map).map_err(|error| format!("{MAP_FILE}: {error}"))?;
        if map.live_rule.is_empty() {
            return Err(format!("{MAP_FILE}: no [[live_rule]] table"));
        }
        let path_rules = map
            .live_rule
            .into_iter()
            .map(|rule| {
                Ok(PathRule {
                    kind: Kind::parse(&rule.class).ok_or_else(|| {
                        format!("{MAP_FILE} live_rule {}: unknown class {}", rule.name, rule.class)
                    })?,
                    pattern: FastRegex::compile(&rule.pattern)
                        .map_err(|error| format!("{MAP_FILE} live_rule {}: {error}", rule.name))?,
                    reason: rule.reason,
                })
            })
            .collect::<Result<Vec<_>, String>>()?;
        let order = file
            .order
            .iter()
            .map(|name| {
                Kind::parse(name)
                    .ok_or_else(|| format!("{RULES_FILE} order: unknown verdict {name}"))
            })
            .collect::<Result<Vec<_>, _>>()?;
        let classes = match classes {
            Some(text) => {
                let parsed: ClassesFile = serde_json::from_str(text)
                    .map_err(|error| format!("{CLASSES_FILE}: {error}"))?;
                parsed
                    .classes
                    .into_iter()
                    .map(|class| {
                        Ok(ChangeClass {
                            paths: class.paths.into_iter().map(GlobPattern::compile).collect(),
                            name: class.name,
                            swap: class.swap,
                        })
                    })
                    .collect::<Result<Vec<_>, String>>()?
            }
            None => Vec::new(),
        };
        Ok(Self {
            order,
            path_rules,
            comment: anchored("comment", &file.comment)?,
            stored: anchored("stored", &file.stored)?,
            func: anchored("func", &file.func)?,
            type_decl: anchored("type_decl", &file.type_decl)?,
            static_let: anchored("static_let", &file.static_let)?,
            file_let: anchored("file_let", &file.file_let)?,
            entry: anchored("entry", &file.entry)?,
            case: anchored("case", &file.case)?,
            live_module: anchored("live_module", &file.live_module)?,
            live_package: compile("live_package", &file.live_package)?,
            swift_module: compile("swift_module", &file.swift_module)?,
            classes,
            ffi,
        })
    }

    /// The rules of the checkout at `root`, as its own files say them.
    pub fn load(root: &Path, ffi: FfiClosure) -> Result<Self, String> {
        let read = |rel: &str| {
            std::fs::read_to_string(root.join(rel))
                .map_err(|error| format!("{}: {error}", root.join(rel).display()))
        };
        let rules = read(RULES_FILE)?;
        let map = read(MAP_FILE)?;
        let classes = std::fs::read_to_string(root.join(CLASSES_FILE)).ok();
        Self::parse(&rules, &map, classes.as_deref(), ffi)
    }

    /// The heaviest of `kinds`, by the rules' order.
    pub fn heaviest(&self, kinds: impl IntoIterator<Item = Kind>) -> Kind {
        let mut mask = 0u8;
        for kind in kinds {
            mask |= 1u8 << (kind as u8);
        }
        self.order
            .iter()
            .copied()
            .find(|kind| (mask & (1u8 << (*kind as u8))) != 0)
            .unwrap_or(Kind::NoApp)
    }

    /// The first change class whose paths match `path`.
    pub fn change_class(&self, path: &str) -> Option<&ChangeClass> {
        self.classes.iter().find(|class| class.paths.iter().any(|pat| pat.is_match(path)))
    }

    /// One file's verdict, as `live_apply.classify` gives it. `diff` is the
    /// file's `-U0` diff lines (`+` or `-`, text); only Swift reads it.
    pub fn classify(&self, status: Status, path: &str, diff: &[(char, String)]) -> Verdict {
        let plain = |kind| Verdict { kind, reasons: Vec::new() };
        // The first [[live_rule]] that matches decides, as live_apply's PATH_RULES.
        // A pattern fancy_regex gives up on (its backtrack limit) matches nothing.
        if let Some(rule) = self.path_rules.iter().find(|rule| rule.pattern.is_match(path)) {
            return Verdict { kind: rule.kind, reasons: rule.reason.iter().cloned().collect() };
        }
        if !path.ends_with(".swift") {
            // A deleted file of no known kind: the running app keeps what it
            // had, and nothing that ships reads it any more.
            if status == Status::Deleted {
                return plain(Kind::NoApp);
            }
            return Verdict { kind: Kind::Rebuild, reasons: vec!["other app file".into()] };
        }
        // A deleted file's code stays in the running binary, and nothing calls it any more.
        let mut why = if status == Status::Deleted {
            Vec::new()
        } else {
            self.swift_reasons(diff, status == Status::Added)
        };
        let base = path.rsplit('/').next().unwrap_or(path);
        if status == Status::Added && base == "main.swift" {
            why = vec!["new entry point".into()];
        }
        let module = self.swift_module.captures(path).and_then(|c| c.get(1)).map(|m| m.as_str());
        let live = module.is_some_and(|m| self.live_module.is_match(m))
            && self.live_package.is_match(path);
        if status != Status::Deleted && why.is_empty() && !live {
            why = vec![format!("outside the live code modules ({})", module.unwrap_or(path))];
        }
        if why.is_empty() {
            plain(Kind::SwiftLive)
        } else {
            Verdict { kind: Kind::Rebuild, reasons: why }
        }
    }

    /// Why a Swift change needs a rebuild (`live_apply.swift_reasons`);
    /// empty when it only changes function bodies.
    pub fn swift_reasons(&self, lines: &[(char, String)], added_file: bool) -> Vec<String> {
        if added_file {
            let entry = lines.iter().any(|(sign, text)| *sign == '+' && self.entry.is_match(text));
            return if entry { vec!["new entry point".into()] } else { Vec::new() };
        }
        const REASON_ENUM_CASE: u8 = 1 << 0;
        const REASON_NEW_ENTRY: u8 = 1 << 1;
        const REASON_SIGNATURE: u8 = 1 << 2;
        const REASON_STORED: u8 = 1 << 3;
        const REASON_TYPE: u8 = 1 << 4;

        let mut reason_mask = 0u8;
        let (mut removed, mut added) = (Vec::new(), Vec::new());
        for (sign, line) in lines {
            let body = line.trim_end();
            if body.trim().is_empty() || self.comment.is_match(body) {
                continue;
            }
            let indent = body.bytes().take_while(|&b| b == b' ').count();
            if *sign == '+' && self.entry.is_match(body) {
                reason_mask |= REASON_NEW_ENTRY;
            } else if self.type_decl.is_match(body) {
                reason_mask |= REASON_TYPE;
            } else if (indent <= 4 && self.static_let.is_match(body))
                || (indent == 0 && self.file_let.is_match(body))
            {
                // A constant of no instance: the patch carries it (live_apply.py's STATIC_LET).
                continue;
            } else if indent <= 4 && !body.ends_with('{') && self.stored.is_match(body) {
                reason_mask |= REASON_STORED;
            } else if indent == 4 && self.case.is_match(body) {
                reason_mask |= REASON_ENUM_CASE;
            } else if self.func.is_match(body) {
                let sig = body.trim().trim_end_matches('{').trim();
                let sig = collapse_whitespace(sig);
                if *sign == '-' { removed.push(sig) } else { added.push(sig) }
            }
        }
        let signature_changed = if added.len() > 8 {
            let added_set: std::collections::HashSet<&str> =
                added.iter().map(|s| s.as_ref()).collect();
            removed.iter().any(|sig| !added_set.contains(sig.as_ref()))
        } else {
            removed.iter().any(|sig| !added.contains(sig))
        };
        if signature_changed {
            reason_mask |= REASON_SIGNATURE;
        }
        // Emitted in sorted order matching BTreeSet<&str> iteration.
        let mut out = Vec::with_capacity(reason_mask.count_ones() as usize);
        if (reason_mask & REASON_ENUM_CASE) != 0 {
            out.push("enum case".to_owned());
        }
        if (reason_mask & REASON_NEW_ENTRY) != 0 {
            out.push("new entry point".to_owned());
        }
        if (reason_mask & REASON_SIGNATURE) != 0 {
            out.push("signature".to_owned());
        }
        if (reason_mask & REASON_STORED) != 0 {
            out.push("stored property".to_owned());
        }
        if (reason_mask & REASON_TYPE) != 0 {
            out.push("type or conformance".to_owned());
        }
        out
    }
}

#[cfg(test)]
mod fast_path_tests {
    use super::*;

    fn reference_fnmatch(pattern: &str) -> Regex {
        let mut out = String::from("^");
        for ch in pattern.chars() {
            match ch {
                '*' => out.push_str(".*"),
                '?' => out.push('.'),
                other => out.push_str(&regex::escape(&other.to_string())),
            }
        }
        out.push('$');
        Regex::new(&out).expect("reference fnmatch regex")
    }

    #[test]
    fn glob_pattern_matches_reference_regex_identically() {
        let patterns = [
            "Cargo.toml",
            "webviews/*",
            "*.swift",
            "cmux-tui/crates/*/src/*.rs",
            "a?b*c?d",
            "docs/[a-z]/*.md",
            "***",
            "???",
            "café/*/résumé?.txt",
            "prefix*mid*suffix",
        ];
        let inputs = [
            "",
            "Cargo.toml",
            "Cargo.toml.bak",
            "webviews/src/app.tsx",
            "webviews/line1\nline2",
            "foo/bar.swift",
            "foo\nbar.swift",
            "cmux-tui/crates/foo/src/lib.rs",
            "axb123cyd",
            "a\nb123cyd",
            "axb\ncyd",
            "docs/[a-z]/readme.md",
            "docs/a/readme.md",
            "abc",
            "a\nc",
            "café/dir/résumé1.txt",
            "café/dir/résuméé.txt",
            "prefix123mid456suffix",
            "prefix123mid\n456suffix",
        ];
        for pat in patterns {
            let compiled = GlobPattern::compile(pat.to_owned());
            let ref_re = reference_fnmatch(pat);
            for input in inputs {
                assert_eq!(
                    compiled.is_match(input),
                    ref_re.is_match(input),
                    "mismatch for pattern {pat:?} on input {input:?}"
                );
            }
        }
    }

    #[test]
    fn fast_regex_matches_fancy_regex_identically() {
        let patterns = [
            r"\.rs$|(^|/)Cargo\.toml$|^cmux-tui/|^acpmux/",
            r"\.(strings|plist)$|(^|/)Package\.swift$|/Resources/|^ghostty|^(?!cmux-tui/).*\.(c|h|m|mm|zig)$",
            r"^(?!cmux-tui/).*\.c$",
            r"(?i)^foo|bar$",
            r"[]a|b]x|y",
            r"^(?!foo)(?=bar)barz$",
            r"(?<=/)(foo|bar)\.rs$",
            r"(foo)|(bar)\2",
        ];
        let inputs = [
            "cmux-tui/src/shim.c",
            "native/shim.c",
            "native/dir\n/shim.c",
            "Packages/App/Package.swift",
            "app/Resources/icon.png",
            "ghostty/src/main.zig",
            "cmux-tui/Cargo.toml",
            "FOO",
            "BAR",
            "]x",
            "|x",
            "y",
            "barz",
            "foobarz",
            "a/foo.rs",
            "foo.rs",
            "foo",
            "barbar",
            "bar",
        ];
        for pat in patterns {
            let fast = FastRegex::compile(pat).expect("FastRegex compile");
            let fancy = fancy_regex::Regex::new(pat).expect("fancy_regex compile");
            for input in inputs {
                assert_eq!(
                    fast.is_match(input),
                    fancy.is_match(input).unwrap_or(false),
                    "FastRegex mismatch for {pat:?} on {input:?}"
                );
            }
        }
    }

    #[test]
    fn collapse_whitespace_matches_regex_across_ascii_and_unicode() {
        let rx = Regex::new(r"\s+").expect("ws regex");
        let cases = [
            "",
            "func foo(a: Int, b: String) -> Bool",
            "func  foo(a: Int,\tb: String) -> Bool",
            "   leading and trailing   ",
            "line1\n\t  line2",
            "unicode\u{00A0}\u{2003}space",
            "single space only",
            "func f(a:\x0bInt)",
        ];
        for text in cases {
            assert_eq!(
                collapse_whitespace(text).as_ref(),
                rx.replace_all(text, " ").as_ref(),
                "collapse_whitespace mismatch on {text:?}"
            );
        }
    }
}
