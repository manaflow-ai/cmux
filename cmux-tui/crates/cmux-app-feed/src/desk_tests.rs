use super::*;

#[test]
fn answer_preserves_unicode_and_equals_in_item_names_and_values() {
    let question: Question = serde_json::from_value(json!({"items": [
        {"id": "名=前", "allows_other": true},
        {"id": "別"}
    ]}))
    .unwrap();
    let selected = answer(&["名=前=値=あり".into()], &question).unwrap();
    assert_eq!(selected.get("名=前").unwrap().other.as_deref(), Some("値=あり"));
}

#[test]
fn app_ask_choice_is_the_part_after_the_first_equals() {
    let one = |text: &str| app_ask_choice(&[text.to_owned()]);
    assert_eq!(one("db=MySQL"), "MySQL");
    assert_eq!(one("MySQL"), "MySQL");
    assert_eq!(one("a=b=c"), "b=c");
    assert_eq!(one("x="), "x");
    assert_eq!(one("=y"), "y");
    assert_eq!(app_ask_choice(&["a".into(), "b".into()]), "");
}

#[test]
fn remember_keeps_the_last_fifty() {
    let answered = (0..60).fold(Vec::new(), |answered, index| remember(answered, json!(index)));
    assert_eq!(answered.len(), ANSWERED_LIMIT);
    assert_eq!(answered[0], json!(10));
}
