//! A Sparkle appcast (RSS 2.0 with the `sparkle:` namespace) for the app's updater: its items, which
//! item a Mac is offered, and Sparkle's ordering of build strings (`SUStandardVersionComparator`).
//! Ops (`call`):
//!
//! - `appcast.parse` `{xml}` → the items (`version`, `displayVersion`, `title`, `minimumSystemVersion`,
//!   `maximumSystemVersion`, `releaseNotesURL`, `downloadURL`, `description`, `date` as epoch seconds,
//!   `channel`, `listsDeltas`, `edSignature`, `length`), or `{error}` when the feed is unreadable.
//! - `appcast.select` `{items: [{version, min, max}], currentBuild, system}` → `{kind, item, latest,
//!   required}`: `updateAvailable`, `requiresNewerSystem` or `upToDate`, with indexes into `items`.
//! - `appcast.is_older` `{lhs, rhs}` → whether Sparkle orders `lhs` before `rhs`.

use super::OpError;
use quick_xml::Reader;
use quick_xml::events::Event;
use serde::Deserialize;
use serde_json::{Value, json};
use std::cmp::Ordering;

pub fn call(op: &str, request: &Value) -> Result<Value, OpError> {
    #[derive(Deserialize)]
    struct Xml {
        xml: String,
    }
    #[derive(Deserialize)]
    struct Pair {
        lhs: String,
        rhs: String,
    }
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Select {
        items: Vec<Candidate>,
        current_build: String,
        system: String,
    }
    let de = |e: serde_json::Error| OpError::Invalid(e.to_string());
    match op {
        "appcast.parse" => {
            let Xml { xml } = Xml::deserialize(request).map_err(de)?;
            Ok(match parse(&xml) {
                Ok(items) => json!(items),
                Err(error) => json!({ "error": error }),
            })
        }
        "appcast.select" => {
            let Select { items, current_build, system } =
                Select::deserialize(request).map_err(de)?;
            let system = parse_system(&system).ok_or_else(|| OpError::Invalid("system".into()))?;
            Ok(select(&items, &current_build, system))
        }
        "appcast.is_older" => {
            let Pair { lhs, rhs } = Pair::deserialize(request).map_err(de)?;
            Ok(json!(is_older(&lhs, &rhs)))
        }
        _ => Err(OpError::Unknown),
    }
}

/// `major.minor.patch` of a macOS version.
type System = (u64, u64, u64);

/// `"26"`, `"26.0"` or `"15.6.1"`; none for anything else.
fn parse_system(text: &str) -> Option<System> {
    let mut parts = text.trim().split('.');
    let mut n = [0u64; 3];
    let mut count = 0usize;
    for slot in &mut n {
        let Some(part) = parts.next() else {
            break;
        };
        if part.is_empty() || !part.bytes().all(|b| b.is_ascii_digit()) {
            return None;
        }
        *slot = part.parse().ok()?;
        count = count.saturating_add(1);
    }
    if count == 0 || parts.next().is_some() {
        return None;
    }
    Some((n[0], n[1], n[2]))
}

/// `26.0`, or `15.6.1` when the patch is set.
fn system_text((major, minor, patch): System) -> String {
    if patch == 0 { format!("{major}.{minor}") } else { format!("{major}.{minor}.{patch}") }
}

#[derive(Default)]
struct EnclosureFields {
    version: Option<String>,
    short_version: Option<String>,
    url: Option<String>,
    ed_signature: Option<String>,
    length: Option<i64>,
}

#[derive(Default)]
struct ItemFields {
    version: Option<String>,
    short_version: Option<String>,
    title: Option<String>,
    min_system: Option<String>,
    max_system: Option<String>,
    full_release_notes: Option<String>,
    release_notes: Option<String>,
    description: Option<String>,
    pub_date: Option<i64>,
    channel: Option<String>,
    enclosure: EnclosureFields,
    lists_deltas: bool,
}

impl ItemFields {
    fn into_value(self) -> Option<Value> {
        let version = self.version.or(self.enclosure.version)?;
        let display = self.short_version.or(self.enclosure.short_version);
        let min_sys = self.min_system.as_deref().and_then(parse_system).map(system_text);
        let max_sys = self.max_system.as_deref().and_then(parse_system).map(system_text);
        let release_notes = self.full_release_notes.or(self.release_notes);
        Some(json!({
            "version": &version,
            "displayVersion": display.as_deref().unwrap_or(&version),
            "title": self.title,
            "minimumSystemVersion": min_sys,
            "maximumSystemVersion": max_sys,
            "releaseNotesURL": release_notes,
            "downloadURL": self.enclosure.url,
            "description": self.description,
            "date": self.pub_date,
            "channel": self.channel,
            "listsDeltas": self.lists_deltas,
            "edSignature": self.enclosure.ed_signature,
            "length": self.enclosure.length,
        }))
    }
}

/// The items of `xml`, or why it is not a Sparkle feed. Only the fields an update needs; deltas are skipped.
pub fn parse(xml: &str) -> Result<Vec<Value>, String> {
    let mut reader = Reader::from_str(xml);
    let mut items = Vec::new();
    let mut saw_channel = false;
    let mut current: Option<ItemFields> = None;
    let mut delta_depth = 0u32;
    let mut text = String::new();
    loop {
        let event = reader.read_event().map_err(|e| e.to_string())?;
        let (start, end) = match &event {
            Event::Start(e) => (Some(e), None),
            Event::Empty(e) => (Some(e), Some(e.name())),
            Event::End(e) => (None, Some(e.name())),
            _ => (None, None),
        };
        if let Some(e) = start {
            text.clear();
            match e.name().as_ref() {
                "channel" => saw_channel = true,
                "item" => current = Some(ItemFields::default()),
                "sparkle:deltas" => {
                    delta_depth = delta_depth.saturating_add(1);
                    if let Some(it) = current.as_mut() {
                        it.lists_deltas = true;
                    }
                }
                "enclosure" if delta_depth == 0 => {
                    if let Some(it) = current.as_mut() {
                        let mut enc = EnclosureFields::default();
                        for a in e.attributes().flatten() {
                            let key = a.key.as_ref();
                            if !matches!(
                                key,
                                "sparkle:version"
                                    | "sparkle:shortVersionString"
                                    | "url"
                                    | "sparkle:edSignature"
                                    | "length"
                            ) {
                                continue;
                            }
                            let value = a
                                .normalized_value(quick_xml::XmlVersion::Implicit1_0)
                                .map_err(|e| e.to_string())?;
                            match key {
                                "sparkle:version" => enc.version = Some(value.into_owned()),
                                "sparkle:shortVersionString" => {
                                    enc.short_version = Some(value.into_owned());
                                }
                                "url" => enc.url = Some(value.into_owned()),
                                "sparkle:edSignature" => {
                                    enc.ed_signature = Some(value.into_owned());
                                }
                                "length" => enc.length = value.parse::<i64>().ok(),
                                _ => {}
                            }
                        }
                        it.enclosure = enc;
                    }
                }
                _ => {}
            }
        }
        if let Some(name) = end {
            let tag = name.as_ref();
            match tag {
                "sparkle:deltas" => delta_depth = delta_depth.saturating_sub(1),
                "item" => {
                    if let Some(it) = current.take() {
                        items.extend(it.into_value());
                    }
                }
                _ if delta_depth == 0 => {
                    let trimmed = text.trim();
                    if let Some(it) = current.as_mut()
                        && !trimmed.is_empty()
                    {
                        match tag {
                            "sparkle:version" => it.version = Some(trimmed.to_owned()),
                            "sparkle:shortVersionString" => {
                                it.short_version = Some(trimmed.to_owned());
                            }
                            "title" => it.title = Some(trimmed.to_owned()),
                            "sparkle:minimumSystemVersion" => {
                                it.min_system = Some(trimmed.to_owned());
                            }
                            "sparkle:maximumSystemVersion" => {
                                it.max_system = Some(trimmed.to_owned());
                            }
                            "sparkle:fullReleaseNotesLink" => {
                                it.full_release_notes = Some(trimmed.to_owned());
                            }
                            "sparkle:releaseNotesLink" => {
                                it.release_notes = Some(trimmed.to_owned());
                            }
                            "description" => it.description = Some(trimmed.to_owned()),
                            "pubDate" => it.pub_date = rfc822(trimmed),
                            "sparkle:channel" => it.channel = Some(trimmed.to_owned()),
                            _ => {}
                        }
                    }
                }
                _ => {}
            }
            text.clear();
        }
        match event {
            Event::Text(t) => text.push_str(&t),
            Event::CData(c) => text.push_str(&c),
            Event::GeneralRef(r) => match r.resolve_char_ref().map_err(|e| e.to_string())? {
                Some(c) => text.push(c),
                None => match &*r {
                    "lt" => text.push('<'),
                    "gt" => text.push('>'),
                    "amp" => text.push('&'),
                    "apos" => text.push('\''),
                    "quot" => text.push('"'),
                    other => return Err(format!("unknown entity &{other};")),
                },
            },
            Event::Eof => break,
            _ => {}
        }
    }
    if saw_channel { Ok(items) } else { Err("appcast has no <channel>".into()) }
}

/// RSS dates ("Sat, 10 Oct 2026 03:05:21 +0000") as epoch seconds.
fn rfc822(text: &str) -> Option<i64> {
    let mut words = text.split_whitespace();
    let first = words.next()?;
    let day = if first.ends_with(',') { words.next()? } else { first };
    let (month, year, clock, zone) = (words.next()?, words.next()?, words.next()?, words.next()?);
    let month_idx =
        ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]
            .iter()
            .position(|m| m.eq_ignore_ascii_case(month))?;
    let month = i64::try_from(month_idx).ok()?.checked_add(1)?;
    let (day, year): (i64, i64) = (day.parse().ok()?, year.parse().ok()?);
    let mut hms = clock.split(':').map(|p| p.parse::<i64>().ok());
    let (h, m, s) = (hms.next()??, hms.next()??, hms.next()??);
    let sign: i64 = match zone.as_bytes().first()? {
        b'+' => 1,
        b'-' => -1,
        _ => return None,
    };
    let z: i64 = zone.get(1..)?.parse().ok()?;
    let offset = sign.checked_mul(
        z.checked_div(100)?.checked_mul(3600)?.checked_add(z.checked_rem(100)?.checked_mul(60)?)?,
    )?;
    // Days from the civil date (Howard Hinnant's algorithm).
    let y = if month <= 2 { year.checked_sub(1)? } else { year };
    let era = y.div_euclid(400);
    let yoe = y.checked_sub(era.checked_mul(400)?)?;
    let mp = if month > 2 { month.checked_sub(3)? } else { month.checked_add(9)? };
    let doy =
        mp.checked_mul(153)?.checked_add(2)?.checked_div(5)?.checked_add(day)?.checked_sub(1)?;
    let doe = yoe
        .checked_mul(365)?
        .checked_add(yoe.checked_div(4)?)?
        .checked_sub(yoe.checked_div(100)?)?
        .checked_add(doy)?;
    let days = era.checked_mul(146_097)?.checked_add(doe)?.checked_sub(719_468)?;
    days.checked_mul(86_400)?
        .checked_add(h.checked_mul(3600)?)?
        .checked_add(m.checked_mul(60)?)?
        .checked_add(s)?
        .checked_sub(offset)
}

#[derive(Deserialize)]
struct Candidate {
    version: String,
    #[serde(default)]
    min: Option<String>,
    #[serde(default)]
    max: Option<String>,
}

impl Candidate {
    /// Whether Sparkle offers this item on `system`: `min <= system <= max`.
    fn supports(&self, system: System) -> bool {
        let bound = |b: &Option<String>| b.as_deref().and_then(parse_system);
        bound(&self.min).is_none_or(|m| system >= m) && bound(&self.max).is_none_or(|m| system <= m)
    }
}

/// The newest of `items` (the first of equals), by Sparkle's order.
fn newest<'a>(
    items: impl Iterator<Item = (usize, &'a Candidate)>,
) -> Option<(usize, &'a Candidate)> {
    let mut best: Option<(usize, &'a Candidate)> = None;
    for (i, c) in items {
        if best.is_none_or(|(_, b)| is_older(&b.version, &c.version)) {
            best = Some((i, c));
        }
    }
    best
}

/// What a feed offers a Mac on `current_build` and `system`: the newest item it can run when that is
/// newer than the build; else the newest item at all when it is newer but needs a newer macOS.
fn select(items: &[Candidate], current_build: &str, system: System) -> Value {
    let newest_any = newest(items.iter().enumerate());
    let compatible = newest(items.iter().enumerate().filter(|(_, c)| c.supports(system)));
    if let Some((i, _)) = compatible.filter(|(_, c)| is_older(current_build, &c.version)) {
        return json!({ "kind": "updateAvailable", "item": i });
    }
    if let Some((i, c)) =
        newest_any.filter(|(_, c)| is_older(current_build, &c.version) && !c.supports(system))
    {
        let required = c.min.as_deref().and_then(parse_system).unwrap_or(system);
        return json!({ "kind": "requiresNewerSystem", "item": i, "required": system_text(required) });
    }
    json!({ "kind": "upToDate", "latest": compatible.map(|(i, _)| i) })
}

#[derive(PartialEq, Clone, Copy)]
enum Kind {
    String,
    Separator,
    Number,
}

fn kind(c: char) -> Kind {
    if c.is_ascii_digit() {
        Kind::Number
    } else if c == '.' || c.is_whitespace() || c.is_ascii_punctuation() {
        Kind::Separator
    } else {
        Kind::String
    }
}

/// Zero-allocation streaming iterator over Sparkle's version segments: runs of
/// digits, runs of other characters, and each separator individually.
struct Parts<'a>(&'a str);

impl<'a> Iterator for Parts<'a> {
    type Item = (Kind, &'a str);

    fn next(&mut self) -> Option<Self::Item> {
        let mut chars = self.0.char_indices();
        let (_, first) = chars.next()?;
        let k = kind(first);
        let end = if k == Kind::Separator {
            first.len_utf8()
        } else {
            chars.find_map(|(idx, c)| (kind(c) != k).then_some(idx)).unwrap_or(self.0.len())
        };
        let (head, tail) = self.0.split_at_checked(end)?;
        self.0 = tail;
        Some((k, head))
    }
}

fn remainder_order(first: (Kind, &str), rest: Parts<'_>, sign: Ordering) -> Ordering {
    for (k, t) in std::iter::once(first).chain(rest) {
        match k {
            Kind::String => return sign.reverse(),
            Kind::Number if t.bytes().any(|b| b != b'0') => return sign,
            _ => {}
        }
    }
    Ordering::Equal
}

/// Sparkle's `SUStandardVersionComparator` ordering of two build strings.
pub fn compare(lhs: &str, rhs: &str) -> Ordering {
    let mut a = Parts(lhs);
    let mut b = Parts(rhs);
    loop {
        match (a.next(), b.next()) {
            (Some((ka, ta)), Some((kb, tb))) => {
                let order = if ka == kb {
                    match ka {
                        Kind::Number => {
                            let parse_num = |t: &str| {
                                t.bytes().fold(0u128, |n, b| {
                                    n.saturating_mul(10)
                                        .saturating_add(u128::from(b.saturating_sub(b'0')))
                                })
                            };
                            parse_num(ta).cmp(&parse_num(tb))
                        }
                        Kind::String => ta.cmp(tb),
                        Kind::Separator => Ordering::Equal,
                    }
                } else {
                    let rank = |k: Kind| match k {
                        Kind::String => 0u8,
                        Kind::Separator => 1u8,
                        Kind::Number => 2u8,
                    };
                    rank(ka).cmp(&rank(kb))
                };
                if order != Ordering::Equal {
                    return order;
                }
            }
            (Some(first), None) => return remainder_order(first, a, Ordering::Greater),
            (None, Some(first)) => return remainder_order(first, b, Ordering::Less),
            (None, None) => return Ordering::Equal,
        }
    }
}

pub fn is_older(lhs: &str, rhs: &str) -> bool {
    compare(lhs, rhs) == Ordering::Less
}

#[cfg(test)]
#[path = "appcast_tests.rs"]
mod tests;
