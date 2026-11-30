use super::*;

#[test]
fn a_named_coord_passes_the_egress_gate_and_nothing_else_does() {
    cmux_egress::set_mode(cmux_egress::Mode::Enforce);
    let raw = ["admin", "--coord", "https://weft-coord-named-test.org"];
    let args = Args::parse(raw.into_iter().map(String::from));
    assert_eq!(args.coord().unwrap(), "https://weft-coord-named-test.org");
    assert!(cmux_egress::check("weft-coord-named-test.org", "test").is_ok());
    assert!(cmux_egress::check("unrelated-weft-coord-test.org", "test").is_err());
}
