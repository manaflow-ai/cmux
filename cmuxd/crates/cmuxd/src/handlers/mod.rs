pub mod agent;
pub mod pane;
pub mod system;
pub mod terminal;
pub mod workspace;

use crate::runtime::DaemonRuntime;
use cmuxd_rpc::RpcRouter;
use std::sync::Arc;

/// Assemble the complete flat `RpcRouter` for `cmuxd`.
pub fn build_router(rt: Arc<DaemonRuntime>) -> Arc<RpcRouter> {
    let mut router = RpcRouter::new();
    system::register(&mut router, Arc::clone(&rt));
    workspace::register(&mut router, Arc::clone(&rt));
    pane::register(&mut router, Arc::clone(&rt));
    terminal::register(&mut router, Arc::clone(&rt));
    agent::register(&mut router, rt);
    system::register_methods_list(&mut router);
    Arc::new(router)
}
