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

/// 2026-12-01: deliveries open on their peer had no bound (4,875 held 18 MB beside the capped
/// settled ones, each a request tree for up to 30 days). Past the bound the ones handed over
/// longest ago stop being open, stay delivered, and leave with the settled ones.
#[test]
fn open_deliveries_are_kept_within_their_bound() {
    let now = crate::store::now_ms();
    let mut book = Book::default();
    let total = MAX_OPEN_ON_PEER * 2;
    for n in 0..total {
        let mut d = delivery(n);
        d.state = State::Delivered;
        d.open_on_peer = true;
        d.created_at = now - (total - n) as u64;
        d.updated_at = d.created_at;
        book.deliveries.insert(d.id.clone(), d);
    }
    // Every change is one more open delivery: the bound holds however many come.
    for n in total..total + 3 * MAX_OPEN_ON_PEER {
        let mut d = delivery(n);
        d.state = State::Delivered;
        d.open_on_peer = true;
        d.created_at = now;
        d.updated_at = now;
        book.deliveries.insert(d.id.clone(), d);
        book.changed_one(&format!("d-{n}"));
        let open = book.deliveries.values().filter(|d| d.open_on_peer).count();
        assert!(open <= MAX_OPEN_ON_PEER + MAX_OPEN_ON_PEER / 10 + 1, "{open} open at {n}");
        assert!(
            book.deliveries.len() <= 2 * (MAX_OPEN_ON_PEER + MAX_OPEN_ON_PEER / 10) + 1,
            "{} kept",
            book.deliveries.len()
        );
    }
    assert!(!book.deliveries.contains_key("d-0"), "the oldest leaves");
    assert!(book.deliveries.contains_key(&format!("d-{}", total + 3 * MAX_OPEN_ON_PEER - 1)));
}
