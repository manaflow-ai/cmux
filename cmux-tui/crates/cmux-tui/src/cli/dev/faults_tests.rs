use super::*;

fn words(text: &str) -> Vec<String> {
    text.split_whitespace().map(str::to_owned).collect()
}

#[test]
fn set_names_every_field_so_one_left_out_goes_back_to_none() {
    assert_eq!(
        parse(&words("set --delay-ms 300 --fail-pct 10 --log debug")),
        Ok(Verb::Set(json!({"delay_ms": 300, "fail_pct": 10, "stall": false, "log": "debug"})))
    );
    assert_eq!(
        parse(&words("set --stall --delay-ms=50")),
        Ok(Verb::Set(json!({"delay_ms": 50, "fail_pct": 0, "stall": true, "log": null})))
    );
    assert_eq!(
        parse(&words("clear")),
        Ok(Verb::Set(json!({"delay_ms": 0, "fail_pct": 0, "stall": false, "log": null})))
    );
    assert_eq!(parse(&words("show")), Ok(Verb::Show));
    assert_eq!(parse(&words("--help")), Ok(Verb::Help));
}

#[test]
fn bad_words_are_refused_with_the_reason() {
    for (text, says) in [
        ("", "give set"),
        ("reset", "unknown verb"),
        ("show --stall", "no options"),
        ("set --delay-ms", "takes a value"),
        ("set --delay-ms 60001", "0 to 60000"),
        ("set --fail-pct 101", "0 to 100"),
        ("set --fail-pct half", "0 to 100"),
        ("set --log loud", "--log takes"),
        ("set --stall=yes", "unknown option"),
    ] {
        let error = parse(&words(text)).unwrap_err();
        assert!(error.contains(says), "{text:?}: {error}");
    }
}

#[test]
fn only_dev_faults_is_taken() {
    assert_eq!(run_if_requested(&words("dev load --ram-mb 1")), None);
    assert_eq!(run_if_requested(&words("workspace list")), None);
    assert_eq!(run_if_requested(&words("dev faults set --bogus")), Some(2));
    assert_eq!(run_if_requested(&words("--json dev faults")), Some(2));
}

#[test]
fn the_faults_read_plainly() {
    let all =
        json!({"delay_ms": 300, "fail_pct": 10, "stall": true, "log": "debug", "allowed": true});
    assert_eq!(describe(&all), "every request stalls, 300 ms delay, 10% fail (log debug)");
    let none = json!({"delay_ms": 0, "fail_pct": 0, "stall": false, "log": null, "allowed": false});
    assert_eq!(
        describe(&none),
        "no faults (log off); this daemon is not a DEV build's, so set has no effect"
    );
}
