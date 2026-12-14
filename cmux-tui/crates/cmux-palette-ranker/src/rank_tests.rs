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
