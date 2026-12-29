use super::*;

#[test]
fn category_ids_round_trip_and_aliases_resolve() {
    for category in Category::ALL {
        assert_eq!(Category::from_id(category.id()), Some(category));
    }
    assert_eq!(Category::from_id("memory"), Some(Category::ChiefMemory));
    assert_eq!(Category::from_id("nope"), None);
}

#[test]
fn from_id_is_case_insensitive_and_summarize_counts_all_categories() {
    assert_eq!(Category::from_id("  KEYBINDINGS "), Some(Category::Keybindings));
    assert_eq!(Category::from_id("Shortcuts"), Some(Category::Keybindings));
    assert_eq!(Category::from_id("BROWSER"), Some(Category::BrowserProfiles));
    let items = vec![
        Item {
            category: Category::Settings,
            id: "cmux.json".into(),
            action: Action::Merge,
            source: None,
            target: None,
            added: vec!["a".into(), "b".into()],
            differing: vec!["c".into()],
            note: None,
            write: Write::None,
        },
        Item {
            category: Category::Themes,
            id: "dark.json".into(),
            action: Action::Add,
            source: None,
            target: None,
            added: Vec::new(),
            differing: Vec::new(),
            note: None,
            write: Write::None,
        },
    ];
    let steps = vec![Step::ChiefMemory { from: PathBuf::from("/from"), to: PathBuf::from("/to") }];
    let summary = summarize(&items, &steps);
    assert_eq!(summary.len(), 3);
    assert_eq!(summary[0].category, Some(Category::Settings));
    assert_eq!((summary[0].add, summary[0].differs), (2, 1));
    assert_eq!(summary[1].category, Some(Category::Themes));
    assert_eq!(summary[1].add, 1);
    assert_eq!(summary[2].category, Some(Category::ChiefMemory));
    assert_eq!(summary[2].steps, 1);
}
