//! Which answers bring back a machine the hub's address book dropped, and how long a machine the
//! platform cannot check stays.

use super::*;

struct Silent;

#[async_trait]
impl Tickets for Silent {
    async fn register(&self) -> Result<CarrierAnswer, String> {
        Err("down".into())
    }

    async fn connect(&self, _peer: &str) -> Result<CarrierAnswer, String> {
        Err("down".into())
    }
}

fn b64(key: &[u8; 32]) -> String {
    base64::engine::general_purpose::STANDARD.encode(key)
}

fn answer(peers: &[[u8; 32]], unread: &[[u8; 32]], age: Option<u64>) -> CarrierAnswer {
    serde_json::from_value(serde_json::json!({
        "relay": "relay+do://relay.example", "slot": "s", "ticket": "t",
        "peers": peers.iter().map(b64).collect::<Vec<_>>(),
        "unread_peers": unread.iter().map(b64).collect::<Vec<_>>(),
        "peers_age_s": age,
    }))
    .unwrap()
}

/// An ask `secs` after `from`, or before it when negative.
fn shifted(from: Asked, secs: i64) -> Asked {
    let by = Duration::from_secs(secs.unsigned_abs());
    if secs < 0 {
        Asked { at: from.at.checked_sub(by).unwrap(), wall: from.wall - by }
    } else {
        Asked { at: from.at + by, wall: from.wall + by }
    }
}

const MOVED: [u8; 32] = [1u8; 32];
const OTHER: [u8; 32] = [2u8; 32];

/// A carrier whose address book listed [`MOVED`] and then dropped it.
fn dropped() -> (Arc<HubCarrier>, Asked) {
    let carrier = HubCarrier::new(Arc::new(Silent), [7u8; 32], Timings::default());
    carrier.allowed.set(&answer(&[MOVED, OTHER], &[], Some(0)), Asked::now());
    carrier.book_lists(&[b64(&MOVED), b64(&OTHER)]);
    carrier.book_lists(&[b64(&OTHER)]);
    assert!(carrier.allowed.held().listed(&MOVED).is_none(), "the book did not remove it");
    (carrier, Asked::now())
}

fn lists(carrier: &HubCarrier) -> bool {
    carrier.allowed.held().listed(&MOVED).is_some()
}

/// The person's other Mac moved to another team and kept its key: this team's book lost it, and
/// the platform read its list again after that and still lists it.
#[test]
fn a_machine_that_moved_to_another_team_is_let_in_by_a_list_read_after_the_move() {
    let (carrier, gone) = dropped();
    carrier.allowed.set(&answer(&[MOVED, OTHER], &[], Some(5)), shifted(gone, 30));
    assert!(lists(&carrier), "a list read 25 s after the book lost the machine did not count");
    // The next read of the same book does not remove it again.
    carrier.book_lists(&[b64(&OTHER)]);
    assert!(lists(&carrier), "the book removed a moved machine twice");
}

/// A removed machine never comes back through a list the platform read before the removal,
/// however late the answer is, nor through an answer that does not say how old its list is.
#[test]
fn a_removed_machine_does_not_return_through_a_kept_list() {
    for (asked, age) in [(5, 5), (30, 30), (120, 120), (200, 195), (359, 359)] {
        let (carrier, gone) = dropped();
        carrier.allowed.set(&answer(&[MOVED, OTHER], &[], Some(age)), shifted(gone, asked));
        assert!(!lists(&carrier), "asked {asked} s later, a {age} s old list let it in");
    }
    let (carrier, gone) = dropped();
    for asked in [1, 60, 200, 350] {
        carrier.allowed.set(&answer(&[MOVED, OTHER], &[], None), shifted(gone, asked));
        assert!(!lists(&carrier), "an answer {asked} s later with no age let it in");
    }
    carrier.allowed.set(&answer(&[MOVED, OTHER], &[], None), shifted(gone, 370));
    assert!(lists(&carrier), "past the oldest list the platform keeps, it stayed out");
}

/// The same for a target-only machine, which the platform names in `target_peers` alone: this
/// machine may dial it again after the move, on a newer list only, and still never lets it in.
#[test]
fn a_target_only_machine_that_moved_returns_on_a_newer_list_and_stays_target_only() {
    let stated = |age| {
        let mut answer = answer(&[OTHER], &[], Some(age));
        answer.target_peers = vec![b64(&MOVED)];
        answer
    };
    let (carrier, gone) = dropped();
    carrier.allowed.set(&stated(30), shifted(gone, 30));
    assert!(!lists(&carrier), "a list from before the removal brought it back");
    carrier.allowed.set(&stated(5), shifted(gone, 60));
    assert!(lists(&carrier), "a list read 55 s after the book lost the machine did not count");
    assert!(carrier.target_only(&MOVED));
    assert_eq!(carrier.registered_peers(), vec![b64(&OTHER)]);
}

/// A team the platform could not check neither brings a removed machine back nor lets in one no
/// answer listed.
#[test]
fn an_unread_team_lets_no_removed_or_unknown_machine_in() {
    let (carrier, gone) = dropped();
    let unknown = [9u8; 32];
    carrier.allowed.set(&answer(&[OTHER], &[MOVED, unknown], Some(0)), shifted(gone, 60));
    assert_eq!(carrier.registered_peers(), vec![b64(&OTHER)]);
}

/// A list from before the removal does not renew a removed machine for a later answer that could
/// not check it, once the time a removal holds is over.
#[test]
fn an_old_list_does_not_renew_a_removed_machine_for_a_later_unchecked_answer() {
    let (carrier, gone) = dropped();
    carrier.allowed.set(&answer(&[MOVED, OTHER], &[], Some(345)), shifted(gone, 340));
    assert!(!lists(&carrier), "the old list let it in");
    for asked in [370, 400] {
        carrier.allowed.set(&answer(&[OTHER], &[MOVED], Some(0)), shifted(gone, asked));
        assert!(!lists(&carrier), "unchecked {asked} s after the removal, and let in");
    }
}

/// An age that is no whole number of seconds reads as none; the answer still counts.
#[test]
fn an_answer_with_a_bad_age_still_counts() {
    for (age, read) in [
        (serde_json::json!(-1), None),
        (serde_json::json!(1.5), None),
        (serde_json::json!(5.0), None),
        (serde_json::json!("5"), None),
        (serde_json::json!(null), None),
        (serde_json::json!(5), Some(5)),
    ] {
        let sent = serde_json::json!({"relay": "relay+do://relay.example", "slot": "s",
            "ticket": "t", "peers": [b64(&OTHER)], "peers_age_s": age});
        let answer: CarrierAnswer =
            serde_json::from_value(sent).unwrap_or_else(|e| panic!("age {age}: {e}"));
        assert_eq!((answer.peers_age_s, answer.peers.len()), (read, 1), "age {age}");
    }
}

/// A machine that keeps its circuits through an outage does not keep one the platform answers
/// about but cannot check for longer than the lapse. In an outage it does.
#[tokio::test]
async fn an_unchecked_machine_stays_for_the_lapse_even_where_outages_are_kept() {
    let now = Asked::now();
    let keeping = |listed: i64| {
        let timings = Timings { lapse: Duration::from_secs(3), ..Timings::default() };
        let carrier = HubCarrier::new(Arc::new(Silent), [7u8; 32], timings);
        carrier.keep_through_outages(true);
        carrier.allowed.set(&answer(&[MOVED], &[], None), shifted(now, listed));
        carrier
    };
    let carrier = keeping(-5);
    assert!(carrier.admits(&MOVED).await.is_some(), "an outage alone refused a listed machine");
    carrier.allowed.set(&answer(&[], &[MOVED], None), now);
    assert!(carrier.admits(&MOVED).await.is_none(), "unchecked past the lapse, and let in");
    let carrier = keeping(-1);
    carrier.allowed.set(&answer(&[], &[MOVED], None), now);
    assert!(carrier.admits(&MOVED).await.is_some(), "unchecked for a second, and refused");
}
