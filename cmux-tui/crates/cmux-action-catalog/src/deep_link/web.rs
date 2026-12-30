//! The links the app opens beyond its own scheme: the Chief's `cmux` scheme, the https forms of
//! cloud group and agent session links, opaque agent references and settings links.

use super::url::{Components, QueryItem};
use super::{DeepLink, Target, is_agent_session, is_group_id, is_resource_id, read_components};

/// The scheme the Chief and its documents write, whatever the build.
pub const CHIEF_SCHEME: &str = "cmux";

/// The hosts that serve a cloud group's https hand-off page (`GET /g/<id>[/w/<ws_>]`).
pub const GROUP_WEB_HOSTS: [&str; 4] =
    ["cloud-api.cmux.dev", "cloud-api-staging.cmux.dev", "cmux.com", "www.cmux.com"];

/// The hosts that serve the agent session link's web page (`/deeplink/agent`).
pub const AGENT_WEB_HOSTS: [&str; 2] = ["cmux.com", "www.cmux.com"];

/// The settings link path that turns Start Agent from Any App on.
pub const START_AGENT_FROM_ANY_APP_PATH: &str = "/start-agent-from-any-app";

/// The link `url` opens in this app, in the `cmux` scheme or `link_scheme`, or a cloud group's
/// https form. A Chief subagent's chat opens only on this machine and when the app has a Chief
/// (`has_chief`); legacy UUID links never.
///
/// A link another build minted (`cmux-nightly://tab/…` in a release or DEV app, `cmux-rc://agent/…`
/// in Nightly) names the same tab, workspace or agent session, so it opens here too: the ids are
/// the same in every build. Leo, 2026-12-12: links must work "not just nightly obviously, but the
/// releases as well and dev build and yada yada". The webview's chips already read every build's
/// scheme (`guest/appLink.ts` `CMUX_SCHEME`); this is the same rule (`is_build_scheme`).
pub fn app_link(url: &str, link_scheme: &str, has_chief: bool) -> Option<DeepLink> {
    let components = Components::parse(url);
    let link = read_components(&components, CHIEF_SCHEME)
        .or_else(|| read_components(&components, link_scheme))
        .or_else(|| {
            let other = components.scheme.as_deref().filter(|s| is_build_scheme_ignore_case(s))?;
            read_components(&components, other)
        })
        .map(|parsed| parsed.link)
        .or_else(|| group_web_components(&components))?;
    match link.target {
        Target::ChiefSession { .. } => (link.machine.is_none() && has_chief).then_some(link),
        Target::LegacyWorkspace { .. }
        | Target::LegacyPane { .. }
        | Target::LegacySurface { .. } => None,
        _ => Some(link),
    }
}

/// Whether `scheme` is a cmux build's own URL scheme: `cmux`, then any `-` or `.` separated
/// lowercase segments (`cmux-nightly`, `cmux-rc`, `cmux-dev`, `cmux-dev-<tag>`, `cmux.<name>`), the
/// webview's `CMUX_SCHEME` (`guest/appLink.ts`).
pub fn is_build_scheme(scheme: &str) -> bool {
    let Some(rest) = scheme.strip_prefix(CHIEF_SCHEME) else { return false };
    let Some(tail) = rest.strip_prefix('-').or_else(|| rest.strip_prefix('.')) else {
        return rest.is_empty();
    };
    tail.split(['-', '.']).all(|segment| {
        !segment.is_empty() && segment.bytes().all(|b| b.is_ascii_lowercase() || b.is_ascii_digit())
    })
}

/// The cloud group link an https URL names (`https://cloud-api.cmux.dev/g/grp_…[/w/ws_…]`).
pub fn group_web(url: &str) -> Option<DeepLink> {
    group_web_components(&Components::parse(url))
}

fn group_web_components(c: &Components) -> Option<DeepLink> {
    if !c.scheme.as_deref().is_some_and(|s| s.eq_ignore_ascii_case("https"))
        || c.user.is_some()
        || c.password.is_some()
        || c.has_port
        || c.encoded_query.is_some()
        || c.fragment.is_some()
    {
        return None;
    }
    let host = c.host.as_deref()?;
    if !GROUP_WEB_HOSTS.iter().any(|allowed| host.eq_ignore_ascii_case(allowed)) {
        return None;
    }
    let segments = c.segments();
    let workspace = match segments.as_slice() {
        [g, id] if g == "g" && is_group_id(id) => (id, None),
        [g, id, w, workspace] if g == "g" && is_group_id(id) => {
            if w != "w" || !is_resource_id(workspace, "ws_") {
                return None;
            }
            (id, Some(workspace.clone()))
        }
        _ => return None,
    };
    let (id, workspace) = workspace;
    Some(DeepLink::new(Target::Group { id: id.clone(), workspace }))
}

/// A cmux.com locale segment (`en`, `zh-CN`): ICU's `^[a-z]{2}(-[A-Z]{2})?$`, whose `$` also
/// matches before a final line terminator.
pub(super) fn is_locale(segment: &str) -> bool {
    let body = ["\r\n", "\n", "\r", "\u{85}", "\u{2028}", "\u{2029}"]
        .iter()
        .find_map(|end| segment.strip_suffix(end))
        .unwrap_or(segment);
    let b = body.as_bytes();
    match b {
        [l1, l2] => l1.is_ascii_lowercase() && l2.is_ascii_lowercase(),
        [l1, l2, b'-', r1, r2] => {
            l1.is_ascii_lowercase()
                && l2.is_ascii_lowercase()
                && r1.is_ascii_uppercase()
                && r2.is_ascii_uppercase()
        }
        _ => false,
    }
}

/// The query of an https agent session link's page, nil for any other URL.
fn agent_web_query(c: &Components) -> Option<Vec<QueryItem>> {
    if !c.scheme.as_deref().is_some_and(|s| s.eq_ignore_ascii_case("https"))
        || c.user.is_some()
        || c.password.is_some()
        || c.has_port
        || c.fragment.is_some()
    {
        return None;
    }
    let host = c.host.as_deref()?;
    if !AGENT_WEB_HOSTS.iter().any(|allowed| host.eq_ignore_ascii_case(allowed)) {
        return None;
    }
    let segments = c.segments();
    let path = match segments.as_slice() {
        [locale, rest @ ..] if rest.len() == 2 && is_locale(locale) => rest,
        all => all,
    };
    (path == ["deeplink", "agent"]).then(|| c.query_items().unwrap_or_default())
}

fn single_named<'a>(query: &'a [QueryItem], name: &str) -> Option<&'a QueryItem> {
    let mut matches = query.iter().filter(|q| q.name == name);
    let only = matches.next()?;
    matches.next().is_none().then_some(only)
}

/// The agent link an https agent session link names (`https://cmux.com/deeplink/agent?harness=
/// claude&session=…&host=…`), read as its `cmux://agent/<harness>/<session>` form. Nil for any
/// other URL and for the opaque `?id=` form.
pub fn agent_web(url: &str) -> Option<DeepLink> {
    let query = agent_web_query(&Components::parse(url))?;
    let harness = single_named(&query, "harness")?.value.as_deref()?;
    let session = single_named(&query, "session")?.value.as_deref()?;
    // The native form, read as the parser reads it: the two values are its path, the hints its
    // query, every value as written.
    let mut encoded_path = String::with_capacity(harness.len() + session.len() + 2);
    encoded_path.push('/');
    push_encoded_part(&mut encoded_path, harness);
    encoded_path.push('/');
    push_encoded_part(&mut encoded_path, session);
    let mut encoded_query = String::new();
    for q in query.iter().filter(|q| matches!(q.name.as_str(), "host" | "name" | "message")) {
        if !encoded_query.is_empty() {
            encoded_query.push('&');
        }
        push_encoded_part(&mut encoded_query, &q.name);
        if let Some(value) = &q.value {
            encoded_query.push('=');
            push_encoded_part(&mut encoded_query, value);
        }
    }
    let native = Components {
        scheme: Some(CHIEF_SCHEME.to_owned()),
        host: Some("agent".to_owned()),
        encoded_path,
        encoded_query: (!encoded_query.is_empty()).then_some(encoded_query),
        ..Components::default()
    };
    let link = read_components(&native, CHIEF_SCHEME)?.link;
    link.target.is_agent().then_some(link)
}

fn push_encoded_part(out: &mut String, text: &str) {
    const HEX: &[u8; 16] = b"0123456789ABCDEF";
    for b in text.bytes() {
        if b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.' | b'~') {
            out.push(char::from(b));
        } else {
            let hi = HEX.get(usize::from(b >> 4)).copied().unwrap_or(b'0');
            let lo = HEX.get(usize::from(b & 0x0f)).copied().unwrap_or(b'0');
            out.push('%');
            out.push(char::from(hi));
            out.push(char::from(lo));
        }
    }
}

/// The harness session id an https agent link names when it names no harness (`?session=&host=`).
pub fn agent_web_session(url: &str) -> Option<String> {
    let query = agent_web_query(&Components::parse(url))?;
    if query.iter().any(|q| q.name == "harness") {
        return None;
    }
    let session = single_named(&query, "session")?.value.as_deref()?;
    is_agent_session(session).then(|| session.to_owned())
}

/// The opaque agent reference (`aid-` and 20 lowercase hex digits) a link names in place of a
/// session: `cmux://agent?id=aid-…` (in `cmux` or `link_scheme`) or
/// `https://cmux.com/deeplink/agent?id=aid-…`. Nil for any other URL, for one that also names a
/// harness or session, and for an `id` written twice.
pub fn agent_reference(url: &str, link_scheme: &str) -> Option<String> {
    agent_reference_components(&Components::parse(url), link_scheme)
}

pub(super) fn is_build_scheme_ignore_case(scheme: &str) -> bool {
    if scheme.bytes().all(|b| !b.is_ascii_uppercase()) {
        is_build_scheme(scheme)
    } else {
        is_build_scheme(&scheme.to_ascii_lowercase())
    }
}

fn agent_reference_components(c: &Components, link_scheme: &str) -> Option<String> {
    let query = match agent_web_query(c) {
        Some(web) => web,
        None => {
            let scheme = c.scheme.as_deref()?;
            if !(c.scheme_eq_lower(link_scheme) || is_build_scheme_ignore_case(scheme))
                || !c.host_eq_lower("agent")
                || c.user.is_some()
                || c.has_port
                || c.fragment.is_some()
            {
                return None;
            }
            let path = c.path_cow();
            if !(path.is_empty() || path == "/") {
                return None;
            }
            c.query_items().unwrap_or_default()
        }
    };
    if query.iter().any(|q| q.name == "harness" || q.name == "session") {
        return None;
    }
    let id = single_named(&query, "id")?.value.as_deref()?;
    is_agent_reference(id).then(|| id.to_owned())
}

/// Whether `url` opens an agent's chat: an agent link in `link_scheme` or any build's scheme
/// (`is_build_scheme`), or an opaque reference.
pub fn opens_agent_chat(url: &str, link_scheme: &str) -> bool {
    let c = Components::parse(url);
    agent_reference_components(&c, link_scheme).is_some()
        || read_components(&c, link_scheme).is_some_and(|parsed| parsed.link.target.is_agent())
        || c.scheme.as_deref().filter(|s| is_build_scheme_ignore_case(s)).is_some_and(|s| {
            read_components(&c, s).is_some_and(|parsed| parsed.link.target.is_agent())
        })
}

/// `aid-` and 20 lowercase hex digits.
pub fn is_agent_reference(text: &str) -> bool {
    text.len() == 24
        && text.strip_prefix("aid-").is_some_and(|hex| {
            hex.bytes().all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
        })
}

/// A settings link's path (`URL.path`, lowercased) when `url` is one in `cmux` or `link_scheme`.
pub fn settings_path(url: &str, link_scheme: &str) -> Option<String> {
    let c = Components::parse(url);
    ((c.scheme_eq_lower(CHIEF_SCHEME) || c.scheme_eq_lower(link_scheme))
        && c.host_eq_lower("settings"))
    .then(|| c.url_path().to_lowercase())
}

/// The Settings page place a settings link opens (`cmux://settings/models` is `#/settings/models`).
pub fn settings_route(url: &str, link_scheme: &str) -> Option<String> {
    let path = settings_path(url, link_scheme)?;
    let route = match path.as_str() {
        "/models" | "/models/" => "#/settings/models".to_owned(),
        "/models/add" | "/models/add/" => "#/settings/models?focus=models.add".to_owned(),
        "/cloud" | "/cloud/" => cloud_route(None),
        "/cloud/claude" | "/cloud/claude/" => cloud_route(Some("claude")),
        "/cloud/chatgpt" | "/cloud/chatgpt/" => cloud_route(Some("chatgpt")),
        "/cloud/api-key" | "/cloud/api-key/" => cloud_route(Some("apiKey")),
        _ => return None,
    };
    Some(route)
}

/// Settings > Cloud, opened on a row of its Models for Cloud card when one is named.
pub fn cloud_route(row: Option<&str>) -> String {
    match row {
        Some(row) => format!("#/settings/cloud?focus=cloud.{row}"),
        None => "#/settings/cloud".to_owned(),
    }
}
