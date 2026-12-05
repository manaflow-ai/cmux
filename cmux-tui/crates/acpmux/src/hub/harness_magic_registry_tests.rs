use super::*;
use std::collections::HashSet;

#[test]
fn each_feature_row_is_unique() {
    let mut seen = HashSet::new();
    let doubled: Vec<&str> = FEATURES.iter().map(|f| f.name).filter(|n| !seen.insert(*n)).collect();
    assert!(doubled.is_empty(), "FEATURES rows kept twice (merged in twice?): {doubled:?}");
}

#[test]
fn each_turn_end_row_is_unique() {
    let mut seen = HashSet::new();
    let doubled: Vec<&str> = TURN_END.iter().map(|t| t.name).filter(|n| !seen.insert(*n)).collect();
    assert!(doubled.is_empty(), "TURN_END rows kept twice (merged in twice?): {doubled:?}");
}
