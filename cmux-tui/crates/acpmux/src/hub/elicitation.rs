//! ACP form elicitation (`elicitation/create`, ACP v1 schema).
//!
//! Harnesses such as Antigravity (`agy acp`'s `ask_question`) ask the person
//! structured questions by sending a blocking `elicitation/create` request with
//! `mode: "form"` and a JSON Schema `requestedSchema`, then wait for
//! `{action: "accept", content}` (or `"decline"` / `"cancel"`).
//!
//! Each supported form becomes one `session/request_permission` through the
//! hub's normal question path (`toolCall._meta.acpmux.question`, `questions.rs`),
//! answered in the `codex` wire shape (keyed by item id with
//! `{answers: [string, ...]}`) so option labels containing commas round-trip
//! cleanly and duplicate question texts stay distinct. Policy, full access and
//! ancestor sessions never auto-answer it: only the person does, and
//! `$/cancel_request` withdraws an in-flight elicitation cleanly.
//!
//! Antigravity pairs each multiple-choice question `q<n>` with an optional
//! free-text sibling `q<n>_other` (`title: "Other"` or description starting
//! with `"Optional free-form answer to:"`). Those pairs merge into one card
//! item with `allowsOther: true`, mapping picked options back to `q<n>` and
//! custom text back to `q<n>_other`.

use super::*;
use cmux_json::JsonSet as _;
use cmux_tui_util::sort::SliceSortErased as _;
use serde_json::Map;
use std::collections::{HashMap, HashSet};

pub(super) const METHOD: &str = "elicitation/create";

const ANSWER: &str = "allow_once";
const DECLINE: &str = "reject_once";
const NO_ANSWER: &str = "No answer";
const MAX_FIELDS: usize = 16;
const MAX_CHOICES: usize = 64;
const MAX_PATTERN_SIZE: usize = 1 << 16;
const WRITE_IN_PREFIX: &str = "Optional free-form answer to:";

#[derive(Debug, Clone)]
struct CompiledPattern {
    raw: String,
    regex: regex::Regex,
}

impl PartialEq for CompiledPattern {
    fn eq(&self, other: &Self) -> bool {
        self.raw == other.raw
    }
}

#[derive(Debug, Clone, Default, PartialEq)]
struct TextBounds {
    min_len: Option<usize>,
    max_len: Option<usize>,
    pattern: Option<CompiledPattern>,
}

#[derive(Debug, Clone, Default, PartialEq)]
struct NumberBounds {
    min: Option<f64>,
    max: Option<f64>,
    min_int: Option<i64>,
    max_int: Option<i64>,
}

/// A parsed form ready to turn into a question card and decode back into ACP
/// `CreateElicitationResponse` content.
#[derive(Debug, Clone, PartialEq)]
struct Form {
    fields: Vec<Field>,
}

#[derive(Debug, Clone, PartialEq)]
struct Field {
    /// Trimmed unique item id in `toolCall._meta.acpmux.question`.
    id: String,
    /// Raw property key written into `content` for primary selections/values.
    key: String,
    kind: Kind,
    required: bool,
}

#[derive(Debug, Clone, PartialEq)]
enum Kind {
    /// `(unique display label, const JSON value)` per option. When
    /// `write_in_key` is set (paired `q<n>` + `q<n>_other`), custom text goes
    /// into that sibling property instead of rejecting unknown labels.
    Choice {
        choices: Vec<(String, Value)>,
        multi: bool,
        write_in_key: Option<String>,
        min_items: Option<usize>,
        max_items: Option<usize>,
    },
    Bool,
    Text(TextBounds),
    Number {
        integer: bool,
        bounds: NumberBounds,
    },
}

fn text(value: &Value) -> Option<String> {
    value.as_str().map(str::trim).filter(|s| !s.is_empty()).map(str::to_owned)
}

fn non_null<'a>(value: &'a Value, key: &str) -> Option<&'a Value> {
    value.get(key).filter(|v| !v.is_null())
}

fn opt_usize(property: &Value, key: &str) -> Option<Option<usize>> {
    match non_null(property, key) {
        None => Some(None),
        Some(v) => v.as_u64().and_then(|n| usize::try_from(n).ok()).map(Some),
    }
}

fn parse_text_bounds(property: &Value) -> Option<TextBounds> {
    if non_null(property, "format").is_some() {
        return None;
    }
    let min_len = opt_usize(property, "minLength")?;
    let max_len = opt_usize(property, "maxLength")?;
    if let (Some(lo), Some(hi)) = (min_len, max_len)
        && lo > hi
    {
        return None;
    }
    let pattern = match non_null(property, "pattern") {
        None => None,
        Some(v) => {
            let raw = v.as_str()?;
            let regex = regex::RegexBuilder::new(raw).size_limit(MAX_PATTERN_SIZE).build().ok()?;
            Some(CompiledPattern { raw: raw.to_owned(), regex })
        }
    };
    Some(TextBounds { min_len, max_len, pattern })
}

fn parse_number_bounds(property: &Value) -> Option<NumberBounds> {
    let parse = |key: &str| -> Option<(Option<f64>, Option<i64>)> {
        match non_null(property, key) {
            None => Some((None, None)),
            Some(v) => {
                let f = v.as_f64().filter(|n| n.is_finite())?;
                Some((Some(f), v.as_i64()))
            }
        }
    };
    let (min, min_int) = parse("minimum")?;
    let (max, max_int) = parse("maximum")?;
    if let (Some(lo), Some(hi)) = (min, max)
        && lo > hi
    {
        return None;
    }
    Some(NumberBounds { min, max, min_int, max_int })
}

/// Numeric index of an Antigravity question key (`q1` -> `(1, false)`,
/// `q1_other` -> `(1, true)`), so `q2` sorts before `q10`.
fn numbered_key(key: &str) -> Option<(u64, bool)> {
    let rest = key.strip_prefix('q')?;
    if let Some(digits) = rest.strip_suffix("_other") {
        (!digits.is_empty() && digits.bytes().all(|b| b.is_ascii_digit()))
            .then(|| digits.parse::<u64>().ok().map(|n| (n, true)))
            .flatten()
    } else {
        (!rest.is_empty() && rest.bytes().all(|b| b.is_ascii_digit()))
            .then(|| rest.parse::<u64>().ok().map(|n| (n, false)))
            .flatten()
    }
}

/// Deterministic order of `properties`: explicit `propertyOrder` /
/// `property_order` first when present, then `q<n>` keys numerically, then
/// remaining keys lexicographically.
fn ordered_keys<'a>(
    params: &Value,
    schema: &Map<String, Value>,
    props: &'a Map<String, Value>,
) -> Vec<&'a str> {
    let mut keys: Vec<&'a str> = Vec::with_capacity(props.len());
    let mut seen: HashSet<&'a str> = HashSet::new();
    let order = params
        .get("propertyOrder")
        .or_else(|| params.get("property_order"))
        .or_else(|| schema.get("propertyOrder"))
        .or_else(|| schema.get("property_order"))
        .and_then(Value::as_array);
    if let Some(order) = order {
        for name in order.iter().filter_map(Value::as_str) {
            if let Some((k, _)) = props.get_key_value(name)
                && seen.insert(k.as_str())
            {
                keys.push(k.as_str());
            }
        }
    }
    let mut rest: Vec<&'a str> =
        props.keys().map(String::as_str).filter(|k| !seen.contains(*k)).collect();
    rest.sort_by_erased(|a, b| match (numbered_key(a), numbered_key(b)) {
        (Some(na), Some(nb)) => na.cmp(&nb),
        (Some(_), None) => std::cmp::Ordering::Less,
        (None, Some(_)) => std::cmp::Ordering::Greater,
        (None, None) => a.cmp(b),
    });
    keys.extend(rest);
    keys
}

/// Whether `prop` is a plain unconstrained string property suitable as an
/// optional write-in sibling (`q<n>_other`).
fn is_plain_text_property(prop: &Value) -> bool {
    prop.get("type").and_then(Value::as_str) == Some("string")
        && non_null(prop, "oneOf").is_none()
        && non_null(prop, "enum").is_none()
        && non_null(prop, "minLength").is_none()
        && non_null(prop, "maxLength").is_none()
        && non_null(prop, "pattern").is_none()
        && non_null(prop, "format").is_none()
}

/// Whether `prop` is an optional write-in sibling (`q<n>_other`) for a choice
/// property.
fn is_write_in_sibling(prop: &Value, is_required: bool) -> bool {
    if is_required || !is_plain_text_property(prop) {
        return false;
    }
    let title_other = text(&prop["title"]).is_some_and(|t| t.eq_ignore_ascii_case("other"));
    let desc_other =
        prop["description"].as_str().is_some_and(|d| d.trim_start().starts_with(WRITE_IN_PREFIX));
    title_other || desc_other
}

/// Whether `prop` looks like a choice property (`string` with non-null `oneOf`/
/// `enum`, or `array`).
fn is_choice_shape(prop: &Value) -> bool {
    match prop.get("type").and_then(Value::as_str) {
        Some("string") => non_null(prop, "oneOf").is_some() || non_null(prop, "enum").is_some(),
        Some("array") => true,
        _ => false,
    }
}

/// Prompt text for a standalone `q<n>_other` free-text question.
fn standalone_write_in_prompt(prop: &Value, message: Option<&str>, key: &str) -> String {
    if let Some(desc) = text(&prop["description"])
        && let Some(rest) = desc.strip_prefix(WRITE_IN_PREFIX)
        && !rest.trim().is_empty()
    {
        return rest.trim().to_owned();
    }
    text(&prop["title"])
        .filter(|t| !t.eq_ignore_ascii_case("other"))
        .or_else(|| text(&prop["description"]))
        .or_else(|| message.map(str::to_owned))
        .unwrap_or_else(|| key.to_owned())
}

/// Extracts `(unique display label, const JSON value, optional description)`
/// from a `oneOf`/`anyOf` or `enum`+`enumNames` list, bounded by [`MAX_CHOICES`].
fn extract_choices(
    titled: Option<&Value>,
    listed: Option<&Value>,
    names: &Value,
) -> Option<Vec<(String, Value, Option<String>)>> {
    let raw: Vec<(String, Value, Option<String>)> = if let Some(list) = titled {
        let list = list.as_array()?;
        if list.is_empty() || list.len() > MAX_CHOICES {
            return None;
        }
        list.iter()
            .map(|c| {
                let value = c.get("const")?.as_str()?;
                let label = text(&c["title"]).or_else(|| text(&c["const"]))?;
                let detail = text(&c["description"]);
                Some((label, json!(value), detail))
            })
            .collect::<Option<Vec<_>>>()?
    } else if let Some(list) = listed {
        let list = list.as_array()?;
        if list.is_empty() || list.len() > MAX_CHOICES {
            return None;
        }
        list.iter()
            .enumerate()
            .map(|(i, v)| {
                let value = v.as_str()?;
                let label = names.get(i).and_then(text).or_else(|| text(v))?;
                Some((label, json!(value), None))
            })
            .collect::<Option<Vec<_>>>()?
    } else {
        return None;
    };
    let mut used: HashSet<String> = HashSet::with_capacity(raw.len());
    let mut next_suffix: HashMap<String, usize> = HashMap::new();
    let mut out = Vec::with_capacity(raw.len());
    for (label, value, detail) in raw {
        let unique = if used.insert(label.clone()) {
            label
        } else {
            let n = next_suffix.entry(label.clone()).or_insert(2);
            loop {
                let candidate = format!("{label} ({n})");
                *n += 1;
                if used.insert(candidate.clone()) {
                    break candidate;
                }
            }
        };
        out.push((unique, value, detail));
    }
    Some(out)
}

fn property_kind_with_details(
    property: &Value,
) -> Option<(Kind, Vec<(String, Value, Option<String>)>)> {
    match property["type"].as_str()? {
        "string" => {
            let one_of = non_null(property, "oneOf");
            let listed = non_null(property, "enum");
            if one_of.is_some() || listed.is_some() {
                let rich = extract_choices(one_of, listed, &property["enumNames"])?;
                let choices = rich.iter().map(|(l, v, _)| (l.clone(), v.clone())).collect();
                Some((
                    Kind::Choice {
                        choices,
                        multi: false,
                        write_in_key: None,
                        min_items: None,
                        max_items: None,
                    },
                    rich,
                ))
            } else {
                Some((Kind::Text(parse_text_bounds(property)?), Vec::new()))
            }
        }
        "array" => {
            let min_items = opt_usize(property, "minItems")?;
            let max_items = opt_usize(property, "maxItems")?;
            if let (Some(lo), Some(hi)) = (min_items, max_items)
                && lo > hi
            {
                return None;
            }
            let items = &property["items"];
            let titled = non_null(items, "anyOf").or_else(|| non_null(items, "oneOf"));
            let listed = non_null(items, "enum");
            let rich = extract_choices(titled, listed, &items["enumNames"])?;
            let choices = rich.iter().map(|(l, v, _)| (l.clone(), v.clone())).collect();
            Some((
                Kind::Choice { choices, multi: true, write_in_key: None, min_items, max_items },
                rich,
            ))
        }
        "boolean" => Some((Kind::Bool, Vec::new())),
        "number" => Some((
            Kind::Number { integer: false, bounds: parse_number_bounds(property)? },
            Vec::new(),
        )),
        "integer" => Some((
            Kind::Number { integer: true, bounds: parse_number_bounds(property)? },
            Vec::new(),
        )),
        _ => None,
    }
}

/// Parses an ACP `elicitation/create` request into a [`Form`] and normalized
/// `toolCall._meta.acpmux.question` items, or returns why it is unsupported.
fn parse_form(params: &Value) -> Result<(Form, Vec<Value>), &'static str> {
    if !params.is_object() {
        return Err("elicitation params must be an object");
    }
    match params.get("mode") {
        None | Some(Value::Null) => {}
        Some(Value::String(mode)) if mode == "form" => {}
        Some(_) => return Err("only form elicitation is supported"),
    }
    let schema = params
        .get("requestedSchema")
        .and_then(Value::as_object)
        .ok_or("requestedSchema must be an object")?;
    match schema.get("type") {
        None | Some(Value::Null) => {}
        Some(Value::String(kind)) if kind == "object" => {}
        Some(_) => return Err("requestedSchema type must be object"),
    }
    let message = text(&params["message"]);
    let empty_props = Map::new();
    let props = match schema.get("properties") {
        Some(Value::Object(map)) => map,
        Some(_) => return Err("requestedSchema properties must be an object"),
        None => &empty_props,
    };
    if props.len() > MAX_FIELDS * 2 {
        return Err("elicitation form has too many fields");
    }
    let required: HashSet<&str> = schema
        .get("required")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .filter_map(Value::as_str)
        .collect();
    let keys = ordered_keys(params, schema, props);

    // Pre-identify optional `<base>_other` write-in siblings paired with an
    // optional choice `<base>` property, regardless of key order. If `<base>`
    // itself is required, it must stay unpaired so a write-in cannot omit it.
    let mut paired_others: HashSet<String> = HashSet::new();
    for (key, prop) in props {
        if !required.contains(key.as_str()) && is_choice_shape(prop) {
            let sibling_key = format!("{key}_other");
            if let Some(sibling_prop) = props.get(&sibling_key)
                && is_write_in_sibling(sibling_prop, required.contains(sibling_key.as_str()))
            {
                paired_others.insert(sibling_key);
            }
        }
    }

    let item_count = props.len().saturating_sub(paired_others.len());
    if item_count > MAX_FIELDS {
        return Err("elicitation form has too many fields");
    }
    let single_item = item_count == 1;

    let mut fields: Vec<Field> = Vec::with_capacity(item_count);
    let mut items: Vec<Value> = Vec::with_capacity(item_count);
    let mut seen_ids: HashSet<String> = HashSet::with_capacity(item_count);

    for key in keys {
        if paired_others.contains(key) {
            continue;
        }
        let id = key.trim();
        if id.is_empty() {
            return Err("elicitation property key must not be empty");
        }
        if !seen_ids.insert(id.to_owned()) {
            return Err("elicitation property keys must be unique");
        }
        let Some(prop) = props.get(key) else {
            continue;
        };
        let (mut kind, rich_choices) =
            property_kind_with_details(prop).ok_or("unsupported elicitation property schema")?;
        let is_required = required.contains(key);

        // Pair Antigravity's `q<n>` choice field with its optional `q<n>_other`
        // write-in sibling so one question renders as one card item with Other.
        let mut paired_write_in = false;
        if let Kind::Choice { write_in_key, .. } = &mut kind {
            let sibling_key = format!("{key}_other");
            if paired_others.contains(&sibling_key) {
                *write_in_key = Some(sibling_key);
                paired_write_in = true;
            }
        }

        let is_standalone_write_in =
            matches!(kind, Kind::Text(_)) && matches!(numbered_key(key), Some((_, true)));
        let effective_required = is_required || paired_write_in || is_standalone_write_in;

        // Generic optional text fields cannot distinguish typed "No answer"
        // from leaving the field out (same rule as `claude_stdio/elicitation.rs`).
        if matches!(kind, Kind::Text(_)) && !effective_required {
            return Err("optional text field in elicitation is not supported");
        }
        if let Kind::Choice { choices, .. } = &kind
            && !effective_required
            && choices.iter().any(|(label, _)| label == NO_ANSWER)
        {
            return Err("optional choice field conflicts with No answer sentinel");
        }

        let prompt = if is_standalone_write_in {
            standalone_write_in_prompt(prop, message.as_deref(), id)
        } else {
            text(&prop["title"])
                .or_else(|| text(&prop["description"]))
                .or_else(|| if single_item { message.clone() } else { None })
                .unwrap_or_else(|| id.to_owned())
        };

        let mut options: Vec<Value> = match &kind {
            Kind::Choice { .. } => rich_choices
                .iter()
                .map(|(label, _, detail)| {
                    let mut option = json!({"id": label, "label": label});
                    if let Some(detail) = detail {
                        option.set("detail", json!(detail));
                    }
                    option
                })
                .collect(),
            Kind::Bool => {
                vec![json!({"id": "Yes", "label": "Yes"}), json!({"id": "No", "label": "No"})]
            }
            Kind::Text(_) | Kind::Number { .. } => Vec::new(),
        };
        if !effective_required && !matches!(kind, Kind::Text(_)) {
            options.push(json!({"id": NO_ANSWER, "label": NO_ANSWER}));
        }

        let allows_other = paired_write_in || matches!(kind, Kind::Text(_) | Kind::Number { .. });
        let multi = matches!(kind, Kind::Choice { multi: true, .. });
        let mut item = json!({
            "id": id,
            "prompt": prompt,
            "options": options,
            "multiSelect": multi,
            "allowsOther": allows_other,
        });
        if matches!(kind, Kind::Number { .. }) {
            item.set("input", json!("number"));
        }
        items.push(item);
        fields.push(Field {
            id: id.to_owned(),
            key: key.to_owned(),
            kind,
            required: effective_required,
        });
    }

    if fields.is_empty() {
        let prompt = message.ok_or("empty elicitation form requires a message")?;
        items.push(json!({
            "id": "confirm",
            "prompt": prompt,
            "options": [{"id": "Accept", "label": "Accept"}],
            "multiSelect": false,
            "allowsOther": false,
        }));
    }

    Ok((Form { fields }, items))
}

fn agent_label(session: &Session) -> String {
    let (family, harness) = session.read_meta(|m| (m.family.clone(), m.harness.clone()));
    match family.as_deref().unwrap_or(harness.as_str()) {
        "antigravity" => "Antigravity".to_owned(),
        "claude" => "Claude Code".to_owned(),
        "codex" => "Codex".to_owned(),
        "cursor" => "Cursor".to_owned(),
        "gemini" => "Gemini".to_owned(),
        "opencode" => "OpenCode".to_owned(),
        "grok" => "Grok".to_owned(),
        other if !other.is_empty() => other.to_owned(),
        _ => "Agent".to_owned(),
    }
}

fn permission_request(params: &Value, items: Vec<Value>, agent: &str) -> Value {
    let title = text(&params["message"])
        .or_else(|| items.first().and_then(|i| text(&i["prompt"])))
        .unwrap_or_else(|| "Question".to_owned());
    let tool_call_id = params["toolCallId"]
        .as_str()
        .filter(|s| !s.trim().is_empty())
        .unwrap_or("elicitation/create");
    json!({
        "toolCall": {
            "toolCallId": tool_call_id,
            "title": title,
            "kind": "other",
            "status": "pending",
            "rawInput": {
                "message": params["message"],
                "schema": params["requestedSchema"],
            },
            "_meta": {
                "acpmux": {
                    "question": {
                        "harness": "codex",
                        "agent": agent,
                        "items": items,
                    }
                }
            },
        },
        "options": [
            {"optionId": ANSWER, "name": "Submit", "kind": "allow_once"},
            {"optionId": DECLINE, "name": "Skip", "kind": "reject_once"},
        ],
    })
}

/// Converts the permission outcome back into an ACP `CreateElicitationResponse`.
fn reply(form: &Form, outcome: &Value) -> Value {
    let cancelled =
        outcome.pointer("/outcome/outcome").and_then(Value::as_str) == Some("cancelled");
    match outcome.pointer("/outcome/optionId").and_then(Value::as_str) {
        Some(ANSWER) if !cancelled => {
            let answers = outcome.pointer("/_meta/updatedInput/answers");
            match answers.and_then(|a| content(form, a)) {
                Some(content) => json!({"action": "accept", "content": content}),
                None => json!({"action": "cancel"}),
            }
        }
        Some(DECLINE) if !cancelled => json!({"action": "decline"}),
        _ => json!({"action": "cancel"}),
    }
}

fn content(form: &Form, answers: &Value) -> Option<Value> {
    if form.fields.is_empty() {
        let list = answers.get("confirm")?.get("answers")?.as_array()?;
        let entries: Vec<&str> = list.iter().filter_map(Value::as_str).map(str::trim).collect();
        return (entries.as_slice() == ["Accept"]).then(|| Value::Object(Map::new()));
    }
    let mut out = Map::new();
    for field in &form.fields {
        let list = answers.get(&field.id)?.get("answers")?.as_array()?;
        let entries: Vec<&str> =
            list.iter().filter_map(Value::as_str).filter(|s| !s.trim().is_empty()).collect();
        if entries.is_empty() {
            if field.required {
                return None;
            }
            continue;
        }
        match &field.kind {
            Kind::Choice { choices, multi, write_in_key, min_items, max_items } => {
                let mut matched: Vec<Value> = Vec::new();
                let mut seen_matched: HashSet<usize> = HashSet::new();
                let mut unmatched: Vec<&str> = Vec::new();
                for entry in entries {
                    let trimmed = entry.trim();
                    if let Some((idx, (_, val))) = choices
                        .iter()
                        .enumerate()
                        .find(|(_, (label, _))| label == entry || label == trimmed)
                    {
                        if seen_matched.insert(idx) {
                            matched.push(val.clone());
                        }
                    } else if !field.required && trimmed == NO_ANSWER {
                        // Sentinel that leaves an optional field omitted.
                    } else {
                        unmatched.push(entry);
                    }
                }
                if !*multi && matched.len() > 1 {
                    return None;
                }
                if !unmatched.is_empty() {
                    let Some(other_key) = write_in_key else {
                        return None;
                    };
                    if !*multi && !matched.is_empty() {
                        return None;
                    }
                    out.insert(other_key.clone(), json!(unmatched.join(", ")));
                }
                if !matched.is_empty() {
                    if *multi {
                        if min_items.is_some_and(|lo| matched.len() < lo)
                            || max_items.is_some_and(|hi| matched.len() > hi)
                        {
                            return None;
                        }
                        out.insert(field.key.clone(), Value::Array(matched));
                    } else {
                        out.insert(field.key.clone(), matched.into_iter().next()?);
                    }
                } else if unmatched.is_empty() && field.required {
                    return None;
                }
            }
            Kind::Bool => {
                let [entry] = entries.as_slice() else {
                    return None;
                };
                match entry.trim() {
                    "Yes" => {
                        out.insert(field.key.clone(), json!(true));
                    }
                    "No" => {
                        out.insert(field.key.clone(), json!(false));
                    }
                    NO_ANSWER if !field.required => {}
                    _ => return None,
                }
            }
            Kind::Text(bounds) => {
                let [entry] = entries.as_slice() else {
                    return None;
                };
                let char_len = entry.chars().count();
                if bounds.min_len.is_some_and(|lo| char_len < lo)
                    || bounds.max_len.is_some_and(|hi| char_len > hi)
                {
                    return None;
                }
                if let Some(pat) = &bounds.pattern
                    && !pat.regex.is_match(entry)
                {
                    return None;
                }
                out.insert(field.key.clone(), json!(entry));
            }
            Kind::Number { integer, bounds } => {
                let [entry] = entries.as_slice() else {
                    return None;
                };
                let trimmed = entry.trim();
                if !field.required && trimmed == NO_ANSWER {
                    continue;
                }
                let num = if *integer {
                    let val = trimmed.parse::<i64>().ok()?;
                    if let Some(lo) = bounds.min_int {
                        if val < lo {
                            return None;
                        }
                    } else if bounds.min.is_some_and(|lo| (val as f64) < lo) {
                        return None;
                    }
                    if let Some(hi) = bounds.max_int {
                        if val > hi {
                            return None;
                        }
                    } else if bounds.max.is_some_and(|hi| (val as f64) > hi) {
                        return None;
                    }
                    Value::from(val)
                } else {
                    let val = exact_number(trimmed)?;
                    let f = val.as_f64()?;
                    if bounds.min.is_some_and(|lo| f < lo) || bounds.max.is_some_and(|hi| f > hi) {
                        return None;
                    }
                    val
                };
                out.insert(field.key.clone(), num);
            }
        }
    }
    Some(Value::Object(out))
}

fn exact_number(answer: &str) -> Option<Value> {
    if let Ok(integer) = answer.parse::<i64>() {
        return Some(Value::from(integer));
    }
    let digits = |s: &str| s.bytes().all(|b| b.is_ascii_digit());
    let unsigned = answer.strip_prefix('-').unwrap_or(answer);
    let (whole, fraction) = unsigned.split_once('.').unwrap_or((unsigned, ""));
    if whole.is_empty() || !digits(whole) || !digits(fraction) {
        return None;
    }
    let value = answer.parse::<f64>().ok().filter(|v| v.is_finite())?;
    (decimal(answer) == decimal(&value.to_string()))
        .then(|| serde_json::Number::from_f64(value).map(Value::Number))
        .flatten()
}

fn decimal(text: &str) -> String {
    let (negative, unsigned) = match text.strip_prefix('-') {
        Some(rest) => (true, rest),
        None => (false, text),
    };
    let (whole, fraction) = unsigned.split_once('.').unwrap_or((unsigned, ""));
    let whole = match whole.trim_start_matches('0') {
        "" => "0",
        w => w,
    };
    let fraction = fraction.trim_end_matches('0');
    let sign = if negative && (whole != "0" || !fraction.is_empty()) { "-" } else { "" };
    if fraction.is_empty() { format!("{sign}{whole}") } else { format!("{sign}{whole}.{fraction}") }
}

impl Hub {
    /// Handles an agent's ACP `elicitation/create` request through the normal
    /// permission question path and responds with a `CreateElicitationResponse`.
    pub(super) async fn handle_elicitation_create(
        self: &Arc<Self>,
        session: &Arc<Session>,
        params: Value,
        epoch: u64,
        turn_id: Option<String>,
        agent_request_id: Option<&Id>,
        agent_host_incarnation: Option<&str>,
    ) -> Result<Value, RpcError> {
        let (form, items) = parse_form(&params).map_err(RpcError::invalid_params)?;
        let agent = agent_label(session);
        let mut request = permission_request(&params, items, &agent);
        request.set("sessionId", json!(session.read_meta(|m| m.agent_session_id.clone())));
        let outcome = self
            .handle_permission_for(
                session,
                request,
                epoch,
                turn_id,
                agent_request_id,
                agent_host_incarnation,
                None,
            )
            .await;
        Ok(reply(&form, &outcome))
    }

    /// Recovers an adopted host's `elicitation/create` that was already logged
    /// as a permission before daemon restart (`hub/hosts.rs`). A withdrawn or
    /// decided elicitation answers the agent directly without re-asking; a
    /// pending one reissues under the same `permission_id` and translates the
    /// settled outcome back to ACP `CreateElicitationResponse`.
    #[allow(clippy::too_many_arguments)]
    pub(super) async fn recover_elicitation(
        self: &Arc<Self>,
        session: &Arc<Session>,
        child: &Arc<ChildAgent>,
        agent_request_id: Id,
        params: Value,
        permission_id: String,
        mut request: Value,
        decided: Option<Value>,
        incarnation: &str,
        floored: bool,
        log_cancel: bool,
    ) {
        if floored {
            let _ = child.respond(agent_request_id.clone(), Ok(json!({"action": "cancel"}))).await;
            self.finish_agent_request(session, &agent_request_id, Some(incarnation));
            return;
        }
        let form = match parse_form(&params) {
            Ok((form, _)) => form,
            Err(why) => {
                let _ = child
                    .respond(agent_request_id.clone(), Err(RpcError::invalid_params(why)))
                    .await;
                self.finish_agent_request(session, &agent_request_id, Some(incarnation));
                return;
            }
        };
        if let Some(outcome) = decided {
            if log_cancel {
                self.append(
                    session,
                    "mux",
                    "permission_decision",
                    json!({"permissionId": permission_id, "outcome": outcome.clone()}),
                );
            }
            let answer = reply(&form, &super::hosts::permission_answer(outcome));
            let _ = child.respond(agent_request_id.clone(), Ok(answer)).await;
            self.finish_agent_request(session, &agent_request_id, Some(incarnation));
            return;
        }

        super::questions::normalize(&mut request, Self::preview_format(session));
        self.stamp_permission_display(session, &mut request);
        let (tx, rx) = oneshot::channel();
        let decision_nonce = super::person::new_nonce();
        let key =
            super::permission_groups::AgentRequestKey::new(Some(incarnation), &agent_request_id);
        let admitted = {
            let mut state = session.permissions.lock().unwrap_or_else(|e| e.into_inner());
            if state.cancelled_requests.remove(&key) {
                false
            } else {
                state.pending.insert(
                    permission_id.clone(),
                    PendingPermission {
                        ancestor_may_answer: false,
                        request: request.clone(),
                        reply: tx,
                        decision_nonce: decision_nonce.clone(),
                        prev_status: SessionStatus::Waiting,
                        agent_request: Some(agent_request_id.clone()),
                        agent_host_incarnation: Some(incarnation.to_owned()),
                    },
                );
                true
            }
        };
        if !admitted {
            self.append(
                session,
                "mux",
                "permission_decision",
                json!({"permissionId": permission_id, "outcome": {"outcome": "cancelled"}}),
            );
            let _ = child.respond(agent_request_id.clone(), Ok(json!({"action": "cancel"}))).await;
            self.finish_agent_request(session, &agent_request_id, Some(incarnation));
            return;
        }
        self.append(
            session,
            "mux",
            "permission_reissued",
            json!({
                "permissionId": permission_id,
                "decisionNonce": decision_nonce,
                "personInstance": self.person.instance(),
                "request": request.clone(),
                "agentRequestId": agent_request_id.clone(),
            }),
        );
        self.set_waiting(session, super::wait_reason_of_request(&request));
        self.refresh_parent_asks_below(session);
        let hub = self.clone();
        let s = session.clone();
        let c = child.clone();
        let incarnation = incarnation.to_owned();
        // Owned by the hub's scope (check-spawn-owner): a wait for the person's answer, so the
        // hub's close drops it, and the next start recovers the still-pending elicitation again.
        self.scope.spawn_until_cancelled("elicitation-recovered-answer", async move {
            let mut outcome = rx.await.unwrap_or_else(|_| json!({"outcome": "cancelled"}));
            let answered_by =
                outcome.as_object_mut().and_then(|o| o.remove(super::person::ANSWERED_BY_SLOT));
            let mut decision = json!({"permissionId": permission_id, "outcome": outcome.clone()});
            if let Some(by) = answered_by {
                decision.set("answeredBy", by);
            }
            hub.append(&s, "mux", "permission_decision", decision);
            {
                let state = s.permissions.lock().unwrap_or_else(|e| e.into_inner());
                hub.settle_after_ask(&s, &state, || {
                    if s.turn().is_some() {
                        super::NotWaiting::Running
                    } else {
                        super::NotWaiting::Ready
                    }
                });
            }
            let answer = reply(&form, &super::hosts::permission_answer(outcome));
            let _ = c.respond(agent_request_id.clone(), Ok(answer)).await;
            hub.finish_agent_request(&s, &agent_request_id, Some(&incarnation));
        });
    }
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "elicitation_tests.rs"]
mod tests;
