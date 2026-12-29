//! The op table: `AREA.NAME` goes to that area's module.

use serde::de::DeserializeOwned;
use serde_json::Value;

/// Why an op gave no reply.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum OpError {
    /// No op of that name.
    Unknown,
    /// The request is not the JSON the op takes.
    Invalid(String),
}

impl std::fmt::Display for OpError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            OpError::Unknown => f.write_str("unknown op"),
            OpError::Invalid(why) => write!(f, "invalid request: {why}"),
        }
    }
}

impl std::error::Error for OpError {}

/// What one call of an op can cost the thread that makes it (RFD 0226, "Determination", sections 1 and 2):
/// the app's main thread calls `constant` ops inline, calls `derived` ops once per change behind a cache, and
/// never calls `blocking` ops. Each op declares its class once, in its area's [`Op`] table; an op without one
/// does not build. The Swift side reads the same table through `ops.classes`
/// (`HomeRulesOpCostTests` checks the calls the app makes).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord)]
pub enum Cost {
    /// Pure and fixed-size: a call costs the same whatever the app holds (a key, a flag, a name).
    Constant,
    /// Pure and input-sized: a call walks a list, a page or a document the request carries, so the main
    /// thread makes it once per change and keeps the answer.
    Derived,
    /// May wait on a lock, a file, the Keychain or the network: only off the main thread (`async`,
    /// `nonisolated` in Swift).
    Blocking,
}

impl Cost {
    /// The class's name as `ops.classes` and the Swift table write it.
    pub const fn name(self) -> &'static str {
        match self {
            Cost::Constant => "constant",
            Cost::Derived => "derived",
            Cost::Blocking => "blocking",
        }
    }
}

/// One op of an area's table: its name (without the area) and its [`Cost`].
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Op {
    /// The op's name inside its area (`sections` of `inbox.sections`).
    pub name: &'static str,
    /// What a call costs the caller's thread.
    pub cost: Cost,
}

/// An [`Op`] table row.
pub const fn op(name: &'static str, cost: Cost) -> Op {
    Op { name, cost }
}

/// Whether `table` has an op named `name`.
pub fn has(table: &[Op], name: &str) -> bool {
    table.iter().any(|op| op.name == name)
}

/// The areas, in the order `ops.list` reports them.
pub const AREAS: &[&str] = &[
    "inbox",
    "compose",
    "chief_home",
    "chief_brain",
    "chief_settings",
    "cloud",
    "dock",
    "welcome",
    "mapping",
];

/// Runs the op `op` (`AREA.NAME`) on `request`.
pub fn call(op: &str, request: &Value) -> Result<Value, OpError> {
    let Some((area, name)) = op.split_once('.') else {
        return Err(OpError::Unknown);
    };
    match area {
        "ops" => ops_call(name),
        "inbox" => crate::inbox::call(name, request),
        "compose" => crate::compose::call(name, request),
        "chief_home" => crate::chief_home::call(name, request),
        "chief_brain" => crate::chief_brain::call(name, request),
        "chief_settings" => crate::chief_settings::call(name, request),
        "cloud" => crate::cloud::call(name, request),
        "dock" => crate::dock::call(name, request),
        "welcome" => crate::welcome::call(name, request),
        "mapping" => crate::mapping::call(name, request),
        _ => Err(OpError::Unknown),
    }
}

/// The ops of the area `ops` itself.
pub const OPS: &[Op] = &[op("list", Cost::Constant), op("classes", Cost::Constant)];

/// An area's op table.
fn area_table(area: &str) -> &'static [Op] {
    match area {
        "ops" => OPS,
        "inbox" => crate::inbox::OPS,
        "compose" => crate::compose::OPS,
        "chief_home" => crate::chief_home::OPS,
        "chief_brain" => crate::chief_brain::OPS,
        "chief_settings" => crate::chief_settings::OPS,
        "cloud" => crate::cloud::OPS,
        "dock" => crate::dock::OPS,
        "welcome" => crate::welcome::OPS,
        "mapping" => crate::mapping::OPS,
        _ => &[],
    }
}

/// Every op, `AREA.NAME` with its [`Cost`], sorted within its area (`ops` first, then [`AREAS`]).
pub fn op_classes() -> Vec<(String, Cost)> {
    let mut all = Vec::new();
    for area in std::iter::once(&"ops").chain(AREAS) {
        let mut own: Vec<Op> = area_table(area).to_vec();
        own.sort_unstable_by_key(|op| op.name);
        all.extend(own.into_iter().map(|op| (format!("{area}.{}", op.name), op.cost)));
    }
    all
}

/// Every op name, `AREA.NAME`, sorted within its area.
pub fn op_names() -> Vec<String> {
    op_classes().into_iter().map(|(name, _)| name).collect()
}

/// The [`Cost`] of the op `op` (`AREA.NAME`), or `None` for an op no table lists.
pub fn cost_of(op: &str) -> Option<Cost> {
    let (area, name) = op.split_once('.')?;
    area_table(area).iter().find(|row| row.name == name).map(|row| row.cost)
}

fn ops_call(name: &str) -> Result<Value, OpError> {
    match name {
        "list" => Ok(Value::from(op_names())),
        "classes" => Ok(Value::Object(
            op_classes().into_iter().map(|(name, cost)| (name, Value::from(cost.name()))).collect(),
        )),
        _ => Err(OpError::Unknown),
    }
}

fn ops_call_bytes(name: &str, bytes: &[u8]) -> Option<Result<Vec<u8>, OpError>> {
    use std::sync::OnceLock;
    if !is_json_object_bytes(bytes)
        || serde_json::from_slice::<serde::de::IgnoredAny>(bytes).is_err()
    {
        return None;
    }
    match name {
        "list" => {
            static LIST_JSON: OnceLock<Vec<u8>> = OnceLock::new();
            let cached =
                LIST_JSON.get_or_init(|| serde_json::to_vec(&op_names()).unwrap_or_default());
            Some(Ok(cached.clone()))
        }
        "classes" => {
            static CLASSES_JSON: OnceLock<Vec<u8>> = OnceLock::new();
            let cached = CLASSES_JSON.get_or_init(|| {
                let map: std::collections::BTreeMap<String, &'static str> =
                    op_classes().into_iter().map(|(n, c)| (n, c.name())).collect();
                serde_json::to_vec(&map).unwrap_or_default()
            });
            Some(Ok(cached.clone()))
        }
        _ => None,
    }
}

#[inline]
pub(crate) fn is_json_object_bytes(bytes: &[u8]) -> bool {
    bytes.iter().find(|b| !b.is_ascii_whitespace()) == Some(&b'{')
}

#[inline]
pub(crate) fn to_json_vec_with_cap<T: serde::Serialize>(
    reply: &T,
    cap: usize,
) -> Result<Vec<u8>, OpError> {
    let mut out = Vec::with_capacity(cap);
    serde_json::to_writer(&mut out, reply).map_err(|err| OpError::Invalid(err.to_string()))?;
    Ok(out)
}

/// Exact saturating IEEE-754 `f64` -> `i64` conversion without `cast_possible_truncation`.
#[inline]
pub(crate) fn f64_to_i64_saturating(x: f64) -> i64 {
    if x.is_nan() {
        return 0;
    }
    let bits = x.to_bits();
    let neg = (bits >> 63) != 0;
    let biased_exp = (bits >> 52) & 0x7FF;
    let Some(exp) = biased_exp.checked_sub(1023) else {
        return 0;
    };
    if exp >= 63 {
        return if neg { i64::MIN } else { i64::MAX };
    }
    let mantissa = (bits & 0x000F_FFFF_FFFF_FFFF) | 0x0010_0000_0000_0000;
    let mag = if exp <= 52 {
        let shift = u32::try_from(52_u64.saturating_sub(exp)).unwrap_or(64);
        mantissa.checked_shr(shift).unwrap_or(0)
    } else {
        let shift = u32::try_from(exp.saturating_sub(52)).unwrap_or(64);
        mantissa.checked_shl(shift).unwrap_or(u64::MAX)
    };
    let signed = i64::try_from(mag).unwrap_or(i64::MAX);
    if neg { signed.saturating_neg() } else { signed }
}

/// Exact saturating IEEE-754 `f64` -> `u64` conversion without `cast_possible_truncation`.
#[inline]
pub(crate) fn f64_to_u64_saturating(x: f64) -> u64 {
    if x.is_nan() {
        return 0;
    }
    let bits = x.to_bits();
    if (bits >> 63) != 0 {
        return 0;
    }
    let biased_exp = (bits >> 52) & 0x7FF;
    let Some(exp) = biased_exp.checked_sub(1023) else {
        return 0;
    };
    if exp >= 64 {
        return u64::MAX;
    }
    let mantissa = (bits & 0x000F_FFFF_FFFF_FFFF) | 0x0010_0000_0000_0000;
    if exp <= 52 {
        let shift = u32::try_from(52_u64.saturating_sub(exp)).unwrap_or(64);
        mantissa.checked_shr(shift).unwrap_or(0)
    } else {
        let shift = u32::try_from(exp.saturating_sub(52)).unwrap_or(64);
        mantissa.checked_shl(shift).unwrap_or(u64::MAX)
    }
}

/// Reads `request` as `T` (an area's request type).
pub fn parse<T: DeserializeOwned>(request: &Value) -> Result<T, OpError> {
    T::deserialize(request).map_err(|err| OpError::Invalid(err.to_string()))
}

/// Runs the op `op` on `bytes` (a JSON object, UTF-8) and writes its reply as JSON bytes: what
/// `cmux_home_call` (cmux-app-ffi `src/home.rs`) answers. Ops with a typed path read the request
/// straight into their request type and write their reply straight to bytes; the rest go through
/// [`call`]. Either way the reply is the same JSON (key order aside), and a request that is not a
/// JSON object is [`OpError::Invalid`].
pub fn call_json(op: &str, bytes: &[u8]) -> Result<Vec<u8>, OpError> {
    if let Some((area, name)) = op.split_once('.') {
        let fast = match area {
            "ops" => ops_call_bytes(name, bytes),
            "mapping" => crate::mapping::call_bytes(name, bytes),
            "inbox" => crate::inbox::call_bytes(name, bytes),
            "compose" => crate::compose::call_bytes(name, bytes),
            "dock" => crate::dock::call_bytes(name, bytes),
            _ => None,
        };
        if let Some(reply) = fast {
            return reply;
        }
    }
    let request = match serde_json::from_slice::<Value>(bytes) {
        Ok(value @ Value::Object(_)) => value,
        Ok(_) => return Err(OpError::Invalid("the request is not a JSON object".into())),
        Err(err) => return Err(OpError::Invalid(err.to_string())),
    };
    let reply = call(op, &request)?;
    serde_json::to_vec(&reply).map_err(|err| OpError::Invalid(err.to_string()))
}

/// An op's typed path from bytes: `None` when `bytes` is not an object its request type reads
/// (a typed read also takes an array, and refuses duplicate keys the `Value` read keeps the last
/// of), so the `Value` path answers those as it always did.
pub fn typed_bytes<Req: DeserializeOwned, Rep: serde::Serialize>(
    bytes: &[u8],
    op: impl FnOnce(Req) -> Result<Rep, OpError>,
) -> Option<Result<Vec<u8>, OpError>> {
    typed_bytes_sized(bytes, 256, op)
}

/// Like [`typed_bytes`], with an output buffer capacity hint for large replies.
pub(crate) fn typed_bytes_sized<Req: DeserializeOwned, Rep: serde::Serialize>(
    bytes: &[u8],
    cap: usize,
    op: impl FnOnce(Req) -> Result<Rep, OpError>,
) -> Option<Result<Vec<u8>, OpError>> {
    if !is_json_object_bytes(bytes) {
        return None;
    }
    let request: Req = serde_json::from_slice(bytes).ok()?;
    Some(op(request).and_then(|reply| to_json_vec_with_cap(&reply, cap)))
}

/// Infallible variant of [`typed_bytes`].
pub(crate) fn typed_bytes_ok<Req: DeserializeOwned, Rep: serde::Serialize>(
    bytes: &[u8],
    op: impl FnOnce(Req) -> Rep,
) -> Option<Result<Vec<u8>, OpError>> {
    typed_bytes_ok_sized(bytes, 256, op)
}

/// Infallible variant of [`typed_bytes_sized`].
pub(crate) fn typed_bytes_ok_sized<Req: DeserializeOwned, Rep: serde::Serialize>(
    bytes: &[u8],
    cap: usize,
    op: impl FnOnce(Req) -> Rep,
) -> Option<Result<Vec<u8>, OpError>> {
    if !is_json_object_bytes(bytes) {
        return None;
    }
    let request: Req = serde_json::from_slice(bytes).ok()?;
    let reply = op(request);
    Some(to_json_vec_with_cap(&reply, cap))
}

/// Writes `reply` as JSON.
pub fn reply<T: serde::Serialize>(reply: &T) -> Result<Value, OpError> {
    serde_json::to_value(reply).map_err(|err| OpError::Invalid(err.to_string()))
}
