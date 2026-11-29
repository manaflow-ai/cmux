/// interim-coord, 11-25: `cloud chat status --target vm:vm_...` was refused ("machine must be
/// machine:<id>"), though `vm:` is the form `cmux chat --on` and the machine list print.
#[test]
fn machine_id_takes_vm_and_machine_forms() {
    for form in
        ["machine:vm_55575f236c97ed2e811d", "vm:vm_55575f236c97ed2e811d", "vm_55575f236c97ed2e811d"]
    {
        assert_eq!(super::machine_id(form).as_deref(), Some("vm_55575f236c97ed2e811d"), "{form}");
    }
    assert_eq!(super::machine_id("vm:"), None);
    assert_eq!(super::machine_id("vm:a b"), None);
}
use super::*;

/// The prelude and a step run in a real `sh` against a stand-in `cmux` that logs each
/// `computer-use` call (with the session it runs as) and answers like the real one: a tool's
/// JSON on stdout, a refusal on stderr with exit 1, a screenshot as a PNG file. The display is
/// 1920x1080 points and the Chief's screenshot of it 960 pixels wide; window 0x7 (focused,
/// frontmost) spans 200..1000 x 100..700 and its own screenshot is 400 pixels wide; window 0x1
/// fills the display. `mode` picks a misbehaviour. None when this host has no `python3` (the
/// machine image has it).
fn run_on_stub_desktop(op: &str, arguments: Value, mode: &str) -> Option<(i32, String, String)> {
    if cmux_process::Command::new("python3").arg("-c").arg("").status().is_err() {
        eprintln!("skipped: no python3 on this host");
        return None;
    }
    let dir =
        std::env::temp_dir().join(format!("cloud-computer-{}-{op}-{mode}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    let log = dir.join("calls.log");
    let home = dir.join("home");
    let stub = format!(
        r#"#!/bin/sh
if [ "$1" = computer-use ] && [ "$2" = help ]; then
  [ "{mode}" = old ] && {{ echo 'Usage: cmux computer-use <status|doctor>'; exit 0; }}
  echo '  cmux computer-use call TOOL [--args JSON] [--machine M]'; exit 0
fi
[ "$1 $2 $3 $4" = "--json --session cloud computer-use" ] || {{ echo "unexpected: $*" >&2; exit 2; }}
shift 4
png() {{ python3 -c 'import struct,sys;open(sys.argv[1],"wb").write(b"\x89PNG\r\n\x1a\n"+struct.pack(">I",13)+b"IHDR"+struct.pack(">II",int(sys.argv[2]),int(sys.argv[3])))' "$1" "$2" "$3"; }}
if [ "$1" = screenshot ]; then
  echo "screenshot $4 $5 as $CMUX_COMPUTER_USE_SESSION stays=$CMUX_COMPUTER_USE_CURSOR_STAYS" >> {log}
  if [ "$4" = --window ]; then png "$3" 400 300; echo '{{"width":400,"height":300,"target":"w:0x7"}}'; else png "$3" 960 540; echo '{{"width":960,"height":540,"target":"d:main"}}'; fi
  exit 0
fi
echo "$1 $2 $4 as $CMUX_COMPUTER_USE_SESSION stays=$CMUX_COMPUTER_USE_CURSOR_STAYS" >> {log}
case "{mode}:$2" in
  nowin:list_windows) echo '{{"windows":[{{"window_id":"0x7","focused":true,"on_screen":true,"minimized":false,"frame":{{"x":200.0,"y":100.0,"width":800.0,"height":600.0}}}}]}}' ;;
  *:list_windows) echo '{{"windows":[{{"window_id":"0x7","focused":true,"on_screen":true,"minimized":false,"frame":{{"x":200.0,"y":100.0,"width":800.0,"height":600.0}}}},{{"window_id":"0x1","focused":false,"on_screen":true,"minimized":false,"frame":{{"x":0.0,"y":0.0,"width":1920.0,"height":1080.0}}}}]}}' ;;
  *:list_displays) echo '{{"displays":[{{"id":"screen","main":true,"scale":1.0,"frame":{{"x":0.0,"y":0.0,"width":1920.0,"height":1080.0}}}}]}}' ;;
  *:press_key) echo '{{"ok":false,"error":{{"code":"background_unavailable","message":"no route"}}}}' >&2; exit 1 ;;
  fresh:click) if [ -f {dir}/shot-taken ]; then echo '{{"done":"click"}}'; else touch {dir}/shot-taken; echo '{{"ok":false,"error":{{"code":"invalid_arguments","message":"click with no window_id uses your latest display screenshot; take one first, or pass window_id"}}}}' >&2; exit 1; fi ;;
  crash:click) echo 'thread main panicked' >&2; exit 101 ;;
  *) echo '{{"done":"'"$2"'"}}' ;;
esac
"#,
        log = log.display(),
        dir = dir.display(),
    );
    let bin = dir.join("cmux");
    std::fs::write(&bin, stub).unwrap();
    std::fs::set_permissions(&bin, std::os::unix::fs::PermissionsExt::from_mode(0o755)).unwrap();
    let step = desktop_step(op, arguments.as_object().unwrap()).unwrap();
    // The machine's bin dir and the work user's home become the stand-in's.
    let prelude = DESKTOP_PRELUDE
        .replace("/opt/cmux/current/bin", &dir.display().to_string())
        .replace("/home/cmux", &home.display().to_string());
    let script =
        format!("{prelude}{}", step.script).replace("/home/cmux", &home.display().to_string());
    if mode != "noshot" {
        // The Chief's latest screenshot, 960 pixels wide.
        std::fs::create_dir_all(home.join(".cache/cmux-computer")).unwrap();
        let mut png = b"\x89PNG\r\n\x1a\n\0\0\0\x0dIHDR".to_vec();
        png.extend(960_u32.to_be_bytes());
        png.extend(540_u32.to_be_bytes());
        std::fs::write(home.join(".cache/cmux-computer/screen.png"), png).unwrap();
    }
    let output = cmux_process::Command::new("sh").arg("-c").arg(script).output().unwrap();
    Some((
        output.status.code().unwrap_or(-1),
        std::fs::read_to_string(&log).unwrap_or_default(),
        String::from_utf8_lossy(&output.stderr).into_owned(),
    ))
}

/// The JSON a logged `call TOOL JSON as …` line sent.
fn sent(calls: &str, tool: &str) -> Value {
    let line = calls.lines().find(|line| line.starts_with(&format!("call {tool} "))).expect(calls);
    let json = line.trim_start_matches(&format!("call {tool} "));
    serde_json::from_str(&json[..json.rfind(" as ").unwrap()]).unwrap()
}

/// https://github.com/manaflow-ai/cmux/issues/66185: the Chief drives its Cloud machine with the machine's own cmux Computer Use, as its
/// own session whose cursor stays up between calls.
#[test]
fn every_call_runs_as_the_chiefs_session_with_its_cursor_up() {
    let click = json!({"op": "click", "x": 3, "y": 4});
    let Some((code, calls, stderr)) = run_on_stub_desktop("click", click, "") else { return };
    assert_eq!(code, 0, "{stderr}");
    assert_eq!(
        calls.lines().collect::<Vec<_>>(),
        ["call click {\"button\":\"left\",\"x\":3,\"y\":4} as chief stays=1"],
        "{calls}"
    );
}

#[test]
fn a_drag_or_scroll_lands_on_the_window_under_the_point_in_its_own_pixels() {
    // (150, 100) of the 960-pixel screenshot is (300, 200) on the display: window 0x7, 100 points
    // in, 50 of its 400 screenshot pixels; the end point is kept inside it.
    let drag = json!({"op": "drag", "x": 150, "y": 100, "to_x": 1000, "to_y": 10});
    let Some((code, calls, stderr)) = run_on_stub_desktop("drag", drag, "") else { return };
    assert_eq!(code, 0, "{stderr}");
    assert!(calls.contains("screenshot --window 0x7 as chief"), "{calls}");
    assert_eq!(
        sent(&calls, "drag"),
        json!({"from_x": 50, "from_y": 50, "to_x": 400, "to_y": 0, "window_id": "0x7"})
    );

    // (5, 5) is over no part of 0x7: the full-screen window behind it.
    let scroll = json!({"op": "scroll", "x": 5, "y": 5, "direction": "up", "amount": 4});
    let Some((code, calls, stderr)) = run_on_stub_desktop("scroll", scroll, "") else { return };
    assert_eq!(code, 0, "{stderr}");
    // 0x1's own screenshot (the stand-in's 400 pixels for 1920 points): (10, 10) is (2, 2).
    assert!(calls.contains("screenshot --window 0x1 as chief"), "{calls}");
    assert_eq!(
        sent(&calls, "scroll"),
        json!({"x": 2, "y": 2, "dx": 0, "dy": -4, "window_id": "0x1"})
    );

    let scroll = json!({"op": "scroll", "x": 5, "y": 5, "direction": "down"});
    let Some((code, calls, stderr)) = run_on_stub_desktop("scroll", scroll, "nowin") else {
        return;
    };
    assert_eq!(code, 1, "no window at 5,5: {calls}");
    assert!(stderr.contains("no window at (5, 5)"), "{stderr}");
    assert!(!calls.contains("call scroll"), "nothing scrolled: {calls}");

    let scroll = json!({"op": "scroll", "x": 5, "y": 5, "direction": "down"});
    let Some((code, _, stderr)) = run_on_stub_desktop("scroll", scroll, "noshot") else { return };
    assert_eq!(code, 1);
    assert!(stderr.contains("take a screenshot first"), "{stderr}");
}

#[test]
fn typing_and_keys_go_to_the_focused_window() {
    let typed = json!({"op": "type", "text": "it's $HOME"});
    let Some((code, calls, stderr)) = run_on_stub_desktop("type", typed, "") else { return };
    assert_eq!(code, 0, "{stderr}");
    assert_eq!(sent(&calls, "type_text"), json!({"text": "it's $HOME", "window_id": "0x7"}));
}

#[test]
fn a_click_after_the_workers_session_ended_takes_a_fresh_display_screenshot_first() {
    let click = json!({"op": "click", "x": 3, "y": 4});
    let Some((code, calls, stderr)) = run_on_stub_desktop("click", click, "fresh") else { return };
    assert_eq!(code, 0, "{stderr}");
    let lines = calls.lines().collect::<Vec<_>>();
    assert_eq!(lines.len(), 3, "{calls}");
    assert!(lines[1].starts_with("screenshot ") && !lines[1].contains("--window"), "{calls}");
    assert!(lines[2].starts_with("call click "), "{calls}");
}

#[test]
fn a_refusal_a_crash_or_an_old_machine_fails_the_step() {
    let key = json!({"op": "key", "keys": "Return"});
    let Some((code, _, stderr)) = run_on_stub_desktop("key", key, "") else { return };
    assert_eq!(code, 1);
    assert!(
        stderr.contains("cmux computer-use press_key") && stderr.contains("background_unavailable"),
        "{stderr}"
    );
    let click = json!({"op": "click", "x": 3, "y": 4});
    let Some((code, _, stderr)) = run_on_stub_desktop("click", click, "crash") else { return };
    assert_eq!(code, 1, "{stderr}");
    assert!(stderr.contains("cmux computer-use click"), "{stderr}");
    let click = json!({"op": "click", "x": 3, "y": 4});
    let Some((code, calls, stderr)) = run_on_stub_desktop("click", click, "old") else { return };
    assert_eq!(code, 127, "{stderr}");
    assert!(stderr.contains("too old for computer use"), "{stderr}");
    assert!(calls.is_empty(), "{calls}");
}

#[test]
fn a_screenshot_saves_the_chiefs_look_and_prints_its_size() {
    let shot = json!({"op": "screenshot"});
    let Some((code, calls, stderr)) = run_on_stub_desktop("screenshot", shot, "") else { return };
    assert_eq!(code, 0, "{stderr}");
    let line = calls.lines().next().unwrap_or_default();
    assert!(
        line.starts_with("screenshot ") && !line.contains("--window"),
        "a display one: {calls}"
    );
    assert!(line.ends_with("as chief stays=1"), "{calls}");
}

#[test]
fn move_hovers_and_keys_pass_as_one_chord() {
    let step =
        desktop_step("move", json!({"op": "move", "x": 5, "y": 6}).as_object().unwrap()).unwrap();
    assert_eq!(step.script, r#"cu_shown move_pointer '{"x":5,"y":6}'"#);
    let step =
        desktop_step("key", json!({"op": "key", "keys": "ctrl + L"}).as_object().unwrap()).unwrap();
    assert_eq!(step.script, r#"cu_front press_key '{"keys":"ctrl+L"}'"#);
}

#[test]
fn the_desktop_never_reaches_the_old_driver() {
    for word in ["cmux-cua", "agent-desktop", "cmux-agent-cua.service"] {
        assert!(!DESKTOP_PRELUDE.contains(word), "{word}");
    }
    assert!(DESKTOP_PRELUDE.contains(&format!(
        "--session {} computer-use",
        crate::cli::chat_cd::GUEST_DAEMON_SESSION
    )));
}

#[test]
fn open_url_opens_one_quoted_word_in_chrome() {
    let step = desktop_step(
        "open_url",
        json!({"op": "open_url", "url": "https://a.test/?q=x&y='1'"}).as_object().unwrap(),
    )
    .unwrap();
    assert_eq!(step.script, r#"chief_chrome 'https://a.test/?q=x&y='\''1'\'''"#);
}

#[test]
fn every_description_stays_short() {
    for tool in descriptors() {
        let description = tool["description"].as_str().unwrap();
        assert!(description.len() < 300, "{}: {} chars", tool["name"], description.len());
    }
}
