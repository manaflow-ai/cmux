//! Merging IR fragments (app catalogs, cloud ops) into one IR, and checking
//! that a fragment has the IR's shape before it is merged.
//!
//! A fragment has the IR's top-level keys (all optional). Schemas may use
//! only the JSON Schema subset every generator supports (TS lane wire
//! decision 9): codegen refuses anything else, so the merge does too.

use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};
use std::fmt::Write as _;

use serde_json::{Map, Value};

use crate::router::within;

/// Keywords the generators compile.
pub const SUPPORTED_KEYWORDS: &[&str] = &[
    "type",
    "$ref",
    "properties",
    "required",
    "additionalProperties",
    "items",
    "enum",
    "const",
    "anyOf",
    "oneOf",
    "allOf",
    "minimum",
    "maximum",
    "exclusiveMinimum",
    "exclusiveMaximum",
    "minLength",
    "maxLength",
    "pattern",
    "minItems",
    "maxItems",
    "format",
    "x-cmux-secret",
];

/// Keywords generators ignore.
pub const ANNOTATION_KEYWORDS: &[&str] = &[
    "$schema",
    "$id",
    "$comment",
    "title",
    "description",
    "default",
    "examples",
    "deprecated",
    "readOnly",
    "writeOnly",
];

const TOP_LEVEL: &[&str] = &["version", "namespaces", "ops", "events", "interfaces", "types"];
const OP_KINDS: &[&str] = &["read", "mutation", "stream"];

/// Why a fragment cannot be merged; every problem found, not only the first.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct MergeError {
    pub problems: Vec<String>,
}

impl std::fmt::Display for MergeError {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter.write_str(&self.problems.join("; "))
    }
}

impl std::error::Error for MergeError {}

/// Checks a fragment before it is merged. The default is [`ShapeValidator`];
/// a loader may add its own rules (signatures, publisher checks) on top.
pub trait FragmentValidator {
    fn validate(&self, fragment: &Value) -> Result<(), Vec<String>>;
}

/// The IR shape rules.
#[derive(Debug, Clone, Copy, Default)]
pub struct ShapeValidator;

#[derive(Clone, Copy)]
enum SchemaPath<'a> {
    Root(&'a str),
    ListField { key: &'a str, index: usize, field: &'a str },
    TypeName(&'a str),
    Slash(&'a SchemaPath<'a>, &'a str),
    Index(&'a SchemaPath<'a>, usize),
}

impl SchemaPath<'_> {
    fn write_to(&self, out: &mut String) {
        match *self {
            Self::Root(s) => out.push_str(s),
            Self::ListField { key, index, field } => {
                let _ = write!(out, "{key}[{index}].{field}");
            }
            Self::TypeName(name) => {
                out.push_str("types.");
                out.push_str(name);
            }
            Self::Slash(parent, seg) => {
                parent.write_to(out);
                out.push('/');
                out.push_str(seg);
            }
            Self::Index(parent, idx) => {
                parent.write_to(out);
                let _ = write!(out, "/{idx}");
            }
        }
    }

    fn format_err(&self, msg: impl std::fmt::Display) -> String {
        let mut out = String::with_capacity(64);
        self.write_to(&mut out);
        let _ = write!(out, ": {msg}");
        out
    }
}

fn is_allowed_keyword(key: &str) -> bool {
    matches!(
        key,
        "type"
            | "$ref"
            | "properties"
            | "required"
            | "additionalProperties"
            | "items"
            | "enum"
            | "const"
            | "anyOf"
            | "oneOf"
            | "allOf"
            | "minimum"
            | "maximum"
            | "exclusiveMinimum"
            | "exclusiveMaximum"
            | "minLength"
            | "maxLength"
            | "pattern"
            | "minItems"
            | "maxItems"
            | "format"
            | "x-cmux-secret"
            | "$schema"
            | "$id"
            | "$comment"
            | "title"
            | "description"
            | "default"
            | "examples"
            | "deprecated"
            | "readOnly"
            | "writeOnly"
    )
}

fn schema_keywords_supported_path(schema: &Value, path: &SchemaPath<'_>) -> Result<(), String> {
    let Value::Object(map) = schema else {
        return if schema.is_boolean() {
            Ok(())
        } else {
            Err(path.format_err("a schema must be an object or a boolean"))
        };
    };
    for (key, value) in map {
        let key_str = key.as_str();
        let here = SchemaPath::Slash(path, key_str);
        if !is_allowed_keyword(key_str) {
            return Err(
                here.format_err(format_args!("keyword {key:?} is outside the supported subset"))
            );
        }
        match key_str {
            "$ref" => {
                let target =
                    value.as_str().and_then(|r| r.strip_prefix("#/types/")).unwrap_or_default();
                if !is_identifier(target) {
                    return Err(here.format_err("only #/types/<Name> refs are supported"));
                }
            }
            "properties" => {
                let properties =
                    value.as_object().ok_or_else(|| here.format_err("must be an object"))?;
                for (name, property) in properties {
                    let prop_path = SchemaPath::Slash(&here, name.as_str());
                    schema_keywords_supported_path(property, &prop_path)?;
                }
            }
            "items" | "additionalProperties" => schema_keywords_supported_path(value, &here)?,
            "allOf" if value.as_array().is_none_or(|branches| branches.len() != 1) => {
                return Err(here.format_err("only a single-schema allOf is supported"));
            }
            "x-cmux-secret" if !value.is_boolean() => {
                return Err(here.format_err("must be a boolean"));
            }
            "pattern" => {
                let pattern = value.as_str().ok_or_else(|| here.format_err("must be a string"))?;
                portable_pattern(pattern).map_err(|reason| here.format_err(reason))?;
            }
            "anyOf" | "oneOf" | "allOf" => {
                let branches = value
                    .as_array()
                    .filter(|b| !b.is_empty())
                    .ok_or_else(|| here.format_err("must be a non-empty array"))?;
                for (index, branch) in branches.iter().enumerate() {
                    let branch_path = SchemaPath::Index(&here, index);
                    schema_keywords_supported_path(branch, &branch_path)?;
                }
            }
            _ => {}
        }
    }
    Ok(())
}

/// Check that `schema` uses only supported keywords and `#/types/<Name>` refs.
pub fn schema_keywords_supported(schema: &Value, at: &str) -> Result<(), String> {
    schema_keywords_supported_path(schema, &SchemaPath::Root(at))
}

/// A regex inside the subset RE2 and ECMA-262 agree on (decision 19): no
/// lookaround, no backreferences, no named groups (their syntax differs).
pub fn portable_pattern(pattern: &str) -> Result<(), String> {
    let bytes = pattern.as_bytes();
    let mut index = 0;
    let mut in_class = false;
    while let Some(&byte) = bytes.get(index) {
        match byte {
            b'\\' => {
                match bytes.get(index.saturating_add(1)) {
                    Some(b'1'..=b'9') => return Err("backreferences are not portable".into()),
                    Some(b'k') => return Err("named backreferences are not portable".into()),
                    _ => {}
                }
                index = index.saturating_add(2);
                continue;
            }
            b'[' => in_class = true,
            b']' => in_class = false,
            b'(' if !in_class && bytes.get(index.saturating_add(1)) == Some(&b'?') => {
                let rest = bytes.get(index.saturating_add(2)..).unwrap_or_default();
                if rest.starts_with(b"=")
                    || rest.starts_with(b"!")
                    || rest.starts_with(b"<=")
                    || rest.starts_with(b"<!")
                {
                    return Err("lookaround is not portable".into());
                }
                if rest.starts_with(b"<") || rest.starts_with(b"P") || rest.starts_with(b"'") {
                    return Err("named groups are not portable".into());
                }
            }
            _ => {}
        }
        index = index.saturating_add(1);
    }
    Ok(())
}

fn is_identifier(name: &str) -> bool {
    let mut bytes = name.bytes();
    matches!(bytes.next(), Some(b'A'..=b'Z' | b'a'..=b'z' | b'_'))
        && bytes.all(|b| b.is_ascii_alphanumeric() || b == b'_')
}

/// The MCP tool name of an op: `.` and `-` become `_` (decision 21).
pub fn mcp_tool_name(op: &str) -> String {
    if op.is_ascii() {
        let mut out = Vec::with_capacity(op.len());
        for b in op.bytes() {
            out.push(if b == b'.' || b == b'-' { b'_' } else { b });
        }
        return String::from_utf8(out).unwrap_or_else(|_| op.replace(['.', '-'], "_"));
    }
    op.replace(['.', '-'], "_")
}

/// The longest MCP tool name.
pub const MAX_MCP_TOOL_NAME: usize = 48;

/// `^[a-z][a-z0-9-]*( [a-z][a-z0-9-]*){0,2}$`: one to three words.
pub fn valid_cli_path(path: &str) -> bool {
    let mut count = 0usize;
    for word in path.split(' ') {
        count = count.saturating_add(1);
        if count > 3
            || !word.as_bytes().first().is_some_and(u8::is_ascii_lowercase)
            || !word.bytes().all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-')
        {
            return false;
        }
    }
    true
}

/// Whether any schema reachable from `schema` (through `#/types/` refs)
/// carries `x-cmux-secret: true`.
pub fn secret_output(schema: &Value, types: &Map<String, Value>) -> bool {
    fn walk<'a>(
        value: &'a Value,
        types: &'a Map<String, Value>,
        seen: &mut Option<BTreeSet<&'a str>>,
    ) -> bool {
        match value {
            Value::Object(map) => {
                if map.get("x-cmux-secret") == Some(&Value::Bool(true)) {
                    return true;
                }
                if let Some(name) =
                    map.get("$ref").and_then(Value::as_str).and_then(|r| r.strip_prefix("#/types/"))
                {
                    let set = seen.get_or_insert_with(BTreeSet::new);
                    if set.insert(name)
                        && types.get(name).is_some_and(|target| walk(target, types, seen))
                    {
                        return true;
                    }
                }
                map.values().any(|child| walk(child, types, seen))
            }
            Value::Array(items) => items.iter().any(|child| walk(child, types, seen)),
            _ => false,
        }
    }
    walk(schema, types, &mut None)
}

const MCP_EXPOSE: &[&str] = &["default", "opt_in", "never"];

fn check_mcp_and_cli(op: &Map<String, Value>, key: &str, index: usize, problems: &mut Vec<String>) {
    if let Some(mcp) = op.get("mcp") {
        let Some(mcp) = mcp.as_object() else {
            problems.push(format!("{key}[{index}].mcp must be an object"));
            return;
        };
        if !text(mcp, "expose").is_some_and(|expose| MCP_EXPOSE.contains(&expose)) {
            problems.push(format!("{key}[{index}].mcp.expose must be default, opt_in or never"));
        }
        if mcp.contains_key("group") && text(mcp, "group").is_none() {
            problems.push(format!("{key}[{index}].mcp.group must be a non-empty string"));
        }
        if let Some(k) = mcp.keys().find(|k| !matches!(k.as_str(), "expose" | "group")) {
            problems.push(format!("{key}[{index}].mcp has unknown key {k:?}"));
        }
    }
    if let Some(cli) = op.get("cli") {
        let Some(cli) = cli.as_object() else {
            problems.push(format!("{key}[{index}].cli must be an object"));
            return;
        };
        if !text(cli, "path").is_some_and(valid_cli_path) {
            problems.push(format!("{key}[{index}].cli.path must be one to three lowercase words"));
        }
        if !cli.get("visible").is_some_and(Value::is_boolean) {
            problems.push(format!("{key}[{index}].cli.visible must be a boolean"));
        }
        if cli.contains_key("positional") && !is_string_array(cli.get("positional")) {
            problems.push(format!("{key}[{index}].cli.positional must be an array of strings"));
        }
        if let Some(k) =
            cli.keys().find(|k| !matches!(k.as_str(), "path" | "visible" | "positional"))
        {
            problems.push(format!("{key}[{index}].cli has unknown key {k:?}"));
        }
    }
    if !text(op, "risk").is_some_and(|risk| crate::op::RISKS.contains(&risk)) {
        problems
            .push(format!("{key}[{index}].risk must be one of {}", crate::op::RISKS.join(", ")));
    }
    if !op.get("gesture").is_some_and(Value::is_boolean) {
        problems.push(format!("{key}[{index}].gesture must be a boolean"));
    }
    for derived in ["scope_class", "server_only"] {
        if op.contains_key(derived) {
            problems.push(format!(
                "{key}[{index}].{derived} is derived by emit-ir and may not be declared"
            ));
        }
    }
    if op.contains_key("paths") && !is_string_array(op.get("paths")) {
        problems.push(format!("{key}[{index}].paths must be an array of strings"));
    }
    if op.contains_key("secret_output") && !op.get("secret_output").is_some_and(Value::is_boolean) {
        problems.push(format!("{key}[{index}].secret_output must be a boolean"));
    }
}

/// The IR without the fields emit-ir derives, as a fragment the merge can
/// check (emit-ir runs this over its own output).
pub fn strip_derived(ir: &Value) -> Value {
    let mut fragment = ir.clone();
    if let Some(ops) = fragment.get_mut("ops").and_then(Value::as_array_mut) {
        for op in ops.iter_mut().filter_map(Value::as_object_mut) {
            op.remove("scope_class");
            op.remove("server_only");
        }
    }
    fragment
}

/// Decision 26: an op name is `<namespace>.<family>.<verb>`, at least two
/// segments below its longest declared namespace.
fn short_name(name: &str, namespaces: &BTreeMap<String, Value>) -> Option<String> {
    let namespace = namespaces.keys().filter(|ns| within(name, ns)).max_by_key(|ns| ns.len())?;
    let rest = name.get(namespace.len().saturating_add(1)..).unwrap_or_default();
    (rest.split('.').count() < 2 || rest.is_empty())
        .then(|| format!("op {name} must be <namespace>.<family>.<verb> below {namespace}"))
}

/// The top-level properties of a params schema (one `$ref` deep).
fn param_properties<'a>(
    params: &'a Value,
    types: &'a Map<String, Value>,
) -> Option<&'a Map<String, Value>> {
    let target = params
        .get("$ref")
        .and_then(Value::as_str)
        .and_then(|r| r.strip_prefix("#/types/"))
        .and_then(|name| types.get(name))
        .unwrap_or(params);
    target.get("properties").and_then(Value::as_object)
}

/// Decision 21 over the merged ops: fill `mcp` (never) and `secret_output`,
/// and refuse duplicate MCP tool names, duplicate CLI paths per owner, and
/// positional names that are not params.
fn normalize_ops(ops: &mut [Value], types: &Map<String, Value>, problems: &mut Vec<String>) {
    let mut tools: HashMap<String, String> = HashMap::with_capacity(ops.len());
    let mut cli_paths: HashMap<(String, String), String> = HashMap::new();
    for op in ops.iter_mut() {
        let name = name_of(op);
        if op.get("mcp").is_none()
            && let Some(obj) = op.as_object_mut()
        {
            let mut mcp = Map::with_capacity(1);
            mcp.insert("expose".to_owned(), Value::String("never".to_owned()));
            obj.insert("mcp".to_owned(), Value::Object(mcp));
        }
        let is_secret = op.get("result").is_some_and(|res| secret_output(res, types));
        if let Some(obj) = op.as_object_mut() {
            obj.insert("secret_output".to_owned(), Value::Bool(is_secret));
        }
        // Decision 27: the scope class comes from scope-classes.json.
        let scope = op.get("scope").and_then(Value::as_str).unwrap_or_default();
        match crate::scope_class::classify_ref(scope) {
            Ok((class, server_only)) => {
                if let Some(object) = op.as_object_mut() {
                    object.insert("scope_class".to_owned(), Value::String(class.to_owned()));
                    if server_only {
                        object.insert("server_only".to_owned(), Value::Bool(true));
                    } else {
                        object.remove("server_only");
                    }
                }
            }
            Err(reason) => problems.push(format!("op {name}: {reason}")),
        }
        // Every op, exposed or not, reserves its tool name (decision 23).
        let tool = mcp_tool_name(&name);
        if tool.len() > MAX_MCP_TOOL_NAME {
            problems.push(format!(
                "op {name}: MCP tool name {tool} is longer than {MAX_MCP_TOOL_NAME}"
            ));
        }
        if let Some(other) = tools.get(&tool) {
            problems.push(format!("ops {other} and {name} share the MCP tool name {tool}"));
        }
        tools.insert(tool, name.clone());
        if op.get("paths").is_none()
            && let Some(obj) = op.as_object_mut()
        {
            obj.insert("paths".to_owned(), Value::Array(Vec::new()));
        }
        let properties = param_properties(&op["params"], types);
        if let Some(paths) = op.get("paths").and_then(Value::as_array) {
            for path in paths.iter().filter_map(Value::as_str) {
                let is_string = properties.and_then(|p| p.get(path)).is_some_and(|schema| {
                    let ty = &schema["type"];
                    ty == "string"
                        || ty.as_array().is_some_and(|all| all.iter().any(|t| t == "string"))
                });
                if !is_string {
                    problems.push(format!(
                        "op {name}: path param {path:?} is not a top-level string param"
                    ));
                }
            }
        }
        if let Some(cli) = op.get("cli")
            && let Some(path) = cli.get("path").and_then(Value::as_str)
        {
            let key = (op["owner"].as_str().unwrap_or_default().to_owned(), path.to_owned());
            if let Some(other) = cli_paths.insert(key, name.clone()) {
                problems.push(format!("ops {other} and {name} share the CLI path {path:?}"));
            }
            if let Some(positionals) = cli.get("positional").and_then(Value::as_array) {
                for positional in positionals.iter().filter_map(Value::as_str) {
                    if !properties.is_some_and(|p| p.contains_key(positional)) {
                        problems
                            .push(format!("op {name}: positional {positional:?} is not a param"));
                    }
                }
            }
        }
    }
}

/// Checks one object of a list, appending problems.
type Check<'a> = &'a dyn Fn(&Map<String, Value>, &str, usize, &mut Vec<String>);

fn text<'a>(object: &'a Map<String, Value>, field: &str) -> Option<&'a str> {
    object.get(field).and_then(Value::as_str).filter(|value| !value.is_empty())
}

fn valid_owner(owner: &str) -> bool {
    owner == "first-party" || owner.strip_prefix("app:").is_some_and(|app| !app.is_empty())
}

fn is_string_array(value: Option<&Value>) -> bool {
    value.and_then(Value::as_array).is_some_and(|items| items.iter().all(Value::is_string))
}

impl FragmentValidator for ShapeValidator {
    fn validate(&self, fragment: &Value) -> Result<(), Vec<String>> {
        let mut problems = Vec::new();
        let Some(map) = fragment.as_object() else {
            return Err(vec!["a fragment must be an object".into()]);
        };
        for key in map.keys().filter(|key| !TOP_LEVEL.contains(&key.as_str())) {
            problems.push(format!("unknown top-level key {key:?}"));
        }
        let list =
            |key: &str| map.get(key).map_or(Some(&[][..]), |v| v.as_array().map(Vec::as_slice));
        let check_list = |key: &str, problems: &mut Vec<String>, each: Check<'_>| match list(key) {
            None => problems.push(format!("{key} must be an array")),
            Some(items) => {
                for (index, item) in items.iter().enumerate() {
                    match item.as_object() {
                        Some(object) => each(object, key, index, problems),
                        None => problems.push(format!("{key}[{index}] must be an object")),
                    }
                }
            }
        };
        check_list("namespaces", &mut problems, &|ns, key, index, problems| {
            if text(ns, "name").is_none() {
                problems.push(format!("{key}[{index}].name must be a non-empty string"));
            }
            if !text(ns, "owner").is_some_and(valid_owner) {
                problems.push(format!("{key}[{index}].owner must be first-party or app:<id>"));
            }
        });
        check_list("ops", &mut problems, &|op, key, index, problems| {
            if text(op, "name").is_none_or(|name| crate::envelope::check_name(name).is_err()) {
                problems.push(format!("{key}[{index}].name must be <ns>.<family>.<verb>"));
            }
            if !text(op, "kind").is_some_and(|kind| OP_KINDS.contains(&kind)) {
                problems.push(format!("{key}[{index}].kind must be read, mutation or stream"));
            }
            if text(op, "scope").is_none() {
                problems.push(format!("{key}[{index}].scope must be a non-empty string"));
            }
            if !text(op, "owner").is_some_and(valid_owner) {
                problems.push(format!("{key}[{index}].owner must be first-party or app:<id>"));
            }
            if op.contains_key("aliases") && !is_string_array(op.get("aliases")) {
                problems.push(format!("{key}[{index}].aliases must be an array of strings"));
            }
            if op.contains_key("aliases")
                && text(op, "owner").is_some_and(|owner| owner.starts_with("app:"))
            {
                problems.push(format!(
                    "{key}[{index}].aliases: third-party ops may not declare aliases"
                ));
            }
            check_mcp_and_cli(op, key, index, problems);
            if !is_string_array(op.get("errors")) {
                problems.push(format!("{key}[{index}].errors must be an array of strings"));
            }
            for field in ["params", "result"] {
                match op.get(field) {
                    Some(schema) => {
                        let path = SchemaPath::ListField { key, index, field };
                        if let Err(err) = schema_keywords_supported_path(schema, &path) {
                            problems.push(err);
                        }
                    }
                    None => problems.push(format!("{key}[{index}].{field} is missing")),
                }
            }
        });
        check_list("events", &mut problems, &|event, key, index, problems| {
            if text(event, "name").is_none_or(|name| crate::envelope::check_name(name).is_err()) {
                problems.push(format!("{key}[{index}].name must be <ns>.<family>.<event>"));
            }
            if text(event, "scope").is_none() {
                problems.push(format!("{key}[{index}].scope must be a non-empty string"));
            }
            match event.get("data") {
                Some(schema) => {
                    let path = SchemaPath::ListField { key, index, field: "data" };
                    if let Err(err) = schema_keywords_supported_path(schema, &path) {
                        problems.push(err);
                    }
                }
                None => problems.push(format!("{key}[{index}].data is missing")),
            }
        });
        check_list("interfaces", &mut problems, &|interface, key, index, problems| {
            if !text(interface, "name").is_some_and(|name| name.contains('/')) {
                problems.push(format!("{key}[{index}].name must be <name>/<major>"));
            }
            if !interface.get("methods").is_some_and(Value::is_object) {
                problems.push(format!("{key}[{index}].methods must be an object"));
            }
            if !is_string_array(interface.get("events")) {
                problems.push(format!("{key}[{index}].events must be an array of strings"));
            }
        });
        if let Some(types) = map.get("types") {
            match types.as_object() {
                None => problems.push("types must be an object".into()),
                Some(types) => {
                    for (name, schema) in types {
                        if !is_identifier(name) {
                            problems.push(format!("type name {name:?} is not an identifier"));
                        }
                        let path = SchemaPath::TypeName(name.as_str());
                        if let Err(err) = schema_keywords_supported_path(schema, &path) {
                            problems.push(err);
                        }
                    }
                }
            }
        }
        if problems.is_empty() { Ok(()) } else { Err(problems) }
    }
}

fn array<'a>(value: &'a Value, key: &str) -> &'a [Value] {
    value.get(key).and_then(Value::as_array).map_or(&[], Vec::as_slice)
}

fn name_str(item: &Value) -> &str {
    item.get("name").and_then(Value::as_str).unwrap_or_default()
}

fn name_of(item: &Value) -> String {
    name_str(item).to_owned()
}

fn collect_unresolved_refs<'a>(
    value: &'a Value,
    types: &Map<String, Value>,
    missing: &mut BTreeSet<&'a str>,
) {
    match value {
        Value::Object(map) => {
            if let Some(target) =
                map.get("$ref").and_then(Value::as_str).and_then(|r| r.strip_prefix("#/types/"))
                && !types.contains_key(target)
            {
                missing.insert(target);
            }
            for child in map.values() {
                collect_unresolved_refs(child, types, missing);
            }
        }
        Value::Array(items) => {
            for child in items {
                collect_unresolved_refs(child, types, missing);
            }
        }
        _ => {}
    }
}

/// Merge `fragment` into `base` after `validator` accepts it. Names (ops,
/// events and aliases share one space) must be new, a namespace keeps one
/// owner, every op sits in a namespace owned by the op's owner, a type or
/// interface present in both must be identical, and every ref resolves.
pub fn merge(
    base: &Value,
    fragment: &Value,
    validator: &dyn FragmentValidator,
) -> Result<Value, MergeError> {
    validator.validate(fragment).map_err(|problems| MergeError { problems })?;
    let mut problems = Vec::new();
    let mut namespaces: BTreeMap<String, Value> = BTreeMap::new();
    for ns in array(base, "namespaces").iter().chain(array(fragment, "namespaces")) {
        let name = name_str(ns);
        match namespaces.get(name) {
            Some(existing) if existing["owner"] != ns["owner"] => {
                problems.push(format!(
                    "namespace {name} is owned by {} and {}",
                    existing["owner"], ns["owner"]
                ));
            }
            Some(_) => {}
            None => {
                namespaces.insert(name.to_owned(), ns.clone());
            }
        }
    }
    let owner_of = |name: &str| {
        namespaces
            .iter()
            .filter(|(ns, _)| within(name, ns))
            .max_by_key(|(ns, _)| ns.len())
            .and_then(|(_, val)| val.get("owner"))
    };
    let base_ops = array(base, "ops");
    let frag_ops = array(fragment, "ops");
    let base_events = array(base, "events");
    let frag_events = array(fragment, "events");
    let mut taken: HashSet<&str> = HashSet::with_capacity(
        base_ops
            .len()
            .saturating_add(frag_ops.len())
            .saturating_add(base_events.len())
            .saturating_add(frag_events.len()),
    );
    let mut ops = Vec::with_capacity(base_ops.len().saturating_add(frag_ops.len()));
    for op in base_ops.iter().chain(frag_ops) {
        let name = name_str(op);
        if !taken.insert(name) {
            problems.push(format!("name {name} is declared twice"));
        }
        if let Some(aliases) = op.get("aliases").and_then(Value::as_array) {
            for alias in aliases.iter().filter_map(Value::as_str) {
                if !taken.insert(alias) {
                    problems.push(format!("name {alias} is declared twice"));
                }
            }
        }
        if let Some(problem) = short_name(name, &namespaces) {
            problems.push(problem);
        }
        match owner_of(name) {
            Some(owner) if owner == &op["owner"] => {}
            Some(owner) => problems.push(format!(
                "op {name} has owner {} but its namespace is owned by {owner}",
                op["owner"]
            )),
            None => problems.push(format!("op {name} is outside every declared namespace")),
        }
        ops.push(op.clone());
    }
    let mut events = Vec::with_capacity(base_events.len().saturating_add(frag_events.len()));
    for event in base_events.iter().chain(frag_events) {
        let name = name_str(event);
        if !taken.insert(name) {
            problems.push(format!("name {name} is declared twice"));
        }
        if owner_of(name).is_none() {
            problems.push(format!("event {name} is outside every declared namespace"));
        }
        events.push(event.clone());
    }
    let mut interfaces: BTreeMap<String, Value> = BTreeMap::new();
    for interface in array(base, "interfaces").iter().chain(array(fragment, "interfaces")) {
        let name = name_str(interface);
        match interfaces.get(name) {
            Some(existing) if existing != interface => {
                problems.push(format!("interface {name} differs between catalogs"));
            }
            Some(_) => {}
            None => {
                interfaces.insert(name.to_owned(), interface.clone());
            }
        }
    }
    let mut types = base.get("types").and_then(Value::as_object).cloned().unwrap_or_default();
    for (name, schema) in fragment.get("types").and_then(Value::as_object).into_iter().flatten() {
        match types.get(name) {
            Some(existing) if existing != schema => {
                problems.push(format!("type {name} differs between catalogs"));
            }
            Some(_) => {}
            None => {
                types.insert(name.clone(), schema.clone());
            }
        }
    }
    normalize_ops(&mut ops, &types, &mut problems);
    let mut missing = BTreeSet::new();
    for item in ops.iter().chain(&events).chain(types.values()) {
        collect_unresolved_refs(item, &types, &mut missing);
    }
    for name in missing {
        problems.push(format!("ref #/types/{name} does not resolve"));
    }
    if !problems.is_empty() {
        return Err(MergeError { problems });
    }
    let version =
        base.get("version").cloned().unwrap_or_else(|| Value::String(crate::ir::IR_VERSION.into()));
    let mut root = Map::with_capacity(6);
    root.insert("events".to_owned(), Value::Array(events));
    root.insert("interfaces".to_owned(), Value::Array(interfaces.into_values().collect()));
    root.insert("namespaces".to_owned(), Value::Array(namespaces.into_values().collect()));
    root.insert("ops".to_owned(), Value::Array(ops));
    root.insert("types".to_owned(), Value::Object(types));
    root.insert("version".to_owned(), version);
    Ok(crate::ir::canonical_owned(Value::Object(root)))
}
