//! `NativePopupModel.decode(_:)` and `isValid` (NativePopupModel+Validation.swift): the host
//! rejects malformed identities, geometry and recursive control descriptions. Each check names
//! the first rule it fails, so a refusal is legible; the yes/no answer is Swift's.

use super::super::popup::RowKind;
use super::protocol::{Model, Row};
use serde_json::Value;
use std::collections::HashSet;
use unicode_segmentation::UnicodeSegmentation;

/// `Number.MAX_SAFE_INTEGER + 1`: an edit sequence stays below it (the page's numbers are doubles).
pub const EDIT_SEQUENCE_END: i64 = 9_007_199_254_740_991;

/// Swift's `String.count`: grapheme clusters, not bytes or scalars.
pub fn swift_count(text: &str) -> usize {
    text.graphemes(true).count()
}

/// `NativePopupModel.decode(_:)` (Validation.swift:5): the wire JSON as a model, or `None` when it
/// does not decode or is not valid.
pub fn decode(params: &Value) -> Option<Model> {
    if !params.is_object() {
        return None;
    }
    let model: Model = serde::Deserialize::deserialize(params).ok()?;
    is_valid(&model).then_some(model)
}

/// `isValid` (Validation.swift:14).
pub fn is_valid(model: &Model) -> bool {
    validate(model).is_ok()
}

fn edit_sequence_ok(sequence: Option<i64>) -> bool {
    sequence.is_none_or(|s| (0..EDIT_SEQUENCE_END).contains(&s))
}

fn check(ok: bool, rule: &'static str) -> Result<(), &'static str> {
    if ok { Ok(()) } else { Err(rule) }
}

/// The first rule `model` breaks (Validation.swift:14-44), else `Ok`.
pub fn validate(model: &Model) -> Result<(), &'static str> {
    check(model.schema_version == 1, "schemaVersion")?;
    check(!model.id.is_empty() && swift_count(&model.id) <= 128, "id")?;
    check(model.revision >= 0, "revision")?;
    check(model.width.is_finite() && model.width >= 120.0 && model.width <= 1200.0, "width")?;
    // Bounded so the host's anchor width/height and zoom scaling stay finite in AppKit.
    let a = model.anchor;
    check(
        [a.left, a.top, a.right, a.bottom].iter().all(|v| v.is_finite() && v.abs() <= 1_000_000.0),
        "anchor",
    )?;
    check(a.right >= a.left && a.bottom >= a.top, "anchor")?;
    let mut identifiers: HashSet<String> = HashSet::new();
    if let Some(search) = &model.search {
        check(!search.id.is_empty() && swift_count(&search.value) <= 100_000, "search")?;
        check(edit_sequence_ok(search.edit_sequence), "search.editSequence")?;
        identifiers.insert(search.id.clone());
    }
    check(
        model.rail_width.is_none_or(|w| w.is_finite() && w >= 40.0 && w <= model.width / 2.0),
        "railWidth",
    )?;
    if let Some(columns) = &model.columns {
        // Columns replace the rail: a popup is one layout or the other.
        check(
            !columns.is_empty()
                && columns.len() <= 8
                && model.rail.is_none()
                && model.rail_placement.is_none(),
            "columns",
        )?;
        check(
            model.columns_height.is_none_or(|h| h.is_finite() && (40.0..=2000.0).contains(&h)),
            "columnsHeight",
        )?;
        let mut column_ids: HashSet<&str> = HashSet::new();
        for column in columns {
            check(
                !column.id.is_empty()
                    && swift_count(&column.id) <= 128
                    && column_ids.insert(&column.id)
                    && swift_count(&column.label) <= 200
                    && column.width.is_none_or(|w| w.is_finite() && w >= 24.0 && w <= model.width),
                "column",
            )?;
        }
        let fixed: f64 = columns.iter().filter_map(|c| c.width).sum();
        check(fixed <= model.width, "columns.width")?;
    } else if model.columns_height.is_some() {
        return Err("columnsHeight");
    }
    if let Some(accessory) = &model.search_accessory {
        // Only the columns layout draws the search row's accessory.
        check(
            model.search.is_some()
                && model.columns.is_some()
                && matches!(accessory.kind, RowKind::Submenu | RowKind::Action),
            "searchAccessory",
        )?;
    }
    let all: Vec<Row> = model.all_rows().into_iter().cloned().collect();
    validate_rows(&all, 0, &mut identifiers)
}

/// `validate(_:depth:identifiers:)` (Validation.swift:46-89).
fn validate_rows(
    rows: &[Row],
    depth: usize,
    identifiers: &mut HashSet<String>,
) -> Result<(), &'static str> {
    check(depth <= 16, "depth")?;
    check(rows.len() <= 1000, "rows.count")?;
    for row in rows {
        check(
            !row.id.is_empty()
                && swift_count(&row.id) <= 128
                && identifiers.insert(row.id.clone())
                && swift_count(&row.label) <= 10_000,
            "row.id",
        )?;
        check(
            row.mark.as_deref().is_none_or(|m| !m.is_empty() && swift_count(m) <= 128),
            "row.mark",
        )?;
        check(
            row.monogram.as_deref().is_none_or(|m| !m.is_empty() && swift_count(m) <= 8),
            "row.monogram",
        )?;
        check(
            row.side_label.as_deref().is_none_or(|l| swift_count(l) <= 200 && row.opens_children()),
            "row.sideLabel",
        )?;
        // A loading row is one that runs work: never a section, separator or text row.
        check(row.loading != Some(true) || !row.is_noninteractive(), "row.loading")?;
        check(
            edit_sequence_ok(row.edit_sequence)
                && (row.edit_sequence.is_none() || row.kind == RowKind::TextField),
            "row.editSequence",
        )?;
        if let Some(completion) = &row.completion {
            check(
                row.kind == RowKind::Action && swift_count(completion) <= 100_000,
                "row.completion",
            )?;
        }
        for action in row.actions.iter().flatten() {
            check(!action.id.is_empty() && identifiers.insert(action.id.clone()), "row.action")?;
        }
        if row.kind == RowKind::Slider {
            let (Some(minimum), Some(maximum)) = (row.minimum, row.maximum) else {
                return Err("slider.range");
            };
            let single_stop = row.slider.as_ref().is_some_and(|s| s.stops.len() == 1);
            check(
                minimum.is_finite()
                    && maximum.is_finite()
                    && (minimum < maximum || (single_stop && minimum == 0.0 && maximum == 0.0))
                    && row.step.is_none_or(|s| s.is_finite() && s > 0.0),
                "slider.range",
            )?;
            // A plain slider's value goes straight into NSSlider: it must be a finite number.
            if row.slider.is_none()
                && let Some(value) = &row.value
            {
                check(swift_double(value).is_some_and(f64::is_finite), "slider.value")?;
            }
        }
        if let Some(slider) = &row.slider {
            let values: Vec<&str> = slider.stops.iter().map(|s| s.value.as_str()).collect();
            let distinct: HashSet<&str> = values.iter().copied().collect();
            check(
                row.kind == RowKind::Slider
                    && !values.is_empty()
                    && values.len() <= 100
                    && values.iter().all(|v| !v.is_empty())
                    && distinct.len() == values.len()
                    && row.minimum == Some(0.0)
                    && row.maximum == Some(values.len().saturating_sub(1) as f64)
                    && row.step == Some(1.0),
                "slider.stops",
            )?;
            if let Some(value) = &row.value {
                let index = value.parse::<i64>().ok();
                check(
                    index.is_some_and(|i| usize::try_from(i).is_ok_and(|i| i < slider.stops.len())),
                    "slider.value",
                )?;
            }
        }
        if row.kind == RowKind::Choice {
            let options = row.options.as_deref().unwrap_or_default();
            let distinct: HashSet<&str> = options.iter().map(|o| o.id.as_str()).collect();
            check(!options.is_empty() && distinct.len() == options.len(), "choice.options")?;
        }
        if let Some(children) = &row.children {
            validate_rows(children, depth.saturating_add(1), identifiers)?;
        }
    }
    check(identifiers.len() <= 4000, "identifiers")
}

/// Swift's `Double(String)`: strtod over the whole text, no surrounding whitespace, hex floats
/// (`0x1p3`) included. `None` where Swift answers nil.
pub fn swift_double(text: &str) -> Option<f64> {
    if text.is_empty()
        || text.starts_with(char::is_whitespace)
        || text.ends_with(char::is_whitespace)
    {
        return None;
    }
    if let Ok(value) = text.parse::<f64>() {
        return Some(value);
    }
    hex_double(text)
}

/// A C99 hex float: `[+-]0x` digits, an optional `.` fraction and an optional `p` exponent.
fn hex_double(text: &str) -> Option<f64> {
    let (negative, rest) = match text.strip_prefix('-') {
        Some(rest) => (true, rest),
        None => (false, text.strip_prefix('+').unwrap_or(text)),
    };
    let rest = rest.strip_prefix("0x").or_else(|| rest.strip_prefix("0X"))?;
    let (mantissa, exponent) = match rest.split_once(['p', 'P']) {
        Some((mantissa, exponent)) => (mantissa, Some(exponent)),
        None => (rest, None),
    };
    let (whole, fraction) = mantissa.split_once('.').unwrap_or((mantissa, ""));
    if whole.is_empty() && fraction.is_empty() {
        return None;
    }
    let mut value = 0.0_f64;
    for c in whole.chars() {
        value = value * 16.0 + f64::from(c.to_digit(16)?);
    }
    let mut scale = 1.0 / 16.0;
    for c in fraction.chars() {
        value += f64::from(c.to_digit(16)?) * scale;
        scale /= 16.0;
    }
    if let Some(exponent) = exponent {
        let digits = exponent.strip_prefix(['+', '-']).unwrap_or(exponent);
        if digits.is_empty() || !digits.bytes().all(|b| b.is_ascii_digit()) {
            return None;
        }
        // An exponent past i32 saturates: the value is then 0 or infinite either way.
        let power = exponent.parse::<i32>().unwrap_or(if exponent.starts_with('-') {
            i32::MIN
        } else {
            i32::MAX
        });
        value *= 2.0_f64.powi(power);
    }
    Some(if negative { -value } else { value })
}
