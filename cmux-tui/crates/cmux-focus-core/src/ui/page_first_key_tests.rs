use super::*;

const CMD: u64 = 1 << 20;

fn key(event: u64, key_code: u16, timestamp: f64) -> OfferedKey {
    OfferedKey { event, signature: Signature { timestamp, key_code, modifiers: CMD } }
}

#[test]
fn a_second_offer_keeps_the_first_key() {
    let mut offers = PageFirstKeyOffer::default();
    let (find, next) = (key(1, 3, 10.0), key(2, 5, 11.0));
    offers.offer(find, 100, 9);
    offers.offer(next, 200, 9);
    assert_eq!(offers.take(find, 9), Some(100), "the first key was replaced by the second");
    assert_eq!(offers.take(next, 9), Some(200));
    assert_eq!(offers.count(), 0);
}

#[test]
fn a_report_releases_its_key_and_the_older_ones() {
    let mut offers = PageFirstKeyOffer::default();
    let (handled, unhandled) = (key(1, 3, 20.0), key(2, 5, 21.0));
    offers.offer(handled, 100, 9);
    offers.offer(unhandled, 200, 9);
    assert_eq!(offers.take(unhandled, 9), Some(200));
    assert_eq!(offers.take(handled, 9), None, "a key older than a reported one is still held");
}

#[test]
fn a_report_from_another_tab_runs_nothing() {
    let mut offers = PageFirstKeyOffer::default();
    let find = key(1, 3, 30.0);
    offers.offer(find, 100, 9);
    assert_eq!(offers.take(find, 8), None, "another tab's report ran the offered tab's action");
    assert_eq!(offers.count(), 0);
}

#[test]
fn a_copy_matches_by_its_signature_but_not_at_timestamp_zero() {
    let mut offers = PageFirstKeyOffer::default();
    offers.offer(key(1, 3, 40.0), 100, 9);
    let copy = OfferedKey {
        event: 77,
        signature: Signature { modifiers: CMD | 0x8, ..key(1, 3, 40.0).signature },
    };
    assert_eq!(offers.take(copy, 9), Some(100), "device bits kept a copy from matching");
    offers.offer(key(2, 3, 0.0), 200, 9);
    assert_eq!(offers.take(key(78, 3, 0.0), 9), None);
    assert_eq!(offers.take_resent(2), Some(200));
}

#[test]
fn the_queue_keeps_the_newest_keys() {
    let mut offers = PageFirstKeyOffer::default();
    for n in 0..20 {
        offers.offer(key(n, 3, n as f64 + 1.0), n, 9);
    }
    assert_eq!(offers.count(), LIMIT);
    assert_eq!(offers.held().first(), Some(&4));
    assert_eq!(offers.take(key(0, 3, 1.0), 9), None);
}
