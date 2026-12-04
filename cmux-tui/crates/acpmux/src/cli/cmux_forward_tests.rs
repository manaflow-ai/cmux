use super::*;

fn os(words: &[&str]) -> Vec<OsString> {
    words.iter().map(OsString::from).collect()
}

#[test]
fn a_cmux_word_goes_to_cmux_with_every_word_after_the_program() {
    let argv = os(&["acpmux", "--json", "identify"]);
    assert_eq!(cmux_args(&argv, 2, false), Some(os(&["--json", "identify"])));
    let argv = os(&["acpmux", "pane", "current", "neighbor", "right"]);
    assert_eq!(cmux_args(&argv, 1, false), Some(os(&["pane", "current", "neighbor", "right"])));
}

#[test]
fn other_words_and_a_forwarded_call_stay_acpmux_s() {
    assert_eq!(cmux_args(&os(&["acpmux", "identify"]), 1, true), None);
    assert_eq!(cmux_args(&os(&["acpmux", "not-a-word"]), 1, false), None);
    assert_eq!(cmux_args(&os(&["acpmux"]), 1, false), None);
}

#[test]
fn no_cmux_word_is_an_acpmux_command() {
    // Handing on only words acpmux lacks keeps every acpmux command as it was.
    for word in CMUX_WORDS {
        assert!(!crate::cli::entry::is_command(word), "{word} is an acpmux command");
    }
}
