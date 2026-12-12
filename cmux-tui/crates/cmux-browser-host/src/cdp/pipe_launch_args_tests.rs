use super::*;

fn options() -> HeadlessOptions {
    HeadlessOptions::new(PathBuf::from("/bin/chromium"))
}

#[test]
fn launch_args_refuse_running_without_the_sandbox() {
    for switch in [
        "--no-sandbox",
        "--NO-SANDBOX",
        "-no-sandbox",
        "--no-sandbox=1",
        "--disable-setuid-sandbox",
        "--disable-gpu-sandbox",
        "--disable-renderer-sandbox",
        "--disable-seccomp-filter-sandbox",
        "--disable-namespace-sandbox",
        "--no-zygote-sandbox",
        "--no-zygote",
        "--single-process",
        "--in-process-gpu",
        "--disable-web-security",
        "--disable-site-isolation-trials",
        "--disable-site-isolation-for-policy",
        "--allow-running-insecure-content",
        "--allow-file-access-from-files",
        "--ignore-certificate-errors",
        "--ignore-certificate-errors-spki-list=abc",
        "--reduce-security-for-testing",
        "--gpu-launcher=/bin/sh",
        "--renderer-cmd-prefix=/bin/sh",
        "--utility-cmd-prefix=/bin/sh",
        "--ppapi-plugin-launcher=/bin/sh",
        "--zygote-cmd-prefix=/bin/sh",
        "--browser-subprocess-path=/bin/sh",
        "--variations-server-url=https://attacker.example/seed",
        "--variations-insecure-server-url=http://attacker.example/seed",
        "--accept-empty-variations-seed-signature",
    ] {
        let mut options = options();
        options.extra_args = vec!["--lang=en".into(), switch.into()];
        let error = launch_args(&options, std::path::Path::new("/tmp/p")).unwrap_err();
        assert_eq!(error.kind(), io::ErrorKind::PermissionDenied, "{switch}: {error}");
        assert!(error.to_string().contains("sandbox"), "{switch}: {error}");
    }
}

#[test]
fn launch_args_refuse_disabling_guarded_security_features() {
    for extra in [
        vec!["--disable-features=Translate,SitePerProcess".into()],
        vec!["--DISABLE-FEATURES=IsolateOrigins:k/v".into()],
        vec!["-disable-features=*HttpsUpgrades<Trial".into()],
        vec!["--disable-features=StrictOriginIsolation".into()],
        vec!["--disable-features=OriginKeyedProcessesByDefault".into()],
        vec!["--disable-features=DocumentIsolationPolicy".into()],
        vec!["--disable-features=NetworkServiceSandbox".into()],
        vec!["--disable-features=MacDisclaimGpuTccResponsibility".into()],
        vec!["--disable-features=ThirdPartyStoragePartitioning".into()],
        vec!["--disable-features=PartitionedCookies".into()],
        vec!["--disable-features=HttpsFirstBalancedMode".into()],
        vec!["--disable-features=HttpsFirstBalancedModeAutoEnable".into()],
        vec!["--disable-features=HttpsFirstModeV2ForEngagedSites".into()],
        vec!["--disable-features=BoundSessionCredentials".into()],
        vec!["--disable-features=StandardBoundSessionCredentials".into()],
        vec!["--disable-features=LocalNetworkAccessChecks".into()],
        vec!["--disable-features".into(), "Translate,BoundSessionCredentials".into()],
    ] {
        let mut options = options();
        options.extra_args = extra.clone();
        let error = launch_args(&options, std::path::Path::new("/tmp/p")).unwrap_err();
        assert_eq!(error.kind(), io::ErrorKind::PermissionDenied, "{extra:?}: {error}");
    }
}

#[test]
fn launch_args_follow_the_headless_and_background_options() {
    let path = std::path::Path::new("/tmp/p");
    let default = launch_args(&options(), path).unwrap();
    assert!(default.contains(&"--headless".to_string()));
    assert!(default.contains(&"--disable-background-timer-throttling".to_string()));
    let mut headful = options();
    headful.headless = false;
    headful.full_rate_background = false;
    let args = launch_args(&headful, path).unwrap();
    assert!(!args.iter().any(|a| a.starts_with("--headless")), "{args:?}");
    for switch in [
        "--disable-background-timer-throttling",
        "--disable-renderer-backgrounding",
        "--disable-backgrounding-occluded-windows",
    ] {
        assert!(!args.contains(&switch.to_string()), "{switch} in {args:?}");
    }
    // The page URL stays last.
    assert_eq!(args.last().map(String::as_str), Some("about:blank"));
}

#[test]
fn disabled_features_merge_into_one_switch() {
    let mut options = options();
    options.extra_args = vec![
        "--disable-features=Translate,PaintHolding".into(),
        "--DISABLE-FEATURES=AutofillServerCommunication".into(),
        "-disable-features=MediaRouter".into(),
        "--disable-features".into(),
        "OptimizationHints".into(),
        "--disable-features".into(),
        "--lang=en".into(),
    ];
    let args = launch_args(&options, std::path::Path::new("/tmp/p")).unwrap();
    let switches: Vec<&String> = args
        .iter()
        .filter(|a| normalize_switch_name(a).as_deref() == Some("disable-features"))
        .collect();
    assert_eq!(
        switches,
        vec![
            "--disable-features=PaintHolding,HappyEyeballsV3,Translate,AutofillServerCommunication,MediaRouter,OptimizationHints"
        ],
        "{args:?}"
    );
    assert_eq!(args.last().map(String::as_str), Some("about:blank"));
}

#[test]
fn trailing_bare_disable_features_does_not_absorb_url() {
    let mut options = options();
    options.extra_args = vec!["--disable-features".into()];
    let args = launch_args(&options, std::path::Path::new("/tmp/p")).unwrap();
    assert!(args.contains(&"--disable-features=PaintHolding,HappyEyeballsV3".to_string()));
    assert_eq!(args.last().map(String::as_str), Some("about:blank"));
}
