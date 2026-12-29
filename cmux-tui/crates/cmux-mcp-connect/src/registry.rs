//! The servers cmux knows by name (`registry.json`, probed live; see its
//! `probed` line). A registry hit is the only way a card shows "Verified".

use std::sync::OnceLock;

use serde::Deserialize;

/// How a server signs in.
#[derive(Clone, Copy, Debug, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "lowercase")]
pub enum AuthKind {
    /// No sign-in.
    None,
    /// OAuth 2.1 authorization code with PKCE, client from DCR or metadata.
    Oauth,
    /// OAuth 2.0 device code (RFC 8628) with the entry's public `client_id`.
    Device,
    /// A key the person types into the card's private field.
    Key,
}

/// One known server.
#[derive(Clone, Debug, Deserialize, PartialEq, Eq)]
pub struct Entry {
    pub name: String,
    #[serde(default)]
    pub aliases: Vec<String>,
    pub title: String,
    /// The registrable domain the card shows as "By".
    pub publisher: String,
    pub url: String,
    pub auth: AuthKind,
    /// The least scopes asked by default; empty means what the server's
    /// metadata names as its default.
    #[serde(default)]
    pub scopes: Vec<String>,
    /// A public client registered ahead with the service, for a server
    /// that takes no dynamic client registration (Slack: an app with PKCE
    /// on, so no client secret). Its redirect is the loopback port below.
    #[serde(default)]
    pub client_id: Option<String>,
    /// The fixed loopback port of `client_id`'s registered redirect
    /// (`http://localhost:<port>/callback`); a DCR client takes any port.
    #[serde(default)]
    pub redirect_port: Option<u16>,
    /// How the authorize URL joins scopes (`,` for Slack); a space by default.
    #[serde(default)]
    pub scope_delimiter: Option<String>,
    /// The header a key goes in (`auth: key`).
    #[serde(default)]
    pub key_header: Option<String>,
    /// The server also works without a key.
    #[serde(default)]
    pub key_optional: bool,
    #[serde(default)]
    pub docs: Option<String>,
}

#[derive(Deserialize)]
struct File {
    servers: Vec<Entry>,
}

/// The known servers.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Registry {
    pub entries: Vec<Entry>,
}

/// Writes the normalized key of `s` into `out`: lower case, with spaces, `-`,
/// `_` and `.` dropped: "Hugging Face", "hugging-face" and "huggingface" are
/// one key.
fn key_into(s: &str, out: &mut String) {
    out.clear();
    let trimmed = s.trim();
    if trimmed.is_ascii() {
        out.reserve(trimmed.len());
        for &b in trimmed.as_bytes() {
            if !matches!(b, b' ' | b'-' | b'_' | b'.') {
                out.push(b.to_ascii_lowercase() as char);
            }
        }
        return;
    }
    for c in trimmed.chars() {
        if !matches!(c, ' ' | '-' | '_' | '.') {
            for lc in c.to_lowercase() {
                out.push(lc);
            }
        }
    }
}

fn key(s: &str) -> String {
    let mut out = String::new();
    key_into(s, &mut out);
    out
}

/// Zero-alloc comparison between `key(raw)` and an already-normalized `normalized_key`.
fn key_eq(raw: &str, normalized_key: &str) -> bool {
    let trimmed = raw.trim();
    if trimmed.is_ascii() && normalized_key.is_ascii() {
        let mut iter = normalized_key.bytes();
        for &b in trimmed.as_bytes() {
            if matches!(b, b' ' | b'-' | b'_' | b'.') {
                continue;
            }
            if iter.next() != Some(b.to_ascii_lowercase()) {
                return false;
            }
        }
        return iter.next().is_none();
    }
    trimmed
        .chars()
        .filter(|c| !matches!(c, ' ' | '-' | '_' | '.'))
        .flat_map(char::to_lowercase)
        .eq(normalized_key.chars())
}

static BUILTIN_REGISTRY: OnceLock<Registry> = OnceLock::new();

impl Registry {
    /// The registry shipped in this build.
    pub fn builtin() -> Self {
        BUILTIN_REGISTRY
            .get_or_init(|| Self::parse(include_str!("registry.json")).unwrap_or_default())
            .clone()
    }

    /// Parses a registry file.
    pub fn parse(text: &str) -> Result<Self, String> {
        let file: File = serde_json::from_str(text).map_err(|e| e.to_string())?;
        Ok(Self { entries: file.servers })
    }

    /// The entry a name or alias names (case, spaces and punctuation
    /// ignored), or the entry whose URL is exactly `text`.
    pub fn find(&self, text: &str) -> Option<&Entry> {
        let k = key(text);
        if k.is_empty() {
            return None;
        }
        let want_url = text.contains(':').then(|| normalize(text)).flatten();
        self.entries.iter().find(|e| {
            want_url
                .as_deref()
                .is_some_and(|want| e.url == want || normalize(&e.url).as_deref() == Some(want))
                || key_eq(&e.name, &k)
                || key_eq(&e.title, &k)
                || e.aliases.iter().any(|a| key_eq(a, &k))
        })
    }

    /// The entry whose URL is exactly this one (the only "Verified" match
    /// for a URL input).
    pub fn by_url(&self, url: &str) -> Option<&Entry> {
        let want = normalize(url)?;
        self.entries
            .iter()
            .find(|e| e.url == want || normalize(&e.url).as_deref() == Some(want.as_str()))
    }

    /// Up to three names close to `text`, for an unknown input.
    pub fn near(&self, text: &str) -> Vec<String> {
        let k = key(text);
        let mut name_key = String::new();
        let mut row: Vec<usize> = Vec::new();
        let mut chars_buf: Vec<char> = Vec::new();
        let mut scored: Vec<(usize, &str)> = Vec::new();
        for e in &self.entries {
            key_into(&e.name, &mut name_key);
            let d = distance_reuse(&k, &name_key, &mut row, &mut chars_buf);
            if d <= 2.max(e.name.len() / 3) {
                scored.push((d, e.name.as_str()));
            }
        }
        scored.sort();
        scored.into_iter().take(3).map(|(_, n)| n.to_owned()).collect()
    }
}

/// A URL as the parser writes it (`https://a.com` and `https://a.com/` are one).
fn normalize(url: &str) -> Option<String> {
    url::Url::parse(url.trim()).ok().map(String::from)
}

/// Levenshtein distance reusing caller scratch buffers.
fn distance_reuse(a: &str, b: &str, row: &mut Vec<usize>, b_chars: &mut Vec<char>) -> usize {
    if a.is_ascii() && b.is_ascii() {
        let (ab, bb) = (a.as_bytes(), b.as_bytes());
        row.clear();
        row.extend(0..=bb.len());
        for (i, &ca) in ab.iter().enumerate() {
            let mut prev = row.first().copied().unwrap_or(0);
            let mut left = i.saturating_add(1);
            if let Some(first) = row.first_mut() {
                *first = left;
            }
            for (j, &cb) in bb.iter().enumerate() {
                let col = j.saturating_add(1);
                let above = row.get(col).copied().unwrap_or(usize::MAX);
                let next = prev
                    .saturating_add(usize::from(ca != cb))
                    .min(above.saturating_add(1))
                    .min(left.saturating_add(1));
                prev = above;
                left = next;
                if let Some(cell) = row.get_mut(col) {
                    *cell = next;
                }
            }
        }
        return row.last().copied().unwrap_or(0);
    }

    b_chars.clear();
    b_chars.extend(b.chars());
    row.clear();
    row.extend(0..=b_chars.len());
    for (i, ca) in a.chars().enumerate() {
        let mut prev = row.first().copied().unwrap_or(0);
        let mut left = i.saturating_add(1);
        if let Some(first) = row.first_mut() {
            *first = left;
        }
        for (j, &cb) in b_chars.iter().enumerate() {
            let col = j.saturating_add(1);
            let above = row.get(col).copied().unwrap_or(usize::MAX);
            let next = prev
                .saturating_add(usize::from(ca != cb))
                .min(above.saturating_add(1))
                .min(left.saturating_add(1));
            prev = above;
            left = next;
            if let Some(cell) = row.get_mut(col) {
                *cell = next;
            }
        }
    }
    row.last().copied().unwrap_or(0)
}
