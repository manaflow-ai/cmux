use super::{LinkOpenSide, link_open_side};

/// The phone reads the daemon's classifier (its table: cmux-local-url `side.rs`).
#[test]
fn the_phone_reads_the_shared_classifier() {
    assert_eq!(link_open_side("https://github.com/login".into()), LinkOpenSide::Phone);
    assert_eq!(link_open_side("http://localhost:3000/".into()), LinkOpenSide::Mac);
    assert_eq!(link_open_side("javascript:alert(1)".into()), LinkOpenSide::NotWeb);
}
