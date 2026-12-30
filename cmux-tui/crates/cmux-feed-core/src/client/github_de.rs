//! Streaming zero-DOM deserializers for GitHub Search and Notifications JSON.

use std::fmt;

use serde::de::{IgnoredAny, MapAccess, SeqAccess, Visitor};
use serde::{Deserialize, Deserializer};

use super::github::{Notification, Pull, parse_time, repo_from_api_url};
use super::wire_de::{KeyStr, LenientI64, LenientString, lenient_ignore};

struct LenientRepo(Option<(Option<String>, Option<String>)>);
impl<'de> Deserialize<'de> for LenientRepo {
    fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = Option<(Option<String>, Option<String>)>;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("repo")
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let (mut full_name, mut html_url) = (None, None);
                while let Some(KeyStr(key)) = map.next_key::<KeyStr<'de>>()? {
                    match key.as_ref() {
                        "full_name" => full_name = map.next_value::<LenientString>()?.0,
                        "html_url" => html_url = map.next_value::<LenientString>()?.0,
                        _ => {
                            let _ = map.next_value::<IgnoredAny>()?;
                        }
                    }
                }
                Ok(Some((full_name, html_url)))
            }
            lenient_ignore!(None; bool, i64, u64, f64, str, unit, seq);
        }
        Ok(Self(d.deserialize_any(V)?))
    }
}

struct LenientPullRequest(Option<String>);
impl<'de> Deserialize<'de> for LenientPullRequest {
    fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        struct HeadRef(Option<String>);
        impl<'de> Deserialize<'de> for HeadRef {
            fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
                struct HV;
                impl<'de> Visitor<'de> for HV {
                    type Value = Option<String>;
                    fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                        f.write_str("head")
                    }
                    fn visit_map<A: MapAccess<'de>>(
                        self,
                        mut map: A,
                    ) -> Result<Self::Value, A::Error> {
                        let mut branch = None;
                        while let Some(KeyStr(key)) = map.next_key::<KeyStr<'de>>()? {
                            if key.as_ref() == "ref" {
                                branch = map.next_value::<LenientString>()?.0;
                            } else {
                                let _ = map.next_value::<IgnoredAny>()?;
                            }
                        }
                        Ok(branch)
                    }
                    lenient_ignore!(None; bool, i64, u64, f64, str, unit, seq);
                }
                Ok(Self(d.deserialize_any(HV)?))
            }
        }
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = Option<String>;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("pr")
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut branch = None;
                while let Some(KeyStr(key)) = map.next_key::<KeyStr<'de>>()? {
                    if key.as_ref() == "head" {
                        branch = map.next_value::<HeadRef>()?.0;
                    } else {
                        let _ = map.next_value::<IgnoredAny>()?;
                    }
                }
                Ok(branch)
            }
            lenient_ignore!(None; bool, i64, u64, f64, str, unit, seq);
        }
        Ok(Self(d.deserialize_any(V)?))
    }
}

struct LenientUser(Option<String>);
impl<'de> Deserialize<'de> for LenientUser {
    fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = Option<String>;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("user")
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut login = None;
                while let Some(KeyStr(key)) = map.next_key::<KeyStr<'de>>()? {
                    if key.as_ref() == "login" {
                        login = map.next_value::<LenientString>()?.0;
                    } else {
                        let _ = map.next_value::<IgnoredAny>()?;
                    }
                }
                Ok(login)
            }
            lenient_ignore!(None; bool, i64, u64, f64, str, unit, seq);
        }
        Ok(Self(d.deserialize_any(V)?))
    }
}

struct LenientPull(Option<Pull>);
impl<'de> Deserialize<'de> for LenientPull {
    fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = Option<Pull>;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("pull")
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let (mut id, mut number, mut title, mut url) = (None, None, None, None);
                let (mut repo_full_name, mut repository_url, mut body, mut state) =
                    (None, None, None, None);
                let (mut branch, mut author, mut updated_at) = (None, None, None);
                while let Some(KeyStr(key)) = map.next_key::<KeyStr<'de>>()? {
                    match key.as_ref() {
                        "id" => id = map.next_value::<LenientI64>()?.0,
                        "number" => number = map.next_value::<LenientI64>()?.0,
                        "title" => title = map.next_value::<LenientString>()?.0,
                        "html_url" => url = map.next_value::<LenientString>()?.0,
                        "repository" => {
                            repo_full_name =
                                map.next_value::<LenientRepo>()?.0.and_then(|(f, _)| f);
                        }
                        "repository_url" => repository_url = map.next_value::<LenientString>()?.0,
                        "body" => body = map.next_value::<LenientString>()?.0,
                        "state" => state = map.next_value::<LenientString>()?.0,
                        "pull_request" => branch = map.next_value::<LenientPullRequest>()?.0,
                        "user" => author = map.next_value::<LenientUser>()?.0,
                        "updated_at" => updated_at = map.next_value::<LenientString>()?.0,
                        _ => {
                            let _ = map.next_value::<IgnoredAny>()?;
                        }
                    }
                }
                let (Some(id), Some(number), Some(title), Some(url), Some(updated_str)) =
                    (id, number, title, url, updated_at)
                else {
                    return Ok(None);
                };
                let Some(updated_at) = parse_time(&updated_str) else { return Ok(None) };
                let repo = repo_full_name
                    .or_else(|| repository_url.as_deref().map(repo_from_api_url))
                    .unwrap_or_default();
                Ok(Some(Pull {
                    id,
                    number,
                    title,
                    url,
                    repo,
                    body,
                    state,
                    branch,
                    author,
                    updated_at,
                }))
            }
            lenient_ignore!(None; bool, i64, u64, f64, str, unit, seq);
        }
        Ok(Self(d.deserialize_any(V)?))
    }
}

struct LenientPullVec(Option<Vec<Pull>>);
impl<'de> Deserialize<'de> for LenientPullVec {
    fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = Option<Vec<Pull>>;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("items")
            }
            fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<Self::Value, A::Error> {
                let mut out = Vec::with_capacity(seq.size_hint().unwrap_or(0));
                while let Some(item) = seq.next_element::<LenientPull>()? {
                    if let Some(pull) = item.0 {
                        out.push(pull);
                    }
                }
                Ok(Some(out))
            }
            lenient_ignore!(None; bool, i64, u64, f64, str, unit, map);
        }
        Ok(Self(d.deserialize_any(V)?))
    }
}

struct LenientSubject(Option<(Option<String>, Option<String>, Option<String>)>);
impl<'de> Deserialize<'de> for LenientSubject {
    fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = Option<(Option<String>, Option<String>, Option<String>)>;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("subject")
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let (mut title, mut url, mut kind) = (None, None, None);
                while let Some(KeyStr(key)) = map.next_key::<KeyStr<'de>>()? {
                    match key.as_ref() {
                        "title" => title = map.next_value::<LenientString>()?.0,
                        "url" => url = map.next_value::<LenientString>()?.0,
                        "type" => kind = map.next_value::<LenientString>()?.0,
                        _ => {
                            let _ = map.next_value::<IgnoredAny>()?;
                        }
                    }
                }
                Ok(Some((title, url, kind)))
            }
            lenient_ignore!(None; bool, i64, u64, f64, str, unit, seq);
        }
        Ok(Self(d.deserialize_any(V)?))
    }
}

struct LenientNotification(Option<Notification>);
impl<'de> Deserialize<'de> for LenientNotification {
    fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = Option<Notification>;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("notif")
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let (mut id, mut reason, mut subject, mut repository, mut updated_at) =
                    (None, None, None, None, None);
                while let Some(KeyStr(key)) = map.next_key::<KeyStr<'de>>()? {
                    match key.as_ref() {
                        "id" => id = map.next_value::<LenientString>()?.0,
                        "reason" => reason = map.next_value::<LenientString>()?.0,
                        "subject" => subject = map.next_value::<LenientSubject>()?.0,
                        "repository" => repository = map.next_value::<LenientRepo>()?.0,
                        "updated_at" => updated_at = map.next_value::<LenientString>()?.0,
                        _ => {
                            let _ = map.next_value::<IgnoredAny>()?;
                        }
                    }
                }
                let (
                    Some(id),
                    Some(reason),
                    Some((Some(title), subject_url, subject_type)),
                    Some((Some(repository), repository_url)),
                    Some(updated_str),
                ) = (id, reason, subject, repository, updated_at)
                else {
                    return Ok(None);
                };
                let Some(updated_at) = parse_time(&updated_str) else { return Ok(None) };
                Ok(Some(Notification {
                    id,
                    reason,
                    title,
                    subject_url,
                    subject_type,
                    repository,
                    repository_url,
                    updated_at,
                }))
            }
            lenient_ignore!(None; bool, i64, u64, f64, str, unit, seq);
        }
        Ok(Self(d.deserialize_any(V)?))
    }
}

/// The rows of a search answer (`{items: [...]}`); rows that do not decode
/// are skipped.
pub(super) fn pulls(body: &[u8]) -> Result<Vec<Pull>, String> {
    struct SearchEnvelope(Option<Vec<Pull>>);
    impl<'de> Deserialize<'de> for SearchEnvelope {
        fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
            struct V;
            impl<'de> Visitor<'de> for V {
                type Value = Option<Vec<Pull>>;
                fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                    f.write_str("search")
                }
                fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                    let mut items = None;
                    while let Some(KeyStr(key)) = map.next_key::<KeyStr<'de>>()? {
                        if key.as_ref() == "items" {
                            items = map.next_value::<LenientPullVec>()?.0;
                        } else {
                            let _ = map.next_value::<IgnoredAny>()?;
                        }
                    }
                    Ok(items)
                }
                lenient_ignore!(None; bool, i64, u64, f64, str, unit, seq);
            }
            Ok(Self(d.deserialize_any(V)?))
        }
    }
    let env: SearchEnvelope = serde_json::from_slice(body).map_err(|error| error.to_string())?;
    env.0.ok_or_else(|| "a search answer has items".to_owned())
}

/// The rows of a notifications answer.
pub(super) fn notifications(body: &[u8]) -> Result<Vec<Notification>, String> {
    struct NotifList(Option<Vec<Notification>>);
    impl<'de> Deserialize<'de> for NotifList {
        fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
            struct V;
            impl<'de> Visitor<'de> for V {
                type Value = Option<Vec<Notification>>;
                fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                    f.write_str("list")
                }
                fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<Self::Value, A::Error> {
                    let mut out = Vec::with_capacity(seq.size_hint().unwrap_or(0));
                    while let Some(item) = seq.next_element::<LenientNotification>()? {
                        if let Some(notif) = item.0 {
                            out.push(notif);
                        }
                    }
                    Ok(Some(out))
                }
                lenient_ignore!(None; bool, i64, u64, f64, str, unit, map);
            }
            Ok(Self(d.deserialize_any(V)?))
        }
    }
    let list: NotifList = serde_json::from_slice(body).map_err(|error| error.to_string())?;
    list.0.ok_or_else(|| "a notifications answer is a list".to_owned())
}
