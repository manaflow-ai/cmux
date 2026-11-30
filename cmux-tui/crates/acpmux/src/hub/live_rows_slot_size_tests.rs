use super::*;

/// A map slot stays two pointers wide; a form inlined back into `Entry` costs every live
/// session kilobytes of table, kept or not (RFD 0231's 300-session heap profile).
#[test]
fn an_entry_is_two_pointers() {
    assert_eq!(std::mem::size_of::<Entry<Arc<str>>>(), 2 * std::mem::size_of::<usize>());
    assert!(std::mem::size_of::<Form<Arc<str>>>() > 16 * std::mem::size_of::<Entry<Arc<str>>>());
}
