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
    // Private project names are not listed here (this repo is public): the
    // private-names check in CI reads them from the team's own repo.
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

fn assert_generic(what: &str, text: &str) {
    let text = text.replace(CMUX_PULLS, "");
    for word in TEAM_ONLY {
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
    for (name, text) in BUILTIN {
        assert_generic(&format!("skill {name}"), text);
    }
}

#[test]
fn the_default_person_profile_has_no_team_quirks() {
    assert_generic("DEFAULT_PERSON", DEFAULT_PERSON);
}
