use std::path::PathBuf;

use super::*;

fn words(words: &[&str]) -> Vec<String> {
    words.iter().map(|word| (*word).to_owned()).collect()
}

fn cwd() -> PathBuf {
    PathBuf::from("/work")
}

#[test]
fn no_flags_opens_the_composer_with_focus() {
    assert_eq!(parse(&[], &cwd()), Ok(Plan::Open));
    let (method, params, _) = request(&Plan::Open);
    assert_eq!(method, "action.run");
    assert_eq!(params["action"], "sendFeedback");
    assert_eq!(params["focus"], true);
    assert_eq!(params["wait"], true);
}

#[test]
fn flags_submit_with_images_resolved_against_the_directory() {
    let plan = parse(
        &words(&[
            "--email",
            " you@example.com ",
            "--body=The sidebar flickers.",
            "--image",
            "shot.png",
            "--image",
            "/tmp/two.png",
        ]),
        &cwd(),
    )
    .unwrap();
    let (method, params, timeout) = request(&plan);
    assert_eq!(method, "feedback.submit");
    assert_eq!(
        params,
        json!({
            "email": "you@example.com",
            "body": "The sidebar flickers.",
            "image_paths": ["/work/shot.png", "/tmp/two.png"],
        })
    );
    assert!(timeout > Duration::from_secs(40), "outlasts the app's 40 s deadline");
}

#[test]
fn a_submit_needs_an_email_and_a_body_as_classic_said() {
    let missing_email = parse(&words(&["--body", "Hi"]), &cwd()).unwrap_err();
    assert!(missing_email.contains("--email"), "{missing_email}");
    let missing_body =
        parse(&words(&["--email", "you@example.com", "--body", "  "]), &cwd()).unwrap_err();
    assert!(missing_body.contains("--body"), "{missing_body}");
    let image_only = parse(&words(&["--image", "a.png"]), &cwd()).unwrap_err();
    assert!(image_only.contains("--email"), "{image_only}");
}

#[test]
fn an_unknown_flag_or_a_missing_value_is_a_usage_error() {
    let unknown = parse(&words(&["--title", "x"]), &cwd()).unwrap_err();
    assert!(unknown.contains("--title") && unknown.contains("--image <path>"), "{unknown}");
    let dangling = parse(&words(&["--email"]), &cwd()).unwrap_err();
    assert!(dangling.contains("--email"), "{dangling}");
}

#[test]
fn help_prints_the_usage_and_other_scopes_pass_through() {
    assert_eq!(parse(&words(&["--help"]), &cwd()), Ok(Plan::Help));
    assert_eq!(parse(&words(&["help"]), &cwd()), Ok(Plan::Help));
    assert_eq!(run_if_requested(&words(&["notification", "list"])), None);
}
