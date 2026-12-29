//! The op cost classes (RFD 0226, piece 2): every op has one, `ops.classes` answers them, and the
//! home rules' `blocking` ops are the listed ones. RFD 0226 open question 2 is decided as a check, not
//! generated Swift (the repo commits no generated files): the app's `HomeRulesOpCostTests` reads
//! `ops.classes` from the linked library and checks every op its Swift calls synchronously.

use cmux_home_rules::ops;

#[test]
fn every_op_has_one_class_and_ops_classes_answers_it() {
    let names = ops::op_names();
    let classes =
        cmux_home_rules::call("ops.classes", &serde_json::json!({})).expect("ops.classes");
    let classes = classes.as_object().expect("an object");
    assert_eq!(classes.len(), names.len(), "an op is listed twice or has no class");
    for name in &names {
        let cost = ops::cost_of(name).unwrap_or_else(|| panic!("{name}: no class"));
        assert_eq!(classes.get(name).and_then(|v| v.as_str()), Some(cost.name()), "{name}");
    }
}

#[test]
fn home_rules_blocking_ops_are_the_listed_ones() {
    // A home rule is a pure function of its request (no file, lock, clock or network: RFD 0226 section 4 row 7)
    // unless it is listed here. A rule that starts to wait says so in its table, its Swift caller runs off the
    // main actor, and it joins this list with that caller named.
    // - chief_home.app_links_unclaimed: stats the control link and connects to its socket;
    //   `ChiefAppLinks.unclaimed` (async, `@concurrent`) calls it through `ChiefHomeRules().callBlocking`.
    let blocking: Vec<String> = ops::op_classes()
        .into_iter()
        .filter(|(_, c)| *c == ops::Cost::Blocking)
        .map(|(name, _)| name)
        .collect();
    assert_eq!(blocking, ["chief_home.app_links_unclaimed"], "{blocking:?}");
}
