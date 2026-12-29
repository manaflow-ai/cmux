//! Pre-compiled typed IR of the embedded `resource-operations-v2.json` catalog.
//!
//! Compiles the embedded catalog once inside a `OnceLock` so every v2 request,
//! result, and error validates directly against flat typed nodes with zero JSON
//! schema DOM traversal, zero `HashMap` cloning on generic `apply`, zero
//! `serde_json::from_value` for selectors, and zero-allocation canonical base64
//! validation.

use std::collections::HashMap;
use std::sync::OnceLock;

use serde_json::{Map, Value, json};

use super::{
    Fault, ValuePath, invalid_value, note_ignored_param, operation_catalog,
    validate_operation_constraints, validation_error,
};
use crate::resource::{ResourceError, ResourceOperation, Selector, WireDecimal};
use crate::resource_selector_types::ResourceSelectors;

pub(super) type TypeId = usize;

/// Standard RFC 4648 base64 decode table: 0..63 for valid symbols, 0xFF otherwise.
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
        // Canonical padding: two '=' require the low 4 bits of v1 to be zero.
        return b3 == b'=' && (v1 & 0x0F) == 0;
    }
    let v2 = b64_val(b2);
    if v2 >= 64 {
        return false;
    }
    if b3 == b'=' {
        // Canonical padding: one '=' requires the low 2 bits of v2 to be zero.
        return (v2 & 0x03) == 0;
    }
    b64_val(b3) < 64
}

#[derive(Clone, Copy)]
pub(super) enum SelectorSlot {
    Machine,
    Session,
    Workspace,
    Screen,
    Pane,
    Tab,
    Terminal,
    Browser,
    Client,
    Split,
    Stream,
    Notification,
    Agent,
    FrontendProjection,
    PairingRequest,
    SidebarView,
}

impl SelectorSlot {
    fn from_name(name: &str) -> Option<Self> {
        match name {
            "machine" => Some(Self::Machine),
            "session" => Some(Self::Session),
            "workspace" => Some(Self::Workspace),
            "screen" => Some(Self::Screen),
            "pane" => Some(Self::Pane),
            "tab" => Some(Self::Tab),
            "terminal" => Some(Self::Terminal),
            "browser" => Some(Self::Browser),
            "client" => Some(Self::Client),
            "split" => Some(Self::Split),
            "stream" => Some(Self::Stream),
            "notification" => Some(Self::Notification),
            "agent" => Some(Self::Agent),
            "frontend_projection" => Some(Self::FrontendProjection),
            "pairing_request" => Some(Self::PairingRequest),
            "sidebar_view" => Some(Self::SidebarView),
            _ => None,
        }
    }

    #[inline]
    fn set(self, target: &mut ResourceSelectors, value: String) {
        match self {
            Self::Machine => target.machine = Some(value),
            Self::Session => target.session = Some(value),
            Self::Workspace => target.workspace = Some(value),
            Self::Screen => target.screen = Some(value),
            Self::Pane => target.pane = Some(value),
            Self::Tab => target.tab = Some(value),
            Self::Terminal => target.terminal = Some(value),
            Self::Browser => target.browser = Some(value),
            Self::Client => target.client = Some(value),
            Self::Split => target.split = Some(value),
            Self::Stream => target.stream = Some(value),
            Self::Notification => target.notification = Some(value),
            Self::Agent => target.agent = Some(value),
            Self::FrontendProjection => target.frontend_projection = Some(value),
            Self::PairingRequest => target.pairing_request = Some(value),
            Self::SidebarView => target.sidebar_view = Some(value),
        }
    }
}

pub(super) struct CompiledSelector {
    pub(super) name: Box<str>,
    pub(super) slot: Option<SelectorSlot>,
    pub(super) required: bool,
}

pub(super) struct CompiledParamField {
    pub(super) name: Box<str>,
    pub(super) ty: TypeId,
    pub(super) required: bool,
    pub(super) default: Option<Value>,
}

pub(super) struct CompiledAlternative {
    pub(super) required: Box<[Box<str>]>,
    pub(super) forbidden: Box<[Box<str>]>,
}

pub(super) struct CompiledParams {
    pub(super) extra: bool,
    pub(super) refuse_unknown: bool,
    pub(super) selectors: Box<[CompiledSelector]>,
    pub(super) fields: Box<[CompiledParamField]>,
    pub(super) declared_sorted: Box<[Box<str>]>,
    pub(super) one_of: Option<Box<[CompiledAlternative]>>,
}

impl CompiledParams {
    #[inline]
    fn is_declared(&self, key: &str) -> bool {
        self.declared_sorted.binary_search_by(|name| name.as_ref().cmp(key)).is_ok()
    }
}

pub(super) struct CompiledOperation {
    pub(super) params: Option<CompiledParams>,
    pub(super) result: TypeId,
    pub(super) errors: Box<[Box<str>]>,
}

pub(super) struct CompiledError {
    pub(super) retryable: Option<bool>,
    pub(super) details: TypeId,
}

pub(super) struct CompiledField {
    pub(super) name: Box<str>,
    pub(super) ty: TypeId,
    pub(super) required: bool,
}

pub(super) struct CompiledObject {
    /// Strictly sorted by `name` (inherited from `serde_json::Map` / `BTreeMap`).
    pub(super) fields: Box<[CompiledField]>,
    pub(super) extra: bool,
}

impl CompiledObject {
    #[inline]
    pub(super) fn has_field(&self, key: &str) -> bool {
        self.fields.binary_search_by(|f| f.name.as_ref().cmp(key)).is_ok()
    }

    /// O(N + M) sorted two-pointer check for unknown keys against a `BTreeMap`-backed `Map`.
    #[inline]
    fn has_unknown_key(&self, object: &Map<String, Value>) -> bool {
        let mut fields = self.fields.iter();
        let mut cur_field = fields.next();
        for key in object.keys() {
            loop {
                match cur_field {
                    None => return true,
                    Some(field) => match key.as_str().cmp(field.name.as_ref()) {
                        std::cmp::Ordering::Less => return true,
                        std::cmp::Ordering::Equal => {
                            cur_field = fields.next();
                            break;
                        }
                        std::cmp::Ordering::Greater => {
                            cur_field = fields.next();
                        }
                    },
                }
            }
        }
        false
    }
}

pub(super) enum CompiledPrimitive {
    Json,
    String { min: Option<usize>, max: Option<usize> },
    Base64,
    Boolean,
    Decimal,
    Float64 { min: Option<f64>, max: Option<f64> },
    Uint16 { min: Option<f64>, max: Option<f64> },
    Uint32 { min: Option<f64>, max: Option<f64> },
    Int32 { min: Option<f64>, max: Option<f64> },
}

pub(super) enum CompiledType {
    Primitive(CompiledPrimitive),
    EnumStrings(Box<[Box<str>]>),
    EnumValues(Box<[Value]>),
    Array { items: TypeId, min: Option<usize>, max: Option<usize> },
    Map { values: TypeId },
    Nullable(TypeId),
    Object(CompiledObject),
    Selector,
    ResourceId { prefix: Box<str> },
    Union(Box<[TypeId]>),
    MissingKind,
    Malformed(Box<str>),
}

pub(super) struct CompiledCatalog {
    /// Direct O(1) lookup indexed by `ResourceOperation as usize` (zero hashing).
    pub(super) operations_by_id: Box<[Option<CompiledOperation>]>,
    pub(super) errors: HashMap<Box<str>, CompiledError>,
    pub(super) types: Vec<CompiledType>,
}

impl CompiledCatalog {
    #[inline]
    fn operation(&self, operation: ResourceOperation) -> Option<&CompiledOperation> {
        self.operations_by_id.get(operation as usize).and_then(Option::as_ref)
    }
}

pub(super) fn compiled_catalog() -> &'static CompiledCatalog {
    static COMPILED: OnceLock<CompiledCatalog> = OnceLock::new();
    COMPILED.get_or_init(|| compile_catalog(operation_catalog()))
}

struct Compiler<'a> {
    root: &'a Value,
    types: Vec<CompiledType>,
    named_types: HashMap<&'a str, TypeId>,
}

impl<'a> Compiler<'a> {
    fn alloc_placeholder(&mut self) -> TypeId {
        let id = self.types.len();
        self.types.push(CompiledType::MissingKind);
        id
    }

    fn push(&mut self, ty: CompiledType) -> TypeId {
        let id = self.types.len();
        self.types.push(ty);
        id
    }

    fn compile_type(&mut self, descriptor: &'a Value, params: &HashMap<&'a str, TypeId>) -> TypeId {
        let Some(kind) = descriptor.get("kind").and_then(Value::as_str) else {
            return self.push(CompiledType::MissingKind);
        };
        match kind {
            "primitive" => {
                let Some(name) = descriptor.get("name").and_then(Value::as_str) else {
                    return self.push(CompiledType::Malformed("primitive.name".into()));
                };
                let min_f = descriptor.get("minimum").and_then(Value::as_f64);
                let max_f = descriptor.get("maximum").and_then(Value::as_f64);
                let prim = match name {
                    "json" => CompiledPrimitive::Json,
                    "string" => CompiledPrimitive::String {
                        min: extract_len_bound(descriptor, "min_length", "min_items"),
                        max: extract_len_bound(descriptor, "max_length", "max_items"),
                    },
                    "base64" => CompiledPrimitive::Base64,
                    "boolean" => CompiledPrimitive::Boolean,
                    "decimal" => CompiledPrimitive::Decimal,
                    "float64" => CompiledPrimitive::Float64 { min: min_f, max: max_f },
                    "uint16" => CompiledPrimitive::Uint16 { min: min_f, max: max_f },
                    "uint32" => CompiledPrimitive::Uint32 { min: min_f, max: max_f },
                    "int32" => CompiledPrimitive::Int32 { min: min_f, max: max_f },
                    other => return self.push(CompiledType::Malformed(other.into())),
                };
                self.push(CompiledType::Primitive(prim))
            }
            "enum" => {
                let values = descriptor.get("values").and_then(Value::as_array);
                match values {
                    Some(list) if list.iter().all(Value::is_string) => {
                        let strings = list
                            .iter()
                            .filter_map(Value::as_str)
                            .map(Box::<str>::from)
                            .collect::<Vec<_>>()
                            .into_boxed_slice();
                        self.push(CompiledType::EnumStrings(strings))
                    }
                    Some(list) => {
                        self.push(CompiledType::EnumValues(list.clone().into_boxed_slice()))
                    }
                    None => self.push(CompiledType::EnumValues(Box::new([]))),
                }
            }
            "array" => {
                let items = match descriptor.get("items") {
                    Some(v) => self.compile_type(v, params),
                    None => self.push(CompiledType::MissingKind),
                };
                let min = extract_len_bound(descriptor, "min_length", "min_items");
                let max = extract_len_bound(descriptor, "max_length", "max_items");
                self.push(CompiledType::Array { items, min, max })
            }
            "map" => {
                let values = match descriptor.get("values") {
                    Some(v) => self.compile_type(v, params),
                    None => self.push(CompiledType::MissingKind),
                };
                self.push(CompiledType::Map { values })
            }
            "nullable" => {
                let inner = match descriptor.get("value") {
                    Some(v) => self.compile_type(v, params),
                    None => self.push(CompiledType::MissingKind),
                };
                self.push(CompiledType::Nullable(inner))
            }
            "object" => {
                let Some(fields_map) = descriptor.get("fields").and_then(Value::as_object) else {
                    return self.push(CompiledType::Malformed("object.fields".into()));
                };
                let extra = descriptor.get("extra") != Some(&Value::Bool(false));
                let mut fields = Vec::with_capacity(fields_map.len());
                for (name, field) in fields_map {
                    let ty = match field.as_object() {
                        Some(field_obj) => match field_obj.get("type") {
                            Some(v) => self.compile_type(v, params),
                            None => self.push(CompiledType::MissingKind),
                        },
                        None => self.push(CompiledType::Malformed(name.as_str().into())),
                    };
                    let required = field.get("required") == Some(&Value::Bool(true));
                    fields.push(CompiledField { name: name.as_str().into(), ty, required });
                }
                fields.sort_by(|a, b| a.name.cmp(&b.name));
                self.push(CompiledType::Object(CompiledObject {
                    fields: fields.into_boxed_slice(),
                    extra,
                }))
            }
            "ref" => {
                let Some(name) = descriptor.get("name").and_then(Value::as_str) else {
                    return self.push(CompiledType::Malformed("ref.name".into()));
                };
                if let Some(&id) = self.named_types.get(name) {
                    return id;
                }
                let Some(target) = self.root.get("types").and_then(|t| t.get(name)) else {
                    return self.push(CompiledType::Malformed(name.into()));
                };
                let slot = self.alloc_placeholder();
                self.named_types.insert(name, slot);
                let compiled_id = self.compile_type(target, &HashMap::new());
                // Copy compiled node into the reserved slot so recursive refs share `slot`.
                if let Some(node) = self.types.get_mut(compiled_id) {
                    let taken = std::mem::replace(node, CompiledType::MissingKind);
                    if let Some(dst) = self.types.get_mut(slot) {
                        *dst = taken;
                    }
                }
                slot
            }
            "apply" => {
                let Some(name) = descriptor.get("name").and_then(Value::as_str) else {
                    return self.push(CompiledType::Malformed("apply.name".into()));
                };
                let Some(generic) = self.root.get("generics").and_then(|g| g.get(name)) else {
                    return self.push(CompiledType::Malformed(name.into()));
                };
                let Some(names) = generic.get("parameters").and_then(Value::as_array) else {
                    return self.push(CompiledType::Malformed("generic.parameters".into()));
                };
                let Some(arguments) = descriptor.get("arguments").and_then(Value::as_array) else {
                    return self.push(CompiledType::Malformed("apply.arguments".into()));
                };
                if names.len() != arguments.len() {
                    return self.push(CompiledType::Malformed("generic argument count".into()));
                }
                let mut bindings = params.clone();
                for (param_name, argument) in names.iter().zip(arguments) {
                    let Some(param_name) = param_name.as_str() else {
                        return self.push(CompiledType::Malformed("generic parameter".into()));
                    };
                    let arg_id = self.compile_type(argument, params);
                    bindings.insert(param_name, arg_id);
                }
                match generic.get("body") {
                    Some(body) => self.compile_type(body, &bindings),
                    None => self.push(CompiledType::MissingKind),
                }
            }
            "parameter" => {
                let Some(name) = descriptor.get("name").and_then(Value::as_str) else {
                    return self.push(CompiledType::Malformed("parameter.name".into()));
                };
                match params.get(name) {
                    Some(&id) => id,
                    None => self.push(CompiledType::Malformed(name.into())),
                }
            }
            "selector" => self.push(CompiledType::Selector),
            "resource_id" => {
                let Some(resource) = descriptor.get("resource").and_then(Value::as_str) else {
                    return self.push(CompiledType::Malformed("resource_id.resource".into()));
                };
                let prefix = match resource {
                    "workspace" => "ws",
                    "terminal" => "term",
                    "frontend_projection" => "projection",
                    "pairing_request" => "pairing",
                    other => other,
                };
                self.push(CompiledType::ResourceId { prefix: prefix.into() })
            }
            "union" => {
                let Some(variants) = descriptor.get("variants").and_then(Value::as_array) else {
                    return self.push(CompiledType::Malformed("union.variants".into()));
                };
                let mut ids = Vec::with_capacity(variants.len());
                for variant in variants {
                    ids.push(self.compile_type(variant, params));
                }
                self.push(CompiledType::Union(ids.into_boxed_slice()))
            }
            other => self.push(CompiledType::Malformed(other.into())),
        }
    }

    fn compile_params(&mut self, descriptor: &'a Map<String, Value>) -> Option<CompiledParams> {
        let selectors_map = descriptor.get("selectors").and_then(Value::as_object)?;
        let fields_map = descriptor.get("fields").and_then(Value::as_object)?;
        let extra = descriptor.get("extra") != Some(&Value::Bool(false));
        let refuse_unknown =
            descriptor.get("unknown_params").and_then(Value::as_str) == Some("refuse");

        let mut selectors = Vec::with_capacity(selectors_map.len());
        for (name, requiredness) in selectors_map {
            selectors.push(CompiledSelector {
                name: name.as_str().into(),
                slot: SelectorSlot::from_name(name),
                required: requiredness.as_str() == Some("required"),
            });
        }

        let empty = HashMap::new();
        let mut fields = Vec::with_capacity(fields_map.len());
        for (name, field) in fields_map {
            let field_obj = field.as_object()?;
            let ty = match field_obj.get("type") {
                Some(v) => self.compile_type(v, &empty),
                None => self.push(CompiledType::MissingKind),
            };
            let required = field_obj.get("required") == Some(&Value::Bool(true));
            let default = field_obj.get("default").cloned();
            fields.push(CompiledParamField { name: name.as_str().into(), ty, required, default });
        }

        let mut declared_sorted: Vec<Box<str>> = selectors
            .iter()
            .map(|s| s.name.clone())
            .chain(fields.iter().map(|f| f.name.clone()))
            .collect();
        declared_sorted.sort();

        let one_of = descriptor.get("one_of").and_then(Value::as_array).map(|alternatives| {
            alternatives
                .iter()
                .map(|alt| CompiledAlternative {
                    required: alt
                        .get("required")
                        .and_then(Value::as_array)
                        .map(|arr| {
                            arr.iter()
                                .filter_map(Value::as_str)
                                .map(Box::<str>::from)
                                .collect::<Vec<_>>()
                                .into_boxed_slice()
                        })
                        .unwrap_or_default(),
                    forbidden: alt
                        .get("forbidden")
                        .and_then(Value::as_array)
                        .map(|arr| {
                            arr.iter()
                                .filter_map(Value::as_str)
                                .map(Box::<str>::from)
                                .collect::<Vec<_>>()
                                .into_boxed_slice()
                        })
                        .unwrap_or_default(),
                })
                .collect::<Vec<_>>()
                .into_boxed_slice()
        });

        Some(CompiledParams {
            extra,
            refuse_unknown,
            selectors: selectors.into_boxed_slice(),
            fields: fields.into_boxed_slice(),
            declared_sorted: declared_sorted.into_boxed_slice(),
            one_of,
        })
    }
}

fn extract_len_bound(descriptor: &Value, primary: &str, secondary: &str) -> Option<usize> {
    descriptor
        .get(primary)
        .and_then(Value::as_u64)
        .or_else(|| descriptor.get(secondary).and_then(Value::as_u64))
        .and_then(|v| usize::try_from(v).ok())
}

fn compile_catalog(root: &Value) -> CompiledCatalog {
    let mut compiler =
        Compiler { root, types: Vec::with_capacity(512), named_types: HashMap::new() };
    let empty = HashMap::new();

    let mut operations_by_id: Vec<Option<CompiledOperation>> = Vec::new();
    if let Some(ops) = root.get("operations").and_then(Value::as_object) {
        for (name, op) in ops {
            let Ok(op_enum) =
                serde_json::from_value::<ResourceOperation>(Value::String(name.clone()))
            else {
                continue;
            };
            let params = op
                .get("params")
                .and_then(Value::as_object)
                .and_then(|p| compiler.compile_params(p));
            let result = match op.get("result") {
                Some(v) => compiler.compile_type(v, &empty),
                None => compiler.push(CompiledType::MissingKind),
            };
            let errors = op
                .get("errors")
                .and_then(Value::as_array)
                .map(|arr| {
                    arr.iter()
                        .filter_map(Value::as_str)
                        .map(Box::<str>::from)
                        .collect::<Vec<_>>()
                        .into_boxed_slice()
                })
                .unwrap_or_default();
            let slot_idx = op_enum as usize;
            if operations_by_id.len() <= slot_idx {
                operations_by_id.resize_with(slot_idx.saturating_add(1), || None);
            }
            if let Some(slot) = operations_by_id.get_mut(slot_idx) {
                *slot = Some(CompiledOperation { params, result, errors });
            }
        }
    }

    let mut errors = HashMap::new();
    if let Some(errs) = root.get("errors").and_then(Value::as_object) {
        errors.reserve(errs.len());
        for (code, err) in errs {
            let retryable = err.get("retryable").and_then(Value::as_bool);
            let details = match err.get("details") {
                Some(v) => compiler.compile_type(v, &empty),
                None => compiler.push(CompiledType::MissingKind),
            };
            errors.insert(code.as_str().into(), CompiledError { retryable, details });
        }
    }

    CompiledCatalog {
        operations_by_id: operations_by_id.into_boxed_slice(),
        errors,
        types: compiler.types,
    }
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
    // Single O(N + M) lockstep merge over sorted `serde_json::Map` (BTreeMap) and sorted `obj.fields`.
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

#[cfg(test)]
#[path = "compiled_tests.rs"]
mod tests;
