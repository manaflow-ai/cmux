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

use std::cell::RefCell;
use std::collections::HashMap;
use std::ops::Range;
use std::sync::LazyLock;

use memchr::{memchr, memrchr};
use regex::bytes::{CaptureLocations, Regex, RegexBuilder, RegexSet};
use serde::Deserialize;

#[path = "secret_scan_allow.rs"]
mod allow;
#[path = "secret_scan_dfa.rs"]
mod dfa;
#[path = "secret_scan_fast.rs"]
mod fast;
#[path = "secret_scan_labels.rs"]
mod labels;
#[path = "secret_scan_matchers.rs"]
mod matchers;
use allow::{
    EXPECTED_GLOBAL_ALLOW_REGEXES, EXPECTED_GLOBAL_ALLOW_STOPWORDS, global_allow_fast,
    is_hex_or_uuid, is_placeholder_bytes, sensitive_field_name_fast,
};
use dfa::{ExactTrigger, KeywordPrefilter, PrefilterHit};
use fast::{
    BitSet, Stopwords, compile_set, contains_ascii_ci, entropy_fast, generic_api_key_windows,
    inside_data, max_impossible_len_for_gt, scan_entropy_candidates,
};
#[cfg(test)]
use labels::in_mask;
use labels::labelled_values;
use matchers::{
    find_cmux_api_key_headers, find_cmux_assignments, find_cmux_auth_headers, find_cmux_bearers,
    find_cmux_private_keys, find_cmux_url_credentials, find_data_uris,
};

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
    cmux_embed::packed_str!(include_str!("../../acpmux/rules/secrets/gitleaks.toml"));
static LABELS: cmux_embed::PackedStr =
    cmux_embed::packed_str!(include_str!("../../acpmux/rules/secrets/labels.toml"));

/// Structured field names supply secret context even for short/non-string values.
/// Callers bounding previews must bound the key before invoking this matcher.
#[inline]
pub fn sensitive_field_name(key: &str) -> bool {
    sensitive_field_name_fast(key.as_bytes())
}

#[derive(Deserialize, Default)]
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

#[derive(Deserialize, Default)]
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

/// Matcher backend for one rule: either a compiled gitleaks regex or a zero-regex `cmux-*` matcher.
enum RuleMatcher {
    Regex(Regex),
    CmuxPrivateKey,
    CmuxAuthHeader,
    CmuxBearer,
    CmuxApiKeyHeader,
    CmuxUrlCredentials,
    CmuxAssignment,
}

struct Rule {
    id: String,
    label: String,
    matcher: RuleMatcher,
    /// Original regex pattern (for guarded exact-case trigger tightening).
    raw_regex: Option<String>,
    /// The secret's capture group; 0 picks the first non-empty group, else the match.
    group: usize,
    entropy: f64,
    /// Any secret with `len <= max_impossible_len` can never satisfy `entropy(s) > self.entropy`.
    max_impossible_len: usize,
    keywords: Vec<String>,
    allow: Vec<Allow>,
    is_assignment: bool,
    is_generic: bool,
    is_generic_api_key: bool,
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
    /// True when `gitleaks.toml`'s global allowlist matches [`global_allow_fast`] verbatim.
    fast_global_allow: bool,
    /// Hybrid Wu-Manber (`len >= 4`) + compact Teddy (`len <= 3`) keyword prefilter.
    /// `None` only if the automaton cannot be built; then every rule is tried (slower, same answer).
    prefilter: Option<KeywordPrefilter>,
    /// For each pattern of `prefilter`, the rules whose keyword it is.
    keyword_rules: Vec<Vec<usize>>,
    /// Per-pattern `PAT_FLAG_*` bits (`PAT_FLAG_LABEL`, `PAT_FLAG_DATA_URI`).
    keyword_flags: Vec<u8>,
    /// Rules with no keywords (always tried).
    always_on_rules: Vec<usize>,
}

impl Rules {
    /// Single SWAR-lowercased Split-Teddy pass over `bytes` that identifies candidate rules,
    /// whether any credential label word can appear, and whether any `data:` URI can appear.
    fn prefilter(&self, bytes: &[u8]) -> PrefilterResult {
        let mut active = BitSet::new(self.rules.len());
        let Some(pf) = &self.prefilter else {
            active.set_all(self.rules.len());
            return PrefilterResult { rules: active, has_label: true, has_data_uri: true };
        };
        for &rule in &self.always_on_rules {
            active.insert(rule);
        }
        let mut has_label = false;
        let mut has_data_uri = false;
        pf.scan(bytes, |hit| match hit {
            PrefilterHit::Keyword(pat) => {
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
            PrefilterHit::ExactRule(rule_idx) => {
                active.insert(rule_idx);
            }
        });
        PrefilterResult { rules: active, has_label, has_data_uri }
    }
}

// Thread-local reusable `CaptureLocations` slots indexed by rule order, avoiding per-call heap
// allocations on matching gitleaks regex rules.
type FindScratch = (Vec<(usize, Found)>, Vec<Found>);

thread_local! {
    static CAPTURE_CACHE: RefCell<Vec<Option<CaptureLocations>>> = const { RefCell::new(Vec::new()) };
    static FIND_SCRATCH: RefCell<FindScratch> = const { RefCell::new((Vec::new(), Vec::new())) };
}

/// A Go RE2 pattern as the `regex` crate reads it: Go takes a `{` that
/// starts no repetition (`{{ env }}`) as a literal, `regex` wants it escaped.
fn translate(pattern: &str) -> String {
    let mut out = String::with_capacity(pattern.len().saturating_add(8));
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

fn own_rule(id: &str, label: &str, matcher: RuleMatcher, keywords: &[&str]) -> Rule {
    Rule {
        is_assignment: id == "cmux-assignment",
        is_generic: id.starts_with("generic"),
        is_generic_api_key: false,
        id: id.to_owned(),
        label: label.to_owned(),
        matcher,
        raw_regex: None,
        group: 0,
        entropy: 0.0,
        max_impossible_len: 0,
        keywords: keywords.iter().map(|k| k.to_ascii_lowercase()).collect(),
        allow: Vec::new(),
    }
}

/// Checks if a rule's degenerate 2-byte case-insensitive keyword can be mathematically tightened
/// to an exact-case literal guaranteed to appear in every match of the rule's own regex.
fn tightened_exact_trigger(rule: &Rule, kw: &str, rule_idx: usize) -> Option<ExactTrigger> {
    let raw = rule.raw_regex.as_deref()?;
    match (rule.id.as_str(), kw) {
        ("jwt", "ey") if raw.contains(r"\.ey") && !raw.contains("(?i") => {
            Some(ExactTrigger { literal: b".ey", rule_idx, word_boundary_before: false })
        }
        ("twilio-api-key", "sk") if raw.contains("SK[") && !raw.contains("(?i") => {
            Some(ExactTrigger { literal: b"SK", rule_idx, word_boundary_before: false })
        }
        ("azure-ad-client-secret", "q~") if raw.contains("Q~") && !raw.contains("(?i") => {
            Some(ExactTrigger { literal: b"Q~", rule_idx, word_boundary_before: false })
        }
        ("vault-service-token", "s.") if raw.contains(r"|s\.") && !raw.starts_with("(?i") => {
            Some(ExactTrigger { literal: b"s.", rule_idx, word_boundary_before: true })
        }
        _ => None,
    }
}

/// Every branch of `LABEL` contains at least one of these ASCII substrings (case-insensitively).
const LABEL_TRIGGERS: &[&str] =
    &["secret", "key", "token", "password", "passwd", "passphrase", "bearer"];
const DATA_URI_TRIGGER: &str = "data:";

/// gitleaks' rules in file order, then cmux's own, then gitleaks' `generic-*`,
/// so a known shape names its kind where a generic match overlaps it.
static RULES: LazyLock<Rules> = LazyLock::new(|| {
    let config: Config = toml::from_str(&GITLEAKS.inflate()).unwrap_or_default();
    let labels: LabelsConfig = toml::from_str(&LABELS.inflate()).unwrap_or_default();
    let mut rules: Vec<Rule> = config
        .rules
        .iter()
        .filter(|rule| rule.path.is_none())
        .filter_map(|rule| {
            let raw = rule.regex.as_deref()?;
            let re = compile(raw)?;
            Some(Rule {
                label: labels
                    .labels
                    .get(&rule.id)
                    .cloned()
                    .unwrap_or_else(|| rule.id.replace('-', " ")),
                is_assignment: rule.id == "cmux-assignment",
                is_generic: rule.id.starts_with("generic"),
                is_generic_api_key: rule.id == "generic-api-key",
                id: rule.id.clone(),
                matcher: RuleMatcher::Regex(re),
                raw_regex: Some(raw.to_owned()),
                group: rule.secret_group,
                entropy: rule.entropy,
                max_impossible_len: max_impossible_len_for_gt(rule.entropy),
                keywords: rule.keywords.iter().map(|k| k.to_ascii_lowercase()).collect(),
                allow: rule.allowlists.iter().filter_map(Allow::of).collect(),
            })
        })
        .collect();
    let generic: Vec<Rule> = rules.extract_if(.., |rule| rule.id.starts_with("generic")).collect();
    rules.extend([
        own_rule("cmux-private-key", "Private Key", RuleMatcher::CmuxPrivateKey, &["private key"]),
        own_rule("cmux-auth-header", "auth token", RuleMatcher::CmuxAuthHeader, &["authorization"]),
        own_rule("cmux-bearer", "auth token", RuleMatcher::CmuxBearer, &["bearer"]),
        own_rule(
            "cmux-api-key-header",
            "auth token",
            RuleMatcher::CmuxApiKeyHeader,
            &["api-key", "x-auth-token"],
        ),
        own_rule("cmux-url-credentials", "credentials", RuleMatcher::CmuxUrlCredentials, &["://"]),
        own_rule(
            "cmux-assignment",
            "secret",
            RuleMatcher::CmuxAssignment,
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
    let fast_global_allow = config.allowlist.regex_target.is_none()
        && config.allowlist.condition.is_none()
        && config.allowlist.regexes.len() == EXPECTED_GLOBAL_ALLOW_REGEXES.len()
        && config.allowlist.regexes.iter().zip(EXPECTED_GLOBAL_ALLOW_REGEXES).all(|(a, b)| a == b)
        && config.allowlist.stopwords.len() == EXPECTED_GLOBAL_ALLOW_STOPWORDS.len()
        && config
            .allowlist
            .stopwords
            .iter()
            .zip(EXPECTED_GLOBAL_ALLOW_STOPWORDS)
            .all(|(a, b)| a == b);
    let global: Vec<Allow> = if fast_global_allow {
        Vec::new()
    } else {
        Allow::of(&config.allowlist).into_iter().collect()
    };

    let mut keywords: Vec<String> = Vec::new();
    let mut keyword_index: HashMap<String, usize> = HashMap::new();
    let mut keyword_rules: Vec<Vec<usize>> = Vec::new();
    let mut keyword_flags: Vec<u8> = Vec::new();
    let mut always_on_rules: Vec<usize> = Vec::new();
    let mut exact_triggers: Vec<ExactTrigger> = Vec::new();

    for (index, rule) in rules.iter().enumerate() {
        if rule.keywords.is_empty() {
            always_on_rules.push(index);
            continue;
        }
        for keyword in &rule.keywords {
            if let Some(exact) = tightened_exact_trigger(rule, keyword, index) {
                exact_triggers.push(exact);
                continue;
            }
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

    let prefilter = KeywordPrefilter::build(&keywords, exact_triggers);
    Rules {
        rules,
        global,
        fast_global_allow,
        prefilter,
        keyword_rules,
        keyword_flags,
        always_on_rules,
    }
});

/// Shannon entropy in bits per byte, as gitleaks measures a secret.
#[inline]
fn entropy(s: &[u8]) -> f64 {
    entropy_fast(s)
}

/// A placeholder or a reference, not a value: `$TOKEN`, `${TOKEN}`,
/// `${{ secrets.X }}`, `<your key>`, `#{password}`, a mask (`[secret]`, or the
/// `[Shopify` a later scan reads of `[Shopify private app access token]`),
/// `process.env.TOKEN`, a `Password:` label. A value that only starts with
/// `$` or `#` (`$up3rS3cret9`) is still a value.
#[inline]
fn is_placeholder(value: &str) -> bool {
    is_placeholder_bytes(value.as_bytes())
}

/// An assignment's value that can be a secret: not a placeholder, not a
/// path (`secret_scan::mask`, `/en/docs`), not a call (`compute_secret(x)`),
/// and with a letter and a digit, so a count (`max_tokens: 100000`) or a word
/// (`token: expired`) is left alone. A name that says secret or password
/// (`strong`) takes a word too when it is assigned (`password = open_sesame`)
/// or quoted, but not a type (`password: String`) or the name again
/// (`passwordLabel: "Password"`).
fn is_value(value: &[u8], strong: bool, assigned: bool) -> bool {
    let mut start = 0usize;
    let mut end = value.len();
    while start < end && value.get(start).is_some_and(|&b| matches!(b, b'"' | b'\'')) {
        start = start.wrapping_add(1);
    }
    while end > start && value.get(end.wrapping_sub(1)).is_some_and(|&b| matches!(b, b'"' | b'\''))
    {
        end = end.wrapping_sub(1);
    }
    let vb = value.get(start..end).unwrap_or_default();
    if matches!(vb.first(), Some(b':' | b'/')) || memchr(b'(', vb).is_some() {
        return false;
    }
    let mut has_alpha = false;
    let mut has_digit = false;
    for &b in vb {
        has_alpha |= b.is_ascii_alphabetic();
        has_digit |= b.is_ascii_digit();
        if has_alpha && has_digit {
            break;
        }
    }
    let mixed = has_alpha && has_digit;
    let word =
        strong && assigned && !contains_ascii_ci(vb, b"passw") && !contains_ascii_ci(vb, b"secret");
    (mixed || word) && !is_placeholder_bytes(vb)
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
#[allow(
    clippy::indexing_slicing,
    reason = "end/start/from are bounded by before.len() and buf has capacity 16 >= raw_token.len()"
)]
fn names_an_id(before: &[u8]) -> bool {
    let end = before
        .iter()
        .rposition(|b| !b" \t:=\"'`,>|?".contains(b))
        .map_or(0, |i| i.saturating_add(1));
    let name = &before[..end];
    let word = |b: &u8| b.is_ascii_alphanumeric() || b"_.-".contains(b);
    let start = name.iter().rposition(|b| !word(b)).map_or(0, |i| i.saturating_add(1));
    let raw_token = &name[start..];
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
        b"key" => {
            let prev = name[..start].trim_ascii_end();
            let from = prev
                .iter()
                .rposition(|b| !b.is_ascii_alphanumeric())
                .map_or(0, |i| i.saturating_add(1));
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
#[allow(clippy::indexing_slicing, reason = "range bounds come from regex matches on text")]
fn line_of(text: &[u8], range: &Range<usize>) -> Range<usize> {
    let start = memrchr(b'\n', &text[..range.start]).map_or(0, |i| i.saturating_add(1));
    let end = memchr(b'\n', &text[range.end..]).map_or(text.len(), |i| range.end.saturating_add(i));
    start..end
}

/// `range` widened to whole characters of `text`.
fn on_chars(text: &str, mut range: Range<usize>) -> Range<usize> {
    while range.start > 0 && !text.is_char_boundary(range.start) {
        range.start = range.start.saturating_sub(1);
    }
    while range.end < text.len() && !text.is_char_boundary(range.end) {
        range.end = range.end.saturating_add(1);
    }
    range
}

static SCANS: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);

/// Texts scanned since start. Nothing scans at a send to a peer; the peer link's gates read it.
pub fn scans() -> u64 {
    SCANS.load(std::sync::atomic::Ordering::Relaxed)
}

/// Applies entropy, assignment, allowlist, id, and data-URI filters to one candidate match.
#[allow(
    clippy::indexing_slicing,
    reason = "whole_range and secret_range come from verified matches within text/bytes"
)]
#[allow(
    clippy::too_many_arguments,
    reason = "internal match filter context passed directly without wrapper allocation"
)]
fn accept_rule_match(
    rules: &'static Rules,
    order: usize,
    rule: &'static Rule,
    text: &str,
    bytes: &[u8],
    data: &[Range<usize>],
    whole_range: Range<usize>,
    secret_range: Range<usize>,
    all: &mut Vec<(usize, Found)>,
) {
    let s = &bytes[secret_range.clone()];
    // Lower-priority generic rules run after all specific rules; if a higher-priority finding
    // already covers `secret_range`, adding this match is a no-op in the final merge, so skip
    // entropy and the 1,446-stopword allowlist completely.
    if rule.is_generic
        && all
            .iter()
            .any(|(_, f)| f.range.start <= secret_range.start && secret_range.end <= f.range.end)
    {
        return;
    }
    // For `generic-api-key`, Allowlist 0 (`^[a-zA-Z_.-]+$`) rejects pure identifier/path words
    // in nanoseconds without needing entropy or the 1,446-stopword automaton.
    if rule.is_generic_api_key
        && !s.is_empty()
        && s.iter().all(|&b| b.is_ascii_alphabetic() || matches!(b, b'_' | b'.' | b'-'))
    {
        return;
    }
    if rule.entropy > 0.0 && (s.len() <= rule.max_impossible_len || entropy(s) <= rule.entropy) {
        return;
    }
    let assignment = rule.is_assignment;
    let whole_bytes = &bytes[whole_range.clone()];
    let name = &whole_bytes[..secret_range.start.saturating_sub(whole_range.start)];
    let strong = assignment && strong_name(name);
    let assigned = name.contains(&b'=') || name.ends_with(b"\"") || name.ends_with(b"'");
    if assignment && !is_value(s, strong, assigned) {
        return;
    }
    let line_range = line_of(bytes, &secret_range);
    let id_name = (assignment && !strong)
        || (rule.is_generic && names_an_id(&bytes[line_range.start..secret_range.start]));
    if id_name && is_hex_or_uuid(s) {
        return;
    }
    if rules.fast_global_allow && global_allow_fast(s) {
        return;
    }
    let line = &bytes[line_range];
    if rule.allow.iter().chain(&rules.global).any(|a| a.allows(s, whole_bytes, line)) {
        return;
    }
    let range = on_chars(text, secret_range);
    if inside_data(data, &range) {
        return;
    }
    all.push((order, Found { rule: &rule.id, label: &rule.label, range }));
}

/// Scans `slice` starting at `start_pos` with `re` using a thread-local `CaptureLocations`.
#[allow(
    clippy::too_many_arguments,
    reason = "internal scan context passed directly without wrapper allocation"
)]
fn run_regex_rule_on_slice(
    rules: &'static Rules,
    order: usize,
    rule: &'static Rule,
    re: &Regex,
    text: &str,
    bytes: &[u8],
    slice: &[u8],
    start_pos: usize,
    data: &[Range<usize>],
    all: &mut Vec<(usize, Found)>,
) {
    CAPTURE_CACHE.with(|cell| {
        let mut cache = cell.borrow_mut();
        if cache.len() <= order {
            cache.resize_with(order.saturating_add(1), || None);
        }
        let Some(slot) = cache.get_mut(order) else { return };
        let locs = slot.get_or_insert_with(|| re.capture_locations());
        let num_groups = re.captures_len();
        let mut pos = start_pos;
        while pos <= slice.len() {
            let Some(whole) = re.captures_read_at(locs, slice, pos) else { break };
            pos = if whole.end() > pos { whole.end() } else { pos.saturating_add(1) };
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
            accept_rule_match(
                rules,
                order,
                rule,
                text,
                bytes,
                data,
                whole_range,
                secret_range,
                all,
            );
        }
    });
}

/// Every secret in `text`, in order, with overlapping finds merged into one.
#[allow(
    clippy::indexing_slicing,
    reason = "ranges come from regex matches and byte-bounded line/entropy scans on bytes"
)]
fn find_into_vecs(text: &str, all: &mut Vec<(usize, Found)>, merged: &mut Vec<Found>) {
    SCANS.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
    #[cfg(any(test, feature = "test-support"))]
    watched::count(text);
    all.clear();
    merged.clear();
    let rules = &*RULES;
    let bytes = text.as_bytes();
    let pre = rules.prefilter(bytes);
    let data: Vec<Range<usize>> = if pre.has_data_uri { find_data_uris(bytes) } else { Vec::new() };
    for order in pre.rules.iter_ones() {
        let Some(rule) = rules.rules.get(order) else { continue };
        match &rule.matcher {
            RuleMatcher::CmuxPrivateKey => {
                find_cmux_private_keys(bytes, |w, s| {
                    accept_rule_match(rules, order, rule, text, bytes, &data, w, s, all);
                });
            }
            RuleMatcher::CmuxAuthHeader => {
                find_cmux_auth_headers(bytes, |w, s| {
                    accept_rule_match(rules, order, rule, text, bytes, &data, w, s, all);
                });
            }
            RuleMatcher::CmuxBearer => {
                find_cmux_bearers(bytes, |w, s| {
                    accept_rule_match(rules, order, rule, text, bytes, &data, w, s, all);
                });
            }
            RuleMatcher::CmuxApiKeyHeader => {
                find_cmux_api_key_headers(bytes, |w, s| {
                    accept_rule_match(rules, order, rule, text, bytes, &data, w, s, all);
                });
            }
            RuleMatcher::CmuxUrlCredentials => {
                find_cmux_url_credentials(bytes, |w, s| {
                    accept_rule_match(rules, order, rule, text, bytes, &data, w, s, all);
                });
            }
            RuleMatcher::CmuxAssignment => {
                find_cmux_assignments(bytes, |w, s| {
                    accept_rule_match(rules, order, rule, text, bytes, &data, w, s, all);
                });
            }
            RuleMatcher::Regex(re) => {
                if rule.is_generic_api_key
                    && let Some(windows) = generic_api_key_windows(bytes, &data)
                {
                    for w in windows {
                        if let Some(slice) = bytes.get(..w.end) {
                            run_regex_rule_on_slice(
                                rules, order, rule, re, text, bytes, slice, w.start, &data, all,
                            );
                        }
                    }
                } else {
                    run_regex_rule_on_slice(
                        rules, order, rule, re, text, bytes, bytes, 0, &data, all,
                    );
                }
            }
        }
    }
    scan_entropy_candidates(bytes, |range| {
        if !all.iter().any(|(_, f)| f.range.start <= range.start && range.end <= f.range.end)
            && !inside_data(&data, &range)
            && entropy(&bytes[range.clone()]) >= 4.3
        {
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
                    rules.rules.len().saturating_add(1),
                    Found { rule: "cmux-labelled", label: "secret", range },
                ));
            }
        }
    }
    if all.is_empty() {
        return;
    }
    if all.len() > 1 {
        all.sort_by_key(|(order, f)| (f.range.start, *order));
    }
    for (_, f) in all.drain(..) {
        match merged.last_mut() {
            Some(last) if f.range.start < last.range.end => {
                last.range.end = last.range.end.max(f.range.end);
            }
            _ => merged.push(f),
        }
    }
}

/// Every secret in `text`, in order, with overlapping finds merged into one.
pub fn find(text: &str) -> Vec<Found> {
    FIND_SCRATCH.with(|cell| {
        let mut scratch = cell.borrow_mut();
        let (all, merged) = &mut *scratch;
        find_into_vecs(text, all, merged);
        if merged.is_empty() {
            return Vec::new();
        }
        let mut out = Vec::with_capacity(merged.len());
        out.append(merged);
        out
    })
}

/// Fast chunk-level check for streaming callers: returns `true` only when no rule trigger,
/// no credential label trigger, and no high-entropy candidate exists anywhere in `bytes`.
pub fn block_definitely_clean(bytes: &[u8]) -> bool {
    let rules = &*RULES;
    if !rules.always_on_rules.is_empty() {
        return false;
    }
    let Some(pf) = &rules.prefilter else {
        return false;
    };
    let mut dirty = false;
    pf.scan(bytes, |hit| match hit {
        PrefilterHit::Keyword(pat) => {
            let flags = rules.keyword_flags.get(pat).copied().unwrap_or(0);
            if (flags & PAT_FLAG_LABEL) != 0
                || rules.keyword_rules.get(pat).is_some_and(|r| !r.is_empty())
            {
                dirty = true;
            }
        }
        PrefilterHit::ExactRule(_) => dirty = true,
    });
    if dirty {
        return false;
    }
    let mut has_entropy = false;
    scan_entropy_candidates(bytes, |range| {
        if !has_entropy
            && let Some(slice) = bytes.get(range)
            && entropy(slice) >= 4.3
        {
            has_entropy = true;
        }
    });
    !has_entropy
}

/// Appends `text` with every secret replaced by `[its label]` into `out`, returning whether any
/// secret was masked. Avoids allocating an intermediate `String` in streaming callers.
pub fn mask_into(text: &str, out: &mut Vec<u8>) -> bool {
    FIND_SCRATCH.with(|cell| {
        let mut scratch = cell.borrow_mut();
        let (all, found) = &mut *scratch;
        find_into_vecs(text, all, found);
        if found.is_empty() {
            out.extend_from_slice(text.as_bytes());
            return false;
        }
        out.reserve(text.len());
        let mut at = 0;
        for f in found.iter() {
            out.extend_from_slice(text.get(at..f.range.start).unwrap_or_default().as_bytes());
            out.push(b'[');
            out.extend_from_slice(f.label.as_bytes());
            out.push(b']');
            at = f.range.end;
        }
        out.extend_from_slice(text.get(at..).unwrap_or_default().as_bytes());
        true
    })
}

/// `text` with every secret replaced by `[its label]`.
pub fn mask(text: &str) -> String {
    FIND_SCRATCH.with(|cell| {
        let mut scratch = cell.borrow_mut();
        let (all, found) = &mut *scratch;
        find_into_vecs(text, all, found);
        if found.is_empty() {
            return text.to_owned();
        }
        let mut out = String::with_capacity(text.len());
        let mut at = 0;
        for f in found.iter() {
            out.push_str(text.get(at..f.range.start).unwrap_or_default());
            out.push('[');
            out.push_str(f.label);
            out.push(']');
            at = f.range.end;
        }
        out.push_str(text.get(at..).unwrap_or_default());
        out
    })
}

/// Scans of texts starting with a marker a test watches: `SCANS` counts every test's scans at once.
#[cfg(any(test, feature = "test-support"))]
#[path = "secret_scan_watched_tests.rs"]
pub mod watched;

#[cfg(test)]
#[path = "secret_scan_tests.rs"]
mod tests;
