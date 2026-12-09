use super::*;

fn ask<'a>(
    sessions: &'a [String],
    target: &'a str,
    from: Option<&'a str>,
    all_idle: bool,
) -> Ask<'a> {
    Ask {
        sessions,
        target,
        from,
        all_idle,
        options: &[],
        dry_run: false,
        timings: false,
        yes: false,
    }
}

#[test]
fn cloud_and_here_take_cloud_v2_and_the_rest_keep_their_routes() {
    let one = vec!["s1".to_owned()];
    assert_eq!(place_for(&ask(&one, "cloud", None, false)), Some("cloud"));
    assert_eq!(place_for(&ask(&one, "local", None, false)), Some("local"));
    assert_eq!(place_for(&ask(&one, "local", Some("peer"), false)), None);
    assert_eq!(place_for(&ask(&one, "vm:abc", None, false)), None);
    assert_eq!(place_for(&ask(&one, "auto", None, false)), None);
    assert_eq!(place_for(&ask(&[], "cloud", None, true)), None);
}

#[test]
fn the_url_is_cloud_v2_on_the_apps_api() {
    assert_eq!(
        cloud_v2_url("https://cloud-api.cmux.dev/"),
        "https://cloud-api.cmux.dev/v1/cloud/v2"
    );
}

#[test]
fn the_words_carry_force_and_interrupt_only() {
    let options = ["--interrupt".to_owned(), "--after-turn".to_owned()];
    assert_eq!(
        bridge_words("s1", "cloud", &options),
        ["move", "--session", "s1", "--on", "cloud", "--json", "--interrupt"]
    );
}

#[test]
fn moved_and_already_are_placed() {
    let moved = read_answer(Some(0), "cloud", "{\"status\":\"moved\",\"place\":\"cloud\"}\n", "");
    assert!(
        matches!(moved, Answer::Placed { ref status, ref place, .. } if status == "moved" && place == "cloud")
    );
    let already = read_answer(Some(0), "local", "{\"status\":\"already\",\"place\":\"local\"}", "");
    assert!(matches!(already, Answer::Placed { ref status, .. } if status == "already"));
}

#[test]
fn a_chat_never_in_cloud_is_already_here() {
    let refused = read_answer(
        Some(1),
        "local",
        "{\"error\":{\"message\":\"this chat has not been in Cloud\"}}",
        "",
    );
    assert!(
        matches!(refused, Answer::Placed { ref status, ref place, .. } if status == "already" && place == "local")
    );
}

#[test]
fn a_refusal_keeps_its_code_and_message() {
    let Answer::Failed(error) = read_answer(
        Some(1),
        "cloud",
        "{\"error\":{\"code\":\"busy\",\"message\":\"a turn runs\"}}",
        "",
    ) else {
        panic!("a refusal is a failure");
    };
    assert_eq!(error["code"], "busy");
    assert_eq!(error["message"], "a turn runs");
    let Answer::Failed(error) = read_answer(Some(2), "cloud", "", "usage: x\nboom") else {
        panic!()
    };
    assert_eq!(error["code"], "move.cloud_v2_failed");
    assert_eq!(error["message"], "boom");
}

#[test]
fn the_bridge_is_found_only_beside_cmux() {
    let dir = std::env::temp_dir().join(format!("cmux-move-v2-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    let exe = dir.join("cmux");
    assert_eq!(bridge_beside(&exe), None);
    std::fs::write(dir.join(BRIDGE_BIN), "").unwrap();
    assert_eq!(bridge_beside(&exe), Some(dir.join(BRIDGE_BIN)));
    std::fs::remove_dir_all(&dir).unwrap();
}

#[test]
fn a_person_reads_where_the_chat_is() {
    assert_eq!(human_line("s1", "moved", "cloud"), "moved s1 in Cloud");
    assert_eq!(human_line("s1", "already", "local"), "s1 is already on this computer");
}
