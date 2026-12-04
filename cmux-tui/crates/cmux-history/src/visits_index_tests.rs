//! The page search's trigram index (RFD 0189 step 3). The newest-first `LIKE` scan it replaced
//! for rare words is the oracle: on random logs (folded and unfolded text, short words, `LIKE`
//! wildcards, agent visits, titles that change, removed and restored visits, a log from before
//! the index) both answer the same visits in the same order, at every drive cap (0 forces the
//! index whenever a word has three letters, -1 never uses it), and the index matches the log.

use proptest::prelude::*;
use rusqlite::types::Value as Sql;

use super::search::SHORT_WORD_WINDOW;
use super::*;

/// The query `visits_matching_with_actor` ran before the index.
fn scan_oracle(
    store: &VisitStore,
    filter: &SearchFilter<HistoryKind>,
    limit: usize,
    actor_filter: ActorFilter,
) -> Vec<Visit> {
    let mut sql = String::from(
        "SELECT id, url, title, visit_time_ms, tab, actor, session_id, uid FROM visits WHERE visit_time_ms >= ?",
    );
    let mut bindings = vec![Sql::Integer(filter.after_ms.unwrap_or(0))];
    if let Some(before) = filter.before_ms {
        sql.push_str(" AND visit_time_ms < ?");
        bindings.push(Sql::Integer(before));
    }
    for word in &filter.words {
        sql.push_str(" AND search LIKE ? ESCAPE '\\'");
        bindings.push(Sql::Text(format!("%{}%", escape_like(&fold(word)))));
    }
    for word in &filter.excluded {
        sql.push_str(" AND search NOT LIKE ? ESCAPE '\\'");
        bindings.push(Sql::Text(format!("%{}%", escape_like(&fold(word)))));
    }
    match actor_filter {
        ActorFilter::Mine => sql.push_str(" AND actor = 'person'"),
        ActorFilter::Agents => sql.push_str(" AND actor = 'agent'"),
        ActorFilter::All => {}
    }
    sql.push_str(" ORDER BY visit_time_ms DESC, id DESC LIMIT ?");
    bindings.push(Sql::Integer(i64::try_from(limit).unwrap_or(i64::MAX)));
    let mut statement = store.connection.prepare(&sql).unwrap();
    statement
        .query_map(params_from_iter(bindings), |row| {
            Ok(Visit {
                id: row.get(0)?,
                url: row.get(1)?,
                title: row.get(2)?,
                at_ms: row.get(3)?,
                tab: row.get(4)?,
                actor: VisitActor::from_db(row.get(5)?, row.get(6)?),
                uid: row.get(7)?,
            })
        })
        .unwrap()
        .collect::<Result<_, _>>()
        .unwrap()
}

const WORDS: &[&str] = &[
    "Rust",
    "rüst",
    "needle",
    "ab",
    "x_y",
    "50%",
    "Straße",
    "Ünïcode",
    "ssh",
    "back\\slash",
    "\"quoted\"",
    "page",
];

/// Whole words, their pieces (two, three, four letters), folded spellings and wildcards.
const QUERIES: &[&str] = &[
    "rust",
    "RUST",
    "rüst",
    "ust",
    "us",
    "needle",
    "eed",
    "dle",
    "ab",
    "x_y",
    "_y",
    "x%",
    "50%",
    "%",
    "strasse",
    "straße",
    "ss",
    "unicode",
    "ünï",
    "ssh",
    "back\\slash",
    "\\s",
    "\"quo",
    "quoted\"",
    "page",
    "zzqx",
    "e",
    "a ru",
    "st",
    "sh",
    "ge",
    "le",
    "s5",
];

#[derive(Clone, Debug)]
enum Op {
    Record { site: u8, words: Vec<usize>, agent: bool, at: u16 },
    Title { site: u8, words: Vec<usize> },
    Remove { pick: usize },
    Restore { pick: usize },
}

fn op() -> impl Strategy<Value = Op> {
    let words = || prop::collection::vec(0..WORDS.len(), 0..4);
    prop_oneof![
        6 => (0..6_u8, words(), prop::bool::weighted(0.25), any::<u16>())
            .prop_map(|(site, words, agent, at)| Op::Record { site, words, agent, at }),
        2 => (0..6_u8, words()).prop_map(|(site, words)| Op::Title { site, words }),
        1 => any::<usize>().prop_map(|pick| Op::Remove { pick }),
        1 => any::<usize>().prop_map(|pick| Op::Restore { pick }),
    ]
}

fn text(words: &[usize]) -> String {
    words.iter().map(|&w| WORDS[w]).collect::<Vec<_>>().join(" ")
}

fn apply(store: &VisitStore, ops: &[Op]) {
    let mut backups = Vec::new();
    for (n, op) in ops.iter().enumerate() {
        match op {
            Op::Record { site, words, agent, at } => {
                store
                    .record(&NewVisit {
                        url: format!("https://s{site}.example/{}", text(&words[..words.len() / 2])),
                        title: (!words.is_empty()).then(|| text(words)),
                        tab: None,
                        actor: agent.then_some(VisitActor::Agent { session_id: None }),
                        at_ms: 1_700_000_000_000 + i64::from(*at),
                    })
                    .unwrap();
            }
            Op::Title { site, words } => {
                let url = format!("https://s{site}.example/");
                store.update_title(&url, &text(words)).unwrap();
            }
            Op::Remove { pick } => {
                let ids: Vec<i64> =
                    store.visits("", None, usize::MAX).unwrap().iter().map(|v| v.id).collect();
                if !ids.is_empty() {
                    let backup = format!("b{n}");
                    store.remove_visit(ids[pick % ids.len()], &backup).unwrap();
                    backups.push(backup);
                }
            }
            Op::Restore { pick } => {
                if !backups.is_empty() {
                    let backup = backups.remove(pick % backups.len());
                    store.restore(&backup).unwrap();
                }
            }
        }
    }
}

fn filter() -> impl Strategy<Value = (SearchFilter<HistoryKind>, usize, ActorFilter)> {
    let query = || prop::sample::select(QUERIES).prop_map(str::to_owned);
    (
        prop::collection::vec(query(), 0..3),
        prop::collection::vec(query(), 0..2),
        prop::option::of(0..70_000_i64),
        prop::option::of(0..70_000_i64),
        0..12_usize,
        prop::sample::select(vec![ActorFilter::Mine, ActorFilter::Agents, ActorFilter::All]),
    )
        .prop_map(|(words, excluded, after, before, limit, actor)| {
            let filter = SearchFilter {
                words,
                excluded,
                kinds: Vec::new(),
                after_ms: after.map(|ms| 1_700_000_000_000 + ms),
                before_ms: before.map(|ms| 1_700_000_000_000 + ms),
            };
            (filter, limit, actor)
        })
}

fn assert_index_matches(store: &VisitStore) {
    store
        .connection
        .execute_batch("INSERT INTO visits_fts(visits_fts) VALUES ('integrity-check')")
        .unwrap();
}

fn assert_same(
    store: &VisitStore,
    filters: &[(SearchFilter<HistoryKind>, usize, ActorFilter)],
) -> Result<(), TestCaseError> {
    for (filter, limit, actor) in filters {
        let expected = scan_oracle(store, filter, *limit, *actor);
        for cap in [-1, 0, 1, 3, INDEX_DRIVE_CAP] {
            let got = store.visits_matching_capped(filter, *limit, *actor, cap).unwrap();
            prop_assert_eq!(&got, &expected, "cap {} filter {:?}", cap, filter);
            // The two-letter path: no window (the index alone), windows smaller than the log
            // (ties at their edge), and the shipped one.
            for window in [0, 1, 5, SHORT_WORD_WINDOW] {
                let got = store.visits_matching_tuned(filter, *limit, *actor, cap, window).unwrap();
                prop_assert_eq!(
                    &got,
                    &expected,
                    "cap {} window {} filter {:?}",
                    cap,
                    window,
                    filter
                );
            }
        }
        prop_assert_eq!(
            store.visits_matching_with_actor(filter, *limit, *actor).unwrap(),
            expected
        );
    }
    Ok(())
}

proptest! {
    #[test]
    fn indexed_search_matches_the_like_scan_on_random_logs(
        ops in prop::collection::vec(op(), 0..60),
        filters in prop::collection::vec(filter(), 1..12),
    ) {
        let store = VisitStore::open_in_memory().unwrap();
        apply(&store, &ops);
        assert_index_matches(&store);
        assert_same(&store, &filters)?;

        // A log from before the index (schema 5): the first open builds it from the text there.
        store
            .connection
            .execute_batch(
                "DROP TRIGGER visits_fts_insert; DROP TRIGGER visits_fts_delete;
                 DROP TRIGGER visits_fts_update; DROP TABLE visits_fts;
                 DROP INDEX visits_search_tail;
                 UPDATE visits SET search = NULL WHERE id % 2 = 0;
                 PRAGMA user_version = 5;",
            )
            .unwrap();
        let store = VisitStore::prepare(store.connection).unwrap();
        assert_index_matches(&store);
        assert_same(&store, &filters)?;
    }
}

#[test]
fn a_rare_word_reads_the_index_not_the_log() {
    let store = VisitStore::open_in_memory().unwrap();
    for i in 0..50 {
        let title = if i == 7 { "the needle page" } else { "a rust page" };
        store
            .record(&NewVisit {
                url: format!("https://site.example/{i}"),
                title: Some(title.into()),
                tab: None,
                actor: None,
                at_ms: 1_700_000_000_000 + i,
            })
            .unwrap();
    }
    let rare = SearchFilter::<HistoryKind>::words(vec!["needle".into()]);
    assert!(store.index_drive(&rare, INDEX_DRIVE_CAP).unwrap().is_some());
    let common = SearchFilter::<HistoryKind>::words(vec!["rust".into()]);
    assert!(store.index_drive(&common, 10).unwrap().is_none());
    let short = SearchFilter::<HistoryKind>::words(vec!["ne".into()]);
    assert!(store.index_drive(&short, INDEX_DRIVE_CAP).unwrap().is_none());
    // Two letters: the trigrams they start ("nee") name the one visit.
    let (expression, word) = store.short_drive(&short, INDEX_DRIVE_CAP).unwrap().unwrap();
    assert_eq!((expression.as_deref(), word.as_str()), (Some("\"nee\""), "ne"));
    let found = store.visits_matching_tuned(&short, 10, ActorFilter::Mine, INDEX_DRIVE_CAP, 0);
    assert_eq!(found.unwrap().iter().map(|v| v.at_ms).collect::<Vec<_>>(), [1_700_000_000_007]);
    // At the text's end ("...page" ends in "ge"), only the tail index names them.
    let tail = SearchFilter::<HistoryKind>::words(vec!["ge".into()]);
    let (_, word) = store.short_drive(&tail, INDEX_DRIVE_CAP).unwrap().unwrap();
    assert_eq!(word, "ge");
    let found = store.visits_matching_tuned(&tail, 100, ActorFilter::Mine, INDEX_DRIVE_CAP, 0);
    assert_eq!(found.unwrap().len(), 50);
    let found = store.visits_matching(&rare, 10).unwrap();
    assert_eq!(found.len(), 1);
    assert_eq!(found[0].url, "https://site.example/7");
}
