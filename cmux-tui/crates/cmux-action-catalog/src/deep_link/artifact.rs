//! Artifact links: one artifact in the store (`cmux artifact create`, acpmux `artifact_store`) by
//! its id, as `cmux://artifact/<id>` in the `cmux` scheme, this build's or any build's
//! (`is_build_scheme`), and as the web page `https://cmux.com/deeplink/artifact?id=<id>` that a
//! GitHub PR body can carry (GitHub drops a link in any scheme but http and https). The page hands
//! the native link to the app; the app reading the web form itself opens it with no page between.
//!
//! Leo, 2026-12-15: "for a lot of these 84837 for example i have no idea what that does and there's
//! no screenshot and no way to try out the thing." A link is an address: the app opens the artifact
//! only from this Mac's own store, and a link names nothing else (any other parameter is ignored).

use super::url::Components;
use super::web::{AGENT_WEB_HOSTS, CHIEF_SCHEME, is_build_scheme_ignore_case};

/// The web page an artifact link points to; `artifact_web_link` adds `?id=`.
pub const ARTIFACT_WEB_PAGE: &str = "https://cmux.com/deeplink/artifact";

/// The longest id the store takes (acpmux `artifact_store::MAX_ID_LEN`).
const MAX_ARTIFACT_ID_LEN: usize = 64;

/// An id the artifact store takes (acpmux `artifact_store::validate_artifact_id`): 1 to 64 ASCII
/// letters, digits, `-` or `_`. Generated ids are `art_` and 16 lowercase hex digits.
pub fn is_artifact_id(text: &str) -> bool {
    !text.is_empty()
        && text.len() <= MAX_ARTIFACT_ID_LEN
        && text.bytes().all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_'))
}

/// The link `cmux artifact create` prints for `id`: the web page, which opens the artifact in cmux
/// from a browser or a GitHub PR body. Nil for an id the store would refuse.
pub fn artifact_web_link(id: &str) -> Option<String> {
    is_artifact_id(id).then(|| format!("{ARTIFACT_WEB_PAGE}?id={id}"))
}

/// The native form of the link for `id` in `scheme` (`cmux://artifact/<id>`).
pub fn artifact_native_link(id: &str, scheme: &str) -> Option<String> {
    is_artifact_id(id).then(|| format!("{scheme}://artifact/{id}"))
}

/// The artifact id `url` names: `cmux://artifact/<id>` (in `cmux`, `link_scheme` or any build's
/// scheme; `?id=<id>` with an empty path is the same link) or
/// `https://cmux.com/deeplink/artifact?id=<id>` (with or without a locale segment or a trailing
/// slash). Nil for any other URL, for an id the store would refuse, and for an id written twice.
pub fn artifact_link(url: &str, link_scheme: &str) -> Option<String> {
    let c = Components::parse(url);
    if c.user.is_some() || c.password.is_some() || c.has_port || c.fragment.is_some() {
        return None;
    }
    let scheme = c.scheme.as_deref()?;
    if scheme.eq_ignore_ascii_case("https") {
        return artifact_web_id(&c);
    }
    if !(c.scheme_eq_lower(CHIEF_SCHEME)
        || c.scheme_eq_lower(link_scheme)
        || is_build_scheme_ignore_case(scheme))
        || !c.host_eq_lower("artifact")
    {
        return None;
    }
    match c.segments().as_slice() {
        [id] => is_artifact_id(id).then(|| id.clone()),
        [] => query_id(&c),
        _ => None,
    }
}

/// The `?id=` of the artifact page on cmux.com.
fn artifact_web_id(c: &Components) -> Option<String> {
    if !AGENT_WEB_HOSTS.iter().any(|allowed| c.host_eq_lower(allowed)) {
        return None;
    }
    let segments = c.segments();
    let path = match segments.as_slice() {
        [locale, rest @ ..] if rest.len() == 2 && super::web::is_locale(locale) => rest,
        all => all,
    };
    if path != ["deeplink", "artifact"] {
        return None;
    }
    query_id(c)
}

fn query_id(c: &Components) -> Option<String> {
    let query = c.query_items().unwrap_or_default();
    let mut matches = query.iter().filter(|q| q.name == "id");
    let only = matches.next()?;
    if matches.next().is_some() {
        return None;
    }
    let id = only.value.as_deref()?;
    is_artifact_id(id).then(|| id.to_owned())
}
