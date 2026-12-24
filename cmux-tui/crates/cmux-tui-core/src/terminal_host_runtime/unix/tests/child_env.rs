//! The environment a terminal host gives the program it starts.

use super::*;

/// What a program started by a real host prints for `$LC_CTYPE`, with `ctype`
/// and no other locale in its launch environment.
fn child_ctype(ctype: &str) -> String {
    let bootstrap = HostBootstrap {
        min_version: PROTOCOL_VERSION,
        max_version: PROTOCOL_VERSION,
        terminal_id: TerminalId::random().unwrap(),
        owner_token: CapabilityToken::random().unwrap(),
    };
    let mut request = Vec::new();
    write_frame(&mut request, &bootstrap.into_frame(1)).unwrap();
    let bootstrapped =
        crate::terminal_host::bootstrap_stdio_once(&mut request.as_slice(), &mut Vec::new())
            .unwrap();
    // Its directory doesn't exist, so the host writes no exit record.
    let record = std::env::temp_dir()
        .join(format!("cmux-host-child-env-{}", bootstrapped.terminal_id.to_hex()))
        .join("host.json");
    let launch = HostLaunch {
        endpoint: String::new(),
        record_path: record.to_string_lossy().into_owned(),
        term: "xterm-256color".into(),
        cols: 80,
        rows: 24,
        cell_pixels: (8, 16),
        scrollback: 0,
        cwd: None,
        command: ["/bin/sh", "-c", "printf 'CTYPE=[%s]' \"$LC_CTYPE\""].map(String::from).to_vec(),
        extra_env: [("LC_CTYPE", ctype), ("LC_ALL", ""), ("LANG", "")]
            .map(|(key, value)| (key.to_string(), value.to_string()))
            .to_vec(),
        default_colors: DefaultColors::default(),
        kitty_graphics_limits: KittyGraphicsLimits {
            image_bytes: 1_000,
            inflight_bytes: 500,
            images: 10,
            placements: 20,
        },
        seed: Vec::new(),
        workspace_key: String::new(),
    };
    let host = spawn_host_runtime(&launch, &bootstrapped).unwrap();
    // The host reads its program's output only once its owner is attached.
    host.mark_launch_owner_stream_ready();
    let deadline = Instant::now() + Duration::from_secs(10);
    loop {
        let text = host.term.lock().unwrap().viewport_text().unwrap();
        if let Some((_, rest)) = text.split_once("CTYPE=[")
            && let Some((ctype, _)) = rest.split_once(']')
        {
            return ctype.to_string();
        }
        assert!(Instant::now() < deadline, "the program printed no LC_CTYPE: {text:?}");
        thread::sleep(Duration::from_millis(5));
    }
}

/// A program whose launch and host name no locale gets a UTF-8 `LC_CTYPE`,
/// and one the launch names stays (#86640).
#[test]
fn host_children_without_a_locale_get_a_utf8_ctype() {
    let ctype = child_ctype("");
    assert!(ctype.ends_with(".UTF-8"), "got {ctype:?}");
    assert_eq!(child_ctype("C"), "C");
}
