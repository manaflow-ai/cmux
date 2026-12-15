//! Reading a sign-in's offer from an agent CLI's terminal output: the https
//! link to open (only on a host of [`ALLOWED_HOSTS`]) and, for Codex's and
//! Grok's device flows, the one-time code. Escape sequences are dropped first; an OSC-8
//! hyperlink's target counts as a link too (Claude Code wraps its link in one
//! under a terminal). A link or code counts only once it is complete: followed
//! by whitespace, or the target of a finished OSC-8 sequence.

use super::Agent;

/// The hosts a sign-in link may point at. Anything else is never shown.
pub const ALLOWED_HOSTS: &[&str] = &[
    "claude.com",
    "claude.ai",
    "platform.claude.com",
    "console.anthropic.com",
    "auth.anthropic.com",
    "auth.openai.com",
    "accounts.x.ai",
    "auth.x.ai",
];

/// The hosts Cursor's sign-in link may point at (`cursor-agent login`), and only Cursor's: a
/// Claude, Codex or Grok sign-in never offers one of these, nor Cursor's one of [`ALLOWED_HOSTS`].
pub const CURSOR_HOSTS: &[&str] = &["cursor.com"];

/// The host GitHub's device sign-in link may point at (`gh auth login --web`), and only GitHub's.
pub const GITHUB_HOSTS: &[&str] = &["github.com"];

/// The host Google's OAuth sign-in link may point at (Gemini CLI and Antigravity `agy acp --login`).
pub const GOOGLE_HOSTS: &[&str] = &["accounts.google.com"];

/// The hosts `agent`'s sign-in link may point at.
pub fn hosts(agent: Agent) -> &'static [&'static str] {
    match agent {
        Agent::Cursor => CURSOR_HOSTS,
        Agent::Github => GITHUB_HOSTS,
        Agent::Gemini | Agent::Antigravity => GOOGLE_HOSTS,
        Agent::Claude | Agent::Codex | Agent::Grok | Agent::OpenCode => ALLOWED_HOSTS,
    }
}

/// The hosts `agent`'s sign-in page is still that sign-in's page on, for the app that opened it
/// in a tab of its own: the offered link's host first, then every host the provider's sign-in
/// moves through on the way to its last page (Claude's link on claude.com signs in on claude.ai
/// and ends on platform.claude.com). Once the sign-in ended (finished, cancelled, expired) the
/// app closes that tab only while it shows one of these hosts; a tab the person took anywhere
/// else is theirs and stays. A link that is not an allowed one for `agent` answers no host, so
/// nothing is closed for it.
pub fn page_hosts(agent: Agent, url: &str) -> Vec<String> {
    let url = allowed_url_on(hosts(agent), url)
        .or_else(|| (agent == Agent::Grok).then(|| allowed_url_on(CURSOR_HOSTS, url)).flatten());
    let Some(url) = url else {
        return Vec::new();
    };
    let own: &[&str] = match agent {
        Agent::Claude => &[
            "claude.com",
            "claude.ai",
            "platform.claude.com",
            "console.anthropic.com",
            "auth.anthropic.com",
        ],
        Agent::Codex => &["auth.openai.com"],
        // Grok 2.x's cursor.com link names its own host first (`offer`).
        Agent::Grok => &["accounts.x.ai", "auth.x.ai"],
        Agent::Cursor => CURSOR_HOSTS,
        Agent::Github => GITHUB_HOSTS,
        Agent::Gemini | Agent::Antigravity => GOOGLE_HOSTS,
        Agent::OpenCode => &[],
    };
    let rest = url.strip_prefix("https://").unwrap_or(&url);
    let first = rest.split(['/', '?', '#']).next().unwrap_or(rest).to_ascii_lowercase();
    let mut out = vec![first];
    for host in own {
        if !out.iter().any(|h| h == host) {
            out.push((*host).to_owned());
        }
    }
    out
}

/// Whether `name`, an entry of Grok's `auth.json`, names a login: grok 1.x's x.ai one
/// (`https://auth.x.ai::<id>`) or Grok Build 2.x's Cursor one (`cursor::<id>`).
pub fn grok_login_entry(name: &str) -> bool {
    ["https://auth.x.ai::", "cursor::"]
        .iter()
        .any(|p| name.strip_prefix(p).is_some_and(|id| !id.is_empty()))
}

/// The longest link accepted.
const MAX_URL: usize = 4096;

/// What a started sign-in asks the person to do.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Offer {
    pub url: String,
    /// The device flow's one-time code (Codex, Grok).
    pub user_code: Option<String>,
}

/// `text` without terminal escape sequences, and every OSC-8 hyperlink target
/// in it. CSI (`ESC [ ... final`), OSC (`ESC ] ... BEL` or `ESC ] ... ESC \`)
/// and two-byte escapes are dropped; an OSC still open at the end is dropped
/// with what follows it, as it is not complete yet.
pub fn strip_terminal(text: &str) -> (String, Vec<String>) {
    let mut plain = String::with_capacity(text.len());
    let mut links = Vec::new();
    let mut chars = text.chars().peekable();
    while let Some(c) = chars.next() {
        if c == '\u{9b}' {
            // An 8-bit CSI.
            skip_csi(&mut chars);
            continue;
        }
        if c != '\u{1b}' {
            if c == '\r' {
                continue;
            }
            plain.push(c);
            continue;
        }
        match chars.next() {
            Some('[') => skip_csi(&mut chars),
            Some(']') => {
                let mut body = String::new();
                let mut closed = false;
                while let Some(o) = chars.next() {
                    if o == '\u{7}' {
                        closed = true;
                        break;
                    }
                    if o == '\u{1b}' {
                        if chars.peek() == Some(&'\\') {
                            chars.next();
                        }
                        closed = true;
                        break;
                    }
                    body.push(o);
                }
                // `8;params;URI`: a hyperlink's start (an empty URI ends it).
                if closed
                    && let Some(rest) = body.strip_prefix("8;")
                    && let Some((_, uri)) = rest.split_once(';')
                    && !uri.is_empty()
                {
                    links.push(uri.to_owned());
                }
            }
            Some(_) | None => {}
        }
    }
    (plain, links)
}

fn skip_csi(chars: &mut std::iter::Peekable<std::str::Chars<'_>>) {
    for c in chars.by_ref() {
        if ('\u{40}'..='\u{7e}').contains(&c) {
            break;
        }
    }
}

/// `candidate` when it is an https link to an allowed host: no user part, no
/// port, no whitespace, control or non-ASCII character, at most [`MAX_URL`].
pub fn allowed_url(candidate: &str) -> Option<String> {
    allowed_url_on(ALLOWED_HOSTS, candidate)
}

/// [`allowed_url`] for the hosts `hosts`.
pub fn allowed_url_on(hosts: &[&str], candidate: &str) -> Option<String> {
    if candidate.len() > MAX_URL || !candidate.chars().all(|c| c.is_ascii_graphic()) {
        return None;
    }
    let rest = candidate.strip_prefix("https://")?;
    let authority = rest.split(['/', '?', '#']).next().unwrap_or(rest);
    if authority.is_empty() || authority.contains(['@', ':', '\\']) {
        return None;
    }
    let host = authority.to_ascii_lowercase();
    hosts.contains(&host.as_str()).then(|| candidate.to_owned())
}

/// The first complete allowed link: an OSC-8 target, else a word of `plain`
/// that is followed by whitespace.
pub fn first_url(plain: &str, links: &[String]) -> Option<String> {
    first_url_on(ALLOWED_HOSTS, plain, links)
}

/// [`first_url`] for the hosts `hosts`.
pub fn first_url_on(hosts: &[&str], plain: &str, links: &[String]) -> Option<String> {
    if let Some(url) = links.iter().find_map(|l| allowed_url_on(hosts, l)) {
        return Some(url);
    }
    complete_words(plain)
        .find_map(|w| w.starts_with("https://").then(|| allowed_url_on(hosts, w)).flatten())
}

/// The words of `text` followed by whitespace (the last one may still be
/// arriving).
fn complete_words(text: &str) -> impl Iterator<Item = &str> {
    let ends_open = !text.ends_with(char::is_whitespace);
    let words: Vec<&str> = text.split_whitespace().collect();
    let keep = words.len().saturating_sub(usize::from(ends_open));
    words.into_iter().take(keep)
}

/// Codex's one-time code: the first non-empty line after the line naming the
/// "one-time code", once that line is complete: 4 to 32 of `A-Z`, `0-9` and
/// `-`, with at least one letter or digit.
pub fn device_code(plain: &str) -> Option<String> {
    let complete = match plain.rfind('\n') {
        Some(end) => plain.get(..end).unwrap_or_default(),
        None => return None,
    };
    let mut lines =
        complete.lines().skip_while(|l| !l.to_ascii_lowercase().contains("one-time code"));
    lines.next()?;
    let code = lines.map(str::trim).find(|l| !l.is_empty())?;
    let ok = (4..=32).contains(&code.len())
        && code.chars().all(|c| c.is_ascii_uppercase() || c.is_ascii_digit() || c == '-')
        && code.chars().any(|c| c.is_ascii_alphanumeric());
    ok.then(|| code.to_owned())
}

/// A device-flow code as Grok may print it: groups of 3 to 8 of `A-Z` and
/// `0-9` joined by single dashes (2 to 4 groups, `XXXX-XXXX`), at most 32.
fn code_shaped(word: &str) -> bool {
    let groups: Vec<&str> = word.split('-').collect();
    word.len() <= 32
        && (2..=4).contains(&groups.len())
        && groups.iter().all(|g| {
            (3..=8).contains(&g.len())
                && g.chars().all(|c| c.is_ascii_uppercase() || c.is_ascii_digit())
        })
}

/// Grok's one-time code (`grok login --device-auth`, whose exact words are
/// not pinned): on a complete line that mentions "code", the first word shaped
/// like a code ([`code_shaped`], quotes and punctuation around it dropped,
/// links skipped); else the first non-empty line after it, when that whole
/// line is one.
pub fn grok_code(plain: &str) -> Option<String> {
    let complete = plain.get(..plain.rfind('\n')?).unwrap_or_default();
    let lines: Vec<&str> = complete.lines().collect();
    let trim = |w: &str| {
        w.trim_matches(|c: char| !c.is_ascii_alphanumeric() && c != '-')
            .trim_matches('-')
            .to_owned()
    };
    for (i, line) in lines.iter().enumerate() {
        if !line.to_ascii_lowercase().contains("code") {
            continue;
        }
        let on_line = line
            .split_whitespace()
            .filter(|w| !w.contains("://"))
            .map(trim)
            .find(|w| code_shaped(w));
        if on_line.is_some() {
            return on_line;
        }
        let next = lines.iter().skip(i + 1).map(|l| l.trim()).find(|l| !l.is_empty());
        if let Some(next) = next.map(trim).filter(|w| code_shaped(w)) {
            return Some(next);
        }
    }
    None
}

/// gh's one-time code: `! First copy your one-time code: XXXX-XXXX` (the line names the "code",
/// the code is shaped like one), read as [`grok_code`] reads Grok's.
pub fn github_code(plain: &str) -> Option<String> {
    grok_code(plain)
}

/// What `agent`'s sign-in output offers so far, once it is complete: Claude's
/// link; Codex's link and code; Grok 1.x's x.ai link and code, or Grok 2.x's cursor.com link;
/// Cursor's link. Gemini signs in with a key only.
pub fn offer(agent: Agent, output: &str) -> Option<Offer> {
    let (plain, links) = strip_terminal(output);
    // Grok Build 2.x on pipes signs in with Cursor: one cursor.com link and no code (grok 2.0.15,
    // 2026-12-14). grok 1.x's x.ai device flow still needs its code.
    if agent == Agent::Grok
        && first_url_on(hosts(agent), &plain, &links).is_none()
        && let Some(url) = first_url_on(CURSOR_HOSTS, &plain, &links)
    {
        return Some(Offer { url, user_code: None });
    }
    let url = first_url_on(hosts(agent), &plain, &links)?;
    match agent {
        Agent::Claude | Agent::Cursor | Agent::Gemini | Agent::Antigravity => {
            Some(Offer { url, user_code: None })
        }
        Agent::Codex => Some(Offer { url, user_code: Some(device_code(&plain)?) }),
        Agent::Grok => Some(Offer { url, user_code: Some(grok_code(&plain)?) }),
        Agent::Github => Some(Offer { url, user_code: Some(github_code(&plain)?) }),
        Agent::OpenCode => None,
    }
}

/// `codex login`'s printed page (its browser flow, no device code): an allowed link whose
/// `redirect_uri` is Codex's own listener on this machine, so [`auto_url`] reads its port.
pub fn browser_offer(output: &str) -> Option<Offer> {
    let (plain, links) = strip_terminal(output);
    let url = first_url_on(ALLOWED_HOSTS, &plain, &links)?;
    auto_url(&url)?;
    Some(Offer { url, user_code: None })
}

/// The page a CLI asks `$BROWSER` to open (`agent_login`'s shim saved it, one argument per
/// line): its automatic sign-in link, whose approve sends the code straight back to the CLI's own
/// listener on this machine. Only an allowed link whose `redirect_uri` is
/// `http://localhost:<port>/callback` (Claude) or `http://localhost:<port>/oauth2callback` (Google)
/// counts; the link and that port.
pub fn auto_url(saved: &str) -> Option<(String, u16)> {
    saved.lines().map(str::trim).find_map(|line| {
        let url = allowed_url(line).or_else(|| allowed_url_on(GOOGLE_HOSTS, line))?;
        let port = callback_port(&url)?;
        Some((url, port))
    })
}

/// The port of `url`'s one `redirect_uri` when it is `http://localhost:<port>/callback`
/// or `http://localhost:<port>/oauth2callback`.
fn callback_port(url: &str) -> Option<u16> {
    let query = url.split_once('?')?.1.split('#').next().unwrap_or_default();
    let mut found = query.split('&').filter_map(|pair| pair.strip_prefix("redirect_uri="));
    let raw = found.next()?;
    if found.next().is_some() {
        return None;
    }
    let redirect = percent_decode(raw)?;
    // Claude and Google: `localhost` and `/callback` or `/oauth2callback`; Codex: exactly
    // `127.0.0.1` and `/auth/callback` (its registered redirect).
    let digits = if let Some(rest) = redirect.strip_prefix("http://localhost:") {
        rest.strip_suffix("/callback").or_else(|| rest.strip_suffix("/oauth2callback"))?
    } else {
        redirect.strip_prefix("http://127.0.0.1:")?.strip_suffix("/auth/callback")?
    };
    let port: u16 = digits.parse().ok().filter(|p| *p > 0)?;
    // No leading zeros, no sign: the port as it is written.
    (port.to_string() == digits).then_some(port)
}

/// `%XX` decoded; nil for a broken escape or a result that is not UTF-8.
fn percent_decode(text: &str) -> Option<String> {
    let bytes = text.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while let Some(&b) = bytes.get(i) {
        if b == b'%' {
            let hex = std::str::from_utf8(bytes.get(i + 1..i + 3)?).ok()?;
            if !hex.bytes().all(|c| c.is_ascii_hexdigit()) {
                return None;
            }
            out.push(u8::from_str_radix(hex, 16).ok()?);
            i += 3;
        } else {
            out.push(b);
            i += 1;
        }
    }
    String::from_utf8(out).ok()
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "grok_unified_tests.rs"]
mod grok_unified_tests;
