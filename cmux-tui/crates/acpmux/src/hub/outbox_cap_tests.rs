use super::*;
use crate::hub::outbox::tests::delivery;

/// 2026-11-28: a daemon that sent 17 messages a minute kept 97,000 settled deliveries (59 MB of
/// `outbox.json`, every change walking all of them) and held GBs. Past the bounds the ones
/// settled longest ago leave first; an unsettled one and one open on its peer never do.
#[test]
fn settled_deliveries_and_receipts_are_kept_within_their_bounds() {
    let now = crate::store::now_ms();
    let mut book = Book::default();
    let mut put = |mut d: Delivery, age: u64| {
        d.updated_at = now - age;
        book.deliveries.insert(d.id.clone(), d);
    };
    let settled = |n: usize| {
        let mut d = delivery(n);
        d.state = State::Delivered;
        d
    };
    let total = MAX_SETTLED + MAX_SETTLED / 5;
    for n in 0..total {
        put(settled(n), (total - n) as u64);
    }
    for n in 0..MAX_SETTLED_RECEIPTS + MAX_SETTLED_RECEIPTS / 5 {
        let mut d = settled(n);
        d.id = format!("mesh:{n}");
        d.request = json!({"teamOrigin": true});
        put(d, (MAX_SETTLED_RECEIPTS * 2 - n) as u64);
    }
    let mut waiting = delivery(900_000);
    waiting.state = State::Queued;
    put(waiting, 10_000_000);
    let mut open = settled(900_001);
    open.open_on_peer = true;
    put(open, 10_000_000);
    book.changed();
    let receipts = book.deliveries.values().filter(|d| d.is_team_receipt()).count();
    let plain = book.deliveries.values().filter(|d| d.settled() && !d.is_team_receipt()).count();
    assert_eq!(receipts, MAX_SETTLED_RECEIPTS);
    assert_eq!(plain, MAX_SETTLED + 1, "the bound, and the one open on its peer");
    assert!(book.deliveries.contains_key("d-900000"), "an unsettled delivery stays");
    assert!(book.deliveries.contains_key("d-900001"), "one open on its peer stays");
    assert!(book.deliveries.contains_key(&format!("d-{}", total - 1)), "the newest stays");
    assert!(!book.deliveries.contains_key("d-0"), "the oldest leaves");
    assert!(!book.deliveries.contains_key("mesh:0"));
}
