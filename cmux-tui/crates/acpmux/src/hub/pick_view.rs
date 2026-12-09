//! Part of `Hub`, declared from `hub/health_view.rs`. The model picker's rule over the daemon RPC
//! (`_acpmux/pick/next`, `pick_rule.rs`): the pane sends the pick it shows, one change and what
//! each harness and account offers; the hub answers the next pick, whole, and keeps what the rule
//! remembers (each harness's last account and model, each tab's last harness, each place's pick).

use super::*;

/// The rule's memory per hub (keyed by its address): the daemon runs one hub, a test process
/// several. Kept here rather than on `Hub`, whose file is past its size bound.
static MEMORY: std::sync::LazyLock<
    std::sync::Mutex<std::collections::HashMap<usize, crate::pick_rule::Memory>>,
> = std::sync::LazyLock::new(Default::default);

impl Hub {
    /// `_acpmux/pick/next {current, change, offers}` -> `{pick, code?, reason?}`.
    pub fn next_pick(&self, params: &Value) -> Result<Value, RpcError> {
        let request: crate::pick_rule::Request = serde_json::from_value(params.clone())
            .map_err(|e| RpcError::invalid_params(format!("pick/next: {e}")))?;
        let key = self as *const Hub as usize;
        let outcome = {
            let mut all = MEMORY.lock().unwrap_or_else(|e| e.into_inner());
            let memory = all.entry(key).or_default();
            crate::pick_rule::next(memory, &request.current, &request.change, &request.offers)
        };
        serde_json::to_value(outcome).map_err(|e| RpcError::internal(e.to_string()))
    }
}
