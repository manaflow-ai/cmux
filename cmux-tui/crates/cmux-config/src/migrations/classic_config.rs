//! Plan the confirmed Classic merge before writing anything. A missing
//! section is not itself writable: the owner validates each setting.
use serde_json::{Value, json};

use crate::app_ops::keymap;
use crate::schema::Schema;
use crate::value::{value_at, with_value};

type Addition = (Vec<String>, Value);

pub(crate) fn additions(
    classic: &Value,
    next: &Value,
    terminal_points: Option<f64>,
    chrome_points: Option<f64>,
    preference: Option<&Value>,
) -> Vec<Addition> {
    let mut source = classic.clone();
    // Translate before set_unset so a retired key can't reject the batch
    // and a renamed setting never replaces an explicit NEXT choice.
    for (path, value) in super::classic::rename_edits(classic) {
        if let Some(value) = value {
            source = with_value(&source, value, &path);
        } else if let Some(object) = source.as_object_mut() {
            super::take(object, &path);
        }
    }
    let (mut source, _) = super::migrate(&source);
    let percent = value_at(classic, &["app", "globalFontMagnification"]).or(preference);
    if let Some(scale) = percent.and_then(magnification) {
        // The terminal base is Ghostty's resolved size after the snapshot
        // loaded (including includes). Text Size follows the active density.
        if let Some(base) = terminal_points {
            let points = ((base * scale * 100.0).round() / 100.0).clamp(4.0, 96.0);
            source = with_value(
                &source,
                json!(points),
                &super::classic::owned(&["terminal", "fontSize"]),
            );
        }
        if let Some(base) = chrome_points {
            let points = (base * scale).round().clamp(10.0, 20.0);
            source = with_value(
                &source,
                json!(points),
                &super::classic::owned(&["appearance", "metrics", "chromeFontSize"]),
            );
        }
    }
    // An old flat shortcut and a binding with the same id are one choice.
    let bound = keymap::bindings(&next["shortcuts"]);
    if let Some(keys) = source.get_mut("shortcuts").and_then(Value::as_object_mut) {
        keys.retain(|id, _| !bound.contains_key(id));
        if let Some(bindings) = keys.get_mut("bindings").and_then(Value::as_object_mut) {
            bindings.retain(|id, _| !bound.contains_key(id));
        }
    }
    let mut edits = Vec::new();
    missing(&source, Some(next), &mut Vec::new(), &mut edits);
    edits
}

fn magnification(value: &Value) -> Option<f64> {
    let percent = value.as_f64().or_else(|| value.as_str()?.parse::<f64>().ok())?;
    ((50.0..=200.0).contains(&percent) && percent != 100.0).then_some(percent / 100.0)
}

fn missing(
    source: &Value,
    next: Option<&Value>,
    path: &mut Vec<String>,
    edits: &mut Vec<Addition>,
) {
    if next.is_some_and(|value| !value.is_object()) {
        return;
    }
    let schema = Schema::embedded();
    let binding = matches!(path.as_slice(), [s, b, _] if s == "shortcuts" && b == "bindings");
    if schema.row_at(path).is_some() || binding || !source.is_object() {
        if next.is_none() {
            edits.push((path.clone(), source.clone()));
        }
        return;
    }
    if let Some(children) = source.as_object() {
        for (key, child) in children {
            path.push(key.clone());
            missing(child, next.and_then(|value| value.get(key)), path, edits);
            path.pop();
        }
    }
}
