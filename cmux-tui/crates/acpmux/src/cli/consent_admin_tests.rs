use crate::cli::command::{Cli, Command, PeerCmd};
use crate::cli::command_host::ConsentCmd;
use clap::Parser;

fn grant(args: &[&str]) -> Result<ConsentCmd, clap::Error> {
    let mut argv = vec!["acpmux", "machine", "consent", "grant"];
    argv.extend_from_slice(args);
    match Cli::try_parse_from(argv)?.command.unwrap() {
        Command::Host(PeerCmd::Consent { cmd }) => Ok(cmd),
        _ => panic!("not a consent command"),
    }
}

#[test]
fn consent_cli_takes_exactly_one_surface_including_signed_in_machines() {
    assert!(matches!(
        grant(&["--signed-in-machines"]).unwrap(),
        ConsentCmd::Grant { signed_in_machines: true, screen: false, control: false }
    ));
    assert!(matches!(
        grant(&["--control"]).unwrap(),
        ConsentCmd::Grant { control: true, screen: false, signed_in_machines: false }
    ));
    assert!(grant(&[]).is_err());
    assert!(grant(&["--control", "--screen"]).is_err());
}

/// Not under sudo, nothing is written here: the caller asks the daemon, which a plain shell
/// cannot satisfy.
#[cfg(unix)]
#[test]
fn a_plain_shell_is_not_the_admin() {
    // SAFETY: geteuid has no preconditions.
    if unsafe { libc::geteuid() } == 0 && std::env::var_os("SUDO_UID").is_some() {
        return; // a test runner under sudo is the admin; nothing to check here
    }
    assert!(super::set_if_admin("control", true).unwrap().is_none());
}

fn join_as(home: &std::path::Path, user: &str) {
    std::fs::create_dir_all(home).unwrap();
    let record = serde_json::json!({
        "credential": "x", "machine_id": "m", "team_id": "t", "name": "n", "hub_origin": "h",
        "last_heartbeat": null, "revoked": false, "wgPublicKey": "k", "user_id": user,
    });
    std::fs::write(home.join("machine-credential.json"), record.to_string()).unwrap();
}

fn join(home: &std::path::Path) {
    join_as(home, "user-a");
}

/// The admin's grant reads the join where it is: the default home, else a build that joined (a
/// tagged build keeps its join in `builds/<bundle>`). Builds joined as one account are one answer;
/// builds joined as different accounts are refused, not guessed between.
#[test]
fn the_admin_grant_reads_the_join_of_the_builds_that_joined() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().join(".acpmux");
    assert_eq!(super::joined_home(&root).unwrap(), root, "nothing joined: the default home");

    let builds = root.join("builds");
    let b = builds.join("com.cmuxterm.app.debug.iospair.1aae5e3d.90002");
    std::fs::create_dir_all(builds.join("com.cmuxterm.app.debug.other")).unwrap();
    join(&b);
    assert_eq!(super::joined_home(&root).unwrap(), b, "only a tagged build joined");

    let a = builds.join("com.cmuxterm.app.debug.iospair.1aae5e3d.90001");
    join(&a);
    assert_eq!(super::joined_home(&root).unwrap(), a, "two builds, one account: the first by name");

    join_as(&builds.join("com.cmuxterm.app.debug.second"), "user-b");
    let refusal = super::joined_home(&root).unwrap_err().to_string();
    assert!(refusal.contains("different accounts"), "{refusal}");

    join(&root);
    assert_eq!(super::joined_home(&root).unwrap(), root, "the default home's join comes first");
}
