use super::positional_action;

fn words(text: &str) -> Vec<String> {
    text.split(' ').map(str::to_owned).collect()
}

#[test]
fn a_positional_value_is_the_actions_required_argument() {
    // `cmux setup install`'s extension step runs `cmux apps install REF`.
    let (name, flags) =
        positional_action(&words("apps install github.com/manaflow-ai/cmux-extension-sample"))
            .expect("apps install REF");
    assert_eq!(name, "apps install");
    assert_eq!(flags, ["--app", "github.com/manaflow-ai/cmux-extension-sample"]);
    assert_eq!(
        positional_action(&words("apps remove acme/tool")),
        Some(("apps remove".to_owned(), vec!["--app".to_owned(), "acme/tool".to_owned()]))
    );
}

#[test]
fn exact_names_extra_values_and_unknown_words_are_left_alone() {
    assert_eq!(positional_action(&words("apps install")), None);
    assert_eq!(positional_action(&words("apps remove a b")), None);
    assert_eq!(positional_action(&words("workspace frobnicate")), None);
    assert_eq!(positional_action(&words("frobnicate install x")), None);
}
