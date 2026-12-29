use super::*;

#[test]
fn tokens_never_repeat() {
    let mut m = MenuTokens::default();
    let mut seen = Vec::new();
    for _ in 0..5 {
        let out = m
            .apply(MenuInput::Show {
                kind: MenuKind::Context,
                item_ids: vec![1],
                item_count: 0,
                multiple: false,
            })
            .unwrap();
        let Some(MenuEffect::ViewerShow { token }) = out.effects.last().cloned() else {
            panic!("no show effect");
        };
        assert!(!seen.contains(&token));
        seen.push(token);
    }
}

#[test]
fn select_indices_validation_covers_sorted_unsorted_and_large_sets() {
    let menu = OpenMenu {
        token: 1,
        kind: MenuKind::Select,
        item_ids: Vec::new(),
        item_count: 100,
        multiple: true,
    };
    assert!(menu.accepts(&MenuChoice::Indices { indices: vec![] }));
    assert!(menu.accepts(&MenuChoice::Indices { indices: vec![42] }));
    assert!(menu.accepts(&MenuChoice::Indices { indices: vec![1, 5, 10, 99] }));
    assert!(menu.accepts(&MenuChoice::Indices { indices: vec![99, 1, 50, 10] }));
    assert!(!menu.accepts(&MenuChoice::Indices { indices: vec![5, 5] }));
    assert!(!menu.accepts(&MenuChoice::Indices { indices: vec![10, 2, 10] }));
    assert!(!menu.accepts(&MenuChoice::Indices { indices: vec![1, 100] }));

    // > 32 unsorted elements exercises fallback path
    let mut large_ok: Vec<u32> = (0..40).rev().collect();
    assert!(menu.accepts(&MenuChoice::Indices { indices: large_ok.clone() }));
    large_ok[20] = 0;
    assert!(!menu.accepts(&MenuChoice::Indices { indices: large_ok }));
}
