//! `route` asks each dispatcher's `owns` before it boxes that dispatcher's future (`heap`).
//!
//! Every request walks `route`. Boxing a dispatcher only to learn it answers `None` cost an
//! allocation of its whole future per dispatcher per request: 14 of them, on every page's attach
//! and events page, and the largest share of a 60-page reconnect's worker time
//! (`tests/reconnect_bench.rs`, cmux#69562's harness).

/// No dispatcher in `route` is boxed without its `owns(m)` gate in the same condition.
#[test]
fn route_boxes_a_dispatcher_only_for_its_own_methods() {
    let source = include_str!("chats.rs");
    let body = source
        .split("pub(super) async fn route(")
        .nth(1)
        .and_then(|rest| rest.split("\n}\n").next())
        .expect("route in chats.rs");
    let mut gated = 0;
    for (at, _) in body.match_indices("heap(|| super::") {
        let call = &body[at + "heap(|| super::".len()..];
        let Some(module) = call.split("::dispatch(").next().filter(|m| !m.contains(['(', ' ']))
        else {
            continue;
        };
        let before = &body[..at];
        let condition = &before[before.rfind("if ").expect("an if before the call")..];
        assert!(
            condition.contains(&format!("super::{module}::owns(m)")),
            "route boxes super::{module}::dispatch without asking super::{module}::owns(m) first"
        );
        gated += 1;
    }
    assert!(gated >= 14, "found only {gated} gated dispatchers in route");
}
