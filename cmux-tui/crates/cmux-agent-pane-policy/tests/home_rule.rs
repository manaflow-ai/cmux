//! The home folder rule both the daemon and acpmux judge a remote trust answer by
//! (`src/home_rule.rs`), on folders already resolved.

use std::path::Path;

use cmux_agent_pane_policy::home_rule::{HomeRefusal, judge};

const HOME: &str = "/Users/someone";

fn trusted(folder: &str, home_confirmed: bool) -> Result<(), HomeRefusal> {
    judge(Path::new(folder), Some(Path::new(HOME)), home_confirmed)
}

#[test]
fn root_and_every_folder_above_home_are_refused_even_when_home_was_chosen() {
    for folder in ["/", "/Users"] {
        for confirmed in [false, true] {
            assert_eq!(trusted(folder, confirmed), Err(HomeRefusal::AboveHome), "{folder}");
        }
    }
}

#[test]
fn home_itself_needs_the_persons_choice() {
    assert_eq!(trusted(HOME, false), Err(HomeRefusal::HomeUnconfirmed));
    assert_eq!(trusted(HOME, true), Ok(()));
}

#[test]
fn a_folder_under_home_or_beside_it_is_trusted() {
    for folder in ["/Users/someone/code/app", "/Users/someone-else", "/Users/some", "/opt/work"] {
        assert_eq!(trusted(folder, false), Ok(()), "{folder}");
    }
}

#[test]
fn with_no_home_known_every_folder_needs_the_persons_choice() {
    assert_eq!(judge(Path::new("/"), None, true), Err(HomeRefusal::AboveHome));
    assert_eq!(judge(Path::new("/opt/work"), None, false), Err(HomeRefusal::HomeUnconfirmed));
    assert_eq!(judge(Path::new("/opt/work"), None, true), Ok(()));
}

#[test]
fn the_words_name_no_internal_thing() {
    for refusal in [HomeRefusal::AboveHome, HomeRefusal::HomeUnconfirmed] {
        let message = refusal.message();
        assert!(message.contains("home folder"), "{message}");
        assert!(!message.contains('_') && !message.contains("trust."), "{message}");
    }
}
