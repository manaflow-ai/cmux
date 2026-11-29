//! cmux-tui/spec/window-rules-ops.json against the ops it describes. CmuxNextWindowRules' Swift front is generated
//! from that spec at build time (WindowRulesFrontPlugin), so the spec is the Swift's view of each `window_*` op.
//! Every op is called through the C ABI with a request built from its params (or its `sample`), and its reply must
//! carry every non-optional field the spec declares, in the declared type, with enum values among the declared
//! cases: a Rust change that renames, drops or retypes a field the Swift decodes fails here, not in the app.

use cmux_layout_reducer_ffi::{OK, cmux_layout_reducer_json};
use serde_json::{Map, Value, json};
use std::ffi::CString;

const SPEC: &str = include_str!("../../../spec/window-rules-ops.json");

fn call(operation: &str, request: &Value) -> (i32, Value) {
    let operation = CString::new(operation).unwrap();
    let request = serde_json::to_vec(request).unwrap();
    let mut output = vec![0u8; 1 << 16];
    let mut len = 0usize;
    let code = unsafe {
        cmux_layout_reducer_json(
            request.as_ptr(),
            request.len(),
            operation.as_ptr(),
            output.as_mut_ptr(),
            output.len(),
            &mut len,
        )
    };
    let body =
        if code == OK { serde_json::from_slice(&output[..len]).unwrap() } else { Value::Null };
    (code, body)
}

/// A field or param entry: (name, type, opts).
fn entry(value: &Value) -> (&str, &str, &Value) {
    let parts = value.as_array().expect("a field is an array");
    (parts[0].as_str().unwrap(), parts[1].as_str().unwrap(), parts.get(2).unwrap_or(&Value::Null))
}

/// A param's wire key: its `wire`, else the last word of its name.
fn wire<'a>(name: &'a str, opts: &'a Value) -> &'a str {
    opts.get("wire").and_then(Value::as_str).unwrap_or_else(|| name.rsplit(' ').next().unwrap())
}

/// The key of a `[K: V]` type at the top level of BODY, if it is one.
fn split_dict(body: &str) -> Option<(&str, &str)> {
    let mut depth = 0i32;
    for (at, character) in body.char_indices() {
        match character {
            '[' => depth += 1,
            ']' => depth -= 1,
            ':' if depth == 0 => return Some((body[..at].trim(), body[at + 1..].trim())),
            _ => {}
        }
    }
    None
}

struct Spec {
    types: Map<String, Value>,
}

impl Spec {
    fn sample(&self, kind: &str) -> Value {
        let kind = kind.trim();
        if kind.ends_with('?') {
            return Value::Null;
        }
        if let Some(body) = kind.strip_prefix('[').and_then(|rest| rest.strip_suffix(']')) {
            return if split_dict(body).is_some() { json!({}) } else { json!([]) };
        }
        match kind {
            "String" => json!("a"),
            "Int" | "UInt64" => json!(1),
            "Double" => json!(1.0),
            "Bool" => json!(false),
            name => {
                let decl = &self.types[name];
                if let Some(sample) = decl.get("sample") {
                    return sample.clone();
                }
                if let Some(cases) = decl.get("cases") {
                    return json!(case_name(&cases[0]));
                }
                let mut object = Map::new();
                for field in decl["fields"].as_array().unwrap() {
                    let (name, kind, opts) = entry(field);
                    object.insert(wire(name, opts).to_owned(), self.sample(kind));
                }
                Value::Object(object)
            }
        }
    }

    /// The problems of VALUE read as KIND, at PATH.
    fn check(&self, kind: &str, value: Option<&Value>, path: &str, problems: &mut Vec<String>) {
        let kind = kind.trim();
        if let Some(inner) = kind.strip_suffix('?') {
            if !matches!(value, None | Some(Value::Null)) {
                self.check(inner, value, path, problems);
            }
            return;
        }
        let Some(value) = value.filter(|value| !value.is_null()) else {
            problems.push(format!("{path}: missing {kind}"));
            return;
        };
        if let Some(body) = kind.strip_prefix('[').and_then(|rest| rest.strip_suffix(']')) {
            match (split_dict(body), value) {
                (Some((_, item)), Value::Object(object)) => {
                    for (key, value) in object {
                        self.check(item, Some(value), &format!("{path}.{key}"), problems);
                    }
                }
                (None, Value::Array(items)) => {
                    for (at, value) in items.iter().enumerate() {
                        self.check(body, Some(value), &format!("{path}[{at}]"), problems);
                    }
                }
                _ => problems.push(format!("{path}: {value} is not {kind}")),
            }
            return;
        }
        let fits = match kind {
            "String" => value.is_string(),
            "Int" => value.is_i64() || value.is_u64(),
            "UInt64" => value.is_u64(),
            "Double" => value.is_number(),
            "Bool" => value.is_boolean(),
            name => {
                let decl = &self.types[name];
                if let Some(cases) = decl.get("cases") {
                    cases
                        .as_array()
                        .unwrap()
                        .iter()
                        .any(|case| Some(case_name(case)) == value.as_str())
                } else if let Value::Object(object) = value {
                    self.check_fields(decl["fields"].as_array().unwrap(), object, path, problems);
                    true
                } else {
                    false
                }
            }
        };
        if !fits {
            problems.push(format!("{path}: {value} is not {kind}"));
        }
    }

    fn check_fields(
        &self,
        fields: &[Value],
        object: &Map<String, Value>,
        path: &str,
        problems: &mut Vec<String>,
    ) {
        for field in fields {
            let (name, kind, opts) = entry(field);
            let key = wire(name, opts);
            self.check(kind, object.get(key), &format!("{path}.{key}"), problems);
        }
    }
}

/// A case's value on the wire: its `wire` when it has one, else its name.
fn case_name(case: &Value) -> &str {
    case.as_str().or_else(|| case[2]["wire"].as_str()).or_else(|| case[0].as_str()).unwrap()
}

#[test]
fn every_spec_op_answers_what_the_swift_front_decodes() {
    let spec: Value = serde_json::from_str(SPEC).unwrap();
    let reader = Spec { types: spec["types"].as_object().unwrap().clone() };
    let mut problems = Vec::new();
    for (op, decl) in spec["ops"].as_object().unwrap() {
        let params = decl.get("params").and_then(Value::as_array).cloned().unwrap_or_default();
        let request = if let Some(sample) = decl.get("sample") {
            sample.clone()
        } else if decl.get("request").and_then(Value::as_str) == Some("whole") {
            reader.sample(entry(&params[0]).1)
        } else {
            let mut object = Map::new();
            for param in &params {
                let (name, kind, opts) = entry(param);
                object.insert(wire(name, opts).to_owned(), reader.sample(kind));
            }
            Value::Object(object)
        };
        let (code, body) = call(op, &request);
        if code != OK {
            problems.push(format!("{op}: code {code} for {request}"));
            continue;
        }
        let Value::Object(reply) = &body else {
            problems.push(format!("{op}: reply {body} is not an object"));
            continue;
        };
        match &decl["reply"] {
            Value::String(name) => reader.check(name, Some(&body), op, &mut problems),
            Value::Object(fields) => {
                let fields: Vec<Value> =
                    fields.iter().map(|(name, kind)| json!([name, kind])).collect();
                reader.check_fields(&fields, reply, op, &mut problems);
            }
            other => problems.push(format!("{op}: reply {other} is neither a type nor fields")),
        }
    }
    assert!(problems.is_empty(), "the spec and the ops disagree:\n{}", problems.join("\n"));
}

#[test]
fn a_reply_missing_a_declared_field_is_a_problem() {
    let spec: Value = serde_json::from_str(SPEC).unwrap();
    let reader = Spec { types: spec["types"].as_object().unwrap().clone() };
    let mut problems = Vec::new();
    reader.check("SplitPlan", Some(&json!({"edge": "right"})), "SplitPlan", &mut problems);
    assert!(
        problems.iter().any(|problem| problem == "SplitPlan.do: missing String"),
        "{problems:?}"
    );
    problems.clear();
    reader.check("Refusal", Some(&json!("loud")), "refusal", &mut problems);
    assert_eq!(problems, ["refusal: \"loud\" is not Refusal"]);
}
