//! What a new Chief home starts with is a good default for any cmux user, not one team's
//! setup (https://github.com/manaflow-ai/cmux/issues/66314): the shipped skills and the
//! default person profile name no team branch, repository, worktree script, gateway, build
//! fleet or person. Rules like those belong in one person's own profile or memory.

use optchat_chief::{prompt::DEFAULT_PERSON, skills::BUILTIN};

const TEAM_ONLY: &[&str] = &[
    "feat-cmux-next",
    "cmuxterm-hq",
    "cmux_worktree",
    "git cow",
    "manaflow",
    "sr2",
    "cmux-ci",
    "glaeda",
    "#NEXT",
    "cmux classic",
    "claude-ayw",
    "--dangerously-skip-permissions",
    "/Users/cmux",
    "bead",
];

const PEOPLE: &[&str] = &[
    "Austin", "Andrii", "Leo", "Lawrence", "Aziz", "Stanford", "Ramp",
];

/// The one team URL a skill may name: cmux's own pull requests, which its release notes
/// (the `whats-new` skill) link to.
const CMUX_PULLS: &str = "https://github.com/manaflow-ai/cmux/pull/";

/// Where cmux-native-pane fetches the pane SDK from, word for word: a read-only sparse fetch of the
/// SDK's one folder (SwiftPM cannot depend on a folder of a repository), never a place to send work.
const PANE_SDK_SOURCE: &str = "SDK_REPO=manaflow-ai/cmux\n";

/// The one skill that names every agent's skip-all flag: it lists the levels so the
/// person can pick one, and it says Chief never picks that level itself.
const LEVELS_SKILL: (&str, &str) = ("skill agent-harnesses", "--dangerously-skip-permissions");

fn assert_generic(what: &str, text: &str) {
    let text = text.replace(CMUX_PULLS, "").replace(PANE_SDK_SOURCE, "");
    for word in TEAM_ONLY {
        if (what, *word) == LEVELS_SKILL {
            continue;
        }
        assert!(!text.contains(word), "{what} names team-only {word:?}");
    }
    for name in PEOPLE {
        assert!(
            !text
                .split(|c: char| !c.is_alphanumeric())
                .any(|w| w == *name),
            "{what} names {name:?}"
        );
    }
}

#[test]
fn no_shipped_skill_has_team_quirks() {
    for &(name, text) in BUILTIN.iter() {
        assert_generic(&format!("skill {name}"), text);
    }
}

#[test]
fn the_default_person_profile_has_no_team_quirks() {
    assert_generic("DEFAULT_PERSON", DEFAULT_PERSON);
}
