use super::admit::{Admission, Ledger, Reservation};
use std::path::Path;
use tempfile::tempdir;

#[test]
fn reservation_rejects_when_admitted_growth_exceeds_free_space() {
    let dir = tempdir().unwrap();
    let ledger = Ledger::in_dir(dir.path());
    ledger
        .append(&[Reservation {
            id: "old".into(),
            path: "/v/old".into(),
            budget_bytes: 8,
            used_bytes: 2,
        }])
        .unwrap();
    let result = ledger.admit("new", Path::new("/v/new"), 7, 12, 2);
    assert_eq!(result, Admission::Refused { available_bytes: 2 });
}

#[test]
fn reservation_updates_an_existing_path_without_double_counting_it() {
    let dir = tempdir().unwrap();
    let ledger = Ledger::in_dir(dir.path());
    ledger
        .append(&[Reservation {
            id: "old".into(),
            path: "/v/wt".into(),
            budget_bytes: 8,
            used_bytes: 2,
        }])
        .unwrap();
    assert_eq!(
        ledger.admit("old", Path::new("/v/wt"), 10, 12, 2),
        Admission::Admitted { available_bytes: 0 }
    );
}
