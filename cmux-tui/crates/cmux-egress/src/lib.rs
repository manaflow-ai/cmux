//! The daemon's egress gate (docs/privacy.md, "Egress gate").
//!
//! docs/privacy.md lists every host the app connects to (its `connects` rows);
//! `hosts.txt` beside this crate is that list, kept equal to the doc by
//! tests/test_egress_gate.py. Every HTTP client cmux makes for itself is built
//! with [`client_builder`], whose DNS resolver asks [`check`] before it looks a
//! name up, so a connection to a host the doc does not list is refused before
//! a packet leaves, whatever URL the code was handed (a redirect, a URL from a
//! server's answer, a value from a file).
//!
//! Passes, besides the listed hosts:
//! - hosts the person named (a self-hosted server, an API endpoint, an SSH or
//!   git host): the code that reads such a setting calls [`allow_named`];
//! - loopback, IP literals and reserved names (`localhost`, `.test`,
//!   `.example`, `.invalid`, `.local`, `.lan`, `.internal`), which never reach
//!   a third party by name.
//!
//! - a host a server's answer handed this process for one transfer (a
//!   presigned object URL): the code holds [`allow_session`]'s guard for the
//!   transfer, and only an answer from a host that passes counts.
//!
//! A proxy (`HTTPS_PROXY`, `HTTP_PROXY`, `ALL_PROXY`, less `NO_PROXY`) is
//! chosen by the gate too: the request's own host is checked before the proxy
//! is picked, so a proxy never carries a request the gate would refuse.
//!
//! [`Mode::Enforce`] refuses the rest; [`Mode::Log`] only reports it. The mode
//! is `CMUX_EGRESS` (`enforce`, `log` or `off`) when set, else enforce in a
//! debug build and in a binary inside a NIGHTLY, DEV or staging app bundle
//! ([`bundle_mode`]), else log; the app also sets `CMUX_EGRESS=enforce` for
//! the children it starts in those builds. Every refusal (or would-be refusal) prints one
//! `egress.unlisted host=H site=S mode=M` line to stderr and is kept in
//! [`unlisted`] for diagnostics.
//!
//! The audit trail: every connection the gate sees, allowed or refused, is
//! kept once per (host, site, verdict) in [`audit`]; when `CMUX_EGRESS_AUDIT`
//! names a file, each new entry is also appended to it as one JSON line
//! (`{"ts":…,"host":…,"site":…,"verdict":…,"mode":…,"refused":…}`).
//!
//! tests/test_egress_gate.py finds every client the code makes by hand
//! instead; tests/egress_ungated.json lists those not moved here yet.

#![forbid(unsafe_code)]

#[cfg(feature = "capture")]
pub mod capture;
#[cfg(feature = "http")]
mod http;

#[cfg(feature = "blocking")]
pub use http::blocking_client_builder;
#[cfg(all(test, feature = "http"))]
use http::{
    Env, REFUSED_PROXY_HOST, gated_proxy, gated_proxy_matcher, install_crypto_provider,
    refused_by_proxy, refused_proxy,
};
#[cfg(feature = "http")]
pub use http::{Gate, client, client_builder, client_builder_with, get};

use std::borrow::Cow;
use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};
use std::error::Error;
use std::fmt::{self, Write as _};
use std::net::IpAddr;
use std::sync::atomic::{AtomicBool, AtomicU8, AtomicUsize, Ordering};
use std::sync::{Mutex, OnceLock, RwLock};

/// The `connects` hosts of docs/privacy.md, one per line; `*` stands for one
/// part of a name filled in at run time (`*.atlassian.net`).
const HOSTS_TXT: &str = include_str!("../hosts.txt");

/// Where github.com hands a release download by redirect. The gate checks each hop, so a
/// release fetched from a github.com URL (an agent install, a fork's release asset, a job's
/// log) lands on one of these; each has a `connects` row in docs/privacy.md.
pub const GITHUB_DOWNLOAD_REDIRECTS: [&str; 2] =
    ["release-assets.githubusercontent.com", "objects.githubusercontent.com"];

/// The environment variable that picks the mode.
pub const MODE_ENV: &str = "CMUX_EGRESS";

/// The environment variable naming the audit file (JSON lines, appended).
pub const AUDIT_ENV: &str = "CMUX_EGRESS_AUDIT";

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Mode {
    /// Refuse an unlisted host.
    Enforce,
    /// Report an unlisted host and let it through.
    Log,
    /// Check nothing.
    Off,
}

impl Mode {
    pub fn parse(text: &str) -> Option<Mode> {
        let trimmed = text.trim();
        if trimmed == "1"
            || trimmed.eq_ignore_ascii_case("enforce")
            || trimmed.eq_ignore_ascii_case("on")
        {
            Some(Mode::Enforce)
        } else if trimmed.eq_ignore_ascii_case("log") {
            Some(Mode::Log)
        } else if trimmed == "0" || trimmed.eq_ignore_ascii_case("off") {
            Some(Mode::Off)
        } else {
            None
        }
    }

    pub fn as_str(self) -> &'static str {
        match self {
            Mode::Enforce => "enforce",
            Mode::Log => "log",
            Mode::Off => "off",
        }
    }

    fn code(self) -> u8 {
        match self {
            Mode::Enforce => 1,
            Mode::Log => 2,
            Mode::Off => 3,
        }
    }
}

/// The mode when nothing set one: enforce in a debug build; in a release build, the mode of the
/// app bundle this binary sits in ([`bundle_mode`] of [`bundle_id_of_exe`]), else log. A NIGHTLY's
/// bundled `cmux` started from a shell outside cmux (no `CMUX_EGRESS` inherited) still enforces.
fn default_mode() -> Mode {
    if cfg!(debug_assertions) {
        return Mode::Enforce;
    }
    std::env::current_exe()
        .ok()
        .and_then(|exe| bundle_id_of_exe(&exe))
        .and_then(|id| bundle_mode(&id))
        .unwrap_or(Mode::Log)
}

/// The mode a macOS app's bundle id names, by the app's build kinds (BuildIdentity.Kind):
/// NIGHTLY (`com.cmuxterm.app.nightly[.x]`), DEV (`com.cmuxterm.app.debug[.tag]` or any other
/// `com.cmuxterm.app.x`) and staging (`com.cmuxterm.app.staging[.tag]`) enforce; stable
/// (`com.cmuxterm.app`), rc (`com.cmuxterm.app.rc[.x]`) and any other bundle keep the default (None).
pub fn bundle_mode(bundle_id: &str) -> Option<Mode> {
    let id = bundle_id.trim();
    let rest = id.strip_prefix("com.cmuxterm.app.")?;
    if rest.is_empty() || rest == "rc" || rest.starts_with("rc.") {
        return None;
    }
    Some(Mode::Enforce)
}

/// The `CFBundleIdentifier` of the nearest `*.app` bundle holding `exe` (symlinks resolved, so
/// `/usr/local/bin/cmux` names the app it points into), from its XML `Contents/Info.plist`.
/// None outside a bundle or for a plist that is not XML.
pub fn bundle_id_of_exe(exe: &std::path::Path) -> Option<String> {
    let exe = std::fs::canonicalize(exe).unwrap_or_else(|_| exe.to_path_buf());
    let app = exe.ancestors().find(|dir| dir.extension().is_some_and(|ext| ext == "app"))?;
    let plist = std::fs::read_to_string(app.join("Contents/Info.plist")).ok()?;
    let after = plist.split_once("<key>CFBundleIdentifier</key>")?.1.trim_start();
    let value = after.strip_prefix("<string>")?.split_once("</string>")?.0.trim();
    (!value.is_empty()).then(|| value.to_owned())
}

static MODE: AtomicU8 = AtomicU8::new(0);

/// This process's mode: [`set_mode`]'s, else `CMUX_EGRESS`'s, else the build's default.
pub fn mode() -> Mode {
    match MODE.load(Ordering::Relaxed) {
        1 => Mode::Enforce,
        2 => Mode::Log,
        3 => Mode::Off,
        _ => {
            let mode = std::env::var(MODE_ENV)
                .ok()
                .as_deref()
                .and_then(Mode::parse)
                .unwrap_or_else(default_mode);
            MODE.store(mode.code(), Ordering::Relaxed);
            mode
        }
    }
}

/// Where a mode with nothing set ([`set_mode`] aside) comes from: `CMUX_EGRESS`, the app bundle
/// this binary sits in, a debug build, or the release default (log). `cmux egress status` prints it
/// so a read-back can tell a NIGHTLY that enforces by its bundle from one told to by its parent.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum ModeSource {
    /// `CMUX_EGRESS` holds a mode word (its raw value).
    Env(String),
    /// The `CFBundleIdentifier` of the app bundle holding this binary named the mode.
    Bundle(String),
    /// A debug build: enforce.
    Debug,
    /// A release build outside a NIGHTLY, DEV or staging bundle (the bundle id, if any): log.
    Default(Option<String>),
}

impl ModeSource {
    pub fn kind(&self) -> &'static str {
        match self {
            ModeSource::Env(_) => "env",
            ModeSource::Bundle(_) => "bundle",
            ModeSource::Debug => "debug",
            ModeSource::Default(_) => "default-log",
        }
    }
}

/// The source [`mode`] reads, by the same order: `CMUX_EGRESS`, then a debug build, then the
/// bundle (`exe`'s, for tests; else this process's), else the default.
pub fn mode_source_for(
    env: Option<&str>,
    debug: bool,
    exe: Option<&std::path::Path>,
) -> ModeSource {
    if let Some(value) = env.filter(|value| Mode::parse(value).is_some()) {
        return ModeSource::Env(value.to_owned());
    }
    if debug {
        return ModeSource::Debug;
    }
    let bundle = exe.and_then(bundle_id_of_exe);
    match bundle {
        Some(id) if bundle_mode(&id).is_some() => ModeSource::Bundle(id),
        other => ModeSource::Default(other),
    }
}

/// This process's [`ModeSource`].
pub fn mode_source() -> ModeSource {
    let env = std::env::var(MODE_ENV).ok();
    let exe = std::env::current_exe().ok();
    mode_source_for(env.as_deref(), cfg!(debug_assertions), exe.as_deref())
}

/// Sets the mode for the rest of the process (the daemon's start, tests).
pub fn set_mode(mode: Mode) {
    MODE.store(mode.code(), Ordering::Relaxed);
}

/// Why a host may be reached.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub enum Verdict {
    /// docs/privacy.md lists it.
    Listed,
    /// The person named it in a setting ([`allow_named`]).
    Named,
    /// A server's answer handed it for a transfer still running ([`allow_session`]).
    Session,
    /// Loopback, an IP literal or a reserved name.
    Local,
    /// None of the above.
    Unlisted,
}

struct WildcardPattern {
    parts: Box<[Box<str>]>,
    /// Trailing `.label.label...` suffix of non-wildcard labels for O(1) rejection before splitting.
    literal_suffix: Option<Box<str>>,
}

struct ListedIndex {
    exact: HashSet<Box<str>>,
    wildcards: Box<[WildcardPattern]>,
}

fn listed() -> &'static ListedIndex {
    static LISTED: OnceLock<ListedIndex> = OnceLock::new();
    LISTED.get_or_init(|| {
        let mut exact = HashSet::new();
        let mut wildcards = Vec::new();
        for line in HOSTS_TXT
            .lines()
            .map(str::trim)
            .filter(|line| !line.is_empty() && !line.starts_with('#'))
        {
            let lower = line.to_ascii_lowercase();
            if lower.contains('*') {
                let parts: Box<[Box<str>]> = lower.split('.').map(Box::<str>::from).collect();
                let first_tail_literal = parts
                    .iter()
                    .rposition(|p| p.contains('*'))
                    .map_or(0, |last_wild| last_wild + 1);
                let literal_suffix = if first_tail_literal < parts.len() {
                    let mut suf = String::new();
                    for label in parts.get(first_tail_literal..).unwrap_or_default() {
                        suf.push('.');
                        suf.push_str(label);
                    }
                    Some(suf.into_boxed_str())
                } else {
                    None
                };
                wildcards.push(WildcardPattern { parts, literal_suffix });
            } else {
                exact.insert(lower.into_boxed_str());
            }
        }
        ListedIndex { exact, wildcards: wildcards.into_boxed_slice() }
    })
}

static HAS_NAMED: AtomicBool = AtomicBool::new(false);

fn named() -> &'static RwLock<HashSet<String>> {
    static NAMED: OnceLock<RwLock<HashSet<String>>> = OnceLock::new();
    NAMED.get_or_init(RwLock::default)
}

impl Verdict {
    pub fn as_str(self) -> &'static str {
        match self {
            Verdict::Listed => "listed",
            Verdict::Named => "named",
            Verdict::Session => "session",
            Verdict::Local => "local",
            Verdict::Unlisted => "unlisted",
        }
    }
}

/// One connection the gate saw, kept once per process.
#[derive(Clone, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub struct AuditEntry {
    pub host: String,
    pub site: &'static str,
    pub verdict: Verdict,
    /// The gate refused it ([`Mode::Enforce`] and [`Verdict::Unlisted`]).
    pub refused: bool,
}

type AuditKey = (&'static str, Verdict, bool);

fn audit_log() -> &'static RwLock<BTreeMap<AuditKey, BTreeSet<String>>> {
    static AUDIT: OnceLock<RwLock<BTreeMap<AuditKey, BTreeSet<String>>>> = OnceLock::new();
    AUDIT.get_or_init(RwLock::default)
}

fn audit_path() -> Option<&'static std::path::Path> {
    static PATH: OnceLock<Option<std::path::PathBuf>> = OnceLock::new();
    PATH.get_or_init(|| std::env::var_os(AUDIT_ENV).filter(|p| !p.is_empty()).map(Into::into))
        .as_deref()
}

/// Every connection the gate saw in this process, allowed and refused, once
/// per (host, site, verdict).
pub fn audit() -> Vec<AuditEntry> {
    let mut entries = audit_log()
        .read()
        .map(|seen| {
            let mut out = Vec::new();
            for (&(site, verdict, refused), hosts) in seen.iter() {
                for host in hosts {
                    out.push(AuditEntry { host: host.clone(), site, verdict, refused });
                }
            }
            out
        })
        .unwrap_or_default();
    entries.sort();
    entries
}

fn push_json_string(out: &mut String, text: &str) {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    out.push('"');
    let bytes = text.as_bytes();
    let mut start = 0usize;
    for (i, &b) in bytes.iter().enumerate() {
        if b == b'"' || b == b'\\' || b < 0x20 {
            if start < i
                && let Some(chunk) = text.get(start..i)
            {
                out.push_str(chunk);
            }
            match b {
                b'"' => out.push_str("\\\""),
                b'\\' => out.push_str("\\\\"),
                ctrl => {
                    out.push_str("\\u00");
                    if let Some(&hi) = HEX.get(usize::from(ctrl >> 4)) {
                        out.push(char::from(hi));
                    }
                    if let Some(&lo) = HEX.get(usize::from(ctrl & 0x0f)) {
                        out.push(char::from(lo));
                    }
                }
            }
            start = i + 1;
        }
    }
    if start < bytes.len()
        && let Some(tail) = text.get(start..)
    {
        out.push_str(tail);
    }
    out.push('"');
}

#[cfg(test)]
fn audit_line(entry: &AuditEntry, mode: Mode, ts: u64) -> String {
    audit_line_parts(&entry.host, entry.site, entry.verdict, entry.refused, mode, ts)
}

fn audit_line_parts(
    host: &str,
    site: &str,
    verdict: Verdict,
    refused: bool,
    mode: Mode,
    ts: u64,
) -> String {
    let mut out = String::with_capacity(96 + host.len() + site.len());
    out.push_str("{\"ts\":");
    let _ = write!(&mut out, "{ts}");
    out.push_str(",\"host\":");
    push_json_string(&mut out, host);
    out.push_str(",\"site\":");
    push_json_string(&mut out, site);
    out.push_str(",\"verdict\":\"");
    out.push_str(verdict.as_str());
    out.push_str("\",\"mode\":\"");
    out.push_str(mode.as_str());
    out.push_str("\",\"refused\":");
    out.push_str(if refused { "true" } else { "false" });
    out.push_str("}\n");
    out
}

fn record(host: &str, site: &'static str, verdict: Verdict, refused: bool, mode: Mode) {
    let key = (site, verdict, refused);
    if audit_log().read().is_ok_and(|seen| seen.get(&key).is_some_and(|hosts| hosts.contains(host)))
    {
        return;
    }
    let first = audit_log()
        .write()
        .is_ok_and(|mut seen| seen.entry(key).or_default().insert(host.to_owned()));
    if !first {
        return;
    }
    let Some(path) = audit_path() else { return };
    let ts = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_or(0, |since| since.as_secs());
    let line = audit_line_parts(host, site, verdict, refused, mode, ts);
    let written = std::fs::OpenOptions::new()
        .create(true)
        .append(true)
        .open(path)
        .and_then(|mut file| std::io::Write::write_all(&mut file, line.as_bytes()));
    if let Err(error) = written {
        eprintln!("egress.audit could not append to {}: {error}", path.display());
    }
}

static SESSION_COUNT: AtomicUsize = AtomicUsize::new(0);

fn session() -> &'static RwLock<HashMap<String, usize>> {
    static SESSION: OnceLock<RwLock<HashMap<String, usize>>> = OnceLock::new();
    SESSION.get_or_init(RwLock::default)
}

const MAX_UNLISTED_LOG: usize = 4096;

fn unlisted_log() -> &'static Mutex<BTreeSet<(String, &'static str)>> {
    static SEEN: OnceLock<Mutex<BTreeSet<(String, &'static str)>>> = OnceLock::new();
    SEEN.get_or_init(Mutex::default)
}

/// Lets `host` through: the person named it in a setting (a self-hosted
/// server's URL, an API endpoint, an SSH or git host). Takes a host name or a
/// URL. Never call it with a host from the code or from a server's answer.
pub fn allow_named(host_or_url: &str) {
    let host = host_of_cow(host_or_url);
    if host.is_empty() {
        return;
    }
    if HAS_NAMED.load(Ordering::Acquire)
        && named().read().is_ok_and(|set| set.contains(host.as_ref()))
    {
        return;
    }
    if let Ok(mut set) = named().write() {
        set.insert(host.into_owned());
        HAS_NAMED.store(true, Ordering::Release);
    }
}

/// The proxy variables reqwest reads from the environment, in both cases.
const PROXY_VARS: [&str; 6] =
    ["HTTPS_PROXY", "https_proxy", "HTTP_PROXY", "http_proxy", "ALL_PROXY", "all_proxy"];

/// Lets through the proxy the person's environment names (`HTTPS_PROXY`,
/// `HTTP_PROXY`, `ALL_PROXY`, either case). reqwest sends a request through
/// that proxy and the gate checks the proxy's host in place of the target's,
/// so without this a company proxy refuses every request in enforce mode.
/// Every gated builder calls it; it reads the environment once.
pub fn allow_proxy_env() {
    static READ: OnceLock<()> = OnceLock::new();
    READ.get_or_init(|| allow_proxies_from(|key| std::env::var(key).ok()));
}

/// [`allow_proxy_env`] over `env`, read every time.
fn allow_proxies_from(env: impl Fn(&str) -> Option<String>) {
    for key in PROXY_VARS {
        if let Some(value) = env(key).filter(|value| !value.trim().is_empty()) {
            allow_named(&value);
        }
    }
}

/// A host [`allow_session`] lets through while this guard lives.
#[must_use = "the host passes only while the guard lives"]
#[derive(Debug)]
pub struct SessionHost {
    host: Option<String>,
}

impl SessionHost {
    /// Whether the answer's origin passed, so the host was let through.
    pub fn granted(&self) -> bool {
        self.host.is_some()
    }
}

impl Drop for SessionHost {
    fn drop(&mut self) {
        if let Some(host) = self.host.take()
            && let Ok(mut map) = session().write()
            && let Some(count) = map.get_mut(&host)
        {
            *count -= 1;
            if *count == 0 {
                map.remove(&host);
            }
            SESSION_COUNT.fetch_sub(1, Ordering::Release);
        }
    }
}

/// Lets `host_or_url` through while the returned guard lives: a server at
/// `answered_by` (a URL or host the gate already passes, such as the cloud API
/// or a self-hosted server the person named) handed it for one transfer (a
/// presigned object URL). An answer from a host that does not pass grants
/// nothing. Never call it with a host from the code or a file.
pub fn allow_session(host_or_url: &str, answered_by: &str) -> SessionHost {
    let host = host_of_cow(host_or_url);
    if host.is_empty() || verdict(answered_by) == Verdict::Unlisted {
        return SessionHost { host: None };
    }
    let host = host.into_owned();
    if let Ok(mut map) = session().write() {
        *map.entry(host.clone()).or_default() += 1;
        SESSION_COUNT.fetch_add(1, Ordering::Release);
    }
    SessionHost { host: Some(host) }
}

/// The lower-cased host of a URL or bare host name, without port or trailing dot.
/// Borrows the input slice with zero allocation whenever the host is already lowercase.
pub(crate) fn host_of_cow(text: &str) -> Cow<'_, str> {
    let text = text.trim();
    let rest = text.split_once("://").map_or(text, |(_, rest)| rest);
    let authority = match rest.bytes().position(|b| matches!(b, b'/' | b'?' | b'#')) {
        Some(end) => rest.get(..end).unwrap_or(rest),
        None => rest,
    };
    let authority = authority.rsplit_once('@').map_or(authority, |(_, host)| host);
    let host = if let Some(bracketed) = authority.strip_prefix('[') {
        bracketed.split(']').next().unwrap_or_default()
    } else {
        authority
            .rsplit_once(':')
            .filter(|(_, port)| port.bytes().all(|b| b.is_ascii_digit()))
            .map_or(authority, |(h, _)| h)
    };
    let host = host.trim_end_matches('.');
    if host.bytes().any(|b| b.is_ascii_uppercase()) {
        Cow::Owned(host.to_ascii_lowercase())
    } else {
        Cow::Borrowed(host)
    }
}

/// Whether `label` matches `pattern`, where each `*` stands for one or more characters.
/// Iterative two-pointer matcher: O(P * L) worst-case time, zero recursion.
fn label_matches(pattern: &str, label: &str) -> bool {
    if pattern == "*" {
        return !label.is_empty();
    }
    let p = pattern.as_bytes();
    let l = label.as_bytes();
    if !p.contains(&b'*') {
        return p == l;
    }
    let (mut pi, mut li) = (0usize, 0usize);
    let mut star_pi: Option<usize> = None;
    let mut star_li = 0usize;
    while li < l.len() {
        match p.get(pi).copied() {
            Some(b'*') => {
                // Each `*` must match at least one byte; consume one now and allow backtracking for more.
                pi += 1;
                li += 1;
                star_pi = Some(pi);
                star_li = li;
            }
            Some(pc) if l.get(li).copied() == Some(pc) => {
                pi += 1;
                li += 1;
            }
            _ => {
                let Some(sp) = star_pi else {
                    return false;
                };
                star_li += 1;
                if star_li > l.len() {
                    return false;
                }
                pi = sp;
                li = star_li;
            }
        }
    }
    // Any remaining `*` in `pattern` requires at least one character, so it cannot match empty tail.
    pi == p.len()
}

/// A host that never reaches a third party by name: an IP literal, a dotless name (resolved by
/// the person's own search domains), a reserved suffix, or a private-network suffix (tailnet,
/// `.internal`, `.lan`).
fn is_local(host: &str) -> bool {
    let bytes = host.as_bytes();
    let Some(&first) = bytes.first() else {
        return false;
    };
    if (first.is_ascii_digit() || bytes.contains(&b':')) && host.parse::<IpAddr>().is_ok() {
        return true;
    }
    let Some(dot) = host.rfind('.') else {
        // Non-empty dotless name (including "localhost").
        return true;
    };
    let Some(tld) = host.get(dot..) else {
        return false;
    };
    match tld {
        ".localhost" | ".test" | ".example" | ".invalid" | ".local" | ".internal" | ".lan" => true,
        ".net" => host.ends_with(".ts.net"),
        ".arpa" => host.ends_with(".home.arpa"),
        ".com" => host == "example.com" || host.ends_with(".example.com"),
        _ => false,
    }
}

fn verdict_normalized(host: &str) -> Verdict {
    if is_local(host) {
        return Verdict::Local;
    }
    let index = listed();
    if index.exact.contains(host) {
        return Verdict::Listed;
    }
    for pattern in index.wildcards.iter() {
        if let Some(suffix) = pattern.literal_suffix.as_deref()
            && !host.ends_with(suffix)
        {
            continue;
        }
        let mut iter = host.split('.');
        let mut matched = true;
        for pat in pattern.parts.iter() {
            let Some(label) = iter.next() else {
                matched = false;
                break;
            };
            if !label_matches(pat, label) {
                matched = false;
                break;
            }
        }
        if matched && iter.next().is_none() {
            return Verdict::Listed;
        }
    }
    if HAS_NAMED.load(Ordering::Acquire) && named().read().is_ok_and(|set| set.contains(host)) {
        return Verdict::Named;
    }
    if SESSION_COUNT.load(Ordering::Acquire) > 0
        && session().read().is_ok_and(|map| map.contains_key(host))
    {
        return Verdict::Session;
    }
    Verdict::Unlisted
}

/// Why `host` (a host name or URL) may be reached, or [`Verdict::Unlisted`].
pub fn verdict(host_or_url: &str) -> Verdict {
    let host = host_of_cow(host_or_url);
    verdict_normalized(&host)
}

/// A connection the gate refused.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Refused {
    pub host: String,
    pub site: &'static str,
}

impl fmt::Display for Refused {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(
            f,
            "egress gate: {} is not a host docs/privacy.md lists (from {}); list it there with what it receives",
            self.host, self.site
        )
    }
}

impl Error for Refused {}

pub(crate) fn check_normalized(host: &str, site: &'static str) -> Result<(), Refused> {
    let mode = mode();
    if mode == Mode::Off {
        return Ok(());
    }
    let verdict = verdict_normalized(host);
    let refused = verdict == Verdict::Unlisted && mode == Mode::Enforce;
    record(host, site, verdict, refused, mode);
    if verdict != Verdict::Unlisted {
        return Ok(());
    }
    let host_owned = host.to_owned();
    let first = unlisted_log().lock().is_ok_and(|mut seen| {
        let key = (host_owned.clone(), site);
        if seen.contains(&key) {
            return false;
        }
        if seen.len() >= MAX_UNLISTED_LOG {
            seen.pop_first();
        }
        seen.insert(key)
    });
    if first {
        eprintln!("egress.unlisted host={host_owned} site={site} mode={}", mode.as_str());
    }
    if mode == Mode::Enforce { Err(Refused { host: host_owned, site }) } else { Ok(()) }
}

/// Checks one connection to `host` (a host name or URL) made for `site` (the
/// caller, as `crate::module`). Err only in [`Mode::Enforce`].
pub fn check(host_or_url: &str, site: &'static str) -> Result<(), Refused> {
    if mode() == Mode::Off {
        return Ok(());
    }
    let host = host_of_cow(host_or_url);
    check_normalized(&host, site)
}

/// Every (host, site) the gate found unlisted in this process, refused or not.
pub fn unlisted() -> Vec<(String, &'static str)> {
    unlisted_log().lock().map(|seen| seen.iter().cloned().collect()).unwrap_or_default()
}

/// Whether the seeded-secret capture is on (feature `capture`): a caller that
/// sets its own TLS configuration keeps the builder's capture CA instead.
pub fn capturing() -> bool {
    #[cfg(feature = "capture")]
    if capture::root().is_some() {
        return true;
    }
    false
}

/// The WebSocket half of the gate: tokio-tungstenite's connects, the request's
/// host checked first. A WebSocket handshake follows no redirect, so checking
/// the request's own host covers the whole connection.
#[cfg(feature = "ws")]
pub mod ws {
    use super::check;
    use tokio::net::TcpStream;
    use tokio_tungstenite::tungstenite::Error as WsError;
    use tokio_tungstenite::tungstenite::client::IntoClientRequest;
    use tokio_tungstenite::tungstenite::handshake::client::{Request, Response};
    use tokio_tungstenite::tungstenite::protocol::WebSocketConfig;
    use tokio_tungstenite::{Connector, MaybeTlsStream, WebSocketStream};

    /// What a connect returns, as tokio-tungstenite's do.
    pub type Connected = Result<(WebSocketStream<MaybeTlsStream<TcpStream>>, Response), WsError>;

    /// Turns `request` into a handshake request and checks its host. A caller
    /// that then dials the checked request itself (its own proxy hops or TLS
    /// trust) asks [`capture_route`] first, so the seeded-secret capture sees
    /// its upgrade as it sees this module's connects.
    pub fn checked<R: IntoClientRequest>(
        request: R,
        site: &'static str,
    ) -> Result<Request, WsError> {
        let request = request.into_client_request()?;
        check(request.uri().host().unwrap_or_default(), site).map_err(|refused| {
            WsError::Io(std::io::Error::new(std::io::ErrorKind::PermissionDenied, refused))
        })?;
        Ok(request)
    }

    /// A gated `tokio_tungstenite::connect_async`.
    pub async fn connect_async<R: IntoClientRequest + Unpin>(
        request: R,
        site: &'static str,
    ) -> Connected {
        connect(checked(request, site)?, None, false, None).await
    }

    /// A gated `tokio_tungstenite::connect_async_with_config`.
    pub async fn connect_async_with_config<R: IntoClientRequest + Unpin>(
        request: R,
        config: Option<WebSocketConfig>,
        disable_nagle: bool,
        site: &'static str,
    ) -> Connected {
        connect(checked(request, site)?, config, disable_nagle, None).await
    }

    /// A gated `tokio_tungstenite::connect_async_tls_with_config`.
    pub async fn connect_async_tls_with_config<R: IntoClientRequest + Unpin>(
        request: R,
        config: Option<WebSocketConfig>,
        disable_nagle: bool,
        connector: Option<Connector>,
        site: &'static str,
    ) -> Connected {
        connect(checked(request, site)?, config, disable_nagle, connector).await
    }

    /// Where a `wss://` upgrade of `request` goes instead, and the TLS config
    /// that trusts the capture CA: `Some` only with capture on (feature
    /// `capture`, tests) and the host one it takes (listed or person-named).
    /// Always `None` in a build without the feature.
    pub fn capture_route(
        request: &Request,
    ) -> Option<(std::net::SocketAddr, std::sync::Arc<rustls::ClientConfig>)> {
        #[cfg(feature = "capture")]
        if request.uri().scheme_str() == Some("wss") {
            return request.uri().host().and_then(crate::capture::ws_redirect);
        }
        let _ = request;
        None
    }

    /// The connect of a checked request. With capture on (feature `capture`), a
    /// `wss://` upgrade to a listed or person-named host goes to the capture
    /// server, which keeps the upgrade request (its target and headers) and
    /// answers `200`, so the connect fails after the request was seen.
    async fn connect(
        request: Request,
        config: Option<WebSocketConfig>,
        disable_nagle: bool,
        connector: Option<Connector>,
    ) -> Connected {
        if let Some((addr, tls)) = capture_route(&request) {
            let stream = TcpStream::connect(addr).await.map_err(WsError::Io)?;
            return tokio_tungstenite::client_async_tls_with_config(
                request,
                stream,
                config,
                Some(Connector::Rustls(tls)),
            )
            .await;
        }
        tokio_tungstenite::connect_async_tls_with_config(request, config, disable_nagle, connector)
            .await
    }
}

#[cfg(test)]
#[path = "tests.rs"]
mod tests;
