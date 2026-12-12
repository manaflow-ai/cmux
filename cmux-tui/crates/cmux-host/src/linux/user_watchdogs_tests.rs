#[test]
fn user_watchdogs_script_holds_every_live_user_manager_as_that_user() {
    let s = super::user_watchdogs_script("no");
    assert_eq!(
        s,
        "for d in /run/user/[0-9]*; do [ -S \"$d/systemd/private\" ] && timeout 2 systemctl --user -M \"$(id -nu \"${d##*/}\")@\" service-watchdogs no; done; "
    );
}
