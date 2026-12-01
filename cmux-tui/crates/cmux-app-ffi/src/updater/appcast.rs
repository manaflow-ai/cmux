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
use std::collections::HashMap;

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
    let parts: Vec<&str> = text.trim().split('.').collect();
    if !(1..=3).contains(&parts.len()) {
        return None;
    }
    let mut n = [0u64; 3];
    for (slot, part) in n.iter_mut().zip(&parts) {
        if part.is_empty() || !part.bytes().all(|b| b.is_ascii_digit()) {
            return None;
        }
        *slot = part.parse().ok()?;
    }
    Some((n[0], n[1], n[2]))
}

/// `26.0`, or `15.6.1` when the patch is set.
fn system_text((major, minor, patch): System) -> String {
    if patch == 0 { format!("{major}.{minor}") } else { format!("{major}.{minor}.{patch}") }
}

/// An item as `parse` reads it.
fn item(
    fields: &HashMap<String, String>,
    enclosure: &HashMap<String, String>,
    lists_deltas: bool,
) -> Option<Value> {
    let version = fields.get("sparkle:version").or_else(|| enclosure.get("sparkle:version"))?;
    let display = fields
        .get("sparkle:shortVersionString")
        .or_else(|| enclosure.get("sparkle:shortVersionString"));
    let system = |key: &str| fields.get(key).and_then(|v| parse_system(v)).map(system_text);
    Some(json!({
        "version": version,
        "displayVersion": display.unwrap_or(version),
        "title": fields.get("title"),
        "minimumSystemVersion": system("sparkle:minimumSystemVersion"),
        "maximumSystemVersion": system("sparkle:maximumSystemVersion"),
        "releaseNotesURL": fields.get("sparkle:fullReleaseNotesLink").or_else(|| fields.get("sparkle:releaseNotesLink")),
        "downloadURL": enclosure.get("url"),
        "description": fields.get("description"),
        "date": fields.get("pubDate").and_then(|d| rfc822(d)),
        "channel": fields.get("sparkle:channel"),
        "listsDeltas": lists_deltas,
        "edSignature": enclosure.get("sparkle:edSignature"),
        "length": enclosure.get("length").and_then(|l| l.parse::<i64>().ok()),
    }))
}

/// The items of `xml`, or why it is not a Sparkle feed. Only the fields an update needs; deltas are skipped.
pub fn parse(xml: &str) -> Result<Vec<Value>, String> {
    let mut reader = Reader::from_str(xml);
    let mut items = Vec::new();
    let mut saw_channel = false;
    let mut fields: Option<HashMap<String, String>> = None;
    let mut enclosure: Option<HashMap<String, String>> = None;
    let mut delta_depth = 0u32;
    let mut lists_deltas = false;
    let mut text = String::new();
    loop {
        let event = reader.read_event().map_err(|e| e.to_string())?;
        let (start, end) = match &event {
            Event::Start(e) => (Some((e, false)), None),
            Event::Empty(e) => (Some((e, true)), Some(e.name())),
            Event::End(e) => (None, Some(e.name())),
            _ => (None, None),
        };
        if let Some((e, _)) = start {
            let name = String::from_utf8_lossy(e.name().as_ref()).into_owned();
            text.clear();
            match name.as_str() {
                "channel" => saw_channel = true,
                "item" => {
                    fields = Some(HashMap::new());
                    enclosure = None;
                    lists_deltas = false;
                }
                "sparkle:deltas" => {
                    delta_depth += 1;
                    lists_deltas |= fields.is_some();
                }
                "enclosure" if fields.is_some() && delta_depth == 0 => {
                    let mut attrs = HashMap::new();
                    for a in e.attributes().flatten() {
                        let value = a
                            .normalized_value(quick_xml::XmlVersion::Implicit1_0)
                            .map_err(|e| e.to_string())?;
                        attrs.insert(
                            String::from_utf8_lossy(a.key.as_ref()).into_owned(),
                            value.into_owned(),
                        );
                    }
                    enclosure = Some(attrs);
                }
                _ => {}
            }
        }
        if let Some(name) = end {
            let name = String::from_utf8_lossy(name.as_ref()).into_owned();
            let value = text.trim().to_owned();
            text.clear();
            match name.as_str() {
                "sparkle:deltas" => delta_depth = delta_depth.saturating_sub(1),
                "item" => {
                    if let Some(f) = fields.take() {
                        items.extend(item(&f, &enclosure.take().unwrap_or_default(), lists_deltas));
                    }
                }
                _ => {
                    if let (Some(f), 0, false) = (fields.as_mut(), delta_depth, value.is_empty()) {
                        f.insert(name, value);
                    }
                }
            }
        }
        match event {
            Event::Text(t) => text.push_str(&t.decode().map_err(|e| e.to_string())?),
            Event::CData(c) => text.push_str(&c.decode().map_err(|e| e.to_string())?),
            Event::GeneralRef(r) => match r.resolve_char_ref().map_err(|e| e.to_string())? {
                Some(c) => text.push(c),
                None => match &*String::from_utf8_lossy(&r) {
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
    let month = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]
        .iter()
        .position(|m| m.eq_ignore_ascii_case(month))? as i64
        + 1;
    let (day, year): (i64, i64) = (day.parse().ok()?, year.parse().ok()?);
    let mut hms = clock.split(':').map(|p| p.parse::<i64>().ok());
    let (h, m, s) = (hms.next()??, hms.next()??, hms.next()??);
    let sign = match zone.as_bytes().first()? {
        b'+' => 1,
        b'-' => -1,
        _ => return None,
    };
    let z: i64 = zone.get(1..)?.parse().ok()?;
    let offset = sign * ((z / 100) * 3600 + (z % 100) * 60);
    // Days from the civil date (Howard Hinnant's algorithm).
    let y = if month <= 2 { year - 1 } else { year };
    let era = y.div_euclid(400);
    let yoe = y - era * 400;
    let doy = (153 * (if month > 2 { month - 3 } else { month + 9 }) + 2) / 5 + day - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    let days = era * 146_097 + doe - 719_468;
    Some(days * 86_400 + h * 3600 + m * 60 + s - offset)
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

/// The index of the newest of `items` (the first of equals), by Sparkle's order.
fn newest<'a>(items: impl Iterator<Item = (usize, &'a Candidate)>) -> Option<usize> {
    let mut best: Option<(usize, &Candidate)> = None;
    for (i, c) in items {
        if best.is_none_or(|(_, b)| is_older(&b.version, &c.version)) {
            best = Some((i, c));
        }
    }
    best.map(|(i, _)| i)
}

/// What a feed offers a Mac on `current_build` and `system`: the newest item it can run when that is
/// newer than the build; else the newest item at all when it is newer but needs a newer macOS.
fn select(items: &[Candidate], current_build: &str, system: System) -> Value {
    let newest_any = newest(items.iter().enumerate());
    let compatible = newest(items.iter().enumerate().filter(|(_, c)| c.supports(system)));
    if let Some(i) = compatible.filter(|&i| is_older(current_build, &items[i].version)) {
        return json!({ "kind": "updateAvailable", "item": i });
    }
    if let Some(i) = newest_any
        .filter(|&i| is_older(current_build, &items[i].version) && !items[i].supports(system))
    {
        let required = items[i].min.as_deref().and_then(parse_system).unwrap_or(system);
        return json!({ "kind": "requiresNewerSystem", "item": i, "required": system_text(required) });
    }
    json!({ "kind": "upToDate", "latest": compatible })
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

/// Sparkle's parts of a version: runs of digits, runs of other characters, each separator alone.
fn parts(version: &str) -> Vec<(Kind, String)> {
    let mut out: Vec<(Kind, String)> = Vec::new();
    for c in version.chars() {
        let k = kind(c);
        match out.last_mut() {
            Some((last, text)) if *last == k && k != Kind::Separator => text.push(c),
            _ => out.push((k, c.to_string())),
        }
    }
    out
}

/// Sparkle's `SUStandardVersionComparator` ordering of two build strings.
pub fn compare(lhs: &str, rhs: &str) -> Ordering {
    let (a, b) = (parts(lhs), parts(rhs));
    for ((ka, ta), (kb, tb)) in a.iter().zip(&b) {
        let order = if ka == kb {
            match ka {
                Kind::Number => {
                    let n = |t: &str| {
                        t.chars()
                            .filter_map(|c| c.to_digit(10))
                            .fold(0u128, |n, d| n.saturating_mul(10).saturating_add(d as u128))
                    };
                    n(ta).cmp(&n(tb))
                }
                Kind::String => ta.cmp(tb),
                Kind::Separator => Ordering::Equal,
            }
        } else {
            let rank = |k: Kind| match k {
                Kind::String => 0,
                Kind::Separator => 1,
                Kind::Number => 2,
            };
            rank(*ka).cmp(&rank(*kb))
        };
        if order != Ordering::Equal {
            return order;
        }
    }
    // The longer one's remainder: a word (1.0beta) makes it older, a nonzero number newer.
    let (longer, sign) = if a.len() > b.len() {
        (&a[b.len()..], Ordering::Greater)
    } else {
        (&b[a.len()..], Ordering::Less)
    };
    for (k, t) in longer {
        match k {
            Kind::String => return sign.reverse(),
            Kind::Number if t.chars().any(|c| c != '0') => return sign,
            _ => {}
        }
    }
    Ordering::Equal
}

pub fn is_older(lhs: &str, rhs: &str) -> bool {
    compare(lhs, rhs) == Ordering::Less
}

#[cfg(test)]
#[path = "appcast_tests.rs"]
mod tests;
