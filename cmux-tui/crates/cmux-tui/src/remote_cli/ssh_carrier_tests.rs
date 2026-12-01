use super::*;

fn words(args: &[&str]) -> Vec<String> {
    args.iter().map(|word| (*word).to_owned()).collect()
}

#[test]
fn carrier_and_ssh_flags_choose_the_way_and_leave_the_rest() {
    assert_eq!(split_way(&words(&["box"])).unwrap(), (Way::Auto, words(&["box"])));
    assert_eq!(
        split_way(&words(&["box", "--carrier"])).unwrap(),
        (Way::CarrierOnly, words(&["box"]))
    );
    assert_eq!(split_way(&words(&["--ssh", "box"])).unwrap(), (Way::SshOnly, words(&["box"])));
    // A word after --ssh-arg is ssh's, not ours.
    assert_eq!(
        split_way(&words(&["box", "--ssh-arg", "--ssh"])).unwrap(),
        (Way::Auto, words(&["box", "--ssh-arg", "--ssh"]))
    );
    assert!(split_way(&words(&["box", "--carrier", "--ssh"])).is_err());
}

#[test]
fn only_a_bare_machine_name_with_no_option_tries_the_carrier() {
    assert_eq!(carrier_host(&words(&["buildbox"])), Some("buildbox"));
    assert_eq!(carrier_host(&words(&["air-blue.local"])), Some("air-blue.local"));
    for ssh_only in [
        words(&["leo@box"]),
        words(&["box:2222"]),
        words(&["box", "--session", "work"]),
        words(&["box", "--ssh-arg", "-v"]),
        words(&["-box"]),
        words(&[]),
    ] {
        assert_eq!(carrier_host(&ssh_only), None, "{ssh_only:?}");
    }
}

#[test]
fn an_unpaired_name_or_no_link_is_quiet_and_goes_to_ssh() {
    assert!(Refusal::new("machine.unlisted", "x").is_quiet());
    assert!(Refusal::new("link.off", "x").is_quiet());
    // A paired machine's refusal is said before ssh takes it.
    assert!(!Refusal::new("owner_session.refused", "x").is_quiet());
    assert!(!Refusal::new("link.unavailable", "x").is_quiet());
}

#[test]
fn carrier_only_without_a_bare_machine_name_is_refused_before_any_dial() {
    let error = reach(&words(&["leo@box"]), Way::CarrierOnly).err().unwrap();
    assert!(error.to_string().contains("--carrier"), "{error:#}");
    assert!(reach(&words(&["leo@box"]), Way::Auto).unwrap().is_none());
}
