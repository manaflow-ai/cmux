//! `cmux-remote-browser-host`: serves remote browser tabs (remote-tab-r2.md).
//!
//! Modes (browser process; CEF helpers carry `--type=`):
//! - `--serve [--listen 127.0.0.1:4103] [--url URL | --ui-page | --picker-page] [--once] [--lifeline]`:
//!   one tab over cmux.rd/1 (service rb/1, stream carrier). macOS. Port 0 binds a free port;
//!   stdout gets one `{"listening":"ADDR"}` line. `--lifeline` is required: the per-launch secret is
//!   the first stdin line (a viewer's hello token must equal it; no secret, no start) and the host
//!   quits at stdin end of file. Loopback only.
//! - `--supervise [--listen 127.0.0.1:0] [--host PATH] [-- HOST_ARGS]`: one shared host for many
//!   tabs, each with its own request context, restarted with its tabs when it crashes
//!   (src/supervise.rs; its wire is there). Starts `--serve --shared --listen-fd 3 --lifeline`.
//! - `--probe ADDR OUT_DIR [--keys N] [--idle-ms N] [--ui] [--pickers] [--stuck-key]`: the loopback viewer
//!   that measures a serving host (any platform). Its first stdin line is the host's secret.
//! - `--smoke OUT_DIR`: the shim's own capture proof. macOS.

/// `--probe ADDR OUT_DIR [--keys N] [--idle-ms N] [--ui] [--pickers] [--stuck-key]`.
fn probe(args: &[String]) -> Option<std::process::ExitCode> {
    use cmux_remote_browser_host::probe::{Plan, run};
    let i = args.iter().position(|a| a == "--probe")?;
    let usage = || {
        eprintln!(
            "usage: --probe ADDR OUT_DIR [--keys N] [--idle-ms N] [--ui] [--pickers] [--stuck-key] \
             (stdin: the host's secret as the first line)"
        );
        Some(std::process::ExitCode::from(2))
    };
    let (Some(addr), Some(out)) = (args.get(i + 1), args.get(i + 2)) else { return usage() };
    let Ok(addr) = addr.parse() else { return usage() };
    let mut plan = Plan::default();
    let value = |flag: &str| {
        args.iter()
            .position(|a| a == flag)
            .and_then(|j| args.get(j + 1))
            .and_then(|v| v.parse::<u64>().ok())
    };
    if let Some(keys) = value("--keys") {
        plan.keys = usize::try_from(keys).unwrap_or(plan.keys);
    }
    if let Some(ms) = value("--idle-ms") {
        plan.idle_ms = ms;
    }
    plan.ui = args.iter().any(|a| a == "--ui");
    plan.pickers = args.iter().any(|a| a == "--pickers");
    plan.stuck_key = args.iter().any(|a| a == "--stuck-key");
    // The host's per-launch secret: the first stdin line, never argv or env.
    let token = cmux_remote_browser_host::launch::read_secret(&mut std::io::stdin().lock());
    let report = run(addr, std::path::Path::new(out), plan, token.as_deref());
    println!(
        "{}",
        std::fs::read_to_string(std::path::Path::new(out).join("result.json")).unwrap_or_default()
    );
    Some(std::process::ExitCode::from(u8::from(report.error.is_some())))
}

/// `--supervise [--listen ADDR] [--host PATH] [-- HOST_ARGS...]`: one shared host
/// for many tabs (src/supervise.rs). Runs no CEF itself.
fn supervise(args: &[String]) -> Option<std::process::ExitCode> {
    use cmux_remote_browser_host::supervise::{Policy, run};
    if !args.iter().any(|a| a == "--supervise") {
        return None;
    }
    let flag = |f: &str| args.iter().position(|a| a == f).and_then(|i| args.get(i + 1)).cloned();
    let Some(listen) = flag("--listen")
        .unwrap_or_else(|| "127.0.0.1:0".into())
        .parse()
        .ok()
        .and_then(|a| cmux_remote_browser_host::launch::loopback_only(a).ok())
    else {
        eprintln!("--listen: expected a loopback ADDR:PORT (127.0.0.1 or ::1)");
        return Some(std::process::ExitCode::from(2));
    };
    let Some(host) =
        flag("--host").map(std::path::PathBuf::from).or_else(|| std::env::current_exe().ok())
    else {
        return Some(std::process::ExitCode::from(2));
    };
    let host_args = args
        .iter()
        .position(|a| a == "--")
        .map(|i| args[i + 1..].to_vec())
        .unwrap_or_else(|| vec!["--use-mock-keychain".into()]);
    let root =
        std::env::var_os("CMUX_RB_CACHE_DIR").map(std::path::PathBuf::from).unwrap_or_else(|| {
            std::env::temp_dir().join(format!("cmux-rb-shared-{}", std::process::id()))
        });
    let code =
        run::supervise(run::Options { listen, host, host_args, root, policy: Policy::default() });
    Some(std::process::ExitCode::from(u8::try_from(code).unwrap_or(1)))
}

#[cfg(target_os = "macos")]
fn main() -> std::process::ExitCode {
    use std::ffi::{CString, c_char, c_int};

    use cmux_remote_browser_host::ffi::{RbCallbacks, rb_shim_run};

    let all: Vec<String> = std::env::args().collect();
    let helper = all.iter().any(|a| a.starts_with("--type="));
    if !helper && let Some(code) = probe(&all) {
        return code;
    }
    if !helper && let Some(code) = supervise(&all) {
        return code;
    }
    let args: Vec<CString> =
        std::env::args().map(|a| CString::new(a).unwrap_or_default()).collect();
    let mut argv: Vec<*mut c_char> = args.iter().map(|a| a.as_ptr().cast_mut()).collect();
    if !helper && all.iter().any(|a| a == "--serve") {
        let flag = |f: &str| all.iter().position(|a| a == f).and_then(|i| all.get(i + 1)).cloned();
        let listen = flag("--listen").unwrap_or_else(|| "127.0.0.1:4103".into());
        let Some(listen) = listen
            .parse()
            .ok()
            .and_then(|a| cmux_remote_browser_host::launch::loopback_only(a).ok())
        else {
            eprintln!("--listen: expected a loopback ADDR:PORT (127.0.0.1 or ::1)");
            return std::process::ExitCode::from(2);
        };
        let lifeline = all.iter().any(|a| a == "--lifeline");
        // A shared host (`--supervise` starts it): the supervisor's lines on
        // stdin open each tab with its own token; there is no host secret.
        let shared = all.iter().any(|a| a == "--shared");
        let listen_fd = flag("--listen-fd").and_then(|f| f.parse::<i32>().ok());
        if shared {
            if !lifeline || listen_fd.is_none() {
                eprintln!(
                    "--serve --shared needs --lifeline and --listen-fd (started by --supervise)"
                );
                return std::process::ExitCode::from(2);
            }
            let opts = cmux_remote_browser_host::serve::Options {
                listen,
                listen_fd,
                url: String::new(),
                once: false,
                lifeline,
                secret: None,
                shared,
            };
            let code = cmux_remote_browser_host::serve::run(&mut argv, opts);
            return std::process::ExitCode::from(u8::try_from(code).unwrap_or(1));
        }
        // The app writes the per-launch secret as the lifeline's first line.
        // There is no open mode: without a secret the host does not start.
        let secret = if lifeline {
            cmux_remote_browser_host::launch::read_secret(&mut std::io::stdin().lock())
        } else {
            None
        };
        if secret.is_none() {
            eprintln!(
                "--serve needs --lifeline and the per-launch secret as the first stdin line \
                 (by hand: (printf '%s\\n' \"$SECRET\"; cat) | cmux-remote-browser-host --serve --lifeline)"
            );
            return std::process::ExitCode::from(2);
        }
        let opts = cmux_remote_browser_host::serve::Options {
            listen,
            url: flag("--url").unwrap_or_else(|| {
                if all.iter().any(|a| a == "--ui-page") {
                    cmux_remote_browser_host::probe::UI_PAGE.into()
                } else if all.iter().any(|a| a == "--picker-page") {
                    cmux_remote_browser_host::probe::PICKER_PAGE.into()
                } else {
                    cmux_remote_browser_host::smoke::PAGE.into()
                }
            }),
            once: all.iter().any(|a| a == "--once"),
            lifeline,
            secret,
            listen_fd,
            shared: false,
        };
        let code = cmux_remote_browser_host::serve::run(&mut argv, opts);
        return std::process::ExitCode::from(u8::try_from(code).unwrap_or(1));
    }
    // `--smoke OUT_DIR` (browser process only; helpers carry --type=).
    let smoke_out = if helper {
        None
    } else {
        let a: Vec<String> = std::env::args().collect();
        a.iter()
            .position(|x| x == "--smoke")
            .and_then(|i| a.get(i + 1))
            .map(std::path::PathBuf::from)
    };
    if let Some(out) = smoke_out {
        let code = cmux_remote_browser_host::smoke::run(&mut argv, out);
        return std::process::ExitCode::from(u8::try_from(code).unwrap_or(1));
    }
    let cache = std::env::var("CMUX_RB_CACHE_DIR").unwrap_or_else(|_| "/tmp/cmux-rb-host".into());
    let cache = CString::new(cache).unwrap_or_default();
    let callbacks = RbCallbacks {
        context: std::ptr::null_mut(),
        on_ready: None,
        on_tab_created: None,
        on_tab_closed: None,
        on_title: None,
        on_url: None,
        on_frame: None,
        on_key_unhandled: None,
        on_context_menu: None,
        on_popup_menu: None,
        on_needs_begin_frames: None,
        on_dialog: None,
        on_dialog_reset: None,
        on_surface: None,
        on_surface_frame: None,
        on_loading_state: None,
        on_cursor: None,
        on_open_tab: None,
        on_file_load: None,
        on_text_input: None,
        on_dialog_dropped: None,
        on_find_result: None,
        on_page_colors: None,
    };
    // SAFETY: argv and the strings outlive the call; the callbacks are valid.
    let code = unsafe {
        rb_shim_run(
            c_int::try_from(argv.len()).unwrap_or(0),
            argv.as_mut_ptr(),
            cache.as_ptr(),
            0,
            &callbacks,
        )
    };
    std::process::ExitCode::from(u8::try_from(code).unwrap_or(1))
}

#[cfg(not(target_os = "macos"))]
fn main() -> std::process::ExitCode {
    let all: Vec<String> = std::env::args().collect();
    if let Some(code) = probe(&all) {
        return code;
    }
    if let Some(code) = supervise(&all) {
        return code;
    }
    #[cfg(unix)]
    if all.iter().any(|a| a == "--serve") {
        return serve_cdp(&all);
    }
    eprintln!(
        "cmux-remote-browser-host: off macOS the host runs only --serve (headless Chromium), \
         --probe and --supervise"
    );
    std::process::ExitCode::from(2)
}

/// `--serve` off macOS: one tab of a headless Chromium (src/cdp_serve.rs),
/// with the macOS host's launch contract. `--chromium PATH` and
/// `--openh264-lib PATH` override the lookups (`chromium::find`, Cisco's
/// library in the per-user directory `cmux-rd openh264-install` fills).
#[cfg(all(unix, not(target_os = "macos")))]
fn serve_cdp(all: &[String]) -> std::process::ExitCode {
    use cmux_remote_browser_host::{cdp_serve, chromium, launch};
    let flag = |f: &str| all.iter().position(|a| a == f).and_then(|i| all.get(i + 1)).cloned();
    let listen = flag("--listen").unwrap_or_else(|| "127.0.0.1:4103".into());
    let Some(listen) =
        listen.parse().ok().and_then(|a: std::net::SocketAddr| launch::loopback_only(a).ok())
    else {
        eprintln!("--listen: expected a loopback ADDR:PORT (127.0.0.1 or ::1)");
        return std::process::ExitCode::from(2);
    };
    if all.iter().any(|a| a == "--shared") {
        eprintln!("--serve --shared: not off macOS yet (one tab per host)");
        return std::process::ExitCode::from(2);
    }
    let lifeline = all.iter().any(|a| a == "--lifeline");
    let secret = if lifeline { launch::read_secret(&mut std::io::stdin().lock()) } else { None };
    if secret.is_none() {
        eprintln!(
            "--serve needs --lifeline and the per-launch secret as the first stdin line \
             (by hand: (printf '%s\\n' \"$SECRET\"; cat) | cmux-remote-browser-host --serve --lifeline)"
        );
        return std::process::ExitCode::from(2);
    }
    let Some(binary) = flag("--chromium").map(std::path::PathBuf::from).or_else(chromium::find)
    else {
        eprintln!(
            "--serve: no Chromium (set CMUX_RB_CHROMIUM or pass --chromium; looked for {})",
            chromium::PATH_NAMES.join(", ")
        );
        return std::process::ExitCode::from(2);
    };
    let Some(profile) = chromium::profile_dir() else {
        eprintln!("--serve: no profile directory (set HOME or CMUX_RB_PROFILE_DIR)");
        return std::process::ExitCode::from(2);
    };
    let lib = flag("--openh264-lib").or_else(|| std::env::var("CMUX_RB_OPENH264_LIB").ok());
    let encoder: cdp_serve::EncoderApi =
        std::sync::Arc::new(move || cdp_serve::cisco_api(lib.as_deref()));
    let listener = match std::net::TcpListener::bind(listen) {
        Ok(l) => l,
        Err(e) => {
            eprintln!("--serve: listen on {listen}: {e}");
            return std::process::ExitCode::from(1);
        }
    };
    let Ok(bound) = listener.local_addr() else { return std::process::ExitCode::from(1) };
    println!("{}", launch::listening_line(bound));
    let opts = cdp_serve::Options {
        url: flag("--url").unwrap_or_else(|| "about:blank".into()),
        secret,
        once: all.iter().any(|a| a == "--once"),
        lifeline,
        chromium: binary,
        profile,
        encoder,
        stages: None,
    };
    let code = cdp_serve::run(listener, opts);
    std::process::ExitCode::from(u8::try_from(code).unwrap_or(1))
}
