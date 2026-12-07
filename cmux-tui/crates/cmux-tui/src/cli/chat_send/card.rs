//! `cmux chat card KIND ...`: writes a chat card, the ```cmux-card fence an agent puts in a reply
//! (docs/cmux-next/chat-cards.md). The Mac's Home transcript draws it as a card (a Screen Sharing
//! card with Open, a page's live thumbnail, a compare of labeled pictures, a question with buttons);
//! a client without the kind shows the card's Markdown. The card is checked here with the rules
//! every client reads (schemas/chat-card/vectors.json), so what this prints always draws.
//!
//! It prints the fence: put it in a reply, or send it as a message (`cmux chat send --to chief --text "$(cmux chat card ...)"`).

#[cfg(test)]
mod tests;

use serde_json::{Map, Value, json};
use unicode_segmentation::UnicodeSegmentation;

use super::super::{OutputMode, UsageError};

pub(super) const USAGE: &str = "\
usage: cmux chat card screen MACHINE [--address HOST] [--note TEXT] [--json]
       cmux chat card preview URL [--title TEXT] [--note TEXT] [--json]
       cmux chat card compare --columns NAME,NAME[,...] --row 'LABEL=SHOT,SHOT[,...]' ...
                              [--title TEXT] [--json]
       cmux chat card question TEXT --reason REASON --option 'LABEL[=REPLY]' ...
                               [--destructive LABEL] [--id ID] [--json]

Prints a chat card as a ```cmux-card fence: put it in a reply, or send it:
  cmux chat send --to chief --text \"$(cmux chat card screen cmux-lawrence-2)\"

  screen     Opens Screen Sharing to MACHINE (an SSH alias, a tailnet or Bonjour name) and
             shows whether it answers; --address when the name is not the address
  preview    A page's live thumbnail (http or https), Open, and a larger view in place
  compare    Pictures side by side: one --row per look, one SHOT per column (an absolute
             path, file:// or https URL); two columns also flip and slide
  question   A choice with 2 to 4 buttons; a click sends the option's REPLY (its LABEL when
             none) as the person's message. Rare: REASON is money, legal, destructive,
             credential or setup, and a chat shows one open question at a time

--json prints {\"fence\", \"card\", \"fallback\"}: the fence, the card's JSON and the Markdown a
client without cards shows.
";

/// This command's flags that take the next word as their value.
const TAKES_VALUE: &[&str] = &[
    "--address",
    "--note",
    "--title",
    "--columns",
    "--row",
    "--reason",
    "--option",
    "--destructive",
    "--id",
];

/// The fence's info string.
pub(super) const FENCE: &str = "cmux-card";
const REASONS: &[&str] = &["money", "legal", "destructive", "credential", "setup"];
const MAX_BODY_BYTES: usize = 16 * 1024;

pub(super) fn run_if_requested(args: &[String]) -> Option<i32> {
    let (global, command) = super::super::parse_globals(args).ok()?;
    let [scope, verb, rest @ ..] = command.as_slice() else { return None };
    if scope != "chat" || verb != "card" {
        return None;
    }
    let mut output = global.output;
    let mut words: Vec<String> = Vec::with_capacity(rest.len());
    for word in rest {
        if word == "--json" {
            output = OutputMode::Json;
        } else {
            words.push(word.clone());
        }
    }
    if words.is_empty() || words.iter().any(|w| w == "--help" || w == "-h") {
        print!("{USAGE}");
        return Some(if words.is_empty() { 2 } else { 0 });
    }
    let card = match build(&words) {
        Ok(card) => card,
        Err(error) => {
            return Some(super::super::app::failure(
                "usage.invalid",
                &format!("cmux: {}\n{USAGE}", error.0),
                output,
                2,
            ));
        }
    };
    let body = card.to_string();
    let fallback = match check(&body) {
        Ok(checked) => checked.fallback,
        Err(field) => {
            return Some(super::super::app::failure(
                "card.refused",
                &format!("cmux: the card's {field} is not allowed (docs/cmux-next/chat-cards.md)"),
                output,
                2,
            ));
        }
    };
    let fence = format!("```{FENCE}\n{body}\n```");
    match output {
        OutputMode::Json | OutputMode::JsonLines => {
            println!("{}", json!({ "fence": fence, "card": card, "fallback": fallback }));
        }
        OutputMode::Quiet => {}
        OutputMode::Human => println!("{fence}"),
    }
    Some(0)
}

/// The card's JSON from the command's words (after `chat card`).
pub(super) fn build(words: &[String]) -> Result<Value, UsageError> {
    let (kind, rest) = words
        .split_first()
        .ok_or_else(|| UsageError("which card: screen, preview, compare or question".into()))?;
    let mut positional: Vec<&str> = Vec::new();
    let mut flags: Vec<(&str, &str)> = Vec::new();
    let mut index = 0;
    while index < rest.len() {
        let word = rest[index].as_str();
        if let Some((name, value)) =
            word.split_once('=').filter(|(name, _)| TAKES_VALUE.contains(name))
        {
            flags.push((name, value));
        } else if TAKES_VALUE.contains(&word) {
            let value =
                rest.get(index + 1).ok_or_else(|| UsageError(format!("{word} needs a value")))?;
            flags.push((word, value.as_str()));
            index += 1;
        } else if word.starts_with("--") && word.len() > 2 {
            return Err(UsageError(format!("unknown flag {word}")));
        } else {
            positional.push(word);
        }
        index += 1;
    }
    let one = |name: &str| {
        flags.iter().rev().find(|(flag, _)| *flag == name).map(|(_, value)| (*value).to_owned())
    };
    let all = |name: &str| {
        flags.iter().filter(|(flag, _)| *flag == name).map(|(_, value)| *value).collect::<Vec<_>>()
    };
    let only = |count: usize, what: &str| -> Result<(), UsageError> {
        if positional.len() == count {
            Ok(())
        } else {
            Err(UsageError(format!("{kind} takes {what}")))
        }
    };
    let mut card = Map::new();
    card.insert("card".into(), Value::String(kind.clone()));
    let mut put = |name: &str, value: Option<String>| {
        if let Some(value) = value {
            card.insert(name.into(), Value::String(value));
        }
    };
    match kind.as_str() {
        "screen" => {
            only(1, "one MACHINE")?;
            put("machine", Some(positional[0].to_owned()));
            put("address", one("--address"));
            put("note", one("--note"));
        }
        "preview" => {
            only(1, "one URL")?;
            put("url", Some(positional[0].to_owned()));
            put("title", one("--title"));
            put("note", one("--note"));
        }
        "compare" => {
            only(0, "--columns and --row, no other words")?;
            put("title", one("--title"));
            let columns =
                one("--columns").ok_or_else(|| UsageError("compare needs --columns".into()))?;
            let columns: Vec<Value> =
                columns.split(',').map(|c| Value::String(c.trim().to_owned())).collect();
            let rows = all("--row")
                .into_iter()
                .map(|row| {
                    let (label, shots) = row
                        .split_once('=')
                        .ok_or_else(|| UsageError(format!("--row {row}: LABEL=SHOT,SHOT")))?;
                    let shots: Vec<Value> =
                        shots.split(',').map(|s| Value::String(s.trim().to_owned())).collect();
                    Ok(json!({ "label": label.trim(), "shots": shots }))
                })
                .collect::<Result<Vec<_>, UsageError>>()?;
            card.insert("columns".into(), Value::Array(columns));
            card.insert("rows".into(), Value::Array(rows));
        }
        "question" => {
            only(1, "one question TEXT")?;
            let question = positional[0].to_owned();
            let id = one("--id").unwrap_or_else(|| format!("q-{:08x}", fnv1a(question.as_bytes())));
            put("id", Some(id));
            put("question", Some(question));
            put(
                "reason",
                Some(one("--reason").ok_or_else(|| {
                    UsageError(format!("question needs --reason ({})", REASONS.join(", ")))
                })?),
            );
            let destructive = all("--destructive");
            let options: Vec<Value> = all("--option")
                .into_iter()
                .map(|option| {
                    let (label, reply) = match option.split_once('=') {
                        Some((label, reply)) => (label.trim(), Some(reply.trim())),
                        None => (option.trim(), None),
                    };
                    let mut out = Map::new();
                    out.insert("label".into(), Value::String(label.to_owned()));
                    if let Some(reply) = reply {
                        out.insert("reply".into(), Value::String(reply.to_owned()));
                    }
                    if destructive.contains(&label) {
                        out.insert("style".into(), Value::String("destructive".into()));
                    }
                    Value::Object(out)
                })
                .collect();
            card.insert("options".into(), Value::Array(options));
        }
        other => {
            return Err(UsageError(format!(
                "unknown card {other}: screen, preview, compare or question"
            )));
        }
    }
    Ok(Value::Object(card))
}

/// A body that passed the schema's rules.
#[derive(Debug, PartialEq, Eq)]
pub(super) struct Checked {
    pub(super) kind: String,
    pub(super) fallback: String,
}

/// Checks `body` with the rules every client reads, and returns its Markdown fallback; else the
/// name of the field that refuses it (`json` for no JSON object or a body over 16 KiB).
pub(super) fn check(body: &str) -> Result<Checked, String> {
    if body.len() > MAX_BODY_BYTES {
        return Err("json".into());
    }
    let Ok(Value::Object(object)) = serde_json::from_str::<Value>(body) else {
        return Err("json".into());
    };
    let kind = object.get("card").and_then(Value::as_str).unwrap_or_default().to_owned();
    let fallback = match kind.as_str() {
        "screen" => screen(&object)?,
        "preview" => preview(&object)?,
        "compare" => compare(&object)?,
        "question" => question(&object)?,
        _ => return Err("card".into()),
    };
    Ok(Checked { kind, fallback })
}

/// `raw` as one trimmed line of 1..=max characters.
fn line(raw: &Value, max: usize) -> Option<String> {
    let text = raw.as_str()?;
    if text.chars().any(|c| {
        matches!(c, '\n' | '\r' | '\u{0B}' | '\u{0C}' | '\u{85}' | '\u{2028}' | '\u{2029}')
    }) {
        return None;
    }
    let text = text.trim_matches(|c: char| c == ' ' || c == '\t');
    // Characters as a reader sees them (grapheme clusters), as Swift's `count` and the webview's Intl.Segmenter.
    (!text.is_empty() && text.graphemes(true).count() <= max).then(|| text.to_owned())
}

fn field(object: &Map<String, Value>, name: &str, max: usize) -> Result<Option<String>, String> {
    match object.get(name) {
        None => Ok(None),
        Some(raw) => line(raw, max).map(Some).ok_or_else(|| name.to_owned()),
    }
}

fn required(object: &Map<String, Value>, name: &str, max: usize) -> Result<String, String> {
    field(object, name, max)?.ok_or_else(|| name.to_owned())
}

fn plain(text: &str, extra: &str) -> bool {
    text.chars().all(|c| c.is_ascii_alphanumeric() || extra.contains(c))
}

/// An http or https URL with a host, as written; its host.
fn web_host(raw: &str) -> Option<String> {
    let (scheme, rest) = raw.split_once("://")?;
    if !scheme.eq_ignore_ascii_case("http") && !scheme.eq_ignore_ascii_case("https") {
        return None;
    }
    let authority = rest.split(['/', '?', '#']).next()?;
    if authority.contains('@') {
        return None;
    }
    let host = if let Some(v6) = authority.strip_prefix('[') {
        v6.split(']').next()?
    } else {
        authority.split(':').next()?
    };
    (!host.is_empty() && !host.contains(char::is_whitespace)).then(|| host.to_ascii_lowercase())
}

fn screen(object: &Map<String, Value>) -> Result<String, String> {
    let machine = required(object, "machine", 63)?;
    if !plain(&machine, "._-") {
        return Err("machine".into());
    }
    let address = field(object, "address", 253)?;
    if address.as_deref().is_some_and(|a| !plain(a, ".-:")) {
        return Err("address".into());
    }
    let note = field(object, "note", 140)?;
    let host = address.unwrap_or_else(|| machine.clone());
    Ok(format!("Screen Sharing: [{machine}](vnc://{host})")
        + &note.map(|n| format!(" · {n}")).unwrap_or_default())
}

fn preview(object: &Map<String, Value>) -> Result<String, String> {
    let url = required(object, "url", 2048)?;
    let host = web_host(&url).ok_or("url")?;
    let title = field(object, "title", 80)?;
    field(object, "note", 140)?;
    Ok(format!("[{}]({url})", title.unwrap_or(host)))
}

fn is_source(source: &str) -> bool {
    if source.chars().any(|c| c.is_whitespace() || c == '(' || c == ')') || source.len() > 2048 {
        return false;
    }
    let lower = source.to_ascii_lowercase();
    source.starts_with('/')
        || lower.starts_with("file:///")
        || (lower.starts_with("https://") && web_host(source).is_some())
}

fn compare(object: &Map<String, Value>) -> Result<String, String> {
    let title = field(object, "title", 80)?;
    let columns = object
        .get("columns")
        .and_then(Value::as_array)
        .filter(|c| (2..=4).contains(&c.len()))
        .ok_or("columns")?;
    let columns: Vec<String> =
        columns.iter().map(|c| line(c, 40)).collect::<Option<_>>().ok_or("columns")?;
    let rows = object
        .get("rows")
        .and_then(Value::as_array)
        .filter(|r| (1..=6).contains(&r.len()))
        .ok_or("rows")?;
    let cell = |text: &str| text.replace('|', "\\|");
    let mut lines = Vec::new();
    if let Some(title) = title {
        lines.push(format!("**{title}**"));
        lines.push(String::new());
    }
    lines
        .push(format!("| | {} |", columns.iter().map(|c| cell(c)).collect::<Vec<_>>().join(" | ")));
    lines.push(format!("|{}", "---|".repeat(columns.len() + 1)));
    for row in rows {
        let row = row.as_object().ok_or("rows")?;
        let label = row.get("label").and_then(|l| line(l, 40)).ok_or("rows")?;
        let shots = row
            .get("shots")
            .and_then(Value::as_array)
            .filter(|s| s.len() == columns.len())
            .ok_or("rows")?;
        let shots: Vec<&str> =
            shots.iter().map(Value::as_str).collect::<Option<_>>().ok_or("shots")?;
        if !shots.iter().all(|s| is_source(s)) {
            return Err("shots".into());
        }
        let cells: Vec<String> = columns
            .iter()
            .zip(&shots)
            .map(|(column, shot)| format!("![{} · {}]({shot})", cell(&label), cell(column)))
            .collect();
        lines.push(format!("| {} | {} |", cell(&label), cells.join(" | ")));
    }
    Ok(lines.join("\n"))
}

fn question(object: &Map<String, Value>) -> Result<String, String> {
    let id = required(object, "id", 64)?;
    if !plain(&id, "._-") {
        return Err("id".into());
    }
    let question = required(object, "question", 300)?;
    let reason = object.get("reason").and_then(Value::as_str).unwrap_or_default();
    if !REASONS.contains(&reason) {
        return Err("reason".into());
    }
    let options = object
        .get("options")
        .and_then(Value::as_array)
        .filter(|o| (2..=4).contains(&o.len()))
        .ok_or("options")?;
    let mut replies: Vec<String> = Vec::new();
    for option in options {
        let option = option.as_object().ok_or("options")?;
        let label = option.get("label").and_then(|l| line(l, 40)).ok_or("options")?;
        let reply = match option.get("reply") {
            Some(raw) => line(raw, 200).filter(|r| !r.contains('`')).ok_or("options")?,
            None if label.contains('`') => return Err("options".into()),
            None => label,
        };
        match option.get("style") {
            None => {}
            Some(Value::String(style)) if style == "destructive" => {}
            Some(_) => return Err("options".into()),
        }
        if replies.iter().any(|r| r.to_lowercase() == reply.to_lowercase()) {
            return Err("options".into());
        }
        replies.push(reply);
    }
    let quoted: Vec<String> = replies.iter().map(|r| format!("`{r}`")).collect();
    let list = match quoted.split_last() {
        Some((last, rest)) if !rest.is_empty() => format!("{} or {last}", rest.join(", ")),
        _ => quoted.join(""),
    };
    Ok(format!("**{question}**\nReply {list}."))
}

/// FNV-1a 32, for a question's default id.
fn fnv1a(bytes: &[u8]) -> u32 {
    bytes
        .iter()
        .fold(0x811c_9dc5u32, |hash, byte| (hash ^ u32::from(*byte)).wrapping_mul(0x0100_0193))
}
