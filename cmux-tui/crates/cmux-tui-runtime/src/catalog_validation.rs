//! Validation of v2 request params, results and errors against the operation catalog.

use std::collections::{HashMap, HashSet};
use std::sync::OnceLock;

use base64::Engine as _;
use serde_json::{Map, Value, json};

pub mod mouse;
use mouse::{validate_browser_mouse, validate_terminal_mouse};
use crate::resource::{ResourceError, ResourceOperation, Selector, WireDecimal};
use crate::resource_selector_types::ResourceSelectors;

pub fn operation_name(operation: ResourceOperation) -> String {
    operation.wire_name().to_owned()
}

pub fn validation_error(message: &str, details: Value) -> ResourceError {
    let field = details
        .get("field")
        .or_else(|| details.get("path"))
        .or_else(|| details.get("parameter"))
        .and_then(Value::as_str);
    ResourceError::validation_invalid(field, message)
}

fn parse_name_update_fields(fields: &Map<String, Value>) -> Result<(), ResourceError> {
    let source = match fields.get("name_source") {
        None | Some(Value::Null) => None,
        Some(Value::String(raw)) => match raw.as_str() {
            "user" | "agent" | "auto" => Some(raw.as_str()),
            _ => {
                return Err(ResourceError::validation_invalid(
                    Some("name_source"),
                    format!("unsupported name_source {raw:?}; expected user, agent, or auto"),
                ));
            }
        },
        Some(_) => {
            return Err(ResourceError::validation_invalid(
                Some("name_source"),
                "name_source must be a string",
            ));
        }
    };
    let explicit = match fields.get("name_explicit") {
        None | Some(Value::Null) => None,
        Some(Value::Bool(v)) => Some(*v),
        Some(_) => {
            return Err(ResourceError::validation_invalid(
                Some("name_explicit"),
                "name_explicit must be a boolean",
            ));
        }
    };
    let expected = match fields.get("expected_name_revision") {
        None | Some(Value::Null) => None,
        Some(Value::String(raw)) => {
            let trimmed = raw.trim();
            if trimmed.is_empty() || !trimmed.bytes().all(|b| b.is_ascii_digit()) {
                return Err(ResourceError::validation_invalid(
                    Some("expected_name_revision"),
                    "expected_name_revision must be a decimal integer string",
                ));
            }
            trimmed.parse::<u64>().map(Some).map_err(|_| {
                ResourceError::validation_invalid(
                    Some("expected_name_revision"),
                    "expected_name_revision is out of range",
                )
            })?
        }
        Some(_) => {
            return Err(ResourceError::validation_invalid(
                Some("expected_name_revision"),
                "expected_name_revision must be a decimal integer string",
            ));
        }
    };
    let _ = (source, explicit, expected);
    Ok(())
}


pub fn operation_catalog() -> &'static Value {
    static CATALOG: OnceLock<Value> = OnceLock::new();
    CATALOG.get_or_init(|| {
        serde_json::from_str(crate::packed_catalogs::RESOURCE_OPERATIONS_V2)
            .expect("the checked-in resource operation catalog")
    })
}

pub fn operation_descriptor(
    operation: ResourceOperation,
) -> Result<(String, &'static Map<String, Value>), ResourceError> {
    let operation_name = operation_name(operation);
    let descriptor = operation_catalog()["operations"]
        .get(&operation_name)
        .and_then(Value::as_object)
        .ok_or_else(|| {
            ResourceError::operation_failed(
                operation_name.clone(),
                "operation is absent from the embedded catalog",
                json!({}),
            )
        })?;
    Ok((operation_name, descriptor))
}

/// Checks `params` against the operation's catalog entry and drops every parameter the
/// catalog does not declare, so no handler (and no idempotency fingerprint) ever sees it. A
/// newer client may send a field this daemon does not know yet: the request still runs. Only an operation whose catalog params say
/// `"unknown_params": "refuse"` refuses one (where an ignored field would silently change
/// what the request does, such as a guard on a destructive close).
pub fn validate_catalog_params(
    operation: ResourceOperation,
    params: &mut Value,
) -> Result<(ResourceSelectors, Map<String, Value>), ResourceError> {
    let (operation_name, descriptor) = operation_descriptor(operation)?;
    let params_descriptor = descriptor["params"].as_object().ok_or_else(|| {
        ResourceError::operation_failed(
            operation_name.clone(),
            "operation catalog params are malformed",
            json!({}),
        )
    })?;
    let selector_descriptors = params_descriptor["selectors"]
        .as_object()
        .ok_or_else(|| malformed_catalog(&operation_name, "selectors"))?;
    let field_descriptors = params_descriptor["fields"]
        .as_object()
        .ok_or_else(|| malformed_catalog(&operation_name, "fields"))?;

    let input = params.as_object_mut().expect("request envelope validates params");
    if params_descriptor["extra"] == Value::Bool(false) {
        let declared = |key: &str| {
            selector_descriptors.contains_key(key) || field_descriptors.contains_key(key)
        };
        if input.keys().any(|key| !declared(key)) {
            let mut unknown =
                input.keys().filter(|key| !declared(key)).cloned().collect::<Vec<_>>();
            unknown.sort();
            if params_descriptor.get("unknown_params").and_then(Value::as_str) == Some("refuse") {
                return Err(validation_error(
                    "request contains unknown parameters",
                    json!({"operation":operation_name,"parameters":unknown}),
                ));
            }
            for key in &unknown {
                input.remove(key);
                note_ignored_param(&operation_name, key);
            }
        }
    }
    let input = &*input;

    let mut selector_values = Map::new();
    for (name, requiredness) in selector_descriptors {
        match input.get(name) {
            Some(value) => {
                let raw = value.as_str().ok_or_else(|| {
                    validation_error(
                        "selector must be a string",
                        json!({"operation":operation_name,"parameter":name}),
                    )
                })?;
                Selector::parse(raw)?;
                selector_values.insert(name.clone(), value.clone());
            }
            None if requiredness == "required" => {
                return Err(validation_error(
                    "required selector is missing",
                    json!({"operation":operation_name,"parameter":name}),
                ));
            }
            None => {}
        }
    }

    let mut fields = Map::new();
    for (name, field) in field_descriptors {
        let field = field.as_object().ok_or_else(|| malformed_catalog(&operation_name, name))?;
        match input.get(name) {
            Some(value) => {
                validate_catalog_value(
                    value,
                    &field["type"],
                    ValuePath::root(&operation_name).field(name),
                    &HashMap::new(),
                )?;
                fields.insert(name.clone(), value.clone());
            }
            None if field["required"] == Value::Bool(true) => {
                return Err(validation_error(
                    "required parameter is missing",
                    json!({"operation":operation_name,"parameter":name}),
                ));
            }
            None => {
                if let Some(default) = field.get("default") {
                    fields.insert(name.clone(), default.clone());
                }
            }
        }
    }

    validate_param_alternatives(&operation_name, params_descriptor, input)?;
    validate_operation_constraints(operation, &fields, input)?;
    let selectors = serde_json::from_value(Value::Object(selector_values)).map_err(|error| {
        validation_error(
            "selectors could not be decoded",
            json!({"operation":operation_name,"error":error.to_string()}),
        )
    })?;
    Ok((selectors, fields))
}

/// Logs an ignored parameter once per (operation, name) per process: its name only, never
/// its value (a value may be a secret).
fn note_ignored_param(operation: &str, key: &str) {
    static SEEN: OnceLock<std::sync::Mutex<HashSet<(String, String)>>> = OnceLock::new();
    let seen = SEEN.get_or_init(Default::default);
    let mut seen = seen.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
    // Bounded: a client that sends a new name on every request stops being logged.
    if seen.len() < 1024 && seen.insert((operation.to_owned(), key.to_owned())) {
        eprintln!("cmux-tui: {operation}: ignored unknown parameter {key:?} (a newer client?)");
    }
}

pub fn contract_failure(
    operation_name: &str,
    contract: &str,
    violation: &ResourceError,
) -> ResourceError {
    ResourceError::operation_failed(
        operation_name,
        format!("operation {contract} violates the embedded catalog"),
        json!({
            "contract":contract,
            "violation_code":violation.code,
            "violation":violation.details,
        }),
    )
}

pub fn validate_operation_result(
    operation: ResourceOperation,
    result: &Value,
) -> Result<(), ResourceError> {
    let (operation_name, descriptor) = operation_descriptor(operation)?;
    let root = ValuePath::root(&operation_name);
    validate_catalog_value(result, &descriptor["result"], root.field("result"), &HashMap::new())
        .map_err(|violation| contract_failure(&operation_name, "result", &violation))
}

pub fn validate_operation_error(
    operation: ResourceOperation,
    error: ResourceError,
) -> ResourceError {
    let (operation_name, descriptor) = match operation_descriptor(operation) {
        Ok(descriptor) => descriptor,
        Err(violation) => return contract_failure("catalog.validate", "error", &violation),
    };
    let declared = descriptor["errors"]
        .as_array()
        .is_some_and(|errors| errors.iter().any(|code| code.as_str() == Some(&error.code)));
    if !declared {
        return ResourceError::operation_failed(
            operation_name,
            "operation emitted an error code absent from its catalog contract",
            json!({"contract":"error","emitted_code":error.code}),
        );
    }
    let Some(error_descriptor) = operation_catalog()["errors"].get(&error.code) else {
        return ResourceError::operation_failed(
            operation_name,
            "operation emitted an error absent from the catalog",
            json!({"contract":"error","emitted_code":error.code}),
        );
    };
    let retryable_matches = error_descriptor["retryable"].as_bool() == Some(error.retryable);
    let root = ValuePath::root(&operation_name);
    let of_error = root.field("error");
    let of_code = of_error.field(&error.code);
    let details = validate_catalog_value(
        &error.details,
        &error_descriptor["details"],
        of_code.field("details"),
        &HashMap::new(),
    );
    if retryable_matches && details.is_ok() {
        error
    } else {
        let violation = details.err().unwrap_or_else(|| {
            ResourceError::validation_invalid(
                Some("retryable"),
                "error retryability differs from the catalog",
            )
        });
        contract_failure(&operation_name, "error", &violation)
    }
}

pub fn validate_operation_outcome(
    operation: ResourceOperation,
    outcome: Result<Value, ResourceError>,
) -> Result<Value, ResourceError> {
    match outcome {
        Ok(result) => match validate_operation_result(operation, &result) {
            Ok(()) => Ok(result),
            Err(violation) => degrade_result(operation, result).ok_or(violation),
        },
        Err(error) => Err(validate_operation_error(operation, error)),
    }
}

/// A result that failed its catalog check only because it carries fields the catalog does not
/// list (a reducer ahead of its catalog, as `host_group` was in cmux#66145, where 279 of 279
/// `sidebar.get` calls on Leo's NIGHTLY failed): the same result with those fields removed, when
/// that passes. Each removed field is logged once per process by its place in the schema, never
/// its value. A result that still fails (a wrong type, a missing required field) stays refused.
///
/// Runs only after a failed check, so a result that passes pays nothing for it.
fn degrade_result(operation: ResourceOperation, mut result: Value) -> Option<Value> {
    let (operation_name, descriptor) = operation_descriptor(operation).ok()?;
    let mut place = format!("{operation_name}.result");
    let mut dropped = Vec::new();
    prune_unknown_fields(
        &mut result,
        &descriptor["result"],
        &HashMap::new(),
        &mut place,
        &mut dropped,
    );
    if dropped.is_empty() || validate_operation_result(operation, &result).is_err() {
        return None;
    }
    for place in dropped {
        note_dropped_result_field(&place);
    }
    Some(result)
}

/// Removes, at every level of `value`, the fields its catalog type (`extra: false`) does not
/// list, and records each by its schema place (`sidebar.get.result.sections[].host_group`).
/// A union keeps the one variant that the pruned value then matches; with none or several, it
/// is left as it is (and the check after refuses it).
fn prune_unknown_fields(
    value: &mut Value,
    descriptor: &Value,
    parameters: &HashMap<String, Value>,
    place: &mut String,
    dropped: &mut Vec<String>,
) {
    let catalog = operation_catalog();
    match descriptor["kind"].as_str() {
        Some("object") => {
            let (Some(object), Some(fields)) =
                (value.as_object_mut(), descriptor["fields"].as_object())
            else {
                return;
            };
            if descriptor["extra"] == Value::Bool(false) {
                let mut unknown = object
                    .keys()
                    .filter(|name| !fields.contains_key(*name))
                    .cloned()
                    .collect::<Vec<_>>();
                unknown.sort();
                for name in unknown {
                    object.remove(&name);
                    dropped.push(format!("{place}.{name}"));
                }
            }
            for (name, field) in fields {
                if let Some(inner) = object.get_mut(name) {
                    let length = place.len();
                    place.push('.');
                    place.push_str(name);
                    prune_unknown_fields(inner, &field["type"], parameters, place, dropped);
                    place.truncate(length);
                }
            }
        }
        Some("array") => {
            if let Some(items) = value.as_array_mut() {
                let length = place.len();
                place.push_str("[]");
                for item in items {
                    prune_unknown_fields(item, &descriptor["items"], parameters, place, dropped);
                }
                place.truncate(length);
            }
        }
        Some("map") => {
            if let Some(values) = value.as_object_mut() {
                let length = place.len();
                place.push_str("{}");
                for item in values.values_mut() {
                    prune_unknown_fields(item, &descriptor["values"], parameters, place, dropped);
                }
                place.truncate(length);
            }
        }
        Some("nullable") if !value.is_null() => {
            prune_unknown_fields(value, &descriptor["value"], parameters, place, dropped);
        }
        Some("ref") => {
            if let Some(target) =
                descriptor["name"].as_str().and_then(|name| catalog["types"].get(name))
            {
                prune_unknown_fields(value, target, parameters, place, dropped);
            }
        }
        Some("apply") => {
            let Some(generic) =
                descriptor["name"].as_str().and_then(|name| catalog["generics"].get(name))
            else {
                return;
            };
            let (Some(names), Some(arguments)) =
                (generic["parameters"].as_array(), descriptor["arguments"].as_array())
            else {
                return;
            };
            let mut bindings = parameters.clone();
            for (name, argument) in names.iter().zip(arguments) {
                if let Some(name) = name.as_str() {
                    bindings.insert(name.to_string(), argument.clone());
                }
            }
            prune_unknown_fields(value, &generic["body"], &bindings, place, dropped);
        }
        Some("parameter") => {
            if let Some(target) = descriptor["name"].as_str().and_then(|name| parameters.get(name))
            {
                let target = target.clone();
                prune_unknown_fields(value, &target, parameters, place, dropped);
            }
        }
        Some("union") => {
            let Some(variants) = descriptor["variants"].as_array() else { return };
            let trial = ValuePath::root("").quiet();
            let mut fits = variants.iter().filter_map(|variant| {
                let mut candidate = value.clone();
                let mut candidate_dropped = Vec::new();
                prune_unknown_fields(
                    &mut candidate,
                    variant,
                    parameters,
                    place,
                    &mut candidate_dropped,
                );
                check_value(&candidate, variant, trial, parameters)
                    .is_ok()
                    .then_some((candidate, candidate_dropped))
            });
            if let (Some((candidate, candidate_dropped)), None) = (fits.next(), fits.next()) {
                *value = candidate;
                dropped.extend(candidate_dropped);
            }
        }
        _ => {}
    }
}

/// Logs a result field the daemon removed because its catalog does not list it, once per schema
/// place per process (bounded like `note_ignored_param`).
fn note_dropped_result_field(place: &str) {
    static SEEN: OnceLock<std::sync::Mutex<HashSet<String>>> = OnceLock::new();
    let seen = SEEN.get_or_init(Default::default);
    let mut seen = seen.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
    if seen.len() < 1024 && seen.insert(place.to_owned()) {
        eprintln!(
            "cmux-tui: dropped result field {place:?}: the embedded catalog does not list it (catalog behind the reducer?)"
        );
    }
}

/// Where a checked value is in its document: the steps from the root, each one borrowed from the
/// caller that made it. The path's text (`workspace.list.result.items[3].id`) is written only for
/// a value that fails, so the check of a value that passes builds no path string, whatever the
/// number of its fields and items.
///
/// A union tries its value against each variant only to count the variants that pass. Such a
/// trial is `quiet`: a failure in it makes no error value and no text.
#[derive(Clone, Copy)]
pub struct ValuePath<'a> {
    parent: Option<&'a ValuePath<'a>>,
    step: PathStep<'a>,
    quiet: bool,
}

#[derive(Clone, Copy)]
enum PathStep<'a> {
    Root(&'a str),
    Field(&'a str),
    Index(usize),
}

/// A value that fails its catalog type.
enum Fault {
    Told(ResourceError),
    /// From a quiet path: the caller reads only that the value failed.
    Quiet,
}

impl From<ResourceError> for Fault {
    fn from(error: ResourceError) -> Self {
        Self::Told(error)
    }
}

impl<'a> ValuePath<'a> {
    pub fn root(name: &'a str) -> Self {
        Self { parent: None, step: PathStep::Root(name), quiet: false }
    }

    /// The path of the field `name` of the value at this path.
    pub fn field<'b>(&'b self, name: &'b str) -> ValuePath<'b> {
        ValuePath { parent: Some(self), step: PathStep::Field(name), quiet: self.quiet }
    }

    /// The path of the item `index` of the array at this path.
    fn index(&self, index: usize) -> ValuePath<'_> {
        ValuePath { parent: Some(self), step: PathStep::Index(index), quiet: self.quiet }
    }

    /// This path for a trial whose failure nobody reads.
    fn quiet(self) -> Self {
        Self { quiet: true, ..self }
    }

    /// The path's text, as the errors of the check name it.
    fn text(&self) -> String {
        let mut text = String::new();
        self.write(&mut text);
        text
    }

    fn write(&self, text: &mut String) {
        if let Some(parent) = self.parent {
            parent.write(text);
        }
        match self.step {
            PathStep::Root(name) => text.push_str(name),
            PathStep::Field(name) => {
                text.push('.');
                text.push_str(name);
            }
            PathStep::Index(index) => {
                text.push('[');
                text.push_str(&index.to_string());
                text.push(']');
            }
        }
    }

    /// The fault of the value at this path: `error` makes its error from the path's text, and
    /// does not run on a quiet path.
    fn fault(&self, error: impl FnOnce(&str) -> ResourceError) -> Fault {
        if self.quiet { Fault::Quiet } else { Fault::Told(error(&self.text())) }
    }

    fn invalid(&self, message: &str) -> Fault {
        self.fault(|path| invalid_value(path, message))
    }

    fn malformed(&self, field: &str) -> Fault {
        self.fault(|path| malformed_catalog(path, field))
    }
}

pub fn validate_catalog_value(
    value: &Value,
    descriptor: &Value,
    path: ValuePath<'_>,
    parameters: &HashMap<String, Value>,
) -> Result<(), ResourceError> {
    check_value(value, descriptor, path, parameters).map_err(|fault| match fault {
        Fault::Told(error) => error,
        // Only a quiet path makes this fault, and no caller of this function gives one.
        Fault::Quiet => invalid_value(&path.text(), "value does not match its catalog type"),
    })
}

fn check_value(
    value: &Value,
    descriptor: &Value,
    path: ValuePath<'_>,
    parameters: &HashMap<String, Value>,
) -> Result<(), Fault> {
    let kind = descriptor["kind"].as_str().ok_or_else(|| {
        path.fault(|path| {
            ResourceError::operation_failed(
                "catalog.validate",
                "catalog type omitted its kind",
                json!({"path":path}),
            )
        })
    })?;
    match kind {
        "primitive" => check_primitive(value, descriptor, path),
        "enum" => {
            let matches =
                descriptor["values"].as_array().is_some_and(|values| values.contains(value));
            matches.then_some(()).ok_or_else(|| path.invalid("value is outside the allowed enum"))
        }
        "array" => {
            let values = value.as_array().ok_or_else(|| path.invalid("value must be an array"))?;
            check_length(values.len(), descriptor, path, "items")?;
            for (index, item) in values.iter().enumerate() {
                check_value(item, &descriptor["items"], path.index(index), parameters)?;
            }
            Ok(())
        }
        "map" => {
            let values =
                value.as_object().ok_or_else(|| path.invalid("value must be an object map"))?;
            for (name, item) in values {
                check_value(item, &descriptor["values"], path.field(name), parameters)?;
            }
            Ok(())
        }
        "nullable" => {
            if value.is_null() {
                Ok(())
            } else {
                check_value(value, &descriptor["value"], path, parameters)
            }
        }
        "object" => check_object(value, descriptor, path, parameters),
        "ref" => {
            let name = descriptor["name"].as_str().ok_or_else(|| path.malformed("ref.name"))?;
            let target =
                operation_catalog()["types"].get(name).ok_or_else(|| path.malformed(name))?;
            check_value(value, target, path, parameters)
        }
        "apply" => {
            let name = descriptor["name"].as_str().ok_or_else(|| path.malformed("apply.name"))?;
            let generic =
                operation_catalog()["generics"].get(name).ok_or_else(|| path.malformed(name))?;
            let names = generic["parameters"]
                .as_array()
                .ok_or_else(|| path.malformed("generic.parameters"))?;
            let arguments = descriptor["arguments"]
                .as_array()
                .ok_or_else(|| path.malformed("apply.arguments"))?;
            if names.len() != arguments.len() {
                return Err(path.malformed("generic argument count"));
            }
            let mut bindings = parameters.clone();
            for (name, argument) in names.iter().zip(arguments) {
                let name = name.as_str().ok_or_else(|| path.malformed("generic parameter"))?;
                bindings.insert(name.to_string(), argument.clone());
            }
            check_value(value, &generic["body"], path, &bindings)
        }
        "parameter" => {
            let name =
                descriptor["name"].as_str().ok_or_else(|| path.malformed("parameter.name"))?;
            let target = parameters.get(name).ok_or_else(|| path.malformed(name))?;
            check_value(value, target, path, parameters)
        }
        "selector" => {
            let raw = value.as_str().ok_or_else(|| path.invalid("selector must be a string"))?;
            Selector::parse(raw)?;
            Ok(())
        }
        "resource_id" => check_resource_id(value, descriptor, path),
        "union" => {
            let variants = descriptor["variants"]
                .as_array()
                .ok_or_else(|| path.malformed("union.variants"))?;
            // Each trial is quiet: the union reads only how many variants pass.
            let trial = path.quiet();
            let successes = variants
                .iter()
                .filter(|variant| check_value(value, variant, trial, parameters).is_ok())
                .count();
            if successes == 1 {
                Ok(())
            } else {
                Err(path.invalid("value must match exactly one union variant"))
            }
        }
        _ => Err(path.malformed(kind)),
    }
}

fn check_primitive(value: &Value, descriptor: &Value, path: ValuePath<'_>) -> Result<(), Fault> {
    let name = descriptor["name"].as_str().ok_or_else(|| path.malformed("primitive.name"))?;
    match name {
        "json" => Ok(()),
        "string" => {
            let raw = value.as_str().ok_or_else(|| path.invalid("value must be a string"))?;
            check_length(raw.len(), descriptor, path, "UTF-8 bytes")
        }
        "base64" => {
            let raw =
                value.as_str().ok_or_else(|| path.invalid("value must be a base64 string"))?;
            base64::engine::general_purpose::STANDARD
                .decode(raw)
                .map(|_| ())
                .map_err(|_| path.invalid("value must use canonical base64"))
        }
        "boolean" => {
            value.is_boolean().then_some(()).ok_or_else(|| path.invalid("value must be a boolean"))
        }
        // The text is read where it is: no copy of the value for the parse.
        "decimal" => value
            .as_str()
            .and_then(WireDecimal::parse)
            .map(|_| ())
            .ok_or_else(|| path.invalid("value must be an unsigned decimal string")),
        "float64" => {
            let number = value
                .as_f64()
                .filter(|number| number.is_finite())
                .ok_or_else(|| path.invalid("value must be a finite number"))?;
            check_number(number, descriptor, path)
        }
        "uint16" => {
            let number = value
                .as_u64()
                .filter(|number| *number <= u16::MAX.into())
                .ok_or_else(|| path.invalid("value must be an unsigned 16-bit integer"))?;
            check_number(number as f64, descriptor, path)
        }
        "uint32" => {
            let number = value
                .as_u64()
                .filter(|number| *number <= u32::MAX.into())
                .ok_or_else(|| path.invalid("value must be an unsigned 32-bit integer"))?;
            check_number(number as f64, descriptor, path)
        }
        "int32" => {
            let number = value
                .as_i64()
                .filter(|number| i32::try_from(*number).is_ok())
                .ok_or_else(|| path.invalid("value must be a signed 32-bit integer"))?;
            check_number(number as f64, descriptor, path)
        }
        _ => Err(path.malformed(name)),
    }
}

fn check_object(
    value: &Value,
    descriptor: &Value,
    path: ValuePath<'_>,
    parameters: &HashMap<String, Value>,
) -> Result<(), Fault> {
    let object = value.as_object().ok_or_else(|| path.invalid("value must be an object"))?;
    let fields = descriptor["fields"].as_object().ok_or_else(|| path.malformed("object.fields"))?;
    if descriptor["extra"] == Value::Bool(false)
        && object.keys().any(|name| !fields.contains_key(name))
    {
        // The list of the unknown fields is made for the error only.
        return Err(path.fault(|path| {
            let mut unknown = object
                .keys()
                .filter(|name| !fields.contains_key(*name))
                .cloned()
                .collect::<Vec<_>>();
            unknown.sort();
            validation_error(
                "object contains unknown fields",
                json!({"path":path,"fields":unknown}),
            )
        }));
    }
    for (name, field) in fields {
        let field = field.as_object().ok_or_else(|| path.malformed(name))?;
        match object.get(name) {
            Some(value) => check_value(value, &field["type"], path.field(name), parameters)?,
            None if field["required"] == Value::Bool(true) => {
                return Err(path.fault(|path| {
                    validation_error(
                        "required object field is missing",
                        json!({"path":path,"field":name}),
                    )
                }));
            }
            None => {}
        }
    }
    Ok(())
}

fn check_resource_id(value: &Value, descriptor: &Value, path: ValuePath<'_>) -> Result<(), Fault> {
    let resource =
        descriptor["resource"].as_str().ok_or_else(|| path.malformed("resource_id.resource"))?;
    let prefix = match resource {
        "workspace" => "ws",
        "terminal" => "term",
        "frontend_projection" => "projection",
        "pairing_request" => "pairing",
        other => other,
    };
    let raw = value.as_str().ok_or_else(|| path.invalid("resource id must be a string"))?;
    let payload = raw
        .strip_prefix(prefix)
        .and_then(|rest| rest.strip_prefix('_'))
        .ok_or_else(|| path.invalid("resource id has the wrong type prefix"))?;
    if payload.len() == 32
        && payload.bytes().all(|byte| byte.is_ascii_digit() || (b'a'..=b'f').contains(&byte))
    {
        Ok(())
    } else {
        Err(path.invalid("resource id must contain 32 lowercase hex digits"))
    }
}

fn check_length(
    length: usize,
    descriptor: &Value,
    path: ValuePath<'_>,
    unit: &str,
) -> Result<(), Fault> {
    if descriptor["min_length"]
        .as_u64()
        .or_else(|| descriptor["min_items"].as_u64())
        .is_some_and(|minimum| length < minimum as usize)
    {
        return Err(path.fault(|path| invalid_value(path, &format!("value has too few {unit}"))));
    }
    if descriptor["max_length"]
        .as_u64()
        .or_else(|| descriptor["max_items"].as_u64())
        .is_some_and(|maximum| length > maximum as usize)
    {
        return Err(path.fault(|path| invalid_value(path, &format!("value has too many {unit}"))));
    }
    Ok(())
}

fn check_number(number: f64, descriptor: &Value, path: ValuePath<'_>) -> Result<(), Fault> {
    if descriptor["minimum"].as_f64().is_some_and(|minimum| number < minimum)
        || descriptor["maximum"].as_f64().is_some_and(|maximum| number > maximum)
    {
        return Err(path.invalid("number is outside its allowed range"));
    }
    Ok(())
}

pub fn validate_param_alternatives(
    operation: &str,
    descriptor: &Map<String, Value>,
    input: &Map<String, Value>,
) -> Result<(), ResourceError> {
    let Some(alternatives) = descriptor.get("one_of").and_then(Value::as_array) else {
        return Ok(());
    };
    let matches = alternatives
        .iter()
        .filter(|alternative| {
            alternative["required"].as_array().is_none_or(|required| {
                required.iter().filter_map(Value::as_str).all(|name| input.contains_key(name))
            }) && alternative["forbidden"].as_array().is_none_or(|forbidden| {
                forbidden.iter().filter_map(Value::as_str).all(|name| !input.contains_key(name))
            })
        })
        .count();
    if matches == 1 {
        Ok(())
    } else {
        Err(validation_error(
            "request must match exactly one parameter alternative",
            json!({"operation":operation}),
        ))
    }
}

pub fn validate_operation_constraints(
    operation: ResourceOperation,
    fields: &Map<String, Value>,
    supplied: &Map<String, Value>,
) -> Result<(), ResourceError> {
    if matches!(operation, ResourceOperation::TabRename | ResourceOperation::WorkspaceRename) {
        parse_name_update_fields(fields)?;
    }
    if operation == ResourceOperation::WorkspaceCreate
        && fields.get("initial_content").and_then(Value::as_str) == Some("empty")
        && let Some(field) = ["cwd", "argv", "shell"].into_iter().find(|f| fields.contains_key(*f))
    {
        return Err(invalid_value(
            &format!("workspace.create.{field}"),
            "an empty workspace has no terminal to launch",
        ));
    }
    if matches!(
        operation,
        ResourceOperation::WorkspaceCreate
            | ResourceOperation::PaneSplit
            | ResourceOperation::PaneCreate
            | ResourceOperation::ScreenCreate
            | ResourceOperation::TabCreateTerminal
    ) && fields.contains_key("argv")
        && fields.contains_key("shell")
    {
        return Err(invalid_value(
            &format!("{}.shell", operation_name(operation)),
            "argv and shell are exclusive",
        ));
    }
    if matches!(
        operation,
        ResourceOperation::PaneRun
            | ResourceOperation::PaneSplit
            | ResourceOperation::WorkspaceRun
            | ResourceOperation::WorkspaceCreate
            | ResourceOperation::PaneCreate
            | ResourceOperation::ScreenCreate
            | ResourceOperation::TabCreateTerminal
    ) && let Some(argv) = fields.get("argv").and_then(Value::as_array)
        && argv.first().and_then(Value::as_str).is_none_or(str::is_empty)
    {
        return Err(invalid_value(
            &format!("{}.argv[0]", operation_name(operation)),
            "argv[0] must be non-empty",
        ));
    }
    if matches!(
        operation,
        ResourceOperation::BrowserAttach
            | ResourceOperation::TabCreateBrowser
            | ResourceOperation::PaneCreate
            | ResourceOperation::PaneRun
            | ResourceOperation::PaneSplit
            | ResourceOperation::TabCreateTerminal
            | ResourceOperation::TerminalAttach
            | ResourceOperation::WorkspaceRun
    ) {
        let first = if matches!(
            operation,
            ResourceOperation::BrowserAttach | ResourceOperation::TabCreateBrowser
        ) {
            "width_px"
        } else {
            "cols"
        };
        let second = if first == "width_px" { "height_px" } else { "rows" };
        if fields.contains_key(first) != fields.contains_key(second) {
            return Err(validation_error(
                "paired size parameters must be sent together",
                json!({"operation":operation_name(operation),"parameters":[first,second]}),
            ));
        }
    }
    match operation {
        ResourceOperation::ClientMetadataUpdate => {
            require_any(supplied, operation, &["name", "kind", "capabilities"])?;
        }
        ResourceOperation::SessionTerminalDefaultsUpdate => {
            require_any(
                supplied,
                operation,
                &[
                    "foreground",
                    "background",
                    "cursor",
                    "selection_background",
                    "selection_foreground",
                    "palette",
                    "cursor_style",
                    "cursor_blink",
                    "complete",
                ],
            )?;
        }
        ResourceOperation::SessionJournalSubscribe
            if supplied.contains_key("cursor") && supplied.contains_key("start") =>
        {
            return Err(validation_error(
                "journal cursor and start are mutually exclusive",
                json!({"operation":operation_name(operation),"parameters":["cursor","start"]}),
            ));
        }
        ResourceOperation::PaneSplitRatioSet | ResourceOperation::PaneSplit => {
            if let Some(ratio) = fields.get("ratio").and_then(Value::as_f64)
                && !(0.0 < ratio && ratio < 1.0)
            {
                return Err(invalid_value(
                    &format!("{}.ratio", operation_name(operation)),
                    "ratio must be greater than zero and less than one",
                ));
            }
        }
        ResourceOperation::BrowserInputMouse => validate_browser_mouse(fields)?,
        ResourceOperation::TerminalInputMouse => validate_terminal_mouse(fields)?,
        _ => {}
    }
    Ok(())
}

pub fn require_any(
    fields: &Map<String, Value>,
    operation: ResourceOperation,
    names: &[&str],
) -> Result<(), ResourceError> {
    if names.iter().any(|name| fields.contains_key(*name)) {
        Ok(())
    } else {
        Err(validation_error(
            "at least one update parameter is required",
            json!({"operation":operation_name(operation),"parameters":names}),
        ))
    }
}

pub fn malformed_catalog(operation: &str, field: &str) -> ResourceError {
    ResourceError::operation_failed(
        operation,
        "embedded operation catalog is malformed",
        json!({"field":field}),
    )
}

pub fn invalid_value(path: &str, message: &str) -> ResourceError {
    validation_error(message, json!({"path":path}))
}
