use super::*;

const MS: i64 = 1_000_000;
const START: i64 = 1_000 * MS;

#[test]
fn a_parked_text_is_taken_one_time_and_only_for_its_page() {
    let mut park = TypingPark::default();
    let (page, other) = (1, 2);
    park.park("x", page, 0, START, &[]);
    assert!(park.holds(page));
    assert!(!park.holds(other));
    assert_eq!(park.take(other, START + 10 * MS, &[]), None);
    assert_eq!(park.take(page, START + 300 * MS, &[]).as_deref(), Some("x"));
    assert!(park.is_on_its_way(page));
    assert_eq!(park.take(page, START + 310 * MS, &[]), None, "the text was taken 2 times");
    assert!(park.holds(page));
    park.landed(page, true);
    assert!(!park.holds(page));
    assert!(!park.is_on_its_way(page));
    assert_eq!(park.counts(), Counts { parked: 1, typed: 1, ..Counts::default() });
}

#[test]
fn a_text_that_waited_the_limit_is_dropped_and_counted() {
    let mut park = TypingPark::default();
    assert_eq!(park.limit_ns, 2_000 * MS);
    let (early, late) = (1, 2);
    park.park("a", early, 0, START, &[]);
    park.park("b", late, 0, START, &[]);
    assert_eq!(park.take(early, START + 1_999 * MS, &[]).as_deref(), Some("a"));
    assert_eq!(
        park.take(late, START + 2_000 * MS, &[]),
        None,
        "a text at the limit was typed late"
    );
    assert!(!park.holds(late));
    assert_eq!(park.counts().dropped_old, 1);
    assert_eq!(park.counts().typed, 0);
    park.prune(START + 10_000 * MS, &[]);
    assert!(park.is_on_its_way(early), "the limit took back a text on its way");
    park.landed(early, true);
    assert_eq!(park.counts().typed, 1);
    assert_eq!(park.counts().dropped_old, 1);
}

#[test]
fn a_text_whose_page_is_gone_is_dropped_and_counted() {
    let mut park = TypingPark::default();
    park.park("x", 7, 0, START, &[]);
    park.prune(START + 10 * MS, &[7]);
    assert_eq!(park.counts().dropped_page_gone, 1);
    assert_eq!(park.counts().dropped_old, 0);
    assert_eq!(park.counts().parked, 1);
    assert!(park.is_empty());
}

#[test]
fn a_text_that_the_field_refused_is_counted_and_not_typed() {
    let mut park = TypingPark::default();
    park.park("x", 1, 0, START, &[]);
    assert_eq!(park.take(1, START + 10 * MS, &[]).as_deref(), Some("x"));
    park.landed(1, false);
    assert_eq!(park.counts().dropped_refused, 1);
    assert_eq!(park.counts().typed, 0);
    assert!(!park.holds(1));
}

#[test]
fn two_texts_for_one_page_are_taken_in_the_order_of_their_keys() {
    let mut park = TypingPark::default();
    park.park("a", 1, 0, START, &[]);
    park.park("b", 1, 0, START + 100 * MS, &[]);
    assert_eq!(park.take(1, START + 200 * MS, &[]).as_deref(), Some("a"));
    assert_eq!(park.take(1, START + 210 * MS, &[]), None, "the second text passed the first");
    park.landed(1, true);
    assert!(park.holds(1));
    assert_eq!(park.take(1, START + 220 * MS, &[]).as_deref(), Some("b"));
    park.landed(1, true);
    assert_eq!(park.counts().parked, 2);
    assert_eq!(park.counts().typed, 2);
    assert!(!park.holds(1));
}

#[test]
fn the_keys_from_a_return_on_are_counted_at_the_park() {
    let mut park = TypingPark::default();
    park.park("hello", 1, 2, START, &[]);
    assert_eq!(park.take(1, START + 10 * MS, &[]).as_deref(), Some("hello"));
    park.landed(1, true);
    assert_eq!(park.counts().dropped_returns, 2);
    let want = BTreeMap::from([
        ("parked", 1),
        ("typed", 1),
        ("dropped_old", 0),
        ("dropped_page_gone", 0),
        ("dropped_refused", 0),
        ("dropped_returns", 2),
    ]);
    assert_eq!(park.counts().named(), want);
}

#[test]
fn a_park_round_trips_over_the_wire() {
    let mut park = TypingPark::default();
    park.park("x", 1, 1, START, &[]);
    let _ = park.take(1, START, &[]);
    let back: TypingPark = serde_json::from_value(serde_json::to_value(&park).unwrap()).unwrap();
    assert_eq!(back, park);
}
