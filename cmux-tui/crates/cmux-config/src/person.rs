//! The security settings ([`crate::schema::Row::needs_person`]) in a settings file's text, for a writer that
//! puts a whole file or many keys in place and has no proof of the person: a restore of an earlier
//! file, an import of another build's.

use serde_json::Value;

use crate::jsonc::{self, JsoncError};
use crate::schema::Schema;
use crate::value::{canonical, is_empty_object, value_at};

/// Each value in `root` that is a security setting, or an object that takes the place of one: its path
/// (in the spelling the file has) and the value.
pub fn settings(root: &Value) -> Vec<(Vec<String>, Value)> {
    let mut found = Vec::new();
    walk(Schema::embedded(), root, &mut Vec::new(), &mut found);
    found
}

fn walk(
    schema: &Schema,
    value: &Value,
    path: &mut Vec<String>,
    found: &mut Vec<(Vec<String>, Value)>,
) {
    match value {
        Value::Object(members)
            if path.is_empty() || (!members.is_empty() && schema.row_at(path).is_none()) =>
        {
            for (name, child) in members {
                path.push(name.clone());
                walk(schema, child, path, found);
                path.pop();
            }
        }
        _ if schema.person_row(path).is_some() => found.push((path.clone(), value.clone())),
        _ => {}
    }
}

/// What [`keep_settings`] made of a text.
#[derive(Debug, PartialEq, Eq)]
pub enum Kept {
    /// The text with exactly the security settings asked for.
    Text(String),
    /// No edit gives that: the paths of the security settings that would come out otherwise.
    Stuck(Vec<Vec<String>>),
}

/// `then`, the settings file about to take the place of `now`, with the security settings `now` has:
/// [`Kept::Stuck`] when no edit of `then` gives that. A security setting that a later member of the same name
/// replaces is one too: it counts again once the later one is gone. An empty `now` leaves none.
pub fn keep_settings(now: &Value, then: &str) -> Result<Kept, JsoncError> {
    let same = |a: &Value, b: &Value| canonical(a.clone()) == canonical(b.clone());
    let keeps = settings(now);
    let mut text = if then.trim().is_empty() { "{}\n".to_owned() } else { then.to_owned() };
    for (path, value) in settings(&jsonc::parse(&text)?) {
        if !keeps.iter().any(|(kept, own)| *kept == path && same(own, &value)) {
            text = remove(text, &path)?;
        }
    }
    for (path, value) in &keeps {
        if !value_at(&jsonc::parse(&text)?, path).is_some_and(|there| same(there, value)) {
            text = jsonc::set(&text, path, value)?;
        }
    }
    let after = settings(&jsonc::parse(&text)?);
    let within = |all: &[(Vec<String>, Value)], (path, value): &(Vec<String>, Value)| {
        all.iter().any(|(there, own)| there == path && same(own, value))
    };
    let mut stuck: Vec<Vec<String>> = (keeps.iter().filter(|kept| !within(&after, kept)))
        .chain(after.iter().filter(|there| !within(&keeps, there)))
        .map(|(path, _)| path.clone())
        .collect();
    let mut hidden = Vec::new();
    for (mut path, value) in jsonc::replaced(&text)? {
        walk(Schema::embedded(), &value, &mut path, &mut hidden);
    }
    stuck.extend(hidden.into_iter().map(|(path, _)| path));
    stuck.sort();
    stuck.dedup();
    Ok(if stuck.is_empty() { Kept::Text(text) } else { Kept::Stuck(stuck) })
}

/// `text` without the member at `path` and the objects that are empty without it.
fn remove(text: String, path: &[String]) -> Result<String, JsoncError> {
    let mut text = jsonc::remove(&text, path)?;
    let mut parent = path;
    while let Some((_, above)) = parent.split_last()
        && !above.is_empty()
        && is_empty_object(value_at(&jsonc::parse(&text)?, above))
    {
        text = jsonc::remove(&text, above)?;
        parent = above;
    }
    Ok(text)
}
