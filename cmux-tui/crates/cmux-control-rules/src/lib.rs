//! The control socket's request rules, moved out of the cmux macOS app's Swift
//! (CmuxNextControl `Routing/`).
//!
//! Pure: the app resolves the action in its catalog, checks `origin` (it knows the
//! connection) and words every refusal in its own strings; these rules check the rest. The app
//! reaches them through the app FFI's JSON channel (cmux-layout-reducer-ffi
//! `cmux_layout_reducer_json`, ops in [`ops`]).
//!
//! - [`validate`]: an `action.run` request (or one op of `action.batch`) checked against its
//!   action's schema (`ControlRouter.validatedRequest`).
//! - [`request`]: the request-level members: `caller` (`ControlCaller`) and `action.batch`'s
//!   `ops` (`ControlRouter.batchOps`).

pub mod ops;
pub mod request;
pub mod validate;

/// An `invalid_params` refusal: the message's id, its format arguments, its data and, for one
/// op of `action.batch`, the op's index.
#[derive(Debug, Clone, PartialEq)]
pub struct Refusal {
    pub id: &'static str,
    pub args: Vec<String>,
    pub data: Option<serde_json::Value>,
    pub op: Option<usize>,
}

impl Refusal {
    pub(crate) fn new(id: &'static str, args: &[&str]) -> Self {
        Self { id, args: args.iter().map(|arg| (*arg).to_owned()).collect(), data: None, op: None }
    }

    pub(crate) fn with(mut self, data: serde_json::Value) -> Self {
        self.data = Some(data);
        self
    }

    pub(crate) fn at_op(mut self, index: usize) -> Self {
        self.op = Some(index);
        self
    }

    /// `{id, args, data?, op?}`.
    pub fn json(&self) -> serde_json::Value {
        let mut error = serde_json::Map::new();
        error.insert("id".into(), self.id.into());
        error.insert("args".into(), self.args.clone().into());
        if let Some(data) = &self.data {
            error.insert("data".into(), data.clone());
        }
        if let Some(op) = self.op {
            error.insert("op".into(), op.into());
        }
        serde_json::Value::Object(error)
    }
}
