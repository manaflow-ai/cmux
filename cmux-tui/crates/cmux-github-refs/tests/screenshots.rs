//! The four replies Leo showed on 2026-12-09, each drawn with a wrong or missing repository.

use cmux_github_refs::Store;

const CMUX: &str = "manaflow-ai/cmux";
const HQ: &str = "manaflow-ai/cmuxterm-hq";
const INFRA: &str = "manaflow-ai/cmux-infra";
const CI: &str = "manaflow-ai/cmux-ci";
const LW: &str = "teamleaderleo/leo-workspace";

fn utf16(text: &str) -> Vec<u16> {
    text.encode_utf16().collect()
}

/// A store that has seen these repositories (their addresses in some chat's tool output).
fn seen(repos: &[&str]) -> Store {
    let mut store = Store::new();
    for repo in repos {
        store.observe(Some("elsewhere"), &utf16(&format!("https://github.com/{repo}")));
    }
    store
}

/// Each link in `chat`'s `text` as written, with `owner/repo#N`.
fn links(store: &mut Store, chat: &str, text: &str) -> Vec<(String, String)> {
    let units = utf16(text);
    store
        .link(Some(chat), &units)
        .into_iter()
        .map(|link| {
            (
                String::from_utf16_lossy(&units[link.start..link.end]),
                format!("{}#{}", store.repo(link.repo.unwrap()), link.number),
            )
        })
        .collect()
}

fn pairs(expected: &[(&str, &str)]) -> Vec<(String, String)> {
    expected.iter().map(|(text, link)| ((*text).to_owned(), (*link).to_owned())).collect()
}

/// "this was erroneously marked hq instead of infra": `#3095` follows `cmux-infra #3580` in one list.
#[test]
fn bare_number_after_a_named_one_in_the_same_list_is_that_repository() {
    let mut store = seen(&[CMUX, HQ, INFRA]);
    // The chat's folder is hq's, and hq has a #3095 too: neither outweighs the sentence.
    store.set_folder("coord", Some(HQ));
    store.observe(Some("coord"), &utf16("https://github.com/manaflow-ai/cmuxterm-hq/pull/3095"));
    let text = "Stuck: cmux#78652 (open, approved, all checks green), cmux#78659, and cmux-infra #3580 and #3095. \
                #78652 is the fix for the roughly 30-second reconnect after resume.";
    store.observe(Some("coord"), &utf16(text));
    assert_eq!(
        links(&mut store, "coord", text),
        pairs(&[
            ("cmux#78652", "manaflow-ai/cmux#78652"),
            ("cmux#78659", "manaflow-ai/cmux#78659"),
            ("cmux-infra #3580", "manaflow-ai/cmux-infra#3580"),
            ("#3095", "manaflow-ai/cmux-infra#3095"),
            // A new sentence: the chat named #78652 in cmux.
            ("#78652", "manaflow-ai/cmux#78652"),
        ])
    );
}

/// "idk if we've fixed link guessing yet": `hq#52828` was text beside a `cmuxterm-hq#52330` chip.
#[test]
fn short_names_come_from_the_repositories_seen() {
    let mut store = seen(&[CMUX, HQ, INFRA, CI, LW]);
    let text = "…merged, hq#52828 and cmuxterm-hq#52330.";
    assert_eq!(
        links(&mut store, "c", text),
        pairs(&[
            ("hq#52828", "manaflow-ai/cmuxterm-hq#52828"),
            ("cmuxterm-hq#52330", "manaflow-ai/cmuxterm-hq#52330")
        ])
    );
    // Not seen yet: nothing guessed.
    let mut fresh = seen(&[CMUX]);
    assert_eq!(links(&mut fresh, "c", text), pairs(&[]));
}

/// The third screenshot: `cmux-ci#899`, `cmux-infra#3699`, `cmux-ci#900` and `hq#52826` were text.
#[test]
fn every_seen_repository_links_by_its_name() {
    let mut store = seen(&[CMUX, HQ, INFRA, CI, LW]);
    let text = "| cmux-ci#899 | cmux-infra#3699 | cmux-ci#900 | hq#52826 | cmux#78440 | infra #12 | leo-workspace#7 |";
    assert_eq!(
        links(&mut store, "c", text),
        pairs(&[
            ("cmux-ci#899", "manaflow-ai/cmux-ci#899"),
            ("cmux-infra#3699", "manaflow-ai/cmux-infra#3699"),
            ("cmux-ci#900", "manaflow-ai/cmux-ci#900"),
            ("hq#52826", "manaflow-ai/cmuxterm-hq#52826"),
            ("cmux#78440", "manaflow-ai/cmux#78440"),
            ("infra #12", "manaflow-ai/cmux-infra#12"),
            ("leo-workspace#7", "teamleaderleo/leo-workspace#7"),
        ])
    );
}

/// "like this became cmux instead of cmuxterm-hq": bare hq numbers drawn as `cmux#52790`, because
/// cmux had pull requests of those numbers. Only this chat's evidence binds a bare number.
#[test]
fn bare_numbers_bind_only_on_this_chats_evidence() {
    let text = "- **Other failures:** six open PRs already in the land queue cover the rest: #52790, #52509, \
                #52867, #52822, #52773 and #52290. Main turns green as they merge.";
    let mut store = seen(&[CMUX, HQ]);
    // Another chat named cmux pull requests of these numbers: no evidence for this one.
    store.observe(
        Some("other"),
        &utf16("cmux#52790 and https://github.com/manaflow-ai/cmux/pull/52822"),
    );
    assert_eq!(
        links(&mut store, "coord", text),
        pairs(&[]),
        "no evidence in this chat: text, not cmux"
    );
    // The message this reply answered named them in hq.
    store.observe(
        Some("coord"),
        &utf16("hq main Skills red: hq#52790, hq#52509, hq#52867, https://github.com/manaflow-ai/cmuxterm-hq/pull/52822"),
    );
    assert_eq!(
        links(&mut store, "coord", text),
        pairs(&[
            ("#52790", "manaflow-ai/cmuxterm-hq#52790"),
            ("#52509", "manaflow-ai/cmuxterm-hq#52509"),
            ("#52867", "manaflow-ai/cmuxterm-hq#52867"),
            ("#52822", "manaflow-ai/cmuxterm-hq#52822"),
            // #52773 and #52290: named nowhere, so text; a list carries only a repository it wrote.
        ])
    );
}

#[test]
fn the_folder_stands_only_while_the_chat_named_no_other_repository() {
    let mut store = seen(&[CMUX, HQ]);
    store.set_folder("c", Some(LW));
    assert_eq!(links(&mut store, "c", "#5"), pairs(&[("#5", "teamleaderleo/leo-workspace#5")]));
    // A lane's command named cmux: a bare number the chat never named could be either.
    store.observe(Some("c"), &utf16("gh pr list -R manaflow-ai/cmux"));
    assert_eq!(links(&mut store, "c", "#5"), pairs(&[]));
    store.observe(Some("c"), &utf16("https://github.com/teamleaderleo/leo-workspace/pull/5"));
    assert_eq!(links(&mut store, "c", "#5"), pairs(&[("#5", "teamleaderleo/leo-workspace#5")]));
}

#[test]
fn a_later_turn_never_changes_an_earlier_ones_link() {
    let mut store = seen(&[CMUX]);
    store.set_folder("c", Some(LW));
    store.observe_at(Some("c"), &utf16("o/a#5"), 1);
    store.observe_at(Some("c"), &utf16("o/b#5 and https://github.com/o/c"), 4);
    assert_eq!(store.resolve_upto("c", 5, 0).map(|id| store.repo(id)), Some(LW));
    assert_eq!(store.resolve_upto("c", 5, 2).map(|id| store.repo(id)), Some("o/a"));
    assert_eq!(store.resolve_upto("c", 5, 9).map(|id| store.repo(id)), Some("o/b"));
    assert_eq!(store.resolve_upto("c", 6, 2), None, "o/a named before: the folder is no likelier");
    store.forget_chat("c");
    assert_eq!(store.resolve_upto("c", 5, 9).map(|id| store.repo(id)), Some(LW));
}

#[test]
fn a_message_is_read_in_its_own_order() {
    let mut store = seen(&[CMUX]);
    store.observe(
        Some("c"),
        &utf16("Previously o/a#5; corrected: https://github.com/o/b/pull/5; merged #5."),
    );
    assert_eq!(store.resolve("c", 5).map(|id| store.repo(id)), Some("o/b"));
}

#[test]
fn a_number_shorter_than_the_folders_named_ones_is_text() {
    let mut store = seen(&[CMUX]);
    store.set_folder("c", Some(CMUX));
    store.observe(Some("c"), &utf16("Land https://github.com/manaflow-ai/cmux/pull/27262"));
    assert_eq!(
        links(&mut store, "c", "#1 / #2 and #27263"),
        pairs(&[("#27263", "manaflow-ai/cmux#27263")])
    );
}

#[test]
fn prose_and_unknown_names_are_not_references() {
    let mut store = seen(&[CMUX]);
    store.set_folder("c", Some(CMUX));
    assert_eq!(
        links(
            &mut store,
            "c",
            "PR #12, dev-notes #19225, e.g. #3, x.com/#4, &#123; foo#5 and/or #6 F#7 #012"
        ),
        pairs(&[
            ("#12", "manaflow-ai/cmux#12"),
            ("#3", "manaflow-ai/cmux#3"),
            ("#6", "manaflow-ai/cmux#6")
        ])
    );
    // `owner/repo#N` names its repository even unseen.
    assert_eq!(
        links(&mut store, "c", "see acme/widgets#9"),
        pairs(&[("acme/widgets#9", "acme/widgets#9")])
    );
}

#[test]
fn a_name_two_repositories_share_names_neither() {
    let mut store = seen(&["a/tools", "b/tools", "a/web-ci", "b/cmux-ci"]);
    store.set_folder("c", Some("z/other"));
    assert_eq!(
        links(&mut store, "c", "tools#3 and ci#4 and web-ci#5, tools #6"),
        pairs(&[("web-ci#5", "a/web-ci#5")])
    );
}

#[test]
fn a_fork_a_reply_names_never_takes_this_machines_names() {
    let mut store = Store::new();
    store.add_home_repo(CMUX);
    store.observe(Some("c"), &utf16("forked as someone/cmux#1, see https://github.com/other/cmux"));
    assert_eq!(links(&mut store, "c", "cmux#5"), pairs(&[("cmux#5", "manaflow-ai/cmux#5")]));
}

#[test]
fn saved_store_round_trips() {
    let mut store = seen(&[CMUX, HQ]);
    store.observe(None, &utf16("hq#5 cmux#6"));
    let saved = store.export();
    let mut again = Store::new();
    again.import(&saved);
    assert_eq!(again.export(), saved);
    assert_eq!(links(&mut again, "c", "hq#1"), pairs(&[("hq#1", "manaflow-ai/cmuxterm-hq#1")]));
}

#[test]
fn sentence_carryover_requires_conjoined_list_and_similar_magnitude() {
    let mut store = seen(&[CMUX, INFRA]);
    // Prose or punctuation breaks list carryover: #1, #2, #3 stay text with no folder.
    assert_eq!(
        links(&mut store, "c", "PR cmux#87149: Fix #1 and #2"),
        pairs(&[("cmux#87149", "manaflow-ai/cmux#87149")]),
    );
    assert_eq!(
        links(&mut store, "c", "Landed cmux#87149 (all 7 helpers: #2 cgroup-freeze, #3 home/exec)"),
        pairs(&[("cmux#87149", "manaflow-ai/cmux#87149")]),
    );
    assert_eq!(
        links(&mut store, "c", "Updated manaflow-ai/cmux#87149 — option #1 is ready"),
        pairs(&[("manaflow-ai/cmux#87149", "manaflow-ai/cmux#87149")]),
    );
    // Even directly comma-separated, a huge drop in magnitude blocks carryover.
    assert_eq!(
        links(&mut store, "c", "cmux#87149, #1, #2"),
        pairs(&[("cmux#87149", "manaflow-ai/cmux#87149")]),
    );
    // High-water mark prevents telescoping down through intermediate numbers.
    assert_eq!(
        links(&mut store, "c", "cmux#1000, #100, #10, #1"),
        pairs(&[("cmux#1000", "manaflow-ai/cmux#1000"), ("#100", "manaflow-ai/cmux#100")]),
    );
    // Legitimate conjoined PR lists still carry across separators and power-of-10 boundaries.
    assert_eq!(
        links(&mut store, "c", "cmux#78652, #78659, and #78660"),
        pairs(&[
            ("cmux#78652", "manaflow-ai/cmux#78652"),
            ("#78659", "manaflow-ai/cmux#78659"),
            ("#78660", "manaflow-ai/cmux#78660"),
        ]),
    );
    assert_eq!(
        links(&mut store, "c", "cmux#1000 and #999"),
        pairs(&[("cmux#1000", "manaflow-ai/cmux#1000"), ("#999", "manaflow-ai/cmux#999")]),
    );
    assert_eq!(
        links(&mut store, "c", "acme/tiny#1 and #2"),
        pairs(&[("acme/tiny#1", "acme/tiny#1"), ("#2", "acme/tiny#2")]),
    );
}

#[test]
fn bare_small_numbers_stay_text_in_fresh_chat_of_large_repo_and_persist_across_export() {
    let mut store = seen(&[CMUX]);
    store.observe(Some("other"), &utf16("Merged manaflow-ai/cmux#87149"));
    assert!(!store.in_repo_range_name(CMUX, 1));
    assert!(!store.in_repo_range_name(CMUX, 2));
    assert!(store.in_repo_range_name(CMUX, 87150));

    // A brand-new chat in the same folder has not named any PR yet: #1/#2 stay text, #87150 links.
    store.set_folder("fresh", Some(CMUX));
    assert_eq!(
        links(&mut store, "fresh", "Compare #1 and #2; #87150 is ready."),
        pairs(&[("#87150", "manaflow-ai/cmux#87150")]),
    );
    // Explicit naming in the chat still binds #1 for this chat.
    store.observe(Some("fresh"), &utf16("Check cmux#1"));
    assert_eq!(
        links(&mut store, "fresh", "Re-checking #1 and #2"),
        pairs(&[("#1", "manaflow-ai/cmux#1")])
    );

    // Round-trip via export/import preserves the observed PR scale.
    let saved = store.export();
    let mut restored = Store::new();
    restored.import(&saved);
    restored.set_folder("after-reload", Some(CMUX));
    assert_eq!(
        links(&mut restored, "after-reload", "Option #1 and #2, plus #87150"),
        pairs(&[("#87150", "manaflow-ai/cmux#87150")]),
    );
}

#[test]
fn bare_small_numbers_stay_text_with_no_folder_repo() {
    let mut store = seen(&[CMUX]);
    store.observe(Some("scratch"), &utf16("Landed cmux#87149"));
    assert_eq!(
        links(&mut store, "scratch", "Option #1 and #2, then #87149."),
        pairs(&[("#87149", "manaflow-ai/cmux#87149")]),
    );
    assert_eq!(links(&mut store, "empty", "#1 and #2"), pairs(&[]));
}

#[test]
fn spans_are_utf16_offsets() {
    let mut store = seen(&[HQ]);
    let text = "日本 😀 hq#7";
    let units = utf16(text);
    let link = store.link(Some("c"), &units).remove(0);
    assert_eq!(String::from_utf16_lossy(&units[link.start..link.end]), "hq#7");
}

/// Constant cost per token: a 6,000-row chat's replies are read and linked in well under a frame
/// per row (`cargo test --release -- --ignored --nocapture` prints the numbers).
#[test]
#[ignore = "timing; run by hand for the PR's numbers"]
fn long_chat_cost() {
    let mut store = seen(&[CMUX, HQ, INFRA, CI, LW]);
    let reply = "Stuck: cmux#78652 (open, approved, all checks green), cmux#78659, and cmux-infra #3580 and #3095. \
                 Other PRs cover the rest: #52790, #52509, #52867 and hq#52828, see https://github.com/manaflow-ai/cmuxterm-hq/pull/52790. ";
    let rows: Vec<Vec<u16>> =
        (0..6_000).map(|at| utf16(&format!("{reply} row {at} #{}", at + 1))).collect();
    let started = std::time::Instant::now();
    for row in &rows {
        store.observe(Some("long"), row);
    }
    let observed = started.elapsed();
    let started = std::time::Instant::now();
    let mut count = 0;
    for row in &rows {
        count += store.link(Some("long"), row).len();
    }
    let linked = started.elapsed();
    println!(
        "6000 rows ({} bytes each): observe {observed:?} ({:?}/row), link {linked:?} ({:?}/row), {count} links",
        rows[0].len() * 2,
        observed / 6000,
        linked / 6000
    );
}
