use std::io;
use std::net::SocketAddr;

use super::{LAST_GOOD_MAX_NAMES, LastGood};

fn addr(text: &str) -> SocketAddr {
    text.parse().unwrap()
}

fn down() -> io::Result<Vec<SocketAddr>> {
    Err(io::Error::other(
        "failed to lookup address information: Temporary failure in name resolution",
    ))
}

#[test]
fn a_failed_lookup_dials_the_last_good_addresses() {
    let table = LastGood::default();
    let good = vec![addr("104.18.1.1:443"), addr("[2606:4700::1]:443")];
    assert_eq!(table.settle("relay.example", 443, Ok(good.clone())).unwrap(), good);
    assert_eq!(table.settle("relay.example", 443, down()).unwrap(), good);
    assert_eq!(table.settle("relay.example", 443, Ok(Vec::new())).unwrap(), good);
}

#[test]
fn a_name_never_resolved_still_fails_with_the_lookup_error() {
    let table = LastGood::default();
    let error = table.settle("relay.example", 443, down()).unwrap_err().to_string();
    assert!(error.contains("resolve relay.example"), "{error}");
    assert!(error.contains("Temporary failure"), "{error}");
    let empty = table.settle("relay.example", 443, Ok(Vec::new())).unwrap_err().to_string();
    assert!(empty.contains("resolved to no addresses"), "{empty}");
}

#[test]
fn a_new_answer_replaces_the_last_good_one() {
    let table = LastGood::default();
    table.settle("relay.example", 443, Ok(vec![addr("10.0.0.1:443")])).unwrap();
    table.settle("relay.example", 443, Ok(vec![addr("10.0.0.2:443")])).unwrap();
    assert_eq!(table.settle("relay.example", 443, down()).unwrap(), vec![addr("10.0.0.2:443")]);
}

#[test]
fn the_port_is_part_of_the_name() {
    let table = LastGood::default();
    table.settle("relay.example", 443, Ok(vec![addr("10.0.0.1:443")])).unwrap();
    assert!(table.settle("relay.example", 8443, down()).is_err());
    assert!(table.settle("other.example", 443, down()).is_err());
}

#[test]
fn the_table_stays_bounded() {
    let table = LastGood::default();
    for n in 0..LAST_GOOD_MAX_NAMES + 10 {
        table.settle(&format!("h{n}.example"), 443, Ok(vec![addr("10.0.0.1:443")])).unwrap();
    }
    assert!(table.names.lock().unwrap().len() <= LAST_GOOD_MAX_NAMES);
}
