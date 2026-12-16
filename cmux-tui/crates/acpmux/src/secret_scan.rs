//! Secrets in text this daemon shows elsewhere (hq#2509): API keys, tokens,
//! private keys and credentials a person pasted into a prompt, found and
//! replaced by a mask naming what each one is, such as
//! `[GitHub Personal Access Token]` or `[Slack Bot token]`.
//!
//! The rules are gitleaks' default set (MIT, `rules/secrets/gitleaks.toml`,
//! pinned and refreshed by `rules/secrets/refresh.ts`), read with gitleaks'
//! semantics: a rule's keywords gate it, its secret is its secret group or
//! first non-empty group, a secret at or under the rule's entropy is not
//! one, and the rule's and the global allowlists drop placeholders and
//! examples. Each rule's mask is its label in `rules/secrets/labels.toml`,
//! the noun phrase of its description. After them come a few rules of cmux's
//! own for shapes gitleaks leaves to context (auth headers outside curl,
//! credentials in URLs, truncated private keys, `NAME=value` secrets), and a
//! high-entropy fallback modelled on detect-secrets' base64 plugin: no code
//! is copied from either. Nothing here ever verifies a secret with its
//! provider; that would send it off the machine.
//!
//! This is a destructive transform, not a visual cover: `mask` returns new
//! text that no longer holds the secret, so a client or an acpmux peer that
//! reads only the masked copy never has the source to reveal. The original
//! stays wherever it already was (the transcript, the store, and the
//! summary's raw fields beside the lane).
//!
//! What it leaves alone on purpose: git SHAs and other hex, UUIDs, file
//! paths, and `data:...;base64,` payloads (an inline image is not a secret).
//! What it misses: a secret with no known shape that is short or has no
//! digit (an 8-letter password in prose).

use std::collections::HashMap;
use std::ops::Range;
use std::sync::LazyLock;

use aho_corasick::{AhoCorasick, AhoCorasickBuilder, AhoCorasickKind};
use memchr::{memchr, memchr3, memrchr, memrchr3};
use regex::bytes::{Regex, RegexBuilder, RegexSet};

#[path = "secret_scan_fast.rs"]
mod fast;
use fast::{
    BitSet, LABEL_EDGE_CHAR, LABEL_RUN_CHAR, Stopwords, compile_set, contains_ascii_ci,
    for_each_cap1, inside_data, line_windows, merge_closed_spans, point_in_merged,
    scan_entropy_candidates,
};
use serde::Deserialize;

/// One secret: the rule that found it, what it is, and its byte range.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Found {
    /// The gitleaks rule id (`github-pat`), or `cmux-...` for cmux's own.
    pub rule: &'static str,
    /// What it is (`GitHub Personal Access Token`); its mask is `[label]`.
    pub label: &'static str,
    pub range: Range<usize>,
}

static GITLEAKS: cmux_embed::PackedStr =
    cmux_embed::packed_str!(include_str!("../rules/secrets/gitleaks.toml"));
const LABELS: &str = include_str!("../rules/secrets/labels.toml");

// Shared by assignment scanning and structured tool-input redaction. The structured
// form also treats header/bare key names as sensitive without requiring a token shape.
const ASSIGNMENT_KEY_PATTERN: &str =
    r"api[_-]?key|secret|token|passw(?:or)?d|credentials?|private[_-]?key|access[_-]?key";
static SENSITIVE_FIELD: LazyLock<Option<Regex>> =
    LazyLock::new(|| compile(&format!(r"(?i)(?:{ASSIGNMENT_KEY_PATTERN}|auth|cookie|key|pass)")));

/// Structured field names supply secret context even for short/non-string values.
/// Callers bounding previews must bound the key before invoking this matcher.
pub(crate) fn sensitive_field_name(key: &str) -> bool {
    // Failure to compile a future pattern must redact every field, not leak values.
    SENSITIVE_FIELD.as_ref().is_none_or(|pattern| pattern.is_match(key.as_bytes()))
}

#[derive(Deserialize)]
struct Config {
    #[serde(default)]
    allowlist: AllowConfig,
    rules: Vec<RuleConfig>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct RuleConfig {
    id: String,
    regex: Option<String>,
    #[serde(default)]
    entropy: f64,
    #[serde(default)]
    keywords: Vec<String>,
    #[serde(default)]
    secret_group: usize,
    /// A rule for one kind of file (`*.tf`): text has no path, so it never applies.
    path: Option<String>,
    #[serde(default)]
    allowlists: Vec<AllowConfig>,
}

#[derive(Deserialize, Default)]
#[serde(default, rename_all = "camelCase")]
struct AllowConfig {
    regexes: Vec<String>,
    stopwords: Vec<String>,
    paths: Vec<String>,
    regex_target: Option<String>,
    condition: Option<String>,
}

#[derive(Deserialize)]
struct LabelsConfig {
    labels: HashMap<String, String>,
}

/// What an allowlist regex is matched against.
#[derive(Clone, Copy, PartialEq, Eq)]
enum Target {
    Secret,
    Match,
    Line,
}

struct Allow {
    regexes: Option<RegexSet>,
    stopwords: Option<Stopwords>,
    target: Target,
    /// gitleaks' `condition = "AND"`: every check given must match. A path
    /// check never does here (text has no path), so such a list never applies.
    and: bool,
    paths: bool,
}

impl Allow {
    fn of(config: &AllowConfig) -> Option<Self> {
        let regexes = compile_set(&config.regexes, translate);
        let stopwords = Stopwords::of(&config.stopwords);
        if regexes.is_none() && stopwords.is_none() {
            return None;
        }
        let target = match config.regex_target.as_deref() {
            Some("match") => Target::Match,
            Some("line") => Target::Line,
            _ => Target::Secret,
        };
        let and = config.condition.as_deref().is_some_and(|c| c.eq_ignore_ascii_case("and"));
        Some(Self { regexes, stopwords, target, and, paths: !config.paths.is_empty() })
    }

    fn allows(&self, secret: &[u8], whole: &[u8], line: &[u8]) -> bool {
        if self.and && self.paths {
            return false;
        }
        let target = match self.target {
            Target::Secret => secret,
            Target::Match => whole,
            Target::Line => line,
        };
        if self.and {
            let re_ok = self.regexes.as_ref().is_none_or(|set| set.is_match(target));
            re_ok && self.stopwords.as_ref().is_none_or(|sw| sw.matches(secret))
        } else {
            let re_hit = self.regexes.as_ref().is_some_and(|set| set.is_match(target));
            re_hit || self.stopwords.as_ref().is_some_and(|sw| sw.matches(secret))
        }
    }
}

struct Rule {
    id: String,
    label: String,
    re: Regex,
    /// The secret's capture group; 0 picks the first non-empty group, else the match.
    group: usize,
    entropy: f64,
    keywords: Vec<String>,
    allow: Vec<Allow>,
    is_assignment: bool,
    is_generic: bool,
}

/// Bit flags attached to patterns in the unified keyword prefilter automaton.
const PAT_FLAG_LABEL: u8 = 1 << 0;
const PAT_FLAG_DATA_URI: u8 = 1 << 1;

struct PrefilterResult {
    rules: BitSet,
    has_label: bool,
    has_data_uri: bool,
}

struct Rules {
    rules: Vec<Rule>,
    global: Vec<Allow>,
    /// cmux's own: hex (git SHAs, hashes) and UUIDs are ids, not secrets, as the
    /// value of a `NAME=value` whose name does not say secret or password
    /// (`GIT_COMMIT=<sha>`). A rule that names a header or a key keeps them.
    ids: Allow,
    /// Every rule's keywords plus label/data-URI triggers in one ASCII-case-insensitive
    /// automaton, so a text is scanned once in place without lowercasing or copying.
    /// `None` only if the automaton cannot be built; then every rule is tried (slower, same answer).
    keyword_search: Option<AhoCorasick>,
    /// For each pattern of `keyword_search`, the rules whose keyword it is.
    keyword_rules: Vec<Vec<usize>>,
    /// Per-pattern `PAT_FLAG_*` bits (`PAT_FLAG_LABEL`, `PAT_FLAG_DATA_URI`).
    keyword_flags: Vec<u8>,
    /// Rules with no keywords (always tried).
    always_on_rules: Vec<usize>,
}

impl Rules {
    /// Single zero-allocation ASCII-case-insensitive pass over `bytes` that identifies
    /// candidate rules, whether any credential label word can appear, and whether any
    /// `data:` URI can appear.
    fn prefilter(&self, bytes: &[u8]) -> PrefilterResult {
        let mut active = BitSet::new(self.rules.len());
        let Some(search) = &self.keyword_search else {
            active.set_all(self.rules.len());
            return PrefilterResult { rules: active, has_label: true, has_data_uri: true };
        };
        for &rule in &self.always_on_rules {
            active.insert(rule);
        }
        let mut seen_pat = BitSet::new(self.keyword_rules.len());
        let mut has_label = false;
        let mut has_data_uri = false;
        for m in search.find_overlapping_iter(bytes) {
            let pat = m.pattern().as_usize();
            if !seen_pat.insert(pat) {
                continue;
            }
            let flags = self.keyword_flags.get(pat).copied().unwrap_or(0);
            if (flags & PAT_FLAG_LABEL) != 0 {
                has_label = true;
            }
            if (flags & PAT_FLAG_DATA_URI) != 0 {
                has_data_uri = true;
            }
            for &rule in self.keyword_rules.get(pat).into_iter().flatten() {
                active.insert(rule);
            }
        }
        PrefilterResult { rules: active, has_label, has_data_uri }
    }
}

/// A Go RE2 pattern as the `regex` crate reads it: Go takes a `{` that
/// starts no repetition (`{{ env }}`) as a literal, `regex` wants it escaped.
fn translate(pattern: &str) -> String {
    let mut out = String::with_capacity(pattern.len() + 8);
    let mut class = false;
    let mut chars = pattern.char_indices();
    while let Some((i, c)) = chars.next() {
        if c == '\\' {
            out.push(c);
            if let Some((_, escaped)) = chars.next() {
                out.push(escaped);
            }
            continue;
        }
        match c {
            '[' if !class => class = true,
            ']' if class => class = false,
            '{' if !class && !pattern.get(i..).is_some_and(repetition) => {
                out.push_str("\\{");
                continue;
            }
            _ => {}
        }
        out.push(c);
    }
    out
}

/// `{n}`, `{n,}` or `{n,m}` at the start of `rest`.
fn repetition(rest: &str) -> bool {
    let Some((inner, _)) = rest.strip_prefix('{').and_then(|r| r.split_once('}')) else {
        return false;
    };
    let mut parts = inner.splitn(2, ',');
    let digits = |s: &str| !s.is_empty() && s.bytes().all(|b| b.is_ascii_digit());
    match (parts.next(), parts.next()) {
        (Some(n), None) => digits(n),
        (Some(n), Some(m)) => digits(n) && (m.is_empty() || digits(m)),
        _ => false,
    }
}

/// Go's classes (`\w`, `\s`, `\b`) are ASCII; so are these.
fn compile(pattern: &str) -> Option<Regex> {
    RegexBuilder::new(&translate(pattern)).unicode(false).size_limit(1 << 24).build().ok()
}

fn own(id: &str, label: &str, pattern: &str, group: usize, keywords: &[&str]) -> Rule {
    Rule {
        is_assignment: id == "cmux-assignment",
        is_generic: id.starts_with("generic"),
        id: id.to_owned(),
        label: label.to_owned(),
        re: compile(pattern).expect("constant pattern"), // crash-allow: constant pattern
        group,
        entropy: 0.0,
        keywords: keywords.iter().map(|k| k.to_ascii_lowercase()).collect(),
        allow: Vec::new(),
    }
}

/// Every branch of `LABEL` contains at least one of these ASCII substrings (case-insensitively).
const LABEL_TRIGGERS: &[&str] =
    &["secret", "key", "token", "password", "passwd", "passphrase", "bearer"];
const DATA_URI_TRIGGER: &str = "data:";

/// gitleaks' rules in file order, then cmux's own, then gitleaks' `generic-*`,
/// so a known shape names its kind where a generic match overlaps it.
static RULES: LazyLock<Rules> = LazyLock::new(|| {
    let config: Config = toml::from_str(&GITLEAKS.inflate()).expect("constant pattern"); // crash-allow: constant pattern
    let labels: LabelsConfig = toml::from_str(LABELS).expect("constant pattern"); // crash-allow: constant pattern
    let mut rules: Vec<Rule> = config
        .rules
        .iter()
        .filter(|rule| rule.path.is_none())
        .filter_map(|rule| {
            let re = compile(rule.regex.as_deref()?)?;
            Some(Rule {
                label: labels
                    .labels
                    .get(&rule.id)
                    .cloned()
                    .unwrap_or_else(|| rule.id.replace('-', " ")),
                is_assignment: rule.id == "cmux-assignment",
                is_generic: rule.id.starts_with("generic"),
                id: rule.id.clone(),
                re,
                group: rule.secret_group,
                entropy: rule.entropy,
                keywords: rule.keywords.iter().map(|k| k.to_ascii_lowercase()).collect(),
                allow: rule.allowlists.iter().filter_map(Allow::of).collect(),
            })
        })
        .collect();
    let generic: Vec<Rule> = rules.extract_if(.., |rule| rule.id.starts_with("generic")).collect();
    rules.extend([
        own(
            "cmux-private-key",
            "Private Key",
            r"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----(?s:.*?)(?:-----END [A-Z0-9 ]*PRIVATE KEY-----|\z)",
            0,
            &["private key"],
        ),
        own(
            "cmux-auth-header",
            "auth token",
            r"(?i)\b(?:proxy-)?authorization\s*[:=]\s*(?:bearer|basic|token|digest)\s+([A-Za-z0-9._~+/-]+=*)",
            1,
            &["authorization"],
        ),
        own(
            "cmux-bearer",
            "auth token",
            r"(?i)\bbearer\s+([A-Za-z0-9._~+/-]{16,}=*)",
            1,
            &["bearer"],
        ),
        own(
            "cmux-api-key-header",
            "auth token",
            r#"(?i)\b(?:x-api-key|api-key|x-auth-token)["']?\s*[:=]\s*["']?([A-Za-z0-9._~+/-]{8,})"#,
            1,
            &["api-key", "x-auth-token"],
        ),
        own(
            "cmux-url-credentials",
            "credentials",
            r"\b[a-zA-Z][a-zA-Z0-9+.-]*://([^\s/?#@:]+:[^\s/?#@]+)@",
            1,
            &["://"],
        ),
        own(
            "cmux-assignment",
            "secret",
            &format!(
                r#"(?i)\b[a-z0-9_-]*(?:{ASSIGNMENT_KEY_PATTERN})[a-z0-9_-]*["']?\s*[=:]\s*(?:"([^"\s]{{6,}})"|'([^'\s]{{6,}})'|([^\s"',;]{{6,}}))"#,
            ),
            0,
            &[
                "api_key",
                "api-key",
                "apikey",
                "secret",
                "token",
                "passwd",
                "password",
                "credential",
                "private_key",
                "private-key",
                "privatekey",
                "access_key",
                "access-key",
                "accesskey",
            ],
        ),
    ]);
    rules.extend(generic);
    let global: Vec<Allow> = Allow::of(&config.allowlist).into_iter().collect();
    let ids = Allow::of(&AllowConfig {
        regexes: vec![
            r"^[0-9a-fA-F]{7,128}$".into(),
            r"^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$".into(),
        ],
        ..AllowConfig::default()
    })
    .expect("constant pattern"); // crash-allow: constant pattern

    let mut keywords: Vec<String> = Vec::new();
    let mut keyword_index: HashMap<String, usize> = HashMap::new();
    let mut keyword_rules: Vec<Vec<usize>> = Vec::new();
    let mut keyword_flags: Vec<u8> = Vec::new();
    let mut always_on_rules: Vec<usize> = Vec::new();

    for (index, rule) in rules.iter().enumerate() {
        if rule.keywords.is_empty() {
            always_on_rules.push(index);
            continue;
        }
        for keyword in &rule.keywords {
            let pat = match keyword_index.get(keyword.as_str()) {
                Some(&idx) => idx,
                None => {
                    let idx = keywords.len();
                    keywords.push(keyword.clone());
                    keyword_index.insert(keyword.clone(), idx);
                    keyword_rules.push(Vec::new());
                    keyword_flags.push(0);
                    idx
                }
            };
            if let Some(list) = keyword_rules.get_mut(pat) {
                list.push(index);
            }
        }
    }
    for (kw, bit) in LABEL_TRIGGERS
        .iter()
        .map(|&k| (k, PAT_FLAG_LABEL))
        .chain(std::iter::once((DATA_URI_TRIGGER, PAT_FLAG_DATA_URI)))
    {
        let pat = match keyword_index.get(kw) {
            Some(&idx) => idx,
            None => {
                let idx = keywords.len();
                keywords.push(kw.to_owned());
                keyword_index.insert(kw.to_owned(), idx);
                keyword_rules.push(Vec::new());
                keyword_flags.push(0);
                idx
            }
        };
        if let Some(flag) = keyword_flags.get_mut(pat) {
            *flag |= bit;
        }
    }

    let keyword_search = AhoCorasickBuilder::new()
        .ascii_case_insensitive(true)
        .kind(Some(AhoCorasickKind::DFA))
        .build(&keywords)
        .or_else(|_| AhoCorasickBuilder::new().ascii_case_insensitive(true).build(&keywords))
        .ok();
    Rules { rules, global, ids, keyword_search, keyword_rules, keyword_flags, always_on_rules }
});

/// A credential label in words, any case, a space, `_` or `-` inside it ("Client secret", "API
/// key", "access token"). The label shapes: a credential label followed by its value, or alone
/// on its line with the value below, so a value a person gives after one in prose is masked
/// (card d-08bd4815d1: a "Client secret" label alone on its line with the value below it, and an
/// "API key: ..." line, reached the chat index in clear; the assignment rule reads only
/// `client_secret=` / `api_key:` spellings).
const LABEL: &str = r"(?:client|app|consumer|api|signing|webhook|shared)[ _-]?secret|secret(?:[ _-]?key)?|api[ _-]?key|access[ _-]?key|private[ _-]?key|(?:access|refresh|auth|bearer|api|personal[ _-]access)[ _-]?token|token|password|passwd|passphrase|bearer";
// The label rule's patterns are constants the `labelled` tests compile: one that did not would
// only leave the rule finding nothing (`CODE_VALUE` none: nothing is taken as code).

/// The label alone on its line (a `:` or `=` after it allowed), up to two blank lines, then one
/// word alone on its line: the word.
static LABEL_LINE: LazyLock<Option<Regex>> = LazyLock::new(|| {
    compile(&format!(
        r"(?im)^[ \t]*(?:[-*>#]+[ \t]*)?(?:{LABEL})[ \t]*[:=]?[ \t]*\n(?:[ \t]*\n){{0,2}}[ \t]*([^\s]{{6,512}})[ \t]*$"
    ))
});
/// The label, then `:` or `=` (or "is"/"was"), then the value, maybe in brackets or quotes.
static LABEL_INLINE: LazyLock<Option<Regex>> = LazyLock::new(|| {
    compile(&format!(
        r#"(?i)(?:^|[^\w-])(?:{LABEL})\b["']?[ \t]*(?:[:=][ \t]*|[ \t]+(?:is|was)[ \t]+)[(\[<"'`]?([^\s)\]>"'`]{{8,512}})"#
    ))
});
/// The label as a word, for the high-entropy runs near it.
static LABEL_WORD: LazyLock<Option<Regex>> =
    LazyLock::new(|| compile(&format!(r"(?i)(?:^|[^\w-])((?:{LABEL}))(?:[^\w-]|$)")));
/// A code expression after a label (`secret = compute_secret(input)`, `token = self.config.token`),
/// not its value, matched whole; a known token prefix is never code.
static CODE_VALUE: LazyLock<Option<Regex>> = LazyLock::new(|| {
    compile(concat!(
        r"^(?:(?:[A-Za-z_]\w*\.)*[A-Za-z_]\w*[(\[].*",
        r"|(?:[A-Za-z_]+\.)+[A-Za-z_]+[)\],;:]*",
        r"|[a-z]+(?:_[a-z]+)+[)\],;:]*",
        r#"|f["'](?:\{[^{}]*\})+(?:["'].*)?)$"#,
    ))
});
static TOKEN_PREFIX: LazyLock<Option<Regex>> =
    LazyLock::new(|| compile(r"^(?:gh[pousr]_|github_pat_|sk-|xox[abprs]-|AKIA|eyJ)"));
/// How far from a label, on its line, a high-entropy run is taken as its value.
const NEAR_LABEL: usize = 40;
/// Words that follow a label in prose ("the api key is missing"), not its value.
const NOT_A_VALUE: &[&str] = &[
    "required",
    "optional",
    "missing",
    "expired",
    "changed",
    "invalid",
    "rotated",
    "revoked",
    "redacted",
    "unchanged",
    "unknown",
    "needed",
    "elsewhere",
    "attached",
    "included",
];

/// A path or ref (`/usr/bin`, `~/x`, `./a`, `a/b/c`, `docs/x.md`, `@scope/pkg`), not a value
/// with a slash in it.
fn path_like(word: &str) -> bool {
    if !word.contains('/') {
        return false;
    }
    if word.starts_with(['/', '~', '.', '@']) || word.matches('/').count() >= 2 {
        return true;
    }
    word.split('/').any(|seg| {
        seg.rsplit_once('.').is_some_and(|(_, ext)| {
            (1..=6).contains(&ext.len()) && ext.bytes().all(|b| b.is_ascii_alphabetic())
        })
    })
}

/// A file name or `file:line` (`DevTestPassword.swift:12`), an email, or an env var's name.
fn names_a_thing(word: &str) -> bool {
    let file = {
        let base = word.split(':').next().unwrap_or(word);
        let rest = word.get(base.len()..).unwrap_or_default();
        base.contains('.')
            && base
                .split('.')
                .skip(1)
                .all(|e| (1..=6).contains(&e.len()) && e.bytes().all(|b| b.is_ascii_alphabetic()))
            && base.split('.').next().is_some_and(|n| {
                !n.is_empty()
                    && n.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-')
            })
            && rest
                .split(':')
                .skip(1)
                .all(|n| !n.is_empty() && n.bytes().all(|b| b.is_ascii_digit()))
    };
    let email = word
        .split_once('@')
        .is_some_and(|(u, d)| !u.is_empty() && d.contains('.') && !d.contains('@'));
    let bare = word.trim_start_matches('$').trim_start_matches('{').trim_end_matches('}');
    let env = bare.contains('_')
        && bare.starts_with(|c: char| c.is_ascii_uppercase())
        && bare.bytes().all(|b| b.is_ascii_uppercase() || b.is_ascii_digit() || b == b'_');
    file || email || env
}

/// Whether `value`, given right after a credential label, is the credential: anything with a
/// letter and a digit, a URL (a share link), or a long random-looking run. `alone`: it sits on
/// its own line under the label, where a long run of digits is one too.
fn labelled(value: &str, alone: bool) -> bool {
    let core = value.trim_end_matches(['.', ',', ';', ':', '!', '?', ')']);
    if core.is_empty()
        || NOT_A_VALUE.iter().any(|w| core.eq_ignore_ascii_case(w))
        || is_placeholder(core)
    {
        return false;
    }
    if core.contains("://") {
        return true;
    }
    if path_like(core) || names_a_thing(core) {
        return false;
    }
    let b = core.as_bytes();
    if b.iter().any(u8::is_ascii_digit) && b.iter().any(u8::is_ascii_alphabetic) {
        return true;
    }
    (core.len() >= 16 && entropy(b) >= 3.0)
        || (alone && core.len() >= 6 && b.iter().all(u8::is_ascii_digit))
}

/// Whether `range` sits inside a `[...]` on one line, the shape `mask` writes.
fn in_mask(text: &[u8], range: &Range<usize>) -> bool {
    let open = text.get(..range.start).and_then(|t| memrchr3(b'[', b']', b'\n', t).map(|i| t[i]));
    let close = text.get(range.end..).and_then(|t| memchr3(b'[', b']', b'\n', t).map(|i| t[i]));
    open == Some(b'[') && close == Some(b']')
}

static LABEL_TRIGGER_AC: LazyLock<Option<AhoCorasick>> = LazyLock::new(|| {
    AhoCorasickBuilder::new().ascii_case_insensitive(true).build(LABEL_TRIGGERS).ok()
});

/// A value after a credential label in words, and a high-entropy run near one on its line.
fn labelled_values(text: &str) -> Vec<Range<usize>> {
    let bytes = text.as_bytes();
    let mut out = Vec::new();
    let check_value = |start: usize, end: usize, alone: bool, out: &mut Vec<Range<usize>>| {
        let slice = &bytes[start..end];
        let Ok(value) = std::str::from_utf8(slice) else { return };
        // An unquoted code expression is not a value; a quoted one is a literal.
        let quoted =
            start.checked_sub(1).and_then(|i| bytes.get(i)).is_some_and(|b| b"\"'`".contains(b));
        let code = !quoted
            && !TOKEN_PREFIX.as_ref().is_some_and(|re| re.is_match(slice))
            && CODE_VALUE.as_ref().is_some_and(|re| re.is_match(slice));
        if labelled(value, alone) && !code {
            // Trailing punctuation stays: it is the sentence's, not the value's.
            let core = value.trim_end_matches(['.', ',', ';', ':', '!', '?', ')']);
            out.push(start..start + core.len());
        }
    };
    if memchr(b'\n', bytes).is_some()
        && let Some(re) = &*LABEL_LINE
    {
        let mut locs = re.capture_locations();
        for_each_cap1(re, &mut locs, bytes, 0, |s, e| check_value(s, e, true, &mut out));
    }
    // Only build line windows when the buffer is large enough to amortize windowing.
    let windows = (bytes.len() >= 512)
        .then(|| LABEL_TRIGGER_AC.as_ref().map(|ac| line_windows(ac, bytes)))
        .flatten();
    if let Some(re) = &*LABEL_INLINE {
        let mut locs = re.capture_locations();
        match &windows {
            Some(ws) => {
                for w in ws {
                    for_each_cap1(re, &mut locs, &bytes[w.clone()], w.start, |s, e| {
                        check_value(s, e, false, &mut out);
                    });
                }
            }
            None => {
                for_each_cap1(re, &mut locs, bytes, 0, |s, e| check_value(s, e, false, &mut out));
            }
        }
    }
    let Some(label_word) = &*LABEL_WORD else { return out };
    let mut spans: Vec<Range<usize>> = Vec::new();
    let mut push_span = |s: usize, e: usize| {
        let r = s..e;
        if !in_mask(bytes, &r) {
            let line = line_of(bytes, &r);
            spans
                .push(s.saturating_sub(NEAR_LABEL).max(line.start)..(e + NEAR_LABEL).min(line.end));
        }
    };
    let mut word_locs = label_word.capture_locations();
    match &windows {
        Some(ws) => {
            for w in ws {
                for_each_cap1(
                    label_word,
                    &mut word_locs,
                    &bytes[w.clone()],
                    w.start,
                    &mut push_span,
                );
            }
        }
        None => for_each_cap1(label_word, &mut word_locs, bytes, 0, &mut push_span),
    }
    if spans.is_empty() {
        return out;
    }
    let merged = merge_closed_spans(spans);
    let mut scanned_end = 0usize;
    for span in &merged {
        if span.end < scanned_end {
            continue;
        }
        let mut pos = span.start.max(scanned_end);
        // A maximal run ending inside (or at the start of) `span` may begin before `span.start`.
        if pos == span.start && pos > 0 && LABEL_RUN_CHAR[bytes[pos - 1] as usize] {
            let mut back = pos;
            while back > 0 && LABEL_RUN_CHAR[bytes[back - 1] as usize] {
                back -= 1;
            }
            if back < scanned_end {
                pos = scanned_end;
            } else {
                pos = back;
            }
        }
        while pos <= span.end && pos < bytes.len() {
            if !LABEL_RUN_CHAR[bytes[pos] as usize] {
                pos += 1;
                continue;
            }
            let run_start = pos;
            let mut has_digit = false;
            let mut has_alpha = false;
            while pos < bytes.len() && LABEL_RUN_CHAR[bytes[pos] as usize] {
                let b = bytes[pos];
                has_digit |= b.is_ascii_digit();
                has_alpha |= b.is_ascii_alphabetic();
                pos += 1;
            }
            let run_end = pos;
            if run_end - run_start < 24 || !has_digit || !has_alpha {
                continue;
            }
            if !(point_in_merged(&merged, run_start) || point_in_merged(&merged, run_end)) {
                continue;
            }
            let before_edge = run_start > 0 && LABEL_EDGE_CHAR[bytes[run_start - 1] as usize];
            let after_edge = run_end < bytes.len() && LABEL_EDGE_CHAR[bytes[run_end] as usize];
            if before_edge || after_edge {
                continue;
            }
            let w = &bytes[run_start..run_end];
            let Ok(word) = std::str::from_utf8(w) else { continue };
            // A name built of short parts (CMUX_E2E_ANTHROPIC_API_KEY) is not a credential.
            let part = word.split(['-', '_', '/', '.']).map(str::len).max().unwrap_or(0);
            if part >= 16 && !path_like(word) && entropy(w) >= 3.5 {
                out.push(run_start..run_end);
            }
        }
        if pos > scanned_end {
            scanned_end = pos;
        }
    }
    out
}

static DATA_URI: LazyLock<Regex> = LazyLock::new(|| {
    compile(r"data:[A-Za-z]+/[A-Za-z0-9.+-]+;base64,[A-Za-z0-9+/=]+").expect("constant pattern") // crash-allow: constant pattern
});

/// Shannon entropy in bits per byte, as gitleaks measures a secret.
fn entropy(s: &[u8]) -> f64 {
    let mut counts = [0u32; 256];
    for &b in s {
        counts[b as usize] += 1;
    }
    let n = s.len() as f64;
    counts.iter().filter(|&&c| c > 0).map(|&c| f64::from(c) / n).map(|p| -p * p.log2()).sum()
}

/// A placeholder or a reference, not a value: `$TOKEN`, `${TOKEN}`,
/// `${{ secrets.X }}`, `<your key>`, `#{password}`, a mask (`[secret]`, or the
/// `[Shopify` a later scan reads of `[Shopify private app access token]`),
/// `process.env.TOKEN`, a `Password:` label. A value that only starts with
/// `$` or `#` (`$up3rS3cret9`) is still a value.
fn is_placeholder(value: &str) -> bool {
    let v = value.trim_matches(['"', '\'']);
    v.starts_with('<')
        || v.starts_with("&lt;")
        || v.ends_with(':')
        || v.chars().all(|c| c == '*' || c == 'x' || c == 'X')
        || PLACEHOLDER.is_match(v.as_bytes())
        || CODE_PATH.is_match(v.as_bytes())
}

static PLACEHOLDER: LazyLock<Regex> = LazyLock::new(|| {
    compile(r"^(?:\$\{\{.*|\$\{?(?:[A-Z_][A-Z0-9_]*|[a-z_][a-z0-9_]*)\}?|#\{[^}]*\}|\[[A-Za-z][A-Za-z .-]*\]?)$").expect("constant pattern") // crash-allow: constant pattern
});

/// `process.env.TOKEN`, `config.password`, `os.environ`: a name, not a value.
static CODE_PATH: LazyLock<Regex> = LazyLock::new(|| {
    compile(r"^[A-Za-z_][A-Za-z0-9_]*(?:\.[A-Za-z_][A-Za-z0-9_]*)+(?:\(\))?$")
        .expect("constant pattern") // crash-allow: constant pattern
});

/// An assignment's value that can be a secret: not a placeholder, not a
/// path (`secret_scan::mask`, `/en/docs`), not a call (`compute_secret(x)`),
/// and with a letter and a digit, so a count (`max_tokens: 100000`) or a word
/// (`token: expired`) is left alone. A name that says secret or password
/// (`strong`) takes a word too when it is assigned (`password = open_sesame`)
/// or quoted, but not a type (`password: String`) or the name again
/// (`passwordLabel: "Password"`).
fn is_value(value: &[u8], strong: bool, assigned: bool) -> bool {
    let v = String::from_utf8_lossy(value);
    let v = v.trim_matches(['"', '\'']);
    let vb = v.as_bytes();
    let mixed = vb.iter().any(u8::is_ascii_alphabetic) && vb.iter().any(u8::is_ascii_digit);
    let word =
        strong && assigned && !contains_ascii_ci(vb, b"passw") && !contains_ascii_ci(vb, b"secret");
    !is_placeholder(v) && !v.starts_with([':', '/']) && !v.contains('(') && (mixed || word)
}

/// An assignment whose name says secret or password (`GITHUB_SECRET=`,
/// `password =`): its value is one even when it looks like an id or a word.
fn strong_name(whole: &[u8]) -> bool {
    contains_ascii_ci(whole, b"secret") || contains_ascii_ci(whole, b"passw")
}

/// Whether the name before a value says it is an id (`before` is its line up
/// to the value): a bare `key`, a cache, restore or idempotency key, an etag
/// or a commit. Any other key name (`encryption_key`, `DD_APP_KEY`, "the
/// signing key") may hold a real key, which is often hex.
fn names_an_id(before: &[u8]) -> bool {
    let end = before.iter().rposition(|b| !b" \t:=\"'`,>|?".contains(b)).map_or(0, |i| i + 1);
    let name = &before[..end];
    let word = |b: &u8| b.is_ascii_alphanumeric() || b"_.-".contains(b);
    let start = name.iter().rposition(|b| !word(b)).map_or(0, |i| i + 1);
    let raw_token = &name[start..];
    // Longest matched literal below is `idempotency_key` (15 bytes).
    if raw_token.len() > 16 {
        return false;
    }
    let mut buf = [0u8; 16];
    for (dst, &b) in buf.iter_mut().zip(raw_token.iter()) {
        *dst = if b == b'-' || b == b'.' { b'_' } else { b.to_ascii_lowercase() };
    }
    match &buf[..raw_token.len()] {
        b"cache_key" | b"cachekey" | b"restore_key" | b"restorekey" | b"idempotency_key"
        | b"idempotencykey" | b"etag" | b"commit" | b"commit_sha" | b"commit_id" => true,
        // A bare key, or the second word of "cache key" and the like.
        b"key" => {
            let prev = name[..start].trim_ascii_end();
            let from = prev.iter().rposition(|b| !b.is_ascii_alphanumeric()).map_or(0, |i| i + 1);
            let prev_word = &prev[from..];
            prev_word.is_empty()
                || prev_word.eq_ignore_ascii_case(b"cache")
                || prev_word.eq_ignore_ascii_case(b"restore")
                || prev_word.eq_ignore_ascii_case(b"idempotency")
        }
        _ => false,
    }
}

/// The line of `text` around `range`.
fn line_of(text: &[u8], range: &Range<usize>) -> Range<usize> {
    let start = memrchr(b'\n', &text[..range.start]).map_or(0, |i| i + 1);
    let end = memchr(b'\n', &text[range.end..]).map_or(text.len(), |i| range.end + i);
    start..end
}

/// `range` widened to whole characters of `text`.
fn on_chars(text: &str, mut range: Range<usize>) -> Range<usize> {
    while !text.is_char_boundary(range.start) {
        range.start -= 1;
    }
    while !text.is_char_boundary(range.end) {
        range.end += 1;
    }
    range
}

static SCANS: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);

/// Texts scanned since start. Nothing scans at a send to a peer; the peer link's gates read it.
pub fn scans() -> u64 {
    SCANS.load(std::sync::atomic::Ordering::Relaxed)
}

/// Every secret in `text`, in order, with overlapping finds merged into one.
pub fn find(text: &str) -> Vec<Found> {
    SCANS.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
    #[cfg(test)]
    watched::count(text);
    let rules = &*RULES;
    let bytes = text.as_bytes();
    let pre = rules.prefilter(bytes);
    let data: Vec<Range<usize>> = if pre.has_data_uri {
        DATA_URI.find_iter(bytes).map(|m| m.range()).collect()
    } else {
        Vec::new()
    };
    let mut all: Vec<(usize, Found)> = Vec::new();
    for order in pre.rules.iter_ones() {
        let Some(rule) = rules.rules.get(order) else { continue };
        if !rule.re.is_match(bytes) {
            continue;
        }
        let mut locs = rule.re.capture_locations();
        let num_groups = rule.re.captures_len();
        let mut pos = 0usize;
        while pos <= bytes.len() {
            let Some(whole) = rule.re.captures_read_at(&mut locs, bytes, pos) else { break };
            pos = if whole.end() > pos { whole.end() } else { pos + 1 };
            let whole_range = whole.range();
            let secret_range = match rule.group {
                0 => (1..num_groups)
                    .find_map(|g| locs.get(g).filter(|(s, e)| s < e).map(|(s, e)| s..e))
                    .unwrap_or_else(|| whole_range.clone()),
                g => match locs.get(g) {
                    Some((s, e)) if s < e => s..e,
                    _ => continue,
                },
            };
            let s = &bytes[secret_range.clone()];
            if rule.entropy > 0.0 && entropy(s) <= rule.entropy {
                continue;
            }
            let assignment = rule.is_assignment;
            let whole_bytes = &bytes[whole_range.clone()];
            let name = &whole_bytes[..secret_range.start - whole_range.start];
            let strong = assignment && strong_name(name);
            let assigned = name.contains(&b'=') || name.ends_with(b"\"") || name.ends_with(b"'");
            if assignment && !is_value(s, strong, assigned) {
                continue;
            }
            let line_range = line_of(bytes, &secret_range);
            let line = &bytes[line_range.clone()];
            if rule.allow.iter().chain(&rules.global).any(|a| a.allows(s, whole_bytes, line)) {
                continue;
            }
            // Only a bare `NAME=value`, or a generic match behind a name that says
            // it is an id (a cache key, a commit), drops an id: a header's, a
            // token's or a signing key's hex is its secret.
            let id_name = (assignment && !strong)
                || (rule.is_generic && names_an_id(&bytes[line_range.start..secret_range.start]));
            if id_name && rules.ids.allows(s, whole_bytes, line) {
                continue;
            }
            let range = on_chars(text, secret_range);
            if inside_data(&data, &range) {
                continue;
            }
            all.push((order, Found { rule: &rule.id, label: &rule.label, range }));
        }
    }
    scan_entropy_candidates(bytes, |range| {
        if !inside_data(&data, &range) && entropy(&bytes[range.clone()]) >= 4.3 {
            all.push((
                rules.rules.len(),
                Found { rule: "cmux-high-entropy", label: "secret", range },
            ));
        }
    });
    if pre.has_label {
        for range in labelled_values(text) {
            let range = on_chars(text, range);
            if !inside_data(&data, &range) {
                all.push((
                    rules.rules.len() + 1,
                    Found { rule: "cmux-labelled", label: "secret", range },
                ));
            }
        }
    }
    if all.is_empty() {
        return Vec::new();
    }
    all.sort_by_key(|(order, f)| (f.range.start, *order));
    let mut merged: Vec<Found> = Vec::with_capacity(all.len());
    for (_, f) in all {
        match merged.last_mut() {
            Some(last) if f.range.start < last.range.end => {
                last.range.end = last.range.end.max(f.range.end)
            }
            _ => merged.push(f),
        }
    }
    merged
}

/// `text` with every secret replaced by `[its label]`.
pub fn mask(text: &str) -> String {
    let found = find(text);
    if found.is_empty() {
        return text.to_owned();
    }
    let mut out = String::with_capacity(text.len());
    let mut at = 0;
    for f in found {
        out.push_str(text.get(at..f.range.start).unwrap_or_default());
        out.push('[');
        out.push_str(f.label);
        out.push(']');
        at = f.range.end;
    }
    out.push_str(text.get(at..).unwrap_or_default());
    out
}

/// Scans of texts starting with a marker a test watches: `SCANS` counts every test's scans at once.
#[cfg(test)]
#[path = "secret_scan_watched_tests.rs"]
pub(crate) mod watched;

#[cfg(all(test, acpmux_tests_rest))]
#[path = "secret_scan_tests.rs"]
mod tests;
