use super::{relabel_auto_background, relabel_stopped_step};

#[test]
fn a_stopped_step_is_not_called_the_persons_rejection() {
    let said = "The user doesn't want to proceed with this tool use. The tool use was rejected (eg. if it was a file edit, the new_string was NOT written to the file). STOP what you are doing and wait for the user to tell you how to proceed.";
    let shown = relabel_stopped_step(said);
    assert!(!shown.contains("user"), "{shown}");
    assert!(shown.contains("acpmux stopped the step"), "{shown}");
    assert_eq!(relabel_stopped_step("ok"), "ok");
}

#[test]
fn an_automatic_move_is_not_called_manual() {
    let said = "Command was manually backgrounded by user with ID: b1. Output is being written to: /t/b1.output.";
    assert_eq!(
        relabel_auto_background(said),
        "Command was moved to the background (ID: b1). Output is being written to: /t/b1.output."
    );
    assert_eq!(relabel_auto_background("ok"), "ok");
}
