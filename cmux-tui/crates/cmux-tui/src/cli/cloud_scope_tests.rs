use super::refusal;

fn words(line: &str) -> Vec<String> {
    line.split(' ').filter(|w| !w.is_empty()).map(str::to_owned).collect()
}

#[test]
fn listed_commands_run_and_others_say_what_works() {
    for ok in [
        "machine info",
        "machine request --vcpu 8 --for build",
        "machine resize L --for build",
        "machine keep-warm --hours 2 --for x",
        "machine preview 3000",
        "chat move --on local",
        "capabilities",
        "github credential get",
        "agent hook emit",
        "--help",
        "",
    ] {
        assert_eq!(refusal(&words(ok)), None, "{ok}");
    }
    let (code, message) = refusal(&words("vm resize dev --size xl")).unwrap();
    assert_eq!(code, "cloud.not_available");
    assert!(message.starts_with("`cmux vm resize dev` is not available from a Cloud machine."));
    assert!(message.contains("`cmux machine resize`"), "{message}");
    let (code, message) = refusal(&words("machine pause")).unwrap();
    assert_eq!(code, "cloud.not_available_yet");
    assert!(message.contains("not available yet"), "{message}");
}
