//! Leo's two screenshots of 2026-12-10 in a coordinator chat (a folder with no repository):
//! "PRs: #69996, #77946, #71862, #76550, #47875 and #46485;" with only #76550 linked ("this is weird
//! that a lot of numbers weren't linked"), and "went to helper e1719a86" drawn as a GitHub commit
//! ("this shouldn't be linked to the github then. linking to helpers maybe can be special? idk").

use cmux_github_refs::{IdKind, Store};

const CMUX: &str = "manaflow-ai/cmux";
const HQ: &str = "manaflow-ai/cmuxterm-hq";

fn utf16(text: &str) -> Vec<u16> {
    text.encode_utf16().collect()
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

/// Each id in `chat`'s `text` as written, with what it is: `commit owner/repo`, `commit` (the
/// caller's repository) or `agent ID`.
fn ids(store: &mut Store, chat: &str, text: &str) -> Vec<(String, String)> {
    let units = utf16(text);
    let chat = store.chat_id(chat);
    store
        .prose_ids(Some(chat), &units)
        .into_iter()
        .map(|id| {
            let what = match id.kind {
                IdKind::Commit { repo: Some(repo) } => format!("commit {}", store.repo(repo)),
                IdKind::Commit { repo: None } => "commit".to_owned(),
                IdKind::Agent { agent } => format!("agent {}", store.agent(agent)),
            };
            (String::from_utf16_lossy(&units[id.start..id.end]), what)
        })
        .collect()
}

fn pairs(expected: &[(&str, &str)]) -> Vec<(String, String)> {
    expected.iter().map(|(text, link)| ((*text).to_owned(), (*link).to_owned())).collect()
}

const LIST: &str = "PRs: #69996, #77946, #71862, #76550, #47875 and #46485; the rest are drafts.";

fn every_cmux() -> Vec<(String, String)> {
    ["69996", "77946", "71862", "76550", "47875", "46485"]
        .iter()
        .map(|n| (format!("#{n}"), format!("{CMUX}#{n}")))
        .collect()
}

#[test]
fn a_list_with_one_number_the_chat_named_is_that_repositorys() {
    let mut store = Store::new();
    store.add_home_repo(CMUX);
    store.set_folder("coord", None);
    store.observe(
        Some("coord"),
        &utf16("gh pr view https://github.com/manaflow-ai/cmux/pull/76550"),
    );
    assert_eq!(links(&mut store, "coord", LIST), every_cmux());
}

#[test]
fn a_list_whose_named_numbers_disagree_keeps_only_those() {
    let mut store = Store::new();
    store.observe(Some("c"), &utf16("manaflow-ai/cmux#69996 and manaflow-ai/cmuxterm-hq#77946"));
    // #69996 and #77946 are each their own; the others have no one repository to follow.
    assert_eq!(
        links(&mut store, "c", LIST),
        pairs(&[("#69996", "manaflow-ai/cmux#69996"), ("#77946", "manaflow-ai/cmuxterm-hq#77946")])
    );
}

#[test]
fn a_chat_that_names_one_repositorys_numbers_links_its_bare_ones() {
    let mut store = Store::new();
    store.observe(
        Some("coord"),
        &utf16("merged manaflow-ai/cmux#78652, manaflow-ai/cmux#78659, manaflow-ai/cmux#70001 and manaflow-ai/cmux#71000"),
    );
    store.observe(Some("coord"), &utf16("and manaflow-ai/cmuxterm-hq#52828"));
    // Four of five five-digit numbers are cmux's.
    assert_eq!(links(&mut store, "coord", LIST), every_cmux());
    // A shorter number is no pull request the chat's numbers say anything about.
    assert_eq!(links(&mut store, "coord", "see #812"), pairs(&[]));
    // Two repositories as often: text.
    store.observe(
        Some("coord"),
        &utf16("manaflow-ai/cmuxterm-hq#52829 manaflow-ai/cmuxterm-hq#52830 manaflow-ai/cmuxterm-hq#52831"),
    );
    assert_eq!(links(&mut store, "coord", "see #60000"), pairs(&[]));
}

#[test]
fn the_apps_numbers_link_for_a_repository_this_chat_names() {
    let mut store = Store::new();
    store.observe(Some("other"), &utf16("https://github.com/manaflow-ai/cmux/pull/69996"));
    // This chat named nothing: another chat's numbers pick no repository for it.
    assert_eq!(links(&mut store, "coord", "#69996"), pairs(&[]));
    store.observe(Some("coord"), &utf16("gh pr list -R manaflow-ai/cmux"));
    assert_eq!(
        links(&mut store, "coord", "#69996"),
        pairs(&[("#69996", "manaflow-ai/cmux#69996")])
    );
    // A number two repositories have is neither's.
    store.observe(Some("third"), &utf16("manaflow-ai/cmuxterm-hq#69996"));
    assert_eq!(links(&mut store, "coord", "#69996"), pairs(&[]));
}

#[test]
fn the_apps_numbers_and_commits_survive_a_restart() {
    let mut store = Store::new();
    store.observe(
        Some("a"),
        &utf16("https://github.com/manaflow-ai/cmux/pull/69996 https://github.com/manaflow-ai/cmux/commit/3f9a2c1d0e"),
    );
    let saved = store.export();
    assert_eq!(saved, "manaflow-ai/cmux 69996 @3f9a2c1");
    let mut again = Store::new();
    again.import(&saved);
    assert_eq!(again.export(), saved);
    // An older store's line (a repository alone) still reads.
    again.import(HQ);
    again.observe(Some("b"), &utf16("-R manaflow-ai/cmux"));
    assert_eq!(links(&mut again, "b", "#69996"), pairs(&[("#69996", "manaflow-ai/cmux#69996")]));
    assert_eq!(
        ids(&mut again, "b", "it is 3f9a2c1"),
        pairs(&[("3f9a2c1", "commit manaflow-ai/cmux")])
    );
}

#[test]
fn a_helper_id_is_an_agent_not_a_commit() {
    let mut store = Store::new();
    store.add_home_repo(CMUX);
    assert_eq!(
        ids(&mut store, "c", "went to helper e1719a86"),
        pairs(&[("e1719a86", "agent e1719a86")])
    );
    // A hex word nothing names is text, not the chat repository's commit.
    assert_eq!(ids(&mut store, "c", "e1719a86 finished"), pairs(&[]));
    // Once a tool result named it, it is that agent wherever the reply writes it.
    store.observe(
        Some("c"),
        &utf16("Agent started.\nagentId: e1719a86f3b24c0d (use SendMessage to continue)"),
    );
    assert_eq!(
        ids(&mut store, "c", "e1719a86 finished; e1719a86f3b24c0d too"),
        pairs(&[
            ("e1719a86", "agent e1719a86f3b24c0d"),
            ("e1719a86f3b24c0d", "agent e1719a86f3b24c0d")
        ])
    );
    // The reply that wrote the short id is read too: it keeps the whole id the tool result named.
    store.observe(Some("c"), &utf16("Sent the fix to helper e1719a86; e1719a86 merged it"));
    assert_eq!(
        ids(&mut store, "c", "e1719a86 finished"),
        pairs(&[("e1719a86", "agent e1719a86f3b24c0d")])
    );
    // Another chat's helpers are not this one's.
    assert_eq!(ids(&mut store, "d", "e1719a86 finished"), pairs(&[]));
}

#[test]
fn sessions_a_tool_result_named_are_agents() {
    let mut store = Store::new();
    store.observe(
        Some("c"),
        &utf16(
            r#"{"session_id": "01a1fb14-b643-72a5-b9e4-2458ebd0c54b", "name": "cmux34/opus-lane"}"#,
        ),
    );
    store.observe(
        Some("c"),
        &utf16("open cmux://agent/claude/7d0c33ee-1111-2222-3333-444455556666"),
    );
    assert_eq!(
        ids(&mut store, "c", "cmux34/opus-lane and 01a1fb14 are done; 7d0c33ee is waiting."),
        pairs(&[
            ("cmux34/opus-lane", "agent cmux34/opus-lane"),
            ("01a1fb14", "agent 01a1fb14-b643-72a5-b9e4-2458ebd0c54b"),
            ("7d0c33ee", "agent 7d0c33ee-1111-2222-3333-444455556666"),
        ])
    );
}

#[test]
fn a_hex_word_is_a_commit_when_its_words_or_the_store_say_so() {
    let mut store = Store::new();
    assert_eq!(
        ids(
            &mut store,
            "c",
            "merged as 3f9a2c1, HEAD is 9b8c7d6e, commit `a1b2c3d4`, sha: 0f1e2d3c; build 7a6b5c4d failed"
        ),
        pairs(&[
            ("3f9a2c1", "commit"),
            ("9b8c7d6e", "commit"),
            ("a1b2c3d4", "commit"),
            ("0f1e2d3c", "commit"),
        ])
    );
    // The forms replies wrote before: a fix, a pull request's merge, a SHA after its pull request.
    assert_eq!(
        ids(
            &mut store,
            "c",
            "Fixed in 2f1920a (cmux#2713). MERGED #23825 (4c656ea8); hq#2563 (db0677c6)"
        ),
        pairs(&[("2f1920a", "commit"), ("4c656ea8", "commit"), ("db0677c6", "commit")])
    );
    // `owner/repo@sha` names its commit; a `#` color, a word and a decimal are no commits.
    assert_eq!(
        ids(&mut store, "c", "see manaflow-ai/cmux@5e4d3c2b, #a1b2c3d, deadbeef, 1234567"),
        pairs(&[("manaflow-ai/cmux@5e4d3c2b", "commit manaflow-ai/cmux")])
    );
    // git's `[branch sha] subject` and a commit address make the sha known.
    store.observe(Some("c"), &utf16("[lane/fix 1a2b3c4] fix the thing\n 1 file changed"));
    store
        .observe(Some("c"), &utf16("https://github.com/manaflow-ai/cmuxterm-hq/commit/7e6f5a4b3c"));
    assert_eq!(
        ids(&mut store, "c", "1a2b3c4 and 7e6f5a4 are in"),
        pairs(&[("1a2b3c4", "commit"), ("7e6f5a4", "commit manaflow-ai/cmuxterm-hq")])
    );
}
