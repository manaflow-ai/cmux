//! Every [`super::HttpSource`] in one process shares its HTTP clients: a hub with a source per
//! Cloud machine holds the platform's connections once, not a pool pair per machine.

use std::sync::atomic::Ordering;

use zeroize::Zeroizing;

use super::{CLIENT_BUILDS, Credential, HttpSource};

#[test]
fn many_sources_build_the_clients_once() {
    let source = |n: usize| {
        HttpSource::new(
            "https://platform.example".into(),
            Credential::Value(Zeroizing::new(format!("tok{n}"))),
            Some(format!("team_{n:020x}")),
        )
        .expect("a source")
    };
    let _first = source(0);
    let before = CLIENT_BUILDS.load(Ordering::Relaxed);
    let sources: Vec<_> = (1..=200).map(source).collect();
    assert_eq!(sources.len(), 200);
    assert_eq!(
        CLIENT_BUILDS.load(Ordering::Relaxed),
        before,
        "200 more sources (one per machine) built no new clients"
    );
}
