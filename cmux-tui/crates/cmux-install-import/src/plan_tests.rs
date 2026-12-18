use super::*;

#[test]
fn category_ids_round_trip_and_aliases_resolve() {
    for category in Category::ALL {
        assert_eq!(Category::from_id(category.id()), Some(category));
    }
    assert_eq!(Category::from_id("memory"), Some(Category::ChiefMemory));
    assert_eq!(Category::from_id("nope"), None);
}
