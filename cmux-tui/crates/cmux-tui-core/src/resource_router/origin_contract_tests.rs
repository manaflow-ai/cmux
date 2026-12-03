//! The origin gate may refuse any catalog operation (a page relay without a page id is refused
//! every one, request-origin.md), so every operation's error contract names `origin.forbidden`.
//! One that does not turns the gate's refusal into `operation.failed` ("an error code absent from
//! its catalog contract"): `git.review.start` and `git.review.comment` (#38494) answered a page
//! that way, and `a_page_cannot_reach_the_file_system` went red on feat-cmux-next.

use super::catalog_validation::operation_catalog;

#[test]
fn every_operation_declares_the_origin_gates_refusal() {
    let operations =
        operation_catalog()["operations"].as_object().expect("the catalog's operations");
    let missing: Vec<&String> = operations
        .iter()
        .filter(|(_, operation)| {
            !operation["errors"]
                .as_array()
                .is_some_and(|errors| errors.iter().any(|code| code == "origin.forbidden"))
        })
        .map(|(name, _)| name)
        .collect();
    assert!(missing.is_empty(), "add origin.forbidden to the errors of {missing:?}");
}
