use super::SliceSortErased as _;

#[test]
fn handles_empty_single_and_two_element_slices() {
    let mut empty: Vec<i32> = Vec::new();
    empty.sort_by_erased(|a, b| a.cmp(b));
    assert!(empty.is_empty());

    let mut one = vec![42];
    one.sort_by_erased(|a, b| a.cmp(b));
    assert_eq!(one, vec![42]);

    let mut two = vec![9, 3];
    two.sort_by_erased(|a, b| a.cmp(b));
    assert_eq!(two, vec![3, 9]);
}

#[test]
fn preserves_stability_and_matches_std_sort_by() {
    let mut items: Vec<(u32, String)> =
        (0..64).map(|i| (((i * 37 + 13) % 11) as u32, format!("item-{i:02}"))).collect();
    let mut expected = items.clone();

    items.sort_by_erased(|a, b| a.0.cmp(&b.0));
    expected.sort_by(|a, b| a.0.cmp(&b.0));
    assert_eq!(items, expected);
}

#[test]
fn sort_by_key_erased_matches_std_sort_by_key_on_non_copy_types() {
    let mut items: Vec<String> = vec![
        "delta".into(),
        "alpha".into(),
        "charlie".into(),
        "bravo".into(),
        "alps".into(),
        "echo".into(),
    ];
    let mut expected = items.clone();

    items.sort_by_key_erased(|s| s.len());
    expected.sort_by_key(|s| s.len());
    assert_eq!(items, expected);
}

#[test]
fn matches_std_across_all_permutations_of_six_elements() {
    fn permute(buf: &mut [usize], start: usize, out: &mut Vec<Vec<usize>>) {
        if start == buf.len() {
            out.push(buf.to_vec());
            return;
        }
        for i in start..buf.len() {
            buf.swap(start, i);
            permute(buf, start + 1, out);
            buf.swap(start, i);
        }
    }
    let mut perms = Vec::new();
    permute(&mut [0, 1, 2, 3, 4, 5], 0, &mut perms);
    for p in perms {
        let mut a = p.clone();
        let mut b = p;
        a.sort_by_erased(|x, y| x.cmp(y));
        b.sort_by(|x, y| x.cmp(y));
        assert_eq!(a, b);
    }
}
