use super::*;

#[test]
fn a_named_backend_passes_the_egress_gate_and_nothing_else_does() {
    cmux_egress::set_mode(cmux_egress::Mode::Enforce);
    let named = "https://relay-main-named-test.org/";
    let env = |name: &str| (name == "CMUX_RELAY_BACKEND_URL").then(|| named.to_owned());
    assert_eq!(backend_url(None, env), "https://relay-main-named-test.org");
    assert!(cmux_egress::check("relay-main-named-test.org", "test").is_ok());
    assert!(cmux_egress::check("unrelated-relay-main-test.org", "test").is_err());
}
