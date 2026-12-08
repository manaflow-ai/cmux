use super::*;

const FRESH: Duration = Duration::from_secs(60);

fn lead(t: Turn) -> Leader {
    match t {
        Turn::Lead(l) => l,
        Turn::Follow(_) => panic!("expected Lead, got Follow"),
        Turn::Ready(_) => panic!("expected Lead, got Ready"),
    }
}

fn follow(t: Turn) -> Follower {
    match t {
        Turn::Follow(f) => f,
        Turn::Lead(_) => panic!("expected Follow, got Lead"),
        Turn::Ready(_) => panic!("expected Follow, got Ready"),
    }
}

fn ready(t: Turn) -> Arc<Answer> {
    match t {
        Turn::Ready(a) => a,
        Turn::Lead(_) => panic!("expected Ready, got Lead"),
        Turn::Follow(_) => panic!("expected Ready, got Follow"),
    }
}

fn headers() -> Vec<(String, Bytes)> {
    vec![("content-type".to_owned(), Bytes::from_static(b"application/x-git-upload-pack-result"))]
}

#[test]
fn keys_separate_their_parts() {
    assert_ne!(Shared::key(&[b"ab", b"c"]), Shared::key(&[b"a", b"bc"]));
    assert_eq!(Shared::key(&[b"a", b"b"]), Shared::key(&[b"a", b"b"]));
}

#[tokio::test]
async fn followers_get_the_leaders_answer_and_later_requests_the_kept_one() {
    let shared = Shared::new(ENTRY_CAP, TOTAL_CAP);
    let key = Shared::key(&[b"one"]);
    let mut leader = lead(shared.turn(key, FRESH));
    let followers: Vec<_> = (0..50).map(|_| follow(shared.turn(key, FRESH))).collect();
    let waits: Vec<_> =
        followers.into_iter().map(|f| tokio::spawn(f.wait(Duration::from_secs(5)))).collect();
    leader.push(b"PACK");
    leader.push(b"data");
    leader.publish(200, headers());
    for w in waits {
        let answer = w.await.unwrap().expect("a follower got no answer");
        assert_eq!(&answer.body[..], b"PACKdata");
        assert_eq!(answer.status, 200);
    }
    assert_eq!(&ready(shared.turn(key, FRESH)).body[..], b"PACKdata");
    assert_eq!(shared.kept_bytes(), 8);
    // Another key (another caller, another body) is its own.
    let _other = lead(shared.turn(Shared::key(&[b"two"]), FRESH));
}

#[tokio::test]
async fn a_dropped_or_refused_leader_lets_its_followers_go() {
    let shared = Shared::new(ENTRY_CAP, TOTAL_CAP);
    let key = Shared::key(&[b"k"]);
    let mut leader = lead(shared.turn(key, FRESH));
    let f = follow(shared.turn(key, FRESH));
    leader.push(b"half");
    drop(leader);
    assert!(f.wait(Duration::from_secs(5)).await.is_none());
    let leader = lead(shared.turn(key, FRESH));
    let f = follow(shared.turn(key, FRESH));
    leader.publish(401, headers());
    assert!(f.wait(Duration::from_secs(5)).await.is_none());
    let _again = lead(shared.turn(key, FRESH));
    assert_eq!(shared.kept_bytes(), 0);
}

#[tokio::test]
async fn an_answer_past_the_entry_cap_is_not_buffered_or_waited_on() {
    let shared = Shared::new(8, 64);
    let key = Shared::key(&[b"big"]);
    let mut leader = lead(shared.turn(key, FRESH));
    let f = follow(shared.turn(key, FRESH));
    leader.push(b"12345");
    leader.push(b"67890");
    // The follower is let go before the leader's answer ends.
    assert!(f.wait(Duration::from_secs(5)).await.is_none());
    // A request meanwhile leads its own.
    let _own = lead(shared.turn(key, FRESH));
    leader.publish(200, headers());
    assert_eq!(shared.kept_bytes(), 0);
}

#[tokio::test]
async fn kept_answers_expire_and_stay_under_the_total_cap() {
    let shared = Shared::new(16, 20);
    let publish = |name: &[u8], body: &[u8], fresh: Duration| {
        let mut l = lead(shared.turn(Shared::key(&[name]), fresh));
        l.push(body);
        l.publish(200, headers());
    };
    publish(b"a", b"0123456789", FRESH);
    publish(b"b", b"0123456789", FRESH);
    assert_eq!(shared.kept_bytes(), 20);
    publish(b"c", b"01234", FRESH);
    // The oldest went to make room.
    assert_eq!(shared.kept_bytes(), 15);
    let _a = lead(shared.turn(Shared::key(&[b"a"]), FRESH));
    ready(shared.turn(Shared::key(&[b"b"]), FRESH));
    ready(shared.turn(Shared::key(&[b"c"]), FRESH));
    publish(b"d", b"x", Duration::from_millis(20));
    ready(shared.turn(Shared::key(&[b"d"]), FRESH));
    tokio::time::sleep(Duration::from_millis(40)).await;
    let _d = lead(shared.turn(Shared::key(&[b"d"]), FRESH));
    assert_eq!(shared.kept_bytes(), 15);
}

#[tokio::test]
async fn a_zero_freshness_answer_reaches_its_followers_but_is_not_kept() {
    let shared = Shared::new(ENTRY_CAP, TOTAL_CAP);
    let key = Shared::key(&[b"z"]);
    let mut leader = lead(shared.turn(key, Duration::ZERO));
    let f = follow(shared.turn(key, Duration::ZERO));
    leader.push(b"refs");
    leader.publish(200, headers());
    assert_eq!(&f.wait(Duration::from_secs(5)).await.unwrap().body[..], b"refs");
    let _next = lead(shared.turn(key, Duration::ZERO));
}

#[tokio::test]
async fn a_follower_stops_waiting_at_its_bound() {
    let shared = Shared::new(ENTRY_CAP, TOTAL_CAP);
    let key = Shared::key(&[b"slow"]);
    let _leader = lead(shared.turn(key, FRESH));
    let f = follow(shared.turn(key, FRESH));
    assert!(f.wait(Duration::from_millis(20)).await.is_none());
}
