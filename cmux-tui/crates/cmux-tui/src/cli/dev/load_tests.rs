use super::*;

fn words(text: &str) -> Vec<String> {
    text.split_whitespace().map(str::to_owned).collect()
}

#[test]
fn the_plans_argv_parses() {
    // What cmux-config dev_knobs.rs `Plan::new` builds, after `dev load`.
    let options = parse(&words("--cpu-threads 8 --cpu-duty 90 --ram-mb 4096")).unwrap().unwrap();
    assert_eq!(options, Options { cpu_threads: 8, cpu_duty: 90, ram_mb: 4096, seconds: None });
    let options = parse(&words("--ram-mb=256")).unwrap().unwrap();
    assert_eq!(
        options,
        Options { cpu_threads: 0, cpu_duty: DEFAULT_DUTY, ram_mb: 256, seconds: None }
    );
    let options = parse(&words("--cpu-threads 2 --seconds 3")).unwrap().unwrap();
    assert_eq!((options.cpu_threads, options.cpu_duty, options.seconds), (2, 90, Some(3)));
}

#[test]
fn bad_words_are_refused_with_the_reason() {
    for (text, says) in [
        ("", "nothing to hold"),
        ("--cpu-duty 50", "nothing to hold"),
        ("--cpu-threads", "takes a number"),
        ("--cpu-threads 257", "0 to 256"),
        ("--cpu-threads 2 --cpu-duty 101", "0 to 100"),
        ("--ram-mb 65537", "0 to 65536"),
        ("--ram-mb lots", "0 to 65536"),
        ("--ram-mb 1 --gpu 1", "unknown option"),
    ] {
        let error = parse(&words(text)).unwrap_err();
        assert!(error.contains(says), "{text:?}: {error}");
    }
    assert_eq!(parse(&words("--help")), Ok(None));
}

#[test]
fn only_dev_load_is_taken() {
    assert_eq!(run_if_requested(&words("dev loads --ram-mb 1")), None);
    assert_eq!(run_if_requested(&words("dev stress-mock run")), None);
    assert_eq!(run_if_requested(&words("dev load --bogus")), Some(2));
}

#[test]
fn a_short_run_holds_its_load_and_lets_go() {
    let options = Options { cpu_threads: 1, cpu_duty: 10, ram_mb: 2, seconds: Some(1) };
    let started = Instant::now();
    assert_eq!(run(&options), 0);
    let took = started.elapsed();
    assert!(took >= Duration::from_secs(1) && took < Duration::from_secs(5), "{took:?}");
    assert!(!parent_gone(), "the test's own parent is still there");
}
