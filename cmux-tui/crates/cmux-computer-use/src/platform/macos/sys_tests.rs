//! CoreFoundation array access without a live application or AX grant.

use super::*;

#[test]
fn cf_array_iterates_large_prefix_and_retains_returned_items() {
    let names: Vec<Cf> = (0..4096)
        .map(|n| Cf::string(&n.to_string()).expect("fixture string"))
        .collect();
    let ptrs: Vec<CFTypeRef> = names.iter().map(Cf::ptr).collect();
    let array = Cf::array(&ptrs).expect("fixture array");
    let prefix: Vec<_> = array.iter_items().take(3).filter_map(|item| item.as_string()).collect();
    assert_eq!(prefix, ["0", "1", "2"]);

    let first = array.iter_items().next().expect("first item");
    assert_eq!(array.iter_items().count(), 4096);
    assert_eq!(array.items().len(), 4096);
    drop(array);
    drop(names);
    assert_eq!(first.as_string().as_deref(), Some("0"));
}

#[test]
fn cf_array_iterator_handles_empty_and_non_array_values() {
    let empty = Cf::array(&[]).expect("empty array");
    assert!(empty.iter_items().next().is_none());
    let text = Cf::string("not an array").expect("fixture string");
    assert!(text.iter_items().next().is_none());
    assert!(text.items().is_empty());
}
