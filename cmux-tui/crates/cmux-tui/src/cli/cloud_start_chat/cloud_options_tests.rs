//! `cloud start-chat --size`, `--snapshot` and `--team`: the composer's Cloud options from the CLI.

use serde_json::json;

use super::*;

#[test]
fn size_makes_a_new_machine_at_that_ladder_shape() {
    let asked = request(&["--size", "lg", "--name", "box", "--no-focus"]);
    assert_eq!(asked.size.as_deref(), Some("lg"));
    let mut fake = Fake::new(vec![signed_in(), made(), started(), exec_out("")]);
    let outcome = run(&mut fake, &asked);
    assert!(matches!(outcome, Outcome::Done(_)), "{outcome:?}");
    assert_eq!(
        fake.ran[1],
        strings(&[
            "cloud",
            "new-machine",
            "--name",
            "box",
            "--size",
            "8x16",
            "--no-focus",
            "--json"
        ])
    );
    assert_eq!(
        &fake.ran[2][..4],
        &strings(&["cloud", "start-session", "--target", "machine:vm-1"])[..]
    );
    let mut progress = Progress::default();
    assert!(
        again_command(&progress.rerun(&asked), &Machine::Named("box".into())).contains("--size lg")
    );
    progress.created = Some("box".into());
    assert_eq!(progress.rerun(&asked).size, None);
}

#[test]
fn size_is_a_ladder_name_and_never_with_target() {
    for bad in ["huge", "6x12", ""] {
        assert!(parse(&strings(&["--size", bad]), || Ok(String::new())).is_err(), "{bad:?}");
    }
    assert!(
        parse(&strings(&["--size", "md", "--target", "vm:vm-1"]), || Ok(String::new())).is_err()
    );
    assert_eq!(machine_shape("2xl"), Some("32x64"));
    assert_eq!(machine_shape("sm"), Some("2x4"));
    assert!(TAKES_VALUE.contains(&"--size"));
}

#[test]
fn snapshot_restores_a_new_machine_and_starts_the_chat_there() {
    let asked = request(&["--snapshot", "snap_1", "--no-focus"]);
    let listed = ok(json!({"account": {"signed_in": true}, "loaded": true,
                           "machines": [{"title": "dev", "machine_id": "vm-0"}]}));
    let mut fake = Fake::new(vec![listed, made(), started(), exec_out("")]);
    let outcome = run(&mut fake, &asked);
    assert!(matches!(outcome, Outcome::Done(_)), "{outcome:?}");
    assert_eq!(
        fake.ran[1],
        strings(&[
            "cloud",
            "restore-machine",
            "--snapshot",
            "snap_1",
            "--target",
            "machine:vm-0",
            "--no-focus",
            "--json"
        ])
    );
    assert_eq!(
        &fake.ran[2][..4],
        &strings(&["cloud", "start-session", "--target", "machine:vm-1"])[..]
    );
}

#[test]
fn snapshot_with_no_machine_listed_refuses_before_any_restore() {
    let asked = request(&["--snapshot", "snap_1", "--no-focus"]);
    let listed = ok(json!({"account": {"signed_in": true}, "loaded": true, "machines": []}));
    let mut fake = Fake::new(vec![listed]);
    let Outcome::Failed { error, exit } = run(&mut fake, &asked) else {
        panic!("expected a refusal")
    };
    assert_eq!(exit, 1);
    assert_eq!(error["code"], "cloud.snapshot.no_machine");
    assert_eq!(fake.ran.len(), 1, "no restore-machine without a context machine");
}

#[test]
fn snapshot_never_with_another_machine_choice() {
    for other in [
        &["--target", "vm:vm-1"][..],
        &["--name", "dev"],
        &["--environment", "env_1"],
        &["--size", "md"],
        &["--provider", "gcp"],
    ] {
        let mut words = vec!["--snapshot", "snap_1"];
        words.extend_from_slice(other);
        assert!(parse(&strings(&words), || Ok(String::new())).is_err(), "{other:?}");
    }
    assert!(parse(&strings(&["--snapshot", "snap 1"]), || Ok(String::new())).is_err());
}

#[test]
fn team_refuses_a_start_while_the_app_is_on_another_team() {
    let asked = request(&["--team", "team_b", "--name", "dev"]);
    let listed = ok(json!({"account": {"signed_in": true, "team_id": "team_a"}, "machines": []}));
    let mut fake = Fake::new(vec![listed]);
    let Outcome::Failed { error, exit } = run(&mut fake, &asked) else { panic!() };
    assert_eq!(exit, 1);
    assert_eq!(error["code"], "cloud.team_changed");
    assert_eq!(fake.ran.len(), 1, "nothing was made or started");
    let on_it = ok(json!({"account": {"signed_in": true, "team_id": "team_b"}, "machines": []}));
    let listed: Value = serde_json::from_str::<Value>(&on_it.stdout).unwrap()["result"].clone();
    assert!(on_team(&asked, &listed).is_ok());
    assert!(again_command(&asked, &Machine::Named("dev".into())).contains("--team team_b"));
}
