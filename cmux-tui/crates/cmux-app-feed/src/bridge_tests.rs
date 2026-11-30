use super::*;

#[test]
fn fill_reads_each_value_once() {
    assert_eq!(
        fill("{agent} asks: {text}", &[("agent", "{text}"), ("text", "hi")]),
        "{text} asks: hi"
    );
    assert_eq!(fill("Allow {name}? {x}", &[("name", "ls")]), "Allow ls? {x}");
    assert_eq!(fill("é{{名}} {unknown} {", &[("名", "界")]), "é{界} {unknown} {");
}

#[test]
fn admits_plain_installs_only() {
    assert_eq!(admits("session:abc", None), Err(Refusal::SessionAnswer));
    assert_eq!(admits("mac1", Some("mac1")), Err(Refusal::OwnInstall));
    assert_eq!(admits("has space", None), Err(Refusal::ByNotPlain));
    assert_eq!(admits("", None), Err(Refusal::ByNotPlain));
    assert_eq!(admits(&"a".repeat(129), None), Err(Refusal::ByNotPlain));
    assert_eq!(admits("inst_01:phone-2.a", Some("mac1")), Ok(()));
}
