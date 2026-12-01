use super::*;

fn env<'a>(pairs: &'a [(&'a str, &'a str)]) -> impl Fn(&str) -> Option<String> + 'a {
    move |k| pairs.iter().find(|(n, _)| *n == k).map(|(_, v)| (*v).to_owned())
}

fn pushed() -> UpdateCaller {
    UpdateCaller::from_env(
        false,
        "host-a",
        env(&[("ACPMUX_SESSION_NAME", "s1")]),
        Some("b1-old"),
        Some("b2-new"),
    )
}

/// The rows of the ledger under `home`, each with its raw line.
fn rows(home: &Path) -> Vec<(String, Value)> {
    std::fs::read_to_string(ledger_path(home))
        .unwrap_or_default()
        .lines()
        .map(|l| (l.to_owned(), serde_json::from_str(l).unwrap()))
        .collect()
}

#[test]
#[cfg(unix)]
fn a_pushed_update_carries_its_caller_into_the_swap_line_and_the_ledger_row() {
    let home = tempfile::tempdir().unwrap();
    // The updater's record, written on the host by its own shell.
    let out = std::process::Command::new("sh")
        .args(["-c", &pushed().stamp_script()])
        .env("HOME", home.path())
        .current_dir(home.path())
        .output()
        .unwrap();
    assert!(out.status.success(), "{}", String::from_utf8_lossy(&out.stderr));
    let now = SystemTime::now();
    let caller = read(&home.path().join(".acpmux"), now).expect("the swap reads the fresh record");
    assert_eq!(caller, pushed());
    let note = swap_note(Some(&caller));
    assert_eq!(note, "asked by host-a host update (session s1), from b1-old to b2-new");

    record(home.path(), "exe swap", Some(&caller), "the installed path was replaced", now);
    let rows = rows(home.path());
    let [(line, row)] = rows.as_slice() else { panic!("one row: {rows:?}") };
    assert!(line.starts_with("{\"t\": "), "t is the first key: {line}");
    assert_eq!(row["step"], "exe swap");
    assert_eq!(row["who"], "host-a host update (session s1)");
    assert_eq!(row["why"], "the installed path was replaced; from b1-old to b2-new");
    assert!(row["t"].as_u64().is_some() && row["at"].as_str().is_some_and(|a| a.ends_with('Z')));
}

#[test]
fn an_older_pusher_sends_no_caller_and_the_swap_names_caller_unknown() {
    let home = tempfile::tempdir().unwrap();
    let now = SystemTime::now();
    assert_eq!(read(&home.path().join(".acpmux"), now), None);
    assert_eq!(swap_note(None), "caller unknown");
    record(home.path(), "exe swap", None, "the installed path was replaced", now);
    let rows = rows(home.path());
    let [(_, row)] = rows.as_slice() else { panic!("one row: {rows:?}") };
    assert_eq!(row["who"], "caller unknown");
    assert_eq!(row["why"], "the installed path was replaced");

    // A record another, earlier update left is not this swap's caller.
    let file = home.path().join(".acpmux").join(CALLER_FILE);
    std::fs::create_dir_all(file.parent().unwrap()).unwrap();
    std::fs::write(&file, pushed().json().to_string()).unwrap();
    assert!(read(&home.path().join(".acpmux"), now).is_some());
    assert_eq!(read(&home.path().join(".acpmux"), now + FRESH + Duration::from_secs(1)), None);
    // Nor is a record that does not parse; nothing fails on it.
    std::fs::write(&file, "not json").unwrap();
    assert_eq!(read(&home.path().join(".acpmux"), now), None);
}

#[test]
fn the_self_update_timer_and_an_ssh_self_update_name_themselves() {
    let timer = UpdateCaller::from_env(true, "host-b", env(&[("INVOCATION_ID", "x")]), None, None);
    assert_eq!(timer.who(), "self-update timer");
    let ssh = env(&[("SSH_CONNECTION", "10.0.0.5 50000 10.0.0.6 22"), ("INVOCATION_ID", "x")]);
    let over_ssh = UpdateCaller::from_env(true, "host-b", ssh, None, Some("b2"));
    assert_eq!(over_ssh.who(), "ssh from 10.0.0.5 host self-update");
    assert_eq!(over_ssh.builds(), "from an unknown build to b2");
    let by_hand = UpdateCaller::from_env(true, "host-b", env(&[]), None, None);
    assert_eq!(by_hand.who(), "host-b host self-update");
}

#[test]
#[cfg(unix)]
fn a_pushed_restarts_ledger_row_is_written_by_the_hosts_shell() {
    let home = tempfile::tempdir().unwrap();
    let script = pushed().after_restart("host-c.example", "true".into());
    let out = std::process::Command::new("sh")
        .args(["-c", &script])
        .env("HOME", home.path())
        .current_dir(home.path())
        .output()
        .unwrap();
    assert!(out.status.success(), "{}", String::from_utf8_lossy(&out.stderr));
    let rows = rows(home.path());
    let [(line, row)] = rows.as_slice() else { panic!("one row: {rows:?}") };
    assert!(line.starts_with("{\"t\": "), "t is the first key: {line}");
    assert_eq!(row["slot"], "host-c");
    assert_eq!(row["step"], "host update restart");
    assert_eq!(row["who"], "host-a host update (session s1)");
    assert_eq!(row["why"], "from b1-old to b2-new");
}

/// The app's updater runs `cmux acp machine update-caller --tool "app updater"` before Sparkle
/// replaces the bundle's `acpmux`; Chief's install.sh writes the same record by hand (sorted keys,
/// a null session). The swap names it.
#[test]
fn the_apps_updater_record_names_the_caller_in_the_swap_line() {
    let home = tempfile::tempdir().unwrap();
    std::fs::write(
        home.path().join(CALLER_FILE),
        "{\"from\":\"101\",\"host\":\"mac-a\",\"session\":null,\"to\":\"102\",\"tool\":\"app updater\"}\n",
    )
    .unwrap();
    let caller = read(home.path(), SystemTime::now()).expect("a fresh app record is read");
    assert_eq!(swap_note(Some(&caller)), "asked by mac-a app updater, from 101 to 102");
}

/// `update-caller` writes the build's home and each Chief's acpmux home, once each, owner-only;
/// the swap in any of them names the app updater.
#[test]
#[cfg(unix)]
fn update_caller_stamps_every_acpmux_home_the_swap_reads() {
    use std::os::unix::fs::PermissionsExt as _;
    let user = tempfile::tempdir().unwrap();
    let own = user.path().join("own");
    let chiefs = user.path().join("chiefs");
    let chief = chiefs.join("brain/acpmux");
    std::fs::create_dir_all(&chief).unwrap();
    std::fs::create_dir_all(chiefs.join("no-acpmux")).unwrap();
    assert_eq!(homes(&own, Some(&chiefs)), vec![own.clone(), chief.clone()]);
    assert_eq!(homes(&chief, Some(&chiefs)), vec![chief.clone()], "each home once");
    let caller = UpdateCaller {
        host: "mac-a".into(),
        tool: "app updater".into(),
        from: Some("101".into()),
        to: Some("102".into()),
        ..Default::default()
    };
    let file = user.path().join("file");
    std::fs::write(&file, "").unwrap();
    let written = write_homes(&caller, &[own.clone(), file.join("acpmux"), chief.clone()]);
    assert_eq!(written, vec![own.clone(), chief.clone()], "an unwritable home is skipped");
    for home in [own, chief] {
        let mode = std::fs::metadata(home.join(CALLER_FILE)).unwrap().permissions().mode();
        assert_eq!(mode & 0o777, 0o600);
        let read = read(&home, SystemTime::now()).expect("the swap reads the record");
        assert_eq!(swap_note(Some(&read)), "asked by mac-a app updater, from 101 to 102");
    }
}
