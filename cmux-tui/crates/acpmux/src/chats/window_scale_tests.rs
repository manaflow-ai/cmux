//! All chats search per keystroke at 200 and 5,000 chats: the work one keystroke does (row values
//! built, chat texts searched) must not grow with the number of chats (Leo, 2026-11-04: "never
//! ... acceptable ... linear time growth degradation"). Counted, not timed, so it is the same on
//! every machine. `cargo test -p acpmux --lib chats::window::scale_tests -- --nocapture` prints
//! the counts.

use std::path::{Path, PathBuf};

use cmux_chat_index::transcript::Turn;
use cmux_chat_index::{AdapterKind, ChatRoot, RootSource};

use super::*;

const LIMIT: usize = 50;
/// The chats whose text holds the word typed, by position.
fn holds_word(i: usize, chats: usize) -> bool {
    i == 3 || i == chats / 2 || i == chats - 10
}

fn session_id(i: usize) -> String {
    format!("00000000-0000-4000-8000-{i:012}")
}

fn line(i: usize) -> String {
    let (h, m, s) = (i / 3600, i / 60 % 60, i % 60);
    format!(
        r#"{{"type":"user","isSidechain":false,"cwd":"/work/p{}","sessionId":"{}","timestamp":"2026-10-01T{h:02}:{m:02}:{s:02}.000Z","message":{{"role":"user","content":"chat {i} about the build"}}}}"#,
        i % 50,
        session_id(i)
    )
}

fn index_of(home: &Path, chats: usize) -> ChatIndex {
    let projects = home.join("projects");
    for i in 0..chats {
        let file: PathBuf =
            projects.join(format!("-work-p{}", i % 50)).join(format!("{}.jsonl", session_id(i)));
        std::fs::create_dir_all(file.parent().unwrap()).unwrap();
        std::fs::write(&file, format!("{}\n", line(i))).unwrap();
    }
    let mut index = ChatIndex::new(vec![ChatRoot {
        harness: AdapterKind::ClaudeCode,
        path: projects.clone(),
        real_path: projects.canonicalize().unwrap(),
        source: RootSource::Default,
        aliases: Vec::new(),
        accounts: Vec::new(),
    }]);
    index.rescan_all();
    assert_eq!(index.chats().len(), chats);
    index
}

fn text_of(home: &Path, index: &ChatIndex, chats: usize) -> ChatText {
    let text = ChatText::new(home.join("text.json"));
    let held: Vec<IndexedChat> = index.chats().into_iter().cloned().collect();
    text.update(&held, &|entry| {
        let i: usize = entry.session_id.rsplit('-').next()?.parse().ok()?;
        let answer = if holds_word(i, chats) {
            "the zephyrine migration failed on two columns".to_owned()
        } else {
            format!("we talked about the build in chat {i}")
        };
        Some(vec![Turn {
            prompt: "what happened".into(),
            answer,
            prompt_at: None,
            answer_at: None,
        }])
    });
    text
}

type Costs = Vec<(usize, usize, Vec<String>)>;

/// What each keystroke of `typed` cost (row values built, chat texts searched, its rows), and the
/// keys of the chats whose text holds the word, in the index's order.
fn keystrokes(chats: usize, typed: &str) -> (Costs, Vec<String>) {
    let home = tempfile::tempdir().unwrap();
    let index = index_of(home.path(), chats);
    let text = text_of(home.path(), &index, chats);
    let holders = index
        .chats()
        .into_iter()
        .map(|chat| key_text(&chat.entry.key()))
        .filter(|key| {
            key.rsplit('-')
                .next()
                .and_then(|n| n.parse().ok())
                .is_some_and(|i| holds_word(i, chats))
        })
        .collect();
    let activity = ChatActivity::default();
    let costs = (1..=typed.len())
        .map(|end| {
            let spec = WindowSpec::from_params(&json!({"window": "all", "query": &typed[..end],
                "limit": LIMIT, "content": true, "untitled": "New chat"}))
            .unwrap();
            let (values, scanned) = (values_built(), text.scanned());
            let window = rows(&spec, &index, &activity, Some(&text));
            let keys = window.rows.into_iter().map(|(key, _)| key).collect();
            (values_built() - values, text.scanned() - scanned, keys)
        })
        .collect();
    (costs, holders)
}

/// A title query that every chat passes builds values for the rows it shows, not for every chat.
#[test]
fn a_title_query_builds_values_for_the_page_only_at_200_and_5000_chats() {
    let runs: Vec<(usize, Costs)> =
        [200, 5_000].into_iter().map(|chats| (chats, keystrokes(chats, "build").0)).collect();
    for (chats, costs) in &runs {
        let values: Vec<usize> = costs.iter().map(|(v, _, _)| *v).collect();
        println!(
            "all chats search, title query, {chats} chats: values built per keystroke {values:?}"
        );
    }
    for (chats, costs) in &runs {
        let (_, _, keys) = costs.last().unwrap();
        assert_eq!(keys.len(), LIMIT, "a full page");
        for (n, (values, _, _)) in costs.iter().enumerate() {
            assert!(
                *values <= LIMIT,
                "keystroke {} over {chats} chats built {values} row values; a page shows {LIMIT}",
                n + 1
            );
        }
    }
}

/// Typing a word said in three chats: each keystroke after the first searches only the chats the
/// one before found, and builds values only for the rows it shows.
#[test]
fn typing_a_said_word_searches_only_the_last_hits_at_200_and_5000_chats() {
    let runs: Vec<(usize, (Costs, Vec<String>))> =
        [200, 5_000].into_iter().map(|chats| (chats, keystrokes(chats, "zephyrine"))).collect();
    for (chats, (costs, _)) in &runs {
        let values: Vec<usize> = costs.iter().map(|(v, _, _)| *v).collect();
        let scanned: Vec<usize> = costs.iter().map(|(_, s, _)| *s).collect();
        let shown: Vec<usize> = costs.iter().map(|(_, _, keys)| keys.len()).collect();
        println!(
            "all chats search, said word, {chats} chats: values built per keystroke {values:?}, \
             chat texts searched per keystroke {scanned:?}, rows {shown:?}"
        );
    }
    for (chats, (costs, holders)) in &runs {
        let (_, _, keys) = costs.last().unwrap();
        assert_eq!(holders.len(), 3);
        assert_eq!(keys, holders, "the three chats, in the index's order (newest first)");
        for (n, (values, scanned, _)) in costs.iter().enumerate() {
            assert!(*values <= LIMIT, "keystroke {} built {values} row values", n + 1);
            if n > 0 {
                let before = costs[n - 1].2.len();
                assert!(
                    *scanned <= before,
                    "keystroke {} over {chats} chats searched {scanned} chat texts; the one \
                     before found {before}",
                    n + 1
                );
            }
        }
    }
}

/// A window that keeps its ranker across keystrokes (it compares the chats with the installed
/// entries in place and builds them again only when they differ) shows exactly the rows a fresh
/// rank of newly built entries shows, as the query and the chats it ranks change.
#[test]
fn a_kept_window_shows_the_rows_a_fresh_rank_shows() {
    let home = tempfile::tempdir().unwrap();
    let index = index_of(home.path(), 300);
    let text = text_of(home.path(), &index, 300);
    let activity = ChatActivity::default();
    let excluded = key_text(&index.chats()[7].entry.key());
    let steps = [
        ("b", false),
        ("bu", false),
        ("build", false),
        ("build", true),
        ("chat 12", true),
        ("chat 12", false),
        ("p3", false),
        ("zzz", false),
        ("b", false),
    ];
    for (query, exclude) in steps {
        let exclude: Vec<&str> = if exclude { vec![excluded.as_str()] } else { Vec::new() };
        let spec = WindowSpec::from_params(&json!({"window": "all", "query": query,
            "limit": LIMIT, "untitled": "New chat", "exclude": exclude}))
        .unwrap();
        let kept = rows(&spec, &index, &activity, Some(&text));
        let fresh = rows(&spec, &index, &activity, None);
        assert_eq!(kept, fresh, "query {query:?}, exclude {exclude:?}");
        assert_eq!(kept.rows.is_empty(), query == "zzz", "query {query:?}");
    }
}

#[cfg(target_os = "linux")]
#[test]
#[ignore = "manual latency/allocation benchmark at 1k and 11k chats (scripts/measure/acpmux-chats-window-keystroke.sh)"]
fn bench_keystroke_latency_and_allocations_at_scale() {
    use crate::hub::peer_snapshot::{thread_allocations, thread_peak_bytes};
    use std::time::Instant;

    let home_prefix = dirs::home_dir()
        .map(|h| h.to_string_lossy().trim_end_matches('/').to_owned())
        .unwrap_or_else(|| "/home/user".to_owned());

    let percentile = |sorted: &[u128], num: usize, den: usize| -> u128 {
        if sorted.is_empty() {
            return 0;
        }
        let idx = ((sorted.len() - 1) * num) / den;
        sorted[idx]
    };

    for chats in [1_000usize, 11_000usize] {
        let dir = tempfile::tempdir().unwrap();
        let projects = dir.path().join("projects");
        for i in 0..chats {
            let file = projects
                .join(format!("-work-p{}", i % 50))
                .join(format!("{}.jsonl", session_id(i)));
            std::fs::create_dir_all(file.parent().unwrap()).unwrap();
            let (h, m, s) = ((i / 3600) % 24, i / 60 % 60, i % 60);
            let line = format!(
                r#"{{"type":"user","isSidechain":false,"cwd":"{home_prefix}/work/repo-{}","sessionId":"{}","timestamp":"2026-10-01T{h:02}:{m:02}:{s:02}.000Z","message":{{"role":"user","content":"chat {i} about the build and parser pipeline"}}}}"#,
                i % 50,
                session_id(i),
            );
            std::fs::write(&file, format!("{line}\n")).unwrap();
        }
        let mut index = ChatIndex::new(vec![ChatRoot {
            harness: AdapterKind::ClaudeCode,
            path: projects.clone(),
            real_path: projects.canonicalize().unwrap(),
            source: RootSource::Default,
            aliases: Vec::new(),
            accounts: Vec::new(),
        }]);
        index.rescan_all();
        let text = text_of(dir.path(), &index, chats);
        let activity = ChatActivity::default();

        // Cold install (first keystroke)
        let cold_spec = WindowSpec::from_params(&json!({
            "window": "bench",
            "query": "b",
            "limit": LIMIT,
            "content": false,
            "untitled": "New chat"
        }))
        .unwrap();
        let t0 = Instant::now();
        let ((cold_rows, cold_peak), cold_allocs) = thread_allocations(|| {
            thread_peak_bytes(|| rows(&cold_spec, &index, &activity, Some(&text)))
        });
        let cold_us = t0.elapsed().as_micros();
        std::hint::black_box(cold_rows);

        // Warm title keystrokes (20 rounds x 5 keystrokes = 100 samples)
        let queries = ["bu", "bui", "buil", "build", "buil"];
        let specs: Vec<WindowSpec> = queries
            .iter()
            .map(|q| {
                WindowSpec::from_params(&json!({
                    "window": "bench",
                    "query": q,
                    "limit": LIMIT,
                    "content": false,
                    "untitled": "New chat"
                }))
                .unwrap()
            })
            .collect();
        let mut warm_us = Vec::with_capacity(100);
        let mut warm_allocs = Vec::with_capacity(100);
        let mut warm_peaks = Vec::with_capacity(100);
        for _ in 0..20 {
            for spec in &specs {
                let t = Instant::now();
                let ((w, peak), allocs) = thread_allocations(|| {
                    thread_peak_bytes(|| rows(spec, &index, &activity, Some(&text)))
                });
                let dt = t.elapsed().as_micros();
                std::hint::black_box(w);
                warm_us.push(dt);
                warm_allocs.push(allocs as u128);
                warm_peaks.push(peak as u128);
            }
        }
        warm_us.sort_unstable();
        warm_allocs.sort_unstable();
        warm_peaks.sort_unstable();

        // Warm content-search keystrokes (no content hits vs 3 content hits)
        let content_specs: Vec<WindowSpec> = ["z", "ze", "zep", "zeph", "zephy", "zephyrine"]
            .iter()
            .map(|q| {
                WindowSpec::from_params(&json!({
                    "window": "bench",
                    "query": q,
                    "limit": LIMIT,
                    "content": true,
                    "untitled": "New chat"
                }))
                .unwrap()
            })
            .collect();
        // Prime first query so content narrowing + title ranker are warm
        let _ = rows(&content_specs[0], &index, &activity, Some(&text));
        let mut content_us = Vec::new();
        let mut content_allocs = Vec::new();
        let mut content_peaks = Vec::new();
        for _ in 0..10 {
            for spec in &content_specs[1..] {
                let t = Instant::now();
                let ((w, peak), allocs) = thread_allocations(|| {
                    thread_peak_bytes(|| rows(spec, &index, &activity, Some(&text)))
                });
                let dt = t.elapsed().as_micros();
                std::hint::black_box(w);
                content_us.push(dt);
                content_allocs.push(allocs as u128);
                content_peaks.push(peak as u128);
            }
        }
        content_us.sort_unstable();
        content_allocs.sort_unstable();
        content_peaks.sort_unstable();

        println!(
            "BENCH chats={chats} cold: time={}us allocs={cold_allocs} peak={}B",
            cold_us, cold_peak
        );
        println!(
            "BENCH chats={chats} warm_title: p50={}us p95={}us p99={}us allocs_p50={} peak_p50={}B",
            percentile(&warm_us, 50, 100),
            percentile(&warm_us, 95, 100),
            percentile(&warm_us, 99, 100),
            percentile(&warm_allocs, 50, 100),
            percentile(&warm_peaks, 50, 100),
        );
        println!(
            "BENCH chats={chats} warm_content: p50={}us p95={}us p99={}us allocs_p50={} peak_p50={}B",
            percentile(&content_us, 50, 100),
            percentile(&content_us, 95, 100),
            percentile(&content_us, 99, 100),
            percentile(&content_allocs, 50, 100),
            percentile(&content_peaks, 50, 100),
        );
    }
}

/// A title keystroke over chats the window's ranker already holds allocates for the rows it
/// shows, not for every chat: it built a rank entry and a key per chat (about fifteen
/// allocations) only to find them equal to the installed ones; at 11,000 chats 167,188
/// allocations a keystroke.
#[cfg(target_os = "linux")]
#[test]
fn a_held_title_keystroke_allocates_per_row_shown_not_per_chat() {
    use crate::hub::peer_snapshot::thread_allocations;
    const CHATS: usize = 5_000;
    let home = tempfile::tempdir().unwrap();
    let index = index_of(home.path(), CHATS);
    let text = text_of(home.path(), &index, CHATS);
    let activity = ChatActivity::default();
    let spec = |query: &str| {
        WindowSpec::from_params(&json!({"window": "all", "query": query, "limit": LIMIT,
            "untitled": "New chat"}))
        .unwrap()
    };
    let (bu, build) = (spec("bu"), spec("build"));
    rows(&bu, &index, &activity, Some(&text));
    let (window, allocations) = thread_allocations(|| rows(&build, &index, &activity, Some(&text)));
    assert_eq!(window.rows.len(), LIMIT, "a full page");
    assert!(
        allocations < CHATS,
        "a keystroke over {CHATS} chats allocated {allocations} times; it shows {LIMIT} rows"
    );
}
