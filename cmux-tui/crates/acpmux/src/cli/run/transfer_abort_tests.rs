use super::*;

/// The mover's abort carries its reason: a folder over what a move carries is said to the source,
/// not only printed here.
#[test]
fn an_abort_says_why_the_move_did_not_happen() {
    let why = anyhow!("/work/big is 67108865 bytes packed, over the 67108864 a move carries")
        .context("making its folder on the target");
    let sent = abort_params("s1", "t1", 3, &why);
    assert_eq!(field(&sent, "sessionId"), "s1");
    assert_eq!(field(&sent, "transferId"), "t1");
    assert_eq!(field(&sent, "epoch"), 3);
    let reason = field(&sent, "reason").as_str().unwrap();
    assert!(
        reason.starts_with("making its folder on the target: /work/big is 67108865"),
        "{reason}"
    );
}
