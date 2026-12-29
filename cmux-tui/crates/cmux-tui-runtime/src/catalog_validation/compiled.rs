//! Pre-compiled typed IR and compiler for `resource-operations-v2.json`.
//!
//! Compiles the embedded catalog once inside a `OnceLock` so every v2 request,
//! result, and error validates directly against flat typed nodes with zero JSON
//! schema DOM traversal, zero `HashMap` cloning on generic `apply`, and zero
//! `serde_json::from_value` for selectors.

use std::collections::HashMap;
use std::sync::OnceLock;

use serde_json::{Map, Value};

use super::operation_catalog;
use crate::resource::ResourceOperation;
use crate::resource_selector_types::ResourceSelectors;

pub(super) type TypeId = usize;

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
    pub(super) fn set(self, target: &mut ResourceSelectors, value: String) {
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
    pub(super) fn is_declared(&self, key: &str) -> bool {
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
    pub(super) fn has_unknown_key(&self, object: &Map<String, Value>) -> bool {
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
    /// Indirection to another compiled type (preserves shared targets for named type aliases).
    Alias(TypeId),
    Primitive(CompiledPrimitive),
    EnumStrings(Box<[Box<str>]>),
    EnumValues(Box<[Value]>),
    Array {
        items: TypeId,
        min: Option<usize>,
        max: Option<usize>,
    },
    Map {
        values: TypeId,
    },
    Nullable(TypeId),
    Object(CompiledObject),
    Selector,
    ResourceId {
        prefix: Box<str>,
    },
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
    pub(super) fn operation(&self, operation: ResourceOperation) -> Option<&CompiledOperation> {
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

    /// Compiles a descriptor into a `CompiledType` without overwriting any existing named slot.
    fn compile_node(
        &mut self,
        descriptor: &'a Value,
        params: &HashMap<&'a str, TypeId>,
    ) -> CompiledType {
        let Some(kind) = descriptor.get("kind").and_then(Value::as_str) else {
            return CompiledType::MissingKind;
        };
        match kind {
            "primitive" => {
                let Some(name) = descriptor.get("name").and_then(Value::as_str) else {
                    return CompiledType::Malformed("primitive.name".into());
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
                    other => return CompiledType::Malformed(other.into()),
                };
                CompiledType::Primitive(prim)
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
                        CompiledType::EnumStrings(strings)
                    }
                    Some(list) => CompiledType::EnumValues(list.clone().into_boxed_slice()),
                    None => CompiledType::EnumValues(Box::new([])),
                }
            }
            "array" => {
                let items = match descriptor.get("items") {
                    Some(v) => self.compile_type(v, params),
                    None => self.push(CompiledType::MissingKind),
                };
                let min = extract_len_bound(descriptor, "min_length", "min_items");
                let max = extract_len_bound(descriptor, "max_length", "max_items");
                CompiledType::Array { items, min, max }
            }
            "map" => {
                let values = match descriptor.get("values") {
                    Some(v) => self.compile_type(v, params),
                    None => self.push(CompiledType::MissingKind),
                };
                CompiledType::Map { values }
            }
            "nullable" => {
                let inner = match descriptor.get("value") {
                    Some(v) => self.compile_type(v, params),
                    None => self.push(CompiledType::MissingKind),
                };
                CompiledType::Nullable(inner)
            }
            "object" => {
                let Some(fields_map) = descriptor.get("fields").and_then(Value::as_object) else {
                    return CompiledType::Malformed("object.fields".into());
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
                CompiledType::Object(CompiledObject { fields: fields.into_boxed_slice(), extra })
            }
            "ref" => {
                let id = self.compile_ref(descriptor);
                CompiledType::Alias(id)
            }
            "apply" => {
                let id = self.compile_apply(descriptor, params);
                CompiledType::Alias(id)
            }
            "parameter" => {
                let Some(name) = descriptor.get("name").and_then(Value::as_str) else {
                    return CompiledType::Malformed("parameter.name".into());
                };
                match params.get(name) {
                    Some(&id) => CompiledType::Alias(id),
                    None => CompiledType::Malformed(name.into()),
                }
            }
            "selector" => CompiledType::Selector,
            "resource_id" => {
                let Some(resource) = descriptor.get("resource").and_then(Value::as_str) else {
                    return CompiledType::Malformed("resource_id.resource".into());
                };
                let prefix = match resource {
                    "workspace" => "ws",
                    "terminal" => "term",
                    "frontend_projection" => "projection",
                    "pairing_request" => "pairing",
                    other => other,
                };
                CompiledType::ResourceId { prefix: prefix.into() }
            }
            "union" => {
                let Some(variants) = descriptor.get("variants").and_then(Value::as_array) else {
                    return CompiledType::Malformed("union.variants".into());
                };
                let mut ids = Vec::with_capacity(variants.len());
                for variant in variants {
                    ids.push(self.compile_type(variant, params));
                }
                CompiledType::Union(ids.into_boxed_slice())
            }
            other => CompiledType::Malformed(other.into()),
        }
    }

    fn compile_ref(&mut self, descriptor: &'a Value) -> TypeId {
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
        // Compile directly into a `CompiledType` node so alias targets are never overwritten.
        let node = self.compile_node(target, &HashMap::new());
        if let Some(dst) = self.types.get_mut(slot) {
            *dst = node;
        }
        slot
    }

    fn compile_apply(
        &mut self,
        descriptor: &'a Value,
        params: &HashMap<&'a str, TypeId>,
    ) -> TypeId {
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

    fn compile_type(&mut self, descriptor: &'a Value, params: &HashMap<&'a str, TypeId>) -> TypeId {
        match descriptor.get("kind").and_then(Value::as_str) {
            Some("ref") => self.compile_ref(descriptor),
            Some("apply") => self.compile_apply(descriptor, params),
            Some("parameter") => {
                let Some(name) = descriptor.get("name").and_then(Value::as_str) else {
                    return self.push(CompiledType::Malformed("parameter.name".into()));
                };
                match params.get(name) {
                    Some(&id) => id,
                    None => self.push(CompiledType::Malformed(name.into())),
                }
            }
            _ => {
                let node = self.compile_node(descriptor, params);
                self.push(node)
            }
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

pub(super) fn compile_catalog(root: &Value) -> CompiledCatalog {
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

#[cfg(test)]
#[path = "compiled_tests.rs"]
mod tests;
