use super::*;

#[test]
fn keeps_first_mark_in_order() {
    let timeline = Timeline::new();
    timeline.mark("a");
    timeline.mark("b");
    timeline.mark("a");
    let names: Vec<_> = timeline.marks().into_iter().map(|(n, _)| n).collect();
    assert_eq!(names, ["a", "b"]);
    assert!(timeline.get("b").unwrap() >= timeline.get("a").unwrap());
    assert!(timeline.summary().starts_with("a="));
}
