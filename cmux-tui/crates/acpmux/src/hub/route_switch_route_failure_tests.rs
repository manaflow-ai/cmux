use super::{gated_route_error, is_route_failure};
use crate::routes::RouteError;

#[test]
fn a_spawn_route_refusal_names_its_gate() {
    let gone = gated_route_error(&RouteError::NotFound("gone".into()), "route.spawn.gone");
    let data = gone.data.expect("data");
    assert_eq!(data["reason"], "route.not_found");
    assert_eq!(data["gate"], "route.spawn.gone");
    let env = gated_route_error(&RouteError::Unavailable("x".into()), "route.spawn.env");
    assert_eq!(env.data.expect("data")["gate"], "route.spawn.env");
    // A failure with no reason is not a route refusal: no gate either.
    assert!(gated_route_error(&RouteError::Failed("io".into()), "route.spawn.env").data.is_none());
}

#[test]
fn overloads_with_or_without_a_status_are_route_failures() {
    for m in [
        "{\"type\":\"error\",\"error\":{\"type\":\"overloaded_error\",\"message\":\"Overloaded\"}}",
        "Selected model is at capacity. overloaded",
        "API Error: 529 overloaded_error",
        "API Error: 503 no non-exhausted claude accounts available",
        "You've reached your usage limit for this account",
        "API Error: 500 Internal server error",
        "connection refused",
    ] {
        assert!(is_route_failure(m), "{m}");
    }
    assert!(!is_route_failure("simulated internal error"));
}

#[test]
fn every_route_refusal_names_its_gate() {
    use crate::routes::RouteError;
    for (error, gate) in [
        (RouteError::Unavailable("x".into()), "route.binding.unavailable"),
        (RouteError::NotFound("x".into()), "route.binding.not_found"),
        (RouteError::BadParams("x".into()), "route.binding.invalid"),
    ] {
        let data = super::route_error(&error).data.unwrap();
        assert_eq!(data["gate"], gate, "{data}");
        assert!(data["reason"].as_str().is_some_and(|r| r.starts_with("route.")), "{data}");
    }
    assert!(super::route_error(&RouteError::Failed("x".into())).data.is_none());
}
