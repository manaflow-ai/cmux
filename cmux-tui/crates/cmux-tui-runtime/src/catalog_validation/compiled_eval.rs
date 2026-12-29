//! Runtime validation over the pre-compiled [`CompiledCatalog`] IR.

use serde_json::{Map, Value, json};

use super::compiled::{
    CompiledCatalog, CompiledObject, CompiledPrimitive, CompiledType, TypeId, compiled_catalog,
};
use super::{
    Fault, ValuePath, invalid_value, note_ignored_param, validate_operation_constraints,
    validation_error,
};
use crate::resource::{ResourceError, ResourceOperation, Selector, WireDecimal};
use crate::resource_selector_types::ResourceSelectors;

/// Standard RFC 4648 base64 decode table: 0..63 for valid symbols, 0xFF otherwise.
#[rustfmt::skip]
const B64_DEC: [u8; 256] = [
    0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF,
    0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF,
    0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x3E, 0xFF, 0xFF, 0xFF, 0x3F,
    0x34, 0x35, 0x36, 0x37, 0x38, 0x39, 0x3A, 0x3B, 0x3C, 0x3D, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF,
    0xFF, 0x00, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0x0A, 0x0B, 0x0C, 0x0D, 0x0E,
    0x0F, 0x10, 0x11, 0x12, 0x13, 0x14, 0x15, 0x16, 0x17, 0x18, 0x19, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF,
    0xFF, 0x1A, 0x1B, 0x1C, 0x1D, 0x1E, 0x1F, 0x20, 0x21, 0x22, 0x23, 0x24, 0x25, 0x26, 0x27, 0x28,
    0x29, 0x2A, 0x2B, 0x2C, 0x2D, 0x2E, 0x2F, 0x30, 0x31, 0x32, 0x33, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF,
    0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF,
    0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF,
    0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF,
    0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF,
    0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF,
    0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF,
    0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF,
    0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF,
];

#[inline]
fn b64_val(byte: u8) -> u8 {
    B64_DEC.get(usize::from(byte)).copied().unwrap_or(0xFF)
}

/// Zero-allocation validator matching `base64::engine::general_purpose::STANDARD.decode`.
#[inline]
pub(super) fn is_valid_standard_base64(input: &str) -> bool {
    let bytes = input.as_bytes();
    if bytes.is_empty() {
        return true;
    }
    if (bytes.len() & 3) != 0 {
        return false;
    }
    let Some((prefix, last)) = bytes.split_last_chunk::<4>() else {
        return false;
    };
    for chunk in prefix.chunks_exact(4) {
        let (b0, b1, b2, b3) = match chunk {
            &[b0, b1, b2, b3] => (b0, b1, b2, b3),
            _ => return false,
        };
        let combined = b64_val(b0) | b64_val(b1) | b64_val(b2) | b64_val(b3);
        if combined >= 64 {
            return false;
        }
    }
    let [b0, b1, b2, b3] = *last;
    let v0 = b64_val(b0);
    let v1 = b64_val(b1);
    if (v0 | v1) >= 64 {
        return false;
    }
    if b2 == b'=' {
        return b3 == b'=' && (v1 & 0x0F) == 0;
    }
    let v2 = b64_val(b2);
    if v2 >= 64 {
        return false;
    }
    if b3 == b'=' {
        return (v2 & 0x03) == 0;
    }
    b64_val(b3) < 64
}

pub(super) fn validate_params_compiled(
    operation: ResourceOperation,
    params: &mut Value,
) -> Result<(ResourceSelectors, Map<String, Value>), ResourceError> {
    let operation_name = operation.wire_name();
    let catalog = compiled_catalog();
    let op = catalog.operation(operation).ok_or_else(|| {
        ResourceError::operation_failed(
            operation_name,
            "operation is absent from the embedded catalog",
            json!({}),
        )
    })?;
    let Some(compiled_params) = &op.params else {
        return Err(ResourceError::operation_failed(
            operation_name,
            "operation catalog params are malformed",
            json!({}),
        ));
    };

    let Some(input) = params.as_object_mut() else {
        return Err(validation_error(
            "params must be an object",
            json!({"operation": operation_name}),
        ));
    };
    if !compiled_params.extra && input.keys().any(|key| !compiled_params.is_declared(key)) {
        let mut unknown = input
            .keys()
            .filter(|key| !compiled_params.is_declared(key))
            .cloned()
            .collect::<Vec<_>>();
        unknown.sort();
        if compiled_params.refuse_unknown {
            return Err(validation_error(
                "request contains unknown parameters",
                json!({"operation": operation_name, "parameters": unknown}),
            ));
        }
        for key in &unknown {
            input.remove(key);
            note_ignored_param(operation_name, key);
        }
    }
    let input = &*input;

    let mut selectors = ResourceSelectors::default();
    for sel in &compiled_params.selectors {
        match input.get(sel.name.as_ref()) {
            Some(value) => {
                let raw = value.as_str().ok_or_else(|| {
                    validation_error(
                        "selector must be a string",
                        json!({"operation": operation_name, "parameter": sel.name.as_ref()}),
                    )
                })?;
                Selector::validate(raw)?;
                if let Some(slot) = sel.slot {
                    slot.set(&mut selectors, raw.to_owned());
                } else {
                    return Err(validation_error(
                        "selectors could not be decoded",
                        json!({"operation": operation_name, "error": format!("unknown selector {}", sel.name)}),
                    ));
                }
            }
            None if sel.required => {
                return Err(validation_error(
                    "required selector is missing",
                    json!({"operation": operation_name, "parameter": sel.name.as_ref()}),
                ));
            }
            None => {}
        }
    }

    let mut fields = Map::new();
    let root = ValuePath::root(operation_name);
    for field in &compiled_params.fields {
        match input.get(field.name.as_ref()) {
            Some(value) => {
                check_compiled(catalog, value, field.ty, root.field(field.name.as_ref()))
                    .map_err(|fault| fault.into_error(root.field(field.name.as_ref())))?;
                fields.insert(field.name.as_ref().to_owned(), value.clone());
            }
            None if field.required => {
                return Err(validation_error(
                    "required parameter is missing",
                    json!({"operation": operation_name, "parameter": field.name.as_ref()}),
                ));
            }
            None => {
                if let Some(default) = &field.default {
                    fields.insert(field.name.as_ref().to_owned(), default.clone());
                }
            }
        }
    }

    if let Some(alternatives) = &compiled_params.one_of {
        let mut matches = 0usize;
        for alt in alternatives {
            let ok = alt.required.iter().all(|name| input.contains_key(name.as_ref()))
                && alt.forbidden.iter().all(|name| !input.contains_key(name.as_ref()));
            if ok {
                matches = matches.saturating_add(1);
                if matches > 1 {
                    break;
                }
            }
        }
        if matches != 1 {
            return Err(validation_error(
                "request must match exactly one parameter alternative",
                json!({"operation": operation_name}),
            ));
        }
    }

    validate_operation_constraints(operation, &fields, input)?;
    Ok((selectors, fields))
}

pub(super) fn validate_result_compiled(
    operation: ResourceOperation,
    result: &Value,
) -> Result<(), ResourceError> {
    let operation_name = operation.wire_name();
    let catalog = compiled_catalog();
    let op = catalog.operation(operation).ok_or_else(|| {
        ResourceError::operation_failed(
            operation_name,
            "operation is absent from the embedded catalog",
            json!({}),
        )
    })?;
    let root = ValuePath::root(operation_name);
    let path = root.field("result");
    check_compiled(catalog, result, op.result, path)
        .map_err(|fault| super::contract_failure(operation_name, "result", &fault.into_error(path)))
}

pub(super) fn validate_error_compiled(
    operation: ResourceOperation,
    error: ResourceError,
) -> ResourceError {
    let operation_name = operation.wire_name();
    let catalog = compiled_catalog();
    let Some(op) = catalog.operation(operation) else {
        let violation = ResourceError::operation_failed(
            operation_name,
            "operation is absent from the embedded catalog",
            json!({}),
        );
        return super::contract_failure("catalog.validate", "error", &violation);
    };
    let declared = op.errors.iter().any(|code| code.as_ref() == error.code);
    if !declared {
        return ResourceError::operation_failed(
            operation_name,
            "operation emitted an error code absent from its catalog contract",
            json!({"contract": "error", "emitted_code": error.code}),
        );
    }
    let Some(error_descriptor) = catalog.errors.get(error.code.as_str()) else {
        return ResourceError::operation_failed(
            operation_name,
            "operation emitted an error absent from the catalog",
            json!({"contract": "error", "emitted_code": error.code}),
        );
    };
    let retryable_matches = error_descriptor.retryable == Some(error.retryable);
    let root = ValuePath::root(operation_name);
    let of_error = root.field("error");
    let of_code = of_error.field(&error.code);
    let details_path = of_code.field("details");
    let details = check_compiled(catalog, &error.details, error_descriptor.details, details_path)
        .map_err(|fault| fault.into_error(details_path));
    if retryable_matches && details.is_ok() {
        error
    } else {
        let violation = details.err().unwrap_or_else(|| {
            ResourceError::validation_invalid(
                Some("retryable"),
                "error retryability differs from the catalog",
            )
        });
        super::contract_failure(operation_name, "error", &violation)
    }
}

pub(super) fn check_compiled(
    catalog: &CompiledCatalog,
    value: &Value,
    ty: TypeId,
    path: ValuePath<'_>,
) -> Result<(), Fault> {
    let Some(node) = catalog.types.get(ty) else {
        return Err(path.malformed("type"));
    };
    match node {
        CompiledType::Alias(target) => check_compiled(catalog, value, *target, path),
        CompiledType::Primitive(prim) => check_compiled_primitive(value, prim, path),
        CompiledType::EnumStrings(allowed) => {
            let matches = value
                .as_str()
                .is_some_and(|raw| allowed.iter().any(|candidate| candidate.as_ref() == raw));
            matches.then_some(()).ok_or_else(|| path.invalid("value is outside the allowed enum"))
        }
        CompiledType::EnumValues(allowed) => {
            let matches = allowed.iter().any(|candidate| candidate == value);
            matches.then_some(()).ok_or_else(|| path.invalid("value is outside the allowed enum"))
        }
        CompiledType::Array { items, min, max } => {
            let values = value.as_array().ok_or_else(|| path.invalid("value must be an array"))?;
            check_compiled_length(values.len(), *min, *max, path, "items")?;
            for (index, item) in values.iter().enumerate() {
                check_compiled(catalog, item, *items, path.index(index))?;
            }
            Ok(())
        }
        CompiledType::Map { values: value_ty } => {
            let map =
                value.as_object().ok_or_else(|| path.invalid("value must be an object map"))?;
            for (name, item) in map {
                check_compiled(catalog, item, *value_ty, path.field(name))?;
            }
            Ok(())
        }
        CompiledType::Nullable(inner) => {
            if value.is_null() {
                Ok(())
            } else {
                check_compiled(catalog, value, *inner, path)
            }
        }
        CompiledType::Object(obj) => check_compiled_object(catalog, value, obj, path),
        CompiledType::Selector => {
            let raw = value.as_str().ok_or_else(|| path.invalid("selector must be a string"))?;
            Selector::validate(raw)?;
            Ok(())
        }
        CompiledType::ResourceId { prefix } => {
            let raw = value.as_str().ok_or_else(|| path.invalid("resource id must be a string"))?;
            let payload = raw
                .strip_prefix(prefix.as_ref())
                .and_then(|rest| rest.strip_prefix('_'))
                .ok_or_else(|| path.invalid("resource id has the wrong type prefix"))?;
            if payload.len() == 32
                && payload
                    .bytes()
                    .all(|byte| byte.is_ascii_digit() || (b'a'..=b'f').contains(&byte))
            {
                Ok(())
            } else {
                Err(path.invalid("resource id must contain 32 lowercase hex digits"))
            }
        }
        CompiledType::Union(variants) => {
            let trial = path.quiet();
            let mut successes = 0usize;
            for &variant in variants {
                if check_compiled(catalog, value, variant, trial).is_ok() {
                    successes = successes.saturating_add(1);
                    if successes > 1 {
                        break;
                    }
                }
            }
            if successes == 1 {
                Ok(())
            } else {
                Err(path.invalid("value must match exactly one union variant"))
            }
        }
        CompiledType::MissingKind => Err(path.fault(|path| {
            ResourceError::operation_failed(
                "catalog.validate",
                "catalog type omitted its kind",
                json!({"path": path}),
            )
        })),
        CompiledType::Malformed(field) => Err(path.malformed(field)),
    }
}

#[inline]
fn check_compiled_primitive(
    value: &Value,
    prim: &CompiledPrimitive,
    path: ValuePath<'_>,
) -> Result<(), Fault> {
    match prim {
        CompiledPrimitive::Json => Ok(()),
        CompiledPrimitive::String { min, max } => {
            let raw = value.as_str().ok_or_else(|| path.invalid("value must be a string"))?;
            check_compiled_length(raw.len(), *min, *max, path, "UTF-8 bytes")
        }
        CompiledPrimitive::Base64 => {
            let raw =
                value.as_str().ok_or_else(|| path.invalid("value must be a base64 string"))?;
            if is_valid_standard_base64(raw) {
                Ok(())
            } else {
                Err(path.invalid("value must use canonical base64"))
            }
        }
        CompiledPrimitive::Boolean => {
            value.is_boolean().then_some(()).ok_or_else(|| path.invalid("value must be a boolean"))
        }
        CompiledPrimitive::Decimal => value
            .as_str()
            .and_then(WireDecimal::parse)
            .map(|_| ())
            .ok_or_else(|| path.invalid("value must be an unsigned decimal string")),
        CompiledPrimitive::Float64 { min, max } => {
            let number = value
                .as_f64()
                .filter(|number| number.is_finite())
                .ok_or_else(|| path.invalid("value must be a finite number"))?;
            check_compiled_number(number, *min, *max, path)
        }
        CompiledPrimitive::Uint16 { min, max } => {
            let number = value
                .as_u64()
                .filter(|number| *number <= u64::from(u16::MAX))
                .ok_or_else(|| path.invalid("value must be an unsigned 16-bit integer"))?;
            check_compiled_number(number as f64, *min, *max, path)
        }
        CompiledPrimitive::Uint32 { min, max } => {
            let number = value
                .as_u64()
                .filter(|number| *number <= u64::from(u32::MAX))
                .ok_or_else(|| path.invalid("value must be an unsigned 32-bit integer"))?;
            check_compiled_number(number as f64, *min, *max, path)
        }
        CompiledPrimitive::Int32 { min, max } => {
            let number = value
                .as_i64()
                .filter(|number| i32::try_from(*number).is_ok())
                .ok_or_else(|| path.invalid("value must be a signed 32-bit integer"))?;
            check_compiled_number(number as f64, *min, *max, path)
        }
    }
}

fn check_compiled_object(
    catalog: &CompiledCatalog,
    value: &Value,
    obj: &CompiledObject,
    path: ValuePath<'_>,
) -> Result<(), Fault> {
    let object = value.as_object().ok_or_else(|| path.invalid("value must be an object"))?;
    if !obj.extra && obj.has_unknown_key(object) {
        return Err(path.fault(|path| {
            let mut unknown =
                object.keys().filter(|name| !obj.has_field(name)).cloned().collect::<Vec<_>>();
            unknown.sort();
            validation_error(
                "object contains unknown fields",
                json!({"path": path, "fields": unknown}),
            )
        }));
    }
    let mut entries = object.iter().peekable();
    for field in &obj.fields {
        let field_name = field.name.as_ref();
        let matched = loop {
            match entries.peek() {
                Some(&(key, _)) => match key.as_str().cmp(field_name) {
                    std::cmp::Ordering::Less => {
                        let _ = entries.next();
                    }
                    std::cmp::Ordering::Equal => {
                        break entries.next().map(|(_, val)| val);
                    }
                    std::cmp::Ordering::Greater => break None,
                },
                None => break None,
            }
        };
        match matched {
            Some(val) => {
                check_compiled(catalog, val, field.ty, path.field(field_name))?;
            }
            None if field.required => {
                return Err(path.fault(|path| {
                    validation_error(
                        "required object field is missing",
                        json!({"path": path, "field": field_name}),
                    )
                }));
            }
            None => {}
        }
    }
    Ok(())
}

#[inline]
fn check_compiled_length(
    length: usize,
    min: Option<usize>,
    max: Option<usize>,
    path: ValuePath<'_>,
    unit: &str,
) -> Result<(), Fault> {
    if min.is_some_and(|minimum| length < minimum) {
        return Err(path.fault(|path| invalid_value(path, &format!("value has too few {unit}"))));
    }
    if max.is_some_and(|maximum| length > maximum) {
        return Err(path.fault(|path| invalid_value(path, &format!("value has too many {unit}"))));
    }
    Ok(())
}

#[inline]
fn check_compiled_number(
    number: f64,
    min: Option<f64>,
    max: Option<f64>,
    path: ValuePath<'_>,
) -> Result<(), Fault> {
    if min.is_some_and(|minimum| number < minimum) || max.is_some_and(|maximum| number > maximum) {
        return Err(path.invalid("number is outside its allowed range"));
    }
    Ok(())
}
