use super::*;

fn lists(pairs: &[(&str, &str)]) -> BTreeMap<String, String> {
    pairs.iter().map(|(k, v)| ((*k).into(), (*v).into())).collect()
}

#[test]
fn object_and_array_lists_give_the_same_sorted_names() {
    let object = json!({"b": {}, "a": {}});
    let array = json!([{"name": "b"}, {"method": "a"}]);
    assert_eq!(names(&object).unwrap(), vec!["a", "b"]);
    assert_eq!(names(&array).unwrap(), vec!["a", "b"]);
    assert!(names(&json!([{"x": 1}])).is_err());
}

#[test]
fn digest_moves_on_add_remove_and_rename_not_on_order() {
    let l = lists(&[("methods", "/methods")]);
    let base = measure(&json!({"methods": [{"name": "a"}, {"name": "b"}]}), &l).unwrap();
    let reordered = measure(&json!({"methods": [{"name": "b"}, {"name": "a"}]}), &l).unwrap();
    let renamed = measure(&json!({"methods": [{"name": "a"}, {"name": "c"}]}), &l).unwrap();
    let added =
        measure(&json!({"methods": [{"name": "a"}, {"name": "b"}, {"name": "c"}]}), &l).unwrap();
    assert_eq!(base, reordered);
    assert_ne!(base.1, renamed.1);
    assert_eq!(base.0, renamed.0, "a rename keeps the count; only the digest catches it");
    assert_ne!(base.1, added.1);
    assert_eq!(added.0["methods"], 3);
}

#[test]
fn the_list_name_is_part_of_the_digest() {
    let spec = json!({"commands": {"a": {}}, "events": {"a": {}}});
    let commands = measure(&spec, &lists(&[("commands", "/commands")])).unwrap();
    let events = measure(&spec, &lists(&[("events", "/events")])).unwrap();
    assert_ne!(commands.1, events.1);
}

#[test]
fn a_missing_pointer_is_an_error() {
    assert!(measure(&json!({}), &lists(&[("methods", "/methods")])).is_err());
}
