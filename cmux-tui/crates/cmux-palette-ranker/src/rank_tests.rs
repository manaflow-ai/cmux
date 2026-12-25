use super::*;
use crate::FrecencyEntry;

fn full_sort(store: &Frecency, limit: usize, now: f64) -> Vec<String> {
    let Some(entries) = &store.entries else { return Vec::new() };
    let mut scored: Vec<_> = entries
        .keys()
        .map(|key| (key, frecency_score(Some(store), Some(key), now)))
        .filter(|(_, score)| *score >= 0.05)
        .collect();
    scored.sort_by(|a, b| {
        b.1.partial_cmp(&a.1)
            .filter(|order| order.is_ne())
            .unwrap_or_else(|| js_string_cmp(a.0, b.0))
    });
    scored.into_iter().take(limit).map(|(key, _)| key.clone()).collect()
}

#[test]
fn recent_frecency_selection_matches_full_sort() {
    let mut entries = HashMap::new();
    for index in 0..1024 {
        entries.insert(
            format!("action-{index:04}"),
            FrecencyEntry { score: f64::from(index % 17), last_used: f64::from(index % 13) },
        );
    }
    for key in ["a", "é", "😀", "\u{e000}", "", "nan", "tiny"] {
        let score = match key {
            "nan" => f64::NAN,
            "tiny" => 0.01,
            _ => 100.0,
        };
        entries.insert(key.to_owned(), FrecencyEntry { score, last_used: 20.0 });
    }
    let store = Frecency { entries: Some(entries), half_life: Some(10.0), ..Default::default() };
    for now in [0.0, 20.0, 100.0, 1000.0] {
        for limit in [0, 1, 3, 15, 1024, 1031, usize::MAX] {
            assert_eq!(
                top_frecency_keys(Some(&store), limit, now),
                full_sort(&store, limit, now),
                "limit={limit}, now={now}"
            );
        }
    }
    assert_eq!(top_frecency_keys(Some(&store), 4, 20.0), ["a", "é", "😀", "\u{e000}"]);
    assert!(top_frecency_keys(None, 15, 0.0).is_empty());
}

#[test]
fn recent_frecency_scores_keep_decay_and_empty_key_rules() {
    let entries = HashMap::from([
        ("".to_owned(), FrecencyEntry { score: 1000.0, last_used: 0.0 }),
        ("recent".to_owned(), FrecencyEntry { score: 4.0, last_used: 20.0 }),
        ("older".to_owned(), FrecencyEntry { score: 6.0, last_used: 0.0 }),
        ("below".to_owned(), FrecencyEntry { score: 0.04, last_used: 20.0 }),
    ]);
    let store = Frecency { entries: Some(entries), half_life: Some(10.0), ..Default::default() };
    assert_eq!(frecency_score(Some(&store), Some(""), 20.0), 0.0);
    assert_eq!(frecency_score(Some(&store), Some("recent"), 10.0), 4.0);
    assert_eq!(frecency_score(Some(&store), Some("older"), 20.0), 1.5);
    assert_eq!(top_frecency_keys(Some(&store), 10, 20.0), ["recent", "older"]);
    assert_eq!(top_frecency_keys(Some(&store), 10, 0.0), ["older", "recent"]);
}

/// The previous algorithm scores and sorts all eligible entries before grouping.
fn full_sort_kept(
    request: &RankRequest,
    entries: &[Entry],
    store: Option<&Frecency>,
    keeps: impl Fn(&Entry) -> bool,
    limit: usize,
) -> Vec<RankedSection> {
    let hidden: HashSet<&str> = store
        .and_then(|store| store.hidden.as_ref())
        .map(|hidden| hidden.iter().map(String::as_str).collect())
        .unwrap_or_default();
    let now = request.now.unwrap_or(0.0);
    let mut kept: Vec<_> = entries
        .iter()
        .enumerate()
        .filter(|(_, entry)| {
            keeps(entry) && !entry.frecency_key.as_deref().is_some_and(|key| hidden.contains(key))
        })
        .map(|(index, entry)| {
            (
                index,
                entry.typing_section_index.or(entry.section_index).unwrap_or(0),
                frecency_score(store, entry.frecency_key.as_deref(), now),
            )
        })
        .collect();
    kept.sort_by(|a, b| b.2.total_cmp(&a.2).then(a.0.cmp(&b.0)));
    let (mut order, mut rows_by_section) =
        group(kept.into_iter().map(|(index, section, _)| (section, row(index))));
    section_order(&mut order, request.section_orders.as_deref().unwrap_or_default());
    let mut left = limit;
    for section in &order {
        if let Some(rows) = rows_by_section.get_mut(section) {
            rows.truncate(left);
            left = left.saturating_sub(rows.len());
        }
    }
    order.retain(|section| rows_by_section.get(section).is_some_and(|rows| !rows.is_empty()));
    sections_of(order, rows_by_section)
}

#[test]
fn filter_only_ranking_matches_full_sort_across_section_limits() {
    let mut entries = Vec::new();
    let mut history = HashMap::new();
    for index in 0..320 {
        let key = format!("action-{index}");
        let score = match index % 17 {
            0 => f64::NAN,
            1 => f64::INFINITY,
            2 => -0.0,
            _ => f64::from(index % 13),
        };
        history.insert(key.clone(), FrecencyEntry { score, last_used: f64::from(index % 29) });
        entries.push(Entry {
            title: if index % 7 == 0 { "skip".into() } else { "keep".into() },
            section_index: Some(i64::from(index % 8 - 2)),
            typing_section_index: (index % 4 == 0).then_some(i64::from(index % 5 - 1)),
            frecency_key: (index % 9 != 0).then_some(key),
            ..Default::default()
        });
    }
    let store = Frecency {
        entries: Some(history),
        hidden: Some(vec!["action-1".into(), "action-42".into()]),
        half_life: Some(10.0),
        ..Default::default()
    };
    for section_orders in [None, Some(vec![2, 0, 0, 1])] {
        for now in [0.0, 20.0, 1000.0] {
            let request = RankRequest {
                section_orders: section_orders.clone(),
                now: Some(now),
                ..Default::default()
            };
            for usage in [None, Some(&store)] {
                for limit in [0, 1, 17, 40, 150, 320, usize::MAX] {
                    let keeps = |entry: &Entry| entry.title == "keep";
                    assert_eq!(
                        rank_kept(&request, &entries, usage, keeps, limit),
                        full_sort_kept(&request, &entries, usage, keeps, limit),
                        "limit={limit}, now={now}, order={section_orders:?}"
                    );
                }
            }
        }
    }
}
