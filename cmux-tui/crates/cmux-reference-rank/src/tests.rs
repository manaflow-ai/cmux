use super::*;

fn index() -> Index {
    let mut index = Index::new();
    index.put("manaflow-ai/cmux", 48596, "acpmux: check Claude's store before every --resume");
    index.put(
        "acme/team-hq",
        48596,
        "RFD 0267: Move to Cloud and Bring Back on AutoCloud's handoff",
    );
    index.put("manaflow-ai/cmux", 3448, "Export current workspace layout to project config");
    index.put("acme/platform", 3448, "cloud own-host: every pool of an isolate shares");
    index.put(
        "someone/dev-notes",
        19225,
        "review_approve: an approve service, no agent in the path",
    );
    index
}

const ALL: &[&str] = &["manaflow-ai/cmux", "acme/team-hq", "acme/platform", "someone/dev-notes"];

#[test]
fn the_repository_named_in_the_sentence_wins() {
    let ranked = index().rank(
        "Nothing new. The design write-up PR (hq #48596) is still waiting.",
        48596,
        ALL,
    );
    assert_eq!(ranked[0].repository, "acme/team-hq");
    assert_eq!(ranked.len(), 2);
    let ranked = index().rank("two merged platform PRs (#3447 and #3448)", 3448, ALL);
    assert_eq!(ranked[0].repository, "acme/platform");
}

#[test]
fn the_title_words_win_without_a_name() {
    let ranked = index().rank(
        "Rebuild on AutoCloud's path (#74846, design write-up #48596): start fresh",
        48596,
        ALL,
    );
    assert_eq!(ranked[0].repository, "acme/team-hq");
    assert!(ranked[0].score > ranked[1].score);
}

#[test]
fn one_candidate_and_none() {
    let index = index();
    let ranked = index.rank("the approve service is waiting for CI", 19225, ALL);
    assert_eq!(ranked.len(), 1);
    assert_eq!(ranked[0].repository, "someone/dev-notes");
    assert!(index.rank("anything", 7, ALL).is_empty());
}

#[test]
fn a_tie_keeps_the_candidates_order() {
    let ranked = index().rank("merged #3448", 3448, &["acme/platform", "manaflow-ai/cmux"]);
    assert_eq!(ranked[0].repository, "acme/platform");
    let ranked = index().rank("merged #3448", 3448, &["manaflow-ai/cmux", "acme/platform"]);
    assert_eq!(ranked[0].repository, "manaflow-ai/cmux");
}

#[test]
fn putting_again_replaces_and_counts_stay_right() {
    let mut index = index();
    index.put("manaflow-ai/cmux", 3448, "sandbox grant");
    index.put("manaflow-ai/cmux", 3448, "Export current workspace layout");
    assert_eq!(index.len(), 5);
    assert!(!index.frequency.contains_key("sandbox"));
}

#[test]
fn words_cut_endings_and_stop_words() {
    assert_eq!(words("Pausing the paused VMs, PR #12"), ["paus", "paus", "vms"]);
}

#[test]
fn a_ranking_is_well_under_a_millisecond() {
    let mut index = Index::new();
    for n in 0..5_000 {
        for repo in ALL {
            index.put(
                repo,
                n,
                &format!("{repo} change number {n} touches move cloud sandbox grant {}", n % 97),
            );
        }
    }
    let sentence = "The design write-up PR (hq #48596) is still waiting to be queued, and its helper is checking on it.";
    let start = std::time::Instant::now();
    for n in 0..1_000 {
        std::hint::black_box(index.rank(sentence, n, ALL));
    }
    let each = start.elapsed() / 1_000;
    // Debug builds included; the page's release wasm is faster still.
    assert!(each < std::time::Duration::from_millis(1), "{each:?} per ranking");
}

#[test]
fn a_sentence_names_a_repository_by_its_name_or_its_own_part() {
    assert_eq!(named_in("The design write-up PR (hq #48596) is queued", ALL), ["acme/team-hq"]);
    assert_eq!(named_in("two merged platform PRs", ALL), ["acme/platform"]);
    assert_eq!(named_in("dev-notes #19225 merged", ALL), ["someone/dev-notes"]);
    // "cmux" is cmux's whole name; platform shares the word, so it is not named by it.
    assert_eq!(named_in("the cmux PR", ALL), ["manaflow-ai/cmux"]);
    assert!(named_in("the approve service merged", ALL).is_empty());
}
