//! Reading an agent session link: the web page `https://cmux.com/deeplink/agent?harness=&session=
//! &host=&name=&message=` that every PR footer carries, and the native `cmux://agent/<harness>/
//! <session>?...` cmux NEXT opens. `schemas/deeplinks/agent-link.json` states both; its vectors
//! run here too, so this reader cannot drift from the page or the app. `acpmux resolve`
//! (`hub/locate.rs`) finds the session a link names.

use std::borrow::Cow;

/// What a link names. `session` is the harness's own session id (Claude's, Codex's), which
/// acpmux keeps as a session's `agentSessionId`; the rest are hints.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct AgentLink {
    pub harness: String,
    pub session: String,
    pub host: Option<String>,
    pub name: Option<String>,
    pub message: Option<String>,
    pub machine: Option<String>,
}

impl AgentLink {
    /// The web link, its query in the schema's `queryParams` order; None when the harness or
    /// session is not one the schema takes. A hint it does not take is left out, not escaped.
    pub fn web_url(&self) -> Option<String> {
        if !is_harness(&self.harness) || !is_id(&self.session, 256, ":") {
            return None;
        }
        let host = self.host.as_deref().filter(|v| is_id(v, 64, ""));
        let name = self.name.as_deref().filter(|v| is_id(v, 64, ""));
        let message = self.message.as_deref().filter(|v| is_id(v, 200, ""));
        let machine = self.machine.as_deref().filter(|v| is_machine(v));
        let cap = "https://cmux.com"
            .len()
            .saturating_add(WEB_PATH.len())
            .saturating_add("?harness=".len())
            .saturating_add(self.harness.len())
            .saturating_add("&session=".len())
            .saturating_add(self.session.len())
            .saturating_add(host.map_or(0, |v| "&host=".len().saturating_add(v.len())))
            .saturating_add(name.map_or(0, |v| "&name=".len().saturating_add(v.len())))
            .saturating_add(message.map_or(0, |v| "&message=".len().saturating_add(v.len())))
            .saturating_add(machine.map_or(0, |v| "&machine=".len().saturating_add(v.len())));
        let mut url = String::with_capacity(cap);
        url.push_str("https://cmux.com");
        url.push_str(WEB_PATH);
        url.push_str("?harness=");
        url.push_str(&self.harness);
        url.push_str("&session=");
        url.push_str(&self.session);
        for (key, value) in
            [("host", host), ("name", name), ("message", message), ("machine", machine)]
        {
            if let Some(value) = value {
                url.push('&');
                url.push_str(key);
                url.push('=');
                url.push_str(value);
            }
        }
        Some(url)
    }
}

const WEB_PATH: &str = "/deeplink/agent";

/// What ends a URL in text: whitespace, or what markdown, HTML or a quote puts after one.
const END: &str = r#"\s)>\]"'`"#;

/// The web link: `cmux.com` (or `www.`), an optional locale (`/zh-CN`), then exactly
/// `/deeplink/agent`, its query, and the end of the URL. Group 1 is the query. None only if the
/// pattern did not compile, which `the_schema_vectors_read_the_same_here` would show.
static WEB: std::sync::LazyLock<Option<regex::Regex>> = std::sync::LazyLock::new(|| {
    regex::Regex::new(&format!(
        r"(?:^|[{END}(<\[])https://(?:www\.)?cmux\.com(?:/[a-z]{{2}}(?:-[A-Z]{{2}})?)?{WEB_PATH}/?(?:\?([^{END}]*))?(?:$|[{END}])"
    ))
    .ok()
});

/// The native link, at the start of the text or after what may stand before a URL. Group 1 is
/// everything after `cmux://agent/`.
static NATIVE: std::sync::LazyLock<Option<regex::Regex>> = std::sync::LazyLock::new(|| {
    regex::Regex::new(&format!(r"(?:^|[{END}(<\[])cmux://agent(?:/([^{END}]*))?(?:$|[{END}])")).ok()
});

#[derive(Default)]
enum Slot<'a> {
    #[default]
    Missing,
    One(Option<Cow<'a, str>>),
    Duplicate,
}

impl<'a> Slot<'a> {
    /// Decodes lazily on the first occurrence only; duplicate keys never allocate or decode.
    fn push_raw(&mut self, raw: &'a str) {
        match self {
            Slot::Missing => *self = Slot::One(decode_cow(raw)),
            Slot::One(_) | Slot::Duplicate => *self = Slot::Duplicate,
        }
    }

    fn into_hint(self, ok: impl Fn(&str) -> bool) -> Option<String> {
        match self {
            Slot::One(Some(v)) if ok(&v) => Some(v.into_owned()),
            Slot::Missing | Slot::One(_) | Slot::Duplicate => None,
        }
    }
}

#[derive(Default)]
struct QueryFields<'a> {
    harness: Slot<'a>,
    session: Slot<'a>,
    host: Slot<'a>,
    name: Slot<'a>,
    message: Slot<'a>,
    machine: Slot<'a>,
}

pub(crate) fn normalize_query(query: &str) -> Cow<'_, str> {
    if query.contains("&amp;") {
        Cow::Owned(query.replace("&amp;", "&"))
    } else {
        Cow::Borrowed(query)
    }
}

fn parse_query_fields(normalized: &str) -> QueryFields<'_> {
    let mut fields = QueryFields::default();
    if normalized.is_empty() {
        return fields;
    }
    for pair in normalized.split('&') {
        if pair.is_empty() {
            continue;
        }
        let (k, v) = pair.split_once('=').unwrap_or((pair, ""));
        let Some(key) = decode_cow(k) else { continue };
        match key.as_ref() {
            "harness" => fields.harness.push_raw(v),
            "session" => fields.session.push_raw(v),
            "host" => fields.host.push_raw(v),
            "name" => fields.name.push_raw(v),
            "message" => fields.message.push_raw(v),
            "machine" => fields.machine.push_raw(v),
            _ => {}
        }
    }
    fields
}

/// The link in `text`, which may be the bare URL or a line that carries one (a PR footer's
/// markdown `[my-vm](https://...)`). None when `text` holds no agent link (a URL on another
/// host or path, a session name); an error naming what is wrong when it holds one that names no
/// session.
pub fn find(text: &str) -> Option<Result<AgentLink, String>> {
    if text.contains("cmux://agent")
        && let Some(found) = NATIVE.as_ref().and_then(|re| re.captures(text))
    {
        let rest = found.get(1).map_or("", |m| m.as_str());
        return Some(parse_native_rest(rest));
    }
    if !text.contains("cmux.com") {
        return None;
    }
    let query = WEB.as_ref()?.captures(text)?.get(1).map_or("", |m| m.as_str());
    Some(parse_web_query(query))
}

/// Parses everything after `cmux://agent/` (or empty when the link was bare `cmux://agent`).
pub(crate) fn parse_native_rest(rest: &str) -> Result<AgentLink, String> {
    let (path, query) = rest.split_once('?').unwrap_or((rest, ""));
    let mut segments = path.split('/');
    let (harness, session) = (segments.next().unwrap_or(""), segments.next());
    if segments.next().is_some() {
        return Err(format!("cmux://agent/{path} has more than <harness>/<session>"));
    }
    let normalized = normalize_query(query);
    let fields = parse_query_fields(&normalized);
    build_from_parts(Some(decode_cow(harness)), session.map(decode_cow), fields)
}

/// Parses the query string of a `https://cmux.com/deeplink/agent?...` link.
pub(crate) fn parse_web_query(query: &str) -> Result<AgentLink, String> {
    let normalized = normalize_query(query);
    let fields = parse_query_fields(&normalized);
    let harness = match fields.harness {
        Slot::Missing => None,
        Slot::One(v) => Some(v),
        Slot::Duplicate => return Err("the link names harness more than once".into()),
    };
    let session = match fields.session {
        Slot::Missing => None,
        Slot::One(v) => Some(v),
        Slot::Duplicate => return Err("the link names session more than once".into()),
    };
    build_from_parts(
        harness,
        session,
        QueryFields { harness: Slot::Missing, session: Slot::Missing, ..fields },
    )
}

/// The query of the web link in `text` (empty when it has none), whatever it names: an opaque
/// `id=` link (`opaque_agent_id.rs`) is read from it. None when `text` holds no web agent link.
pub fn web_query(text: &str) -> Option<&str> {
    if !text.contains("cmux.com") {
        return None;
    }
    Some(WEB.as_ref()?.captures(text)?.get(1).map_or("", |m| m.as_str()))
}

fn build_from_parts(
    harness: Option<Option<Cow<'_, str>>>,
    session: Option<Option<Cow<'_, str>>>,
    hints: QueryFields<'_>,
) -> Result<AgentLink, String> {
    let mut link = AgentLink::default();
    for (key, value) in [("harness", harness), ("session", session)] {
        let value = match value {
            None | Some(None) => return Err(format!("the link names no {key}")),
            Some(Some(v)) if v.is_empty() => return Err(format!("the link names no {key}")),
            Some(Some(v)) => v,
        };
        let ok = if key == "harness" { is_harness(&value) } else { is_id(&value, 256, ":") };
        if !ok {
            return Err(format!("the link's {key} {value:?} is not a {key} id"));
        }
        if key == "harness" {
            link.harness = value.into_owned();
        } else {
            link.session = value.into_owned();
        }
    }
    // Optional hints: a repeated, empty or unusable one names nothing (the schema's rule).
    link.host = hints.host.into_hint(|v| is_id(v, 64, ""));
    link.name = hints.name.into_hint(|v| is_id(v, 64, ""));
    link.message = hints.message.into_hint(|v| is_id(v, 200, ""));
    link.machine = hints.machine.into_hint(is_machine);
    Ok(link)
}

#[inline]
fn hex_nibble(b: u8) -> Option<u8> {
    match b {
        b'0'..=b'9' => Some(b.saturating_sub(b'0')),
        b'a'..=b'f' => Some(b.saturating_sub(b'a').saturating_add(10)),
        b'A'..=b'F' => Some(b.saturating_sub(b'A').saturating_add(10)),
        _ => None,
    }
}

/// Percent-decoding without allocating when there are no `%` escapes.
pub(crate) fn decode_cow(s: &str) -> Option<Cow<'_, str>> {
    let bytes = s.as_bytes();
    let Some(first_pct) = bytes.iter().position(|&b| b == b'%') else {
        return Some(Cow::Borrowed(s));
    };
    let mut out = Vec::with_capacity(bytes.len());
    if let Some(prefix) = bytes.get(..first_pct) {
        out.extend_from_slice(prefix);
    }
    let mut i = first_pct;
    while let Some(&byte) = bytes.get(i) {
        if byte == b'%' {
            let hi = hex_nibble(*bytes.get(i.saturating_add(1))?)?;
            let lo = hex_nibble(*bytes.get(i.saturating_add(2))?)?;
            out.push((hi << 4) | lo);
            i = i.saturating_add(3);
        } else {
            out.push(byte);
            i = i.saturating_add(1);
        }
    }
    String::from_utf8(out).ok().map(Cow::Owned)
}

/// Percent-decoding; None for a bad escape or bytes that are not UTF-8.
pub(crate) fn decode(s: &str) -> Option<String> {
    decode_cow(s).map(Cow::into_owned)
}

/// `^[a-z0-9-]{1,64}$`
pub(crate) fn is_harness(v: &str) -> bool {
    (1..=64).contains(&v.len())
        && v.bytes().all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-')
}

/// `^machine_[0-9a-f]{32}$`
pub(crate) fn is_machine(v: &str) -> bool {
    v.strip_prefix("machine_").is_some_and(|hex| {
        hex.len() == 32 && hex.bytes().all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
    })
}

/// `^(?!\.+$)[A-Za-z0-9._<extra>-]{1,max}$`
pub(crate) fn is_id(v: &str, max: usize, extra: &str) -> bool {
    (1..=max).contains(&v.len())
        && !v.bytes().all(|b| b == b'.')
        && v.bytes().all(|b| {
            b.is_ascii_alphanumeric()
                || matches!(b, b'.' | b'_' | b'-')
                || extra.as_bytes().contains(&b)
        })
}

#[cfg(test)]
#[path = "agent_link_tests.rs"]
mod tests;
