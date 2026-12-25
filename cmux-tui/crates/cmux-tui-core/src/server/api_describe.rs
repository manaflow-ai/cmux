//! `api-describe`: the per-method `cmux.api/1` contract.
//!
//! The mux and resource surfaces intentionally keep their source dialects in
//! their own catalogs. This module is the small, deterministic adapter that
//! serves both as JSON Schema 2020-12. References are collected while walking
//! the requested method, so a description contains only the types reachable
//! from that method.

use std::collections::{BTreeMap, BTreeSet};
use std::sync::OnceLock;

use serde_json::{Map, Value, json};

use super::api_list::{API_ENVELOPE, resource_catalog, sdk_schema};

const JSON_SCHEMA: &str = "https://json-schema.org/draft/2020-12/schema";

fn field(value: &Value, key: &str) -> Value {
    value.get(key).cloned().unwrap_or(Value::Null)
}

fn string_field<'a>(value: &'a Value, key: &str) -> Option<&'a str> {
    value.get(key).and_then(Value::as_str)
}

fn array_field(value: &Value, key: &str) -> Vec<Value> {
    value.get(key).and_then(Value::as_array).cloned().unwrap_or_default()
}

fn empty_object() -> &'static Map<String, Value> {
    static EMPTY: OnceLock<Map<String, Value>> = OnceLock::new();
    EMPTY.get_or_init(Map::new)
}

fn with_metadata(mut schema: Value, source: &Value) -> Value {
    if let Some(object) = schema.as_object_mut() {
        if let Some(description) = string_field(source, "description") {
            object.insert("description".into(), json!(description));
        }
        if let Some(since) = source.get("since") {
            object.insert("x-cmux-since".into(), since.clone());
        }
        if let Some(capability) = source.get("capability") {
            object.insert("x-cmux-capability".into(), capability.clone());
        }
        if let Some(constraints) = source.get("constraints") {
            object.insert("x-cmux-constraints".into(), constraints.clone());
        }
    }
    schema
}

fn nullable(schema: Value) -> Value {
    if schema.is_null() {
        return json!({"type": ["null"]});
    }
    if let Some(object) = schema.as_object()
        && let Some(schema_type) = object.get("type")
        && let Some(name) = schema_type.as_str()
    {
        let mut updated = object.clone();
        updated.insert("type".into(), json!([name, "null"]));
        return Value::Object(updated);
    }
    json!({"anyOf": [schema, {"type": "null"}]})
}

fn open_schema(mut schema: Value) -> Value {
    if let Some(object) = schema.as_object_mut() {
        object.insert("x-cmux-open".into(), json!(true));
    }
    schema
}

fn definitions_json(definitions: &BTreeMap<String, Value>) -> Value {
    let mut defs = Map::new();
    for (name, schema) in definitions {
        defs.insert(name.clone(), schema.clone());
    }
    Value::Object(defs)
}

fn document(schema: Value, definitions: &BTreeMap<String, Value>) -> Value {
    let mut object = match schema {
        Value::Object(object) => object,
        other => {
            let mut object = Map::new();
            object.insert("allOf".into(), json!([other]));
            object
        }
    };
    object.insert("$schema".into(), json!(JSON_SCHEMA));
    object.insert("$defs".into(), definitions_json(definitions));
    Value::Object(object)
}

fn scalar_schema(name: &str) -> Value {
    match name {
        "boolean" => json!({"type": "boolean"}),
        "string" | "path" | "url" | "uuid" | "base64" | "bytes" => {
            json!({"type": "string"})
        }
        "json" => json!({}),
        "float32" | "float64" | "decimal" => json!({"type": "number"}),
        name if name.starts_with('u') || name.starts_with('i') => json!({"type": "integer"}),
        _ => json!({}),
    }
}

fn add_bounds(schema: &mut Value, source: &Value) {
    let Some(object) = schema.as_object_mut() else { return };
    for (source_key, schema_key) in [
        ("min_length", "minLength"),
        ("max_length", "maxLength"),
        ("minimum", "minimum"),
        ("maximum", "maximum"),
        ("min_items", "minItems"),
        ("max_items", "maxItems"),
    ] {
        if let Some(value) = source.get(source_key) {
            object.insert(schema_key.into(), value.clone());
        }
    }
}

struct SdkConverter<'a> {
    types: &'a Map<String, Value>,
    definitions: BTreeMap<String, Value>,
    visiting: BTreeSet<String>,
}

impl<'a> SdkConverter<'a> {
    fn new(schema: &'a Value) -> Self {
        Self {
            types: schema.get("types").and_then(Value::as_object).unwrap_or_else(|| empty_object()),
            definitions: BTreeMap::new(),
            visiting: BTreeSet::new(),
        }
    }

    fn reference(&mut self, name: &str) -> Value {
        if !self.definitions.contains_key(name)
            && !self.visiting.contains(name)
            && let Some(spec) = self.types.get(name).cloned()
        {
            self.visiting.insert(name.to_owned());
            let converted = self.type_schema(&spec);
            self.visiting.remove(name);
            self.definitions.insert(name.to_owned(), converted);
        }
        json!({"$ref": format!("#/$defs/{name}")})
    }

    fn type_schema(&mut self, spec: &Value) -> Value {
        let kind = string_field(spec, "kind").unwrap_or_default();
        let mut result = match kind {
            "alias" => self.type_schema(spec.get("target").unwrap_or(&Value::Null)),
            "array" => {
                let mut value = json!({"type": "array", "items": self.type_schema(spec.get("items").unwrap_or(&Value::Null))});
                add_bounds(&mut value, spec);
                value
            }
            "enum" => json!({"enum": array_field(spec, "values")} ),
            "literal" => json!({"const": field(spec, "value")} ),
            "map" => json!({
                "type": "object",
                "additionalProperties": self.type_schema(spec.get("values").unwrap_or(&Value::Null)),
            }),
            "object" => self.object_schema(spec),
            "opaque_json" => json!({}),
            "ref" => self.reference(string_field(spec, "name").unwrap_or_default()),
            "scalar" => scalar_schema(string_field(spec, "name").unwrap_or_default()),
            "tagged_union" => {
                let variants = spec
                    .get("variants")
                    .and_then(Value::as_object)
                    .map(|variants| {
                        variants
                            .values()
                            .map(|variant| self.type_schema(variant))
                            .collect::<Vec<_>>()
                    })
                    .unwrap_or_default();
                json!({"oneOf": variants, "discriminator": {"propertyName": field(spec, "tag")}})
            }
            "untagged_union" => {
                let variants = spec
                    .get("variants")
                    .and_then(Value::as_array)
                    .map(|variants| {
                        variants.iter().map(|variant| self.type_schema(variant)).collect::<Vec<_>>()
                    })
                    .unwrap_or_default();
                json!({"oneOf": variants})
            }
            // These are stream descriptions, not ordinary JSON values. They
            // are still represented as an open object when encountered here.
            "subscribe" | "attach" => json!({"type": "object"}),
            _ => json!({}),
        };
        add_bounds(&mut result, spec);
        with_metadata(result, spec)
    }

    fn object_schema(&mut self, spec: &Value) -> Value {
        let mut properties = Map::new();
        let mut required = Vec::new();
        if let Some(fields) = spec.get("fields").and_then(Value::as_object) {
            for (name, field_spec) in fields {
                let mut schema = self.type_schema(field_spec.get("type").unwrap_or(&Value::Null));
                if field_spec.get("nullable").and_then(Value::as_bool) == Some(true) {
                    schema = nullable(schema);
                }
                schema = with_metadata(schema, field_spec);
                if field_spec.get("presence").and_then(Value::as_str) == Some("required") {
                    required.push(json!(name));
                }
                properties.insert(name.clone(), schema);
            }
        }
        let mut result = json!({
            "type": "object",
            "properties": Value::Object(properties),
            "additionalProperties": spec.get("additional_properties").and_then(Value::as_bool).unwrap_or(false),
        });
        if !required.is_empty() {
            result["required"] = Value::Array(required);
        }
        if let Some(constraints) = spec.get("constraints") {
            result["x-cmux-constraints"] = constraints.clone();
        }
        result
    }

    fn command_schema(&mut self, command: &Value, key: &str) -> Value {
        let mut result = self.object_schema(command.get("request").unwrap_or(&Value::Null));
        result["$id"] = json!(format!("cmux://mux/{key}/input"));
        document(result, &self.definitions)
    }

    fn type_document(&mut self, spec: &Value, key: &str, open: bool) -> Value {
        let mut result = self.type_schema(spec);
        if open {
            result = open_schema(result);
        }
        result["$id"] = json!(format!("cmux://mux/{key}"));
        document(result, &self.definitions)
    }
}

struct ResourceConverter<'a> {
    types: &'a Map<String, Value>,
    generics: &'a Map<String, Value>,
    definitions: BTreeMap<String, Value>,
    visiting: BTreeSet<String>,
    parameters: BTreeMap<String, Value>,
}

impl<'a> ResourceConverter<'a> {
    fn new(catalog: &'a Value) -> Self {
        Self {
            types: catalog
                .get("types")
                .and_then(Value::as_object)
                .unwrap_or_else(|| empty_object()),
            generics: catalog
                .get("generics")
                .and_then(Value::as_object)
                .unwrap_or_else(|| empty_object()),
            definitions: BTreeMap::new(),
            visiting: BTreeSet::new(),
            parameters: BTreeMap::new(),
        }
    }

    fn reference(&mut self, name: &str) -> Value {
        if !self.definitions.contains_key(name)
            && !self.visiting.contains(name)
            && let Some(spec) = self.types.get(name).cloned()
        {
            self.visiting.insert(name.to_owned());
            let converted = self.type_schema(&spec);
            self.visiting.remove(name);
            self.definitions.insert(name.to_owned(), converted);
        }
        json!({"$ref": format!("#/$defs/{name}")})
    }

    fn type_schema(&mut self, spec: &Value) -> Value {
        if let Some(name) = string_field(spec, "kind")
            && name == "parameter"
            && let Some(value) = self.parameters.get(string_field(spec, "name").unwrap_or_default())
        {
            return value.clone();
        }
        let kind = string_field(spec, "kind").unwrap_or_default();
        let mut result = match kind {
            "apply" => {
                let name = string_field(spec, "name").unwrap_or_default();
                let Some(generic) = self.generics.get(name).cloned() else {
                    return json!({});
                };
                let names = generic
                    .get("parameters")
                    .and_then(Value::as_array)
                    .cloned()
                    .unwrap_or_default();
                let args =
                    spec.get("arguments").and_then(Value::as_array).cloned().unwrap_or_default();
                let saved = self.parameters.clone();
                self.parameters.clear();
                for (parameter, argument) in names.iter().zip(args.iter()) {
                    if let Some(parameter) = parameter.as_str() {
                        self.parameters.insert(parameter.to_owned(), argument.clone());
                    }
                }
                let result = self.type_schema(generic.get("body").unwrap_or(&Value::Null));
                self.parameters = saved;
                result
            }
            "array" => {
                let mut value = json!({"type": "array", "items": self.type_schema(spec.get("items").unwrap_or(&Value::Null))});
                add_bounds(&mut value, spec);
                value
            }
            "enum" => json!({"enum": array_field(spec, "values")} ),
            "map" => json!({
                "type": "object",
                "additionalProperties": self.type_schema(spec.get("values").unwrap_or(&Value::Null)),
            }),
            "nullable" => nullable(self.type_schema(spec.get("value").unwrap_or(&Value::Null))),
            "object" => self.object_schema(spec),
            "parameter" => json!({}),
            "primitive" => {
                let name = string_field(spec, "name").unwrap_or_default();
                let mut value = match name {
                    "boolean" => json!({"type": "boolean"}),
                    "string" | "bytes" | "json" => {
                        if name == "json" {
                            json!({})
                        } else {
                            json!({"type": "string"})
                        }
                    }
                    "float" | "number" | "decimal" => json!({"type": "number"}),
                    name if name.starts_with('u') || name.starts_with('i') => {
                        json!({"type": "integer"})
                    }
                    _ => json!({}),
                };
                add_bounds(&mut value, spec);
                value
            }
            "ref" => self.reference(string_field(spec, "name").unwrap_or_default()),
            "resource_id" | "selector" => {
                let key =
                    if kind == "resource_id" { "x-cmux-resource-id" } else { "x-cmux-selector" };
                let mut value = Map::new();
                value.insert("type".into(), json!("string"));
                value.insert(key.into(), field(spec, "resource"));
                Value::Object(value)
            }
            "union" => {
                let variants = spec
                    .get("variants")
                    .and_then(Value::as_array)
                    .map(|variants| {
                        variants.iter().map(|variant| self.type_schema(variant)).collect::<Vec<_>>()
                    })
                    .unwrap_or_default();
                let mut value = json!({"oneOf": variants});
                if let Some(discriminator) = spec.get("discriminator") {
                    value["discriminator"] = discriminator.clone();
                }
                value
            }
            _ => json!({}),
        };
        add_bounds(&mut result, spec);
        with_metadata(result, spec)
    }

    fn object_schema(&mut self, spec: &Value) -> Value {
        let mut properties = Map::new();
        let mut required = Vec::new();
        if let Some(fields) = spec.get("fields").and_then(Value::as_object) {
            for (name, field_spec) in fields {
                let mut schema = self.type_schema(field_spec.get("type").unwrap_or(&Value::Null));
                if field_spec.get("required").and_then(Value::as_bool) != Some(true) {
                    schema = nullable(schema);
                } else {
                    required.push(json!(name));
                }
                schema = with_metadata(schema, field_spec);
                properties.insert(name.clone(), schema);
            }
        }
        let mut result = json!({
            "type": "object",
            "properties": Value::Object(properties),
            "additionalProperties": spec.get("extra").and_then(Value::as_bool).unwrap_or(false),
        });
        if !required.is_empty() {
            result["required"] = Value::Array(required);
        }
        if let Some(constraints) = spec.get("constraints") {
            result["x-cmux-constraints"] = constraints.clone();
        }
        result
    }

    fn operation_input(&mut self, operation: &Value, key: &str) -> Value {
        let selectors =
            operation.get("params").and_then(|p| p.get("selectors")).and_then(Value::as_object);
        let fields =
            operation.get("params").and_then(|p| p.get("fields")).and_then(Value::as_object);
        let mut properties = Map::new();
        let mut selector_properties = Map::new();
        let mut selector_required = Vec::new();
        if let Some(selectors) = selectors {
            for (name, requirement) in selectors {
                selector_properties.insert(name.clone(), json!({"type": "string"}));
                if requirement.as_str() == Some("required") {
                    selector_required.push(json!(name));
                }
            }
        }
        // skew: strict request schema per RFD 0246; unknown fields are typed request errors.
        let mut selector_schema = json!({"type":"object", "properties":Value::Object(selector_properties), "additionalProperties":false});
        if !selector_required.is_empty() {
            selector_schema["required"] = Value::Array(selector_required);
        }
        properties.insert("selectors".into(), selector_schema);
        let mut field_properties = Map::new();
        let mut field_required = Vec::new();
        if let Some(fields) = fields {
            for (name, field_spec) in fields {
                let mut schema = self.type_schema(field_spec.get("type").unwrap_or(&Value::Null));
                schema = with_metadata(schema, field_spec);
                field_properties.insert(name.clone(), schema);
                if field_spec.get("required").and_then(Value::as_bool) == Some(true) {
                    field_required.push(json!(name));
                }
            }
        }
        let mut field_schema = json!({"type":"object", "properties":Value::Object(field_properties), "additionalProperties":operation.get("params").and_then(|p| p.get("extra")).and_then(Value::as_bool).unwrap_or(false)});
        if !field_required.is_empty() {
            field_schema["required"] = Value::Array(field_required);
        }
        properties.insert("fields".into(), field_schema);
        // skew: strict request schema per RFD 0246; unknown fields are typed request errors.
        let result = json!({"type":"object", "properties":Value::Object(properties), "required":["selectors","fields"], "additionalProperties":false, "$id":format!("cmux://resource/{key}/input")});
        document(result, &self.definitions)
    }

    fn type_document(&mut self, spec: &Value, key: &str, open: bool) -> Value {
        let mut result = self.type_schema(spec);
        if open {
            result = open_schema(result);
        }
        result["$id"] = json!(format!("cmux://resource/{key}"));
        document(result, &self.definitions)
    }
}

fn mux_events_schema(converter: &mut SdkConverter<'_>, stream: &Value) -> Value {
    let schema = sdk_schema();
    let event_names =
        stream.get("event_names").and_then(Value::as_array).cloned().unwrap_or_default();
    let mut variants = Vec::new();
    for name in event_names.iter().filter_map(Value::as_str) {
        if let Some(event) = schema.get("events").and_then(|events| events.get(name)) {
            variants.push(converter.type_schema(event.get("payload").unwrap_or(&Value::Null)));
        }
    }
    let item = open_schema(if variants.len() == 1 {
        variants.into_iter().next().unwrap_or_else(|| json!({}))
    } else {
        json!({"oneOf": variants})
    });
    json!({"kind": field(stream, "kind"), "item": item, "stream_item": item, "x-cmux-open": true, "event_names": event_names, "mode_field": field(stream, "mode_field"), "ordering": field(stream, "ordering")})
}

fn mux_description(method: &str, command: &Value, schema: &Value) -> Value {
    let mut converter = SdkConverter::new(schema);
    let input = converter.command_schema(command, method);
    let output_spec = command.get("result").unwrap_or(&Value::Null).clone();
    let output = converter.type_document(&output_spec, &format!("{method}/output"), true);
    let stream = command
        .get("stream")
        .and_then(|stream| if stream.is_null() { None } else { Some(stream) })
        .map(|stream| mux_events_schema(&mut converter, stream));
    let definitions = converter.definitions.clone();
    let stream_item =
        stream.as_ref().and_then(|stream| stream.get("item")).cloned().unwrap_or(Value::Null);
    json!({
        "contract": API_ENVELOPE,
        "envelope": API_ENVELOPE,
        "version": 1,
        "surface": "mux",
        "namespace": "mux",
        "method": method,
        "since": field(command, "since"),
        "deprecated": field(command, "deprecated"),
        "capability": field(command, "capability"),
        "authority": field(command, "authority"),
        "input": input,
        "output": output,
        "stream": stream,
        "stream_item": stream_item,
        "errors": [],
        "constraints": array_field(command, "constraints"),
        "examples": array_field(command, "examples"),
        "types": definitions_json(&definitions),
    })
}

fn resource_errors(
    converter: &mut ResourceConverter<'_>,
    catalog: &Value,
    names: &[Value],
) -> Vec<Value> {
    let Some(errors) = catalog.get("errors").and_then(Value::as_object) else { return Vec::new() };
    names
        .iter()
        .filter_map(Value::as_str)
        .filter_map(|name| {
            errors.get(name).map(|error| {
                let details = error.get("details").map(|details| {
                    converter.type_document(details, &format!("error/{name}"), false)
                });
                json!({"code": name, "retryable": field(error, "retryable"), "schema": details})
            })
        })
        .collect()
}

fn resource_description(method: &str, operation: &Value, catalog: &Value) -> Value {
    let mut converter = ResourceConverter::new(catalog);
    let input = converter.operation_input(operation, method);
    let output = converter.type_document(
        operation.get("result").unwrap_or(&Value::Null),
        &format!("{method}/output"),
        true,
    );
    let errors = resource_errors(&mut converter, catalog, &array_field(operation, "errors"));
    let definitions = converter.definitions.clone();
    json!({
        "contract": API_ENVELOPE,
        "envelope": API_ENVELOPE,
        "version": 1,
        "surface": "resource-api-v2",
        "namespace": "resource-api-v2",
        "method": method,
        "since": field(operation, "since"),
        "deprecated": field(operation, "deprecated"),
        "capability": method,
        "class": field(operation, "class"),
        "idempotency": field(operation, "idempotency"),
        "target": field(operation, "target"),
        "ancestors": field(operation, "ancestors"),
        "input": input,
        "output": output,
        "stream": Value::Null,
        "stream_item": Value::Null,
        "errors": errors,
        "constraints": operation.get("params").and_then(|params| params.get("constraints")).cloned().unwrap_or_else(|| json!([])),
        "examples": array_field(operation, "examples"),
        "types": definitions_json(&definitions),
    })
}

fn build(method: &str) -> anyhow::Result<Value> {
    let schema = sdk_schema();
    if let Some(command) = schema.get("commands").and_then(|commands| commands.get(method)) {
        return Ok(mux_description(method, command, &schema));
    }
    let catalog = resource_catalog();
    if let Some(operation) = catalog.get("operations").and_then(|operations| operations.get(method))
    {
        return Ok(resource_description(method, operation, &catalog));
    }
    anyhow::bail!("unknown api method: {method}")
}

/// Serve the deterministic per-method description. Catalogs are immutable for
/// a process, so each method is cached after its first request.
pub(in crate::server) fn api_describe(method: &str) -> anyhow::Result<Value> {
    static REPLIES: OnceLock<std::sync::Mutex<BTreeMap<String, Value>>> = OnceLock::new();
    let replies = REPLIES.get_or_init(|| std::sync::Mutex::new(BTreeMap::new()));
    if let Ok(guard) = replies.lock()
        && let Some(reply) = guard.get(method)
    {
        return Ok(reply.clone());
    }
    let reply = build(method)?;
    if let Ok(mut guard) = replies.lock() {
        guard.insert(method.to_owned(), reply.clone());
    }
    Ok(reply)
}

#[cfg(test)]
#[path = "api_describe_tests.rs"]
mod tests;
