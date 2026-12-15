use super::*;

fn spec(params: Value) -> WindowSpec {
    WindowSpec::from_params(&params).unwrap()
}

fn row(key: &str, title: &str) -> Row {
    (key.to_owned(), json!({"key": key, "title": title}))
}

fn entry(title: &str, cwd: &str, harness: &str) -> cmux_palette_ranker::Entry {
    rank_entry(
        &format!("{harness}:{title}"),
        Some(title),
        "New chat",
        Some(cwd),
        harness,
        Some("/Users/me"),
    )
}

/// The palette's chats page found a chat by its harness and by words anywhere in it (review of
/// #28090: a substring search lost both); the window ranks with the same ranker.
#[test]
fn a_query_finds_chats_by_harness_and_by_words_that_are_not_adjacent() {
    let entries = || {
        vec![
            entry("Fix the flaky build", "/Users/me/cmux", "claude-code"),
            entry("Port the parser", "/Users/me/tools", "codex"),
            entry("Write the docs", "/Users/me/site", "codex"),
        ]
    };
    let mut codex = ranked("codex", entries(), None);
    codex.sort_unstable();
    assert_eq!(codex, vec![1, 2], "a harness name finds that harness's chats");
    assert_eq!(
        ranked("fix build", entries(), None),
        vec![0],
        "two words that are not next to each other"
    );
    assert_eq!(ranked("tools", entries(), None), vec![1], "the folder");
    let untitled = rank_entry("codex:u", None, "New chat", None, "codex", None);
    assert_eq!(
        ranked("new chat", vec![untitled], None),
        vec![0],
        "an untitled chat by the client's word"
    );
}

/// The palette ranked a chat the person chose before above one with the same match.
#[test]
fn a_chat_chosen_before_ranks_first_among_equal_matches() {
    let entries = || {
        vec![
            rank_entry("codex:a", Some("Fix the build"), "New chat", None, "codex", None),
            rank_entry("codex:b", Some("Fix the build"), "New chat", None, "codex", None),
        ]
    };
    assert_eq!(ranked("fix build", entries(), None), vec![0, 1], "no history: the index order");
    let frecency: cmux_palette_ranker::Frecency = serde_json::from_value(json!({
        "entries": {"chat:codex:b": {"score": 3.0, "lastUsed": 990.0}}, "halfLife": 259_200.0
    }))
    .unwrap();
    assert_eq!(
        ranked("fix build", entries(), Some((1_000.0, frecency))),
        vec![1, 0],
        "the chosen chat first"
    );
}

#[test]
fn a_query_window_reports_how_many_matched() {
    let mut state = WindowState::new(spec(json!({"window": "w", "query": "x"})), 0);
    let full = state
        .next(WindowRows {
            rows: vec![row("a:1", "one")],
            has_more: true,
            total: Some(250),
            ..Default::default()
        })
        .unwrap();
    assert_eq!(full["total"], 250);
    let mut plain = WindowState::new(spec(json!({"window": "w"})), 0);
    assert!(plain.next(WindowRows::default()).unwrap().get("total").is_none());
}

#[test]
fn a_spec_needs_its_window_name_and_reads_its_lists() {
    assert!(WindowSpec::from_params(&json!({})).is_err());
    assert!(WindowSpec::from_params(&json!({"window": "w", "exclude": "x"})).is_err());
    assert!(WindowSpec::from_params(&json!({"window": "w", "topLevel": 1})).is_err());
    assert!(WindowSpec::from_params(&json!({"window": "w", "gen": -1})).is_err());
    assert_eq!(spec(json!({"window": "w", "gen": 7})).generation, 7);
    let s = spec(json!({"window": "w", "limit": 3, "exclude": ["a:1"], "keys": ["b:2"]}));
    assert_eq!(s.filter.limit, 3);
    assert!(s.exclude.contains("a:1"));
    assert_eq!(s.keys, Some(vec!["b:2".to_owned()]));
}

#[test]
fn the_first_message_is_full_and_later_ones_carry_only_changed_rows() {
    let mut state = WindowState::new(spec(json!({"window": "w"})), 0);
    let first = WindowRows {
        rows: vec![row("a:1", "one"), row("a:2", "two")],
        has_more: true,
        total: None,
        ..Default::default()
    };
    let full = state.next(first.clone()).unwrap();
    assert_eq!(full["full"], true);
    assert_eq!(full["revision"], 1);
    assert_eq!(full["gen"], 0);
    assert_eq!(full["rows"].as_array().unwrap().len(), 2);
    assert_eq!(state.next(first), None, "nothing new, nothing sent");
    let moved = WindowRows {
        rows: vec![row("a:2", "two"), row("a:1", "one, renamed")],
        has_more: true,
        total: None,
        ..Default::default()
    };
    let diff = state.next(moved).unwrap();
    assert_eq!(diff["full"], false);
    assert_eq!(diff["revision"], 2);
    assert_eq!(diff["keys"], json!(["a:2", "a:1"]));
    assert_eq!(diff["rows"], json!([{"key": "a:1", "title": "one, renamed"}]));
    let more = WindowRows {
        rows: vec![row("a:2", "two"), row("a:1", "one, renamed")],
        has_more: false,
        total: None,
        ..Default::default()
    };
    let diff = state.next(more).unwrap();
    assert_eq!(diff["rows"], json!([]), "only hasMore changed");
    assert_eq!(diff["hasMore"], false);
}

/// A chat's activity change recomputes only the windows that may show it: before, every
/// status, turn and permission record of any session recomputed every window, each reading
/// the whole index.
#[test]
fn only_a_window_that_shows_a_chat_recomputes_for_its_activity() {
    let mut state = WindowState::new(spec(json!({"window": "w", "topLevel": true})), 0);
    assert!(state.shows_activity_of(Some("a:9"), "status", &mut || false), "nothing sent yet");
    let parented = ("a:2".to_owned(), json!({"key": "a:2", "parent": "a:7"}));
    let mut folded = HashSet::new();
    folded.insert("a:5".to_owned());
    state.next(WindowRows {
        rows: vec![row("a:1", "one"), parented],
        has_more: true,
        total: None,
        filling: false,
        folded,
    });
    assert!(state.shows_activity_of(Some("a:1"), "status", &mut || false), "a row it shows");
    assert!(state.shows_activity_of(Some("a:7"), "turn_end", &mut || false), "a row's parent");
    assert!(
        state.shows_activity_of(Some("a:5"), "status", &mut || false),
        "folded or read past the page"
    );
    assert!(
        !state.shows_activity_of(Some("a:9"), "status", &mut || false),
        "a chat past the window"
    );
    assert!(!state.shows_activity_of(None, "status", &mut || false), "a session with no chat");
    assert!(
        state.shows_activity_of(Some("a:9"), "tags", &mut || false),
        "tags may fold or unfold rows"
    );
    assert!(state.shows_activity_of(None, "purged", &mut || false));
    // A refresh that sends nothing still keeps the chats it folded.
    let parented = ("a:2".to_owned(), json!({"key": "a:2", "parent": "a:7"}));
    let same = |folded: HashSet<String>| WindowRows {
        rows: vec![row("a:1", "one"), parented.clone()],
        has_more: true,
        total: None,
        filling: false,
        folded,
    };
    assert_eq!(state.next(same(HashSet::from(["a:6".to_owned()]))), None);
    assert!(state.shows_activity_of(Some("a:6"), "status", &mut || false), "a chat folded since");
    assert!(
        !state.shows_activity_of(Some("a:5"), "status", &mut || false),
        "a chat no longer folded"
    );
    let mut ranked =
        WindowState::new(spec(json!({"window": "q", "topLevel": true, "query": "x"})), 0);
    ranked.next(WindowRows {
        rows: vec![row("a:1", "one")],
        folded: HashSet::from(["a:5".to_owned()]),
        ..Default::default()
    });
    // A ranked window reads every chat's fold: a chat counts when its fold moved.
    assert!(!ranked.shows_activity_of(Some("a:9"), "status", &mut || false), "fold stays");
    assert!(!ranked.shows_activity_of(Some("a:5"), "status", &mut || true), "stays folded");
    assert!(ranked.shows_activity_of(Some("a:9"), "status", &mut || true), "folds");
    assert!(ranked.shows_activity_of(Some("a:5"), "status", &mut || false), "unfolds");
    assert!(ranked.shows_activity_of(Some("a:1"), "status", &mut || false), "a row it shows");
}

#[test]
fn a_replaced_spec_sends_every_row_again_with_a_later_revision() {
    let mut state = WindowState::new(spec(json!({"window": "w"})), 0);
    state.next(WindowRows {
        rows: vec![row("a:1", "one")],
        has_more: false,
        total: None,
        ..Default::default()
    });
    let mut replaced = WindowState::new(spec(json!({"window": "w", "limit": 5})), state.revision());
    let full = replaced
        .next(WindowRows {
            rows: vec![row("a:1", "one")],
            has_more: false,
            total: None,
            ..Default::default()
        })
        .unwrap();
    assert_eq!(full["full"], true);
    assert_eq!(full["revision"], 2);
}

/// A window's kept ranker gives every keystroke the order a fresh rank gives: while the query
/// grows (it narrows from the last hits), when it shrinks or changes, and when a chat is added or
/// renamed between keys (the ranker installs the new chats).
#[test]
fn a_kept_ranker_ranks_every_keystroke_like_a_fresh_one() {
    let base: Vec<_> = (0..300)
        .map(|i| {
            let title = match i % 4 {
                0 => format!("Fix the flaky build {i}"),
                1 => format!("Port the parser to rust {i}"),
                2 => format!("Write the build docs {i}"),
                _ => format!("Review pull request {i}"),
            };
            let harness = if i % 3 == 0 { "codex" } else { "claude-code" };
            entry(&title, &format!("/Users/me/repo{}", i % 7), harness)
        })
        .collect();
    let mut renamed = base.clone();
    renamed[5] = entry("Fix the parser build", "/Users/me/repo1", "codex");
    renamed.push(entry("Fix build flake for good", "/Users/me/cmux", "claude-code"));
    let frecency: cmux_palette_ranker::Frecency = serde_json::from_value(json!({
        "entries": {"chat:codex:Port the parser to rust 9": {"score": 3.0, "lastUsed": 990.0}},
        "halfLife": 259_200.0
    }))
    .unwrap();
    let cache = TitleRanker::default();
    let typed = ["f", "fi", "fix", "fix ", "fix b", "fix bu", "fix build", "fix", "p", "pa", "par"];
    for (entries, history) in [(&base, None), (&renamed, None), (&base, Some((1_000.0, frecency)))]
    {
        for query in typed.iter().chain(["", "codex", "repo3", "zzz"].iter()) {
            assert_eq!(
                cache.rank("all", query, entries.clone(), history.clone()),
                ranked(query, entries.clone(), history.clone()),
                "query {query:?}"
            );
        }
    }
    for window in 0..=TITLE_RANKER_WINDOWS {
        let query = typed[window % typed.len()];
        assert_eq!(
            cache.rank(&format!("w{window}"), query, base.clone(), None),
            ranked(query, base.clone(), None),
            "past the window bound, window {window}"
        );
    }
}

/// The title ranker that keeps its work across keystrokes ranks as the one-shot `ranked` does,
/// when a query grows, shrinks, jumps or the entries change.
#[test]
fn the_kept_title_ranker_ranks_as_a_fresh_one_does() {
    let mut entries: Vec<_> = (0..60)
        .map(|i| entry(&format!("chat {i} about parser {}", i % 7), "/Users/me/cmux", "codex"))
        .collect();
    let kept = TitleRanker::default();
    for query in ["p", "pa", "par", "pars", "par", "chat 1", "chat 12", "zzz", "p"] {
        assert_eq!(
            kept.rank("all", query, entries.clone(), None),
            ranked(query, entries.clone(), None)
        );
    }
    entries.push(entry("a new parser chat", "/Users/me/site", "claude-code"));
    for query in ["pa", "par", "parser n"] {
        assert_eq!(
            kept.rank("all", query, entries.clone(), None),
            ranked(query, entries.clone(), None)
        );
    }
}

/// Two query windows open at once (the sidebar and the palette) each keep their own installed
/// ranker: alternating keystrokes between them over the same chats installs each once.
#[test]
fn two_windows_alternating_keep_their_own_installed_ranker() {
    let one: Vec<_> =
        (0..40).map(|i| entry(&format!("parser chat {i}"), "/Users/me/cmux", "codex")).collect();
    let mut two = one.clone();
    two.truncate(20);
    let kept = TitleRanker::default();
    for query in ["p", "pa", "par", "pars"] {
        assert_eq!(
            kept.rank("sidebar", query, one.clone(), None),
            ranked(query, one.clone(), None)
        );
        assert_eq!(
            kept.rank("palette", query, two.clone(), None),
            ranked(query, two.clone(), None)
        );
    }
    assert_eq!(kept.version("sidebar"), Some(0), "the sidebar's ranker was installed once");
    assert_eq!(kept.version("palette"), Some(0), "the palette's ranker was installed once");
}

/// A chat's rank entry read in place is the entry `rank_entry` builds, and differs from another
/// chat's whenever a field does: a keystroke reuses the installed entries only when they are the
/// same ones it would build.
#[test]
fn a_rank_view_matches_exactly_the_entry_rank_entry_builds() {
    let mut views = Vec::new();
    for title in [Some("Fix the build"), Some("New chat"), Some(""), None] {
        for cwd in
            [None, Some("/Users/me"), Some("/Users/me/cmux"), Some("/Users/meow"), Some("/srv")]
        {
            for home in [None, Some(""), Some("/Users/me")] {
                for (harness, session_id) in [("codex", "a"), ("claude-code", "a"), ("codex", "b")]
                {
                    views.push(RankView {
                        harness,
                        session_id,
                        title,
                        untitled: "New chat",
                        cwd,
                        home,
                    });
                }
            }
        }
    }
    let entries: Vec<_> = views
        .iter()
        .map(|view| {
            rank_entry(
                &format!("{}:{}", view.harness, view.session_id),
                view.title,
                view.untitled,
                view.cwd,
                view.harness,
                view.home,
            )
        })
        .collect();
    for (view, built) in views.iter().zip(&entries) {
        assert!(same_entries(&[view.build()], std::slice::from_ref(built)));
        for other in &entries {
            assert_eq!(
                view.is(other),
                same_entries(std::slice::from_ref(built), std::slice::from_ref(other)),
                "view {:?} {:?} {:?} {:?} against {:?} {:?} {:?}",
                view.title,
                view.cwd,
                view.home,
                view.session_id,
                other.title,
                other.subtitle,
                other.frecency_key,
            );
        }
    }
}
