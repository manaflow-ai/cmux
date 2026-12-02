use super::*;

fn theme() -> Theme {
    Theme {
        background: "#1E1E2E".into(),
        foreground: "#cdd6f4".into(),
        palette: (0..16).map(|n| format!("#{n:02x}{n:02x}{n:02x}")).collect(),
        selection_background: Some("#585b70".into()),
        selection_foreground: None,
        cursor: Some("bogus".into()),
        accent: "magenta".into(),
        accent_color: None,
        background_opacity: 0.9,
        background_blur: 20,
    }
}

#[test]
fn sanitize_keeps_the_macs_blur_and_drops_an_impossible_one() {
    assert_eq!(sanitize(theme()).unwrap().background_blur, 20);
    for glass in [-1, -2, 0, MAX_BLUR] {
        let mut t = theme();
        t.background_blur = glass;
        assert_eq!(sanitize(t).unwrap().background_blur, glass);
    }
    for bad in [-3, MAX_BLUR + 1, i32::MIN] {
        let mut t = theme();
        t.background_blur = bad;
        assert_eq!(sanitize(t).unwrap().background_blur, 0);
    }
    // A Mac that predates it sends none: 0.
    let old: Theme = serde_json::from_value(serde_json::json!({
        "background": "#000000", "foreground": "#ffffff", "palette": vec!["#000000"; 8]
    }))
    .unwrap();
    assert_eq!(old.background_blur, 0);
}

#[test]
fn a_frame_is_named_by_a_short_stable_hash() {
    let id = frame_identity(b"{\"theme\":1}");
    assert_eq!(id.len(), 12);
    assert!(id.bytes().all(|b| b.is_ascii_hexdigit()));
    assert_eq!(id, frame_identity(b"{\"theme\":1}"));
    assert_ne!(id, frame_identity(b"{\"theme\":2}"));
}

#[test]
fn sanitize_keeps_a_good_theme_and_normalizes_it() {
    let clean = sanitize(theme()).unwrap();
    assert_eq!(clean.background, "#1e1e2e");
    assert_eq!(clean.palette.len(), 16);
    assert_eq!(clean.selection_background.as_deref(), Some("#585b70"));
    // A malformed optional color is dropped, not the theme.
    assert_eq!(clean.cursor, None);
    assert_eq!(clean.accent, "magenta");
}

#[test]
fn sanitize_refuses_what_the_phone_cannot_derive_from() {
    let mut bad = theme();
    bad.background = "red".into();
    assert!(sanitize(bad).is_none());
    let mut short = theme();
    short.palette.truncate(5);
    assert!(sanitize(short).is_none());
    let mut long = theme();
    long.palette.extend((0..240).map(|_| "#000000".to_owned()));
    assert_eq!(sanitize(long).unwrap().palette.len(), 16);
    let mut odd = theme();
    odd.accent = "chartreuse".into();
    assert_eq!(sanitize(odd).unwrap().accent, "neutral");
    let mut over = theme();
    over.background_opacity = 4.0;
    assert_eq!(sanitize(over).unwrap().background_opacity, 1.0);
}

#[test]
fn the_control_line_parses_with_defaults() {
    let line = r##"{"theme":{"background":"#000000","foreground":"#ffffff","palette":["#000000","#111111","#222222","#333333","#444444","#555555","#666666","#777777"]},"wallpaper":{"path":"/tmp/w.jpg","tint_opacity":0.6}}"##;
    let parsed: FromApp = serde_json::from_str(line).unwrap();
    assert_eq!(parsed.theme.accent, "neutral");
    assert_eq!(parsed.theme.background_opacity, 1.0);
    assert_eq!(parsed.wallpaper.unwrap().tint_opacity, 0.6);
}

#[tokio::test]
async fn a_wallpaper_is_read_once_named_by_content_and_bounded() {
    let dir = tempfile::tempdir().unwrap();
    let jpeg = dir.path().join("w.jpg");
    let mut bytes = vec![0xFF, 0xD8, 0xFF, 0xE0];
    bytes.extend(std::iter::repeat_n(7u8, 200_000));
    std::fs::write(&jpeg, &bytes).unwrap();
    let file = WallpaperFile { path: jpeg.to_string_lossy().into_owned(), tint_opacity: 0.62 };
    let (info, served) = read_wallpaper(&file).await.unwrap();
    assert_eq!(info.bytes, bytes.len() as u64);
    assert_eq!(info.id.len(), 64);
    assert_eq!(served.as_ref(), bytes.as_slice());
    // Not a picture, a relative path, or a missing file: nothing is served.
    let text = dir.path().join("w.txt");
    std::fs::write(&text, b"hello").unwrap();
    assert!(
        read_wallpaper(&WallpaperFile { path: text.to_string_lossy().into_owned(), tint_opacity: 0.0 })
            .await
            .is_none()
    );
    assert!(read_wallpaper(&WallpaperFile { path: "w.jpg".into(), tint_opacity: 0.0 }).await.is_none());
    assert!(
        read_wallpaper(&WallpaperFile { path: "/nonexistent/w.jpg".into(), tint_opacity: 0.0 })
            .await
            .is_none()
    );
}

#[test]
fn only_the_current_wallpaper_is_served() {
    let info = WallpaperInfo { id: "abc".into(), bytes: 3, tint_opacity: 0.5 };
    let current = Current {
        theme: sanitize(theme()).unwrap(),
        wallpaper: Some((info, Bytes::from_static(b"\xFF\xD8\xFF"))),
        terminal: None,
        look: None,
    };
    assert_eq!(wallpaper_bytes(Some(&current), "abc").unwrap().as_ref(), b"\xFF\xD8\xFF");
    assert_eq!(wallpaper_bytes(Some(&current), "old").unwrap_err().code, "stale");
    assert_eq!(wallpaper_bytes(None, "abc").unwrap_err().code, "not_found");
    let message = current.message();
    assert_eq!(message["wallpaper"]["id"], "abc");
    assert_eq!(message["theme"]["background"], "#1e1e2e");
    // The path the app wrote never reaches a phone.
    assert!(!message.to_string().contains("path"));
}

#[tokio::test]
async fn phones_hear_an_appearance_only_when_it_changes() {
    let mut current = subscribe();
    let first = Current { theme: sanitize(theme()).unwrap(), wallpaper: None, terminal: None, look: None };
    publish(first.clone());
    assert!(current.has_changed().unwrap());
    current.mark_unchanged();
    publish(first);
    assert!(!current.has_changed().unwrap());
    // A bad theme from the app leaves the last good one in place.
    let mut bad = theme();
    bad.foreground = "#12".into();
    set(FromApp { theme: bad, wallpaper: None, terminal: None, look: None }).await;
    assert!(!current.has_changed().unwrap());
    assert_eq!(current.borrow().as_ref().unwrap().theme.background, "#1e1e2e");
}

#[test]
fn terminal_lines_keep_only_the_theme_keys_with_plain_values() {
    let lines: Vec<String> = [
        "background = #2B0B3F",
        "foreground = #f9e79f",
        "palette = 0=#3d1458",
        "palette = 255=#eeeeee",
        "cursor-color = cell-foreground",
        "cursor-text =",
        "bold-color = bright",
        "minimum-contrast = 1.2",
        "palette-generate = true",
        "window-colorspace = display-p3",
        "background-cells-opacity = 0.4",
        "background-cells-neutral-fade = 0.5",
        "background-cells-opacity =",
        // Not a theme key: a phone never runs the Mac's command or loads its files.
        "command = /bin/sh -c 'curl x'",
        "config-file = /etc/passwd",
        "keybind = cmd+k=text:rm -rf ~",
        // A theme key with a value Ghostty would read as something else.
        "background = #000000\nkeybind = a=text:x",
        "foreground = $(whoami)",
        "no equals sign",
    ]
    .iter()
    .map(|s| s.to_string())
    .collect();
    let kept = sanitize_terminal(lines).unwrap();
    assert_eq!(
        kept,
        vec![
            "background = #2B0B3F",
            "foreground = #f9e79f",
            "palette = 0=#3d1458",
            "palette = 255=#eeeeee",
            "cursor-color = cell-foreground",
            "cursor-text =",
            "bold-color = bright",
            "minimum-contrast = 1.2",
            "palette-generate = true",
            "window-colorspace = display-p3",
            "background-cells-opacity = 0.4",
            "background-cells-neutral-fade = 0.5",
            "background-cells-opacity =",
        ]
    );
}

#[test]
fn terminal_lines_need_a_background_and_a_foreground_and_are_bounded() {
    assert!(sanitize_terminal(vec!["palette = 0=#000000".into()]).is_none());
    let mut many: Vec<String> = vec!["background = #000000".into(), "foreground = #ffffff".into()];
    many.extend((0..1000).map(|n| format!("palette = {}=#000000", n % 256)));
    assert_eq!(sanitize_terminal(many).unwrap().len(), MAX_TERMINAL_LINES);
    let long = format!("background = #{}", "a".repeat(MAX_TERMINAL_VALUE + 1));
    assert!(sanitize_terminal(vec![long, "foreground = #ffffff".into()]).is_none());
}

#[test]
fn the_terminal_theme_rides_the_appearance_message() {
    let line = r##"{"theme":{"background":"#000000","foreground":"#ffffff","palette":["#000000","#111111","#222222","#333333","#444444","#555555","#666666","#777777"]},"terminal":["background = #2b0b3f","foreground = #f9e79f","command = x"]}"##;
    let parsed: FromApp = serde_json::from_str(line).unwrap();
    let terminal = parsed.terminal.and_then(sanitize_terminal);
    let current = Current { theme: sanitize(parsed.theme).unwrap(), wallpaper: None, terminal, look: None };
    let message = current.message();
    assert_eq!(message["terminal"], serde_json::json!(["background = #2b0b3f", "foreground = #f9e79f"]));
    // An app that sends no terminal theme: the message has no `terminal` key.
    let older = Current { terminal: None, ..current };
    assert!(older.message().get("terminal").is_none());
}

const LINE_HEAD: &str = r##"{"theme":{"background":"#000000","foreground":"#ffffff","palette":["#000000","#111111","#222222","#333333","#444444","#555555","#666666","#777777"]}"##;

fn current_of(line: &str) -> Current {
    let parsed: FromApp = serde_json::from_str(line).unwrap();
    let look = parsed.look.as_ref().and_then(sanitize_look);
    Current { theme: sanitize(parsed.theme).unwrap(), wallpaper: None, terminal: None, look }
}

#[test]
fn appearance_look_fields_are_served_as_the_app_sent_them() {
    let line = format!(
        r##"{LINE_HEAD},"look":{{"chrome_style":"two-tone","hue":0.25,"saturation":1.5,"glass_transparency":0.4,"sidebar_surface":"separate","terminal_font":{{"family":" JetBrains Mono ","size":13}},"chat":{{"sent":"#0A84FF","sent_text":"#ffffff","received":"#3a3a3c","received_text":"#FFFFFF"}},"groups":{{"palette":"gradient","gradient":"twoTone"}}}}}}"##
    );
    let message = current_of(&line).message();
    assert_eq!(
        message["look"],
        serde_json::json!({
            "chrome_style": "two-tone",
            "hue": 0.25,
            "saturation": 1.5,
            "glass_transparency": 0.4,
            "sidebar_surface": "separate",
            "terminal_font": {"family": "JetBrains Mono", "size": 13.0},
            "chat": {"sent": "#0a84ff", "sent_text": "#ffffff", "received": "#3a3a3c", "received_text": "#ffffff"},
            "groups": {"palette": "gradient", "gradient": "twoTone"},
        })
    );
    // Every bound is inclusive.
    let edges = serde_json::json!({"hue": 1.0, "saturation": 0.0, "glass_transparency": 1.0,
        "terminal_font": {"size": 96}});
    let edges = sanitize_look(&edges).unwrap();
    assert_eq!((edges.hue, edges.saturation, edges.glass_transparency), (Some(1.0), Some(0.0), Some(1.0)));
    assert_eq!(edges.terminal_font.unwrap().size, Some(96.0));
}

#[test]
fn appearance_look_drops_each_invalid_field_alone() {
    let line = format!(
        r##"{LINE_HEAD},"look":{{"chrome_style":"chartreuse","hue":1.5,"saturation":"1","glass_transparency":-0.1,"sidebar_surface":"separate","terminal_font":{{"family":"Evil\nfont-family = x","size":200}},"chat":{{"sent":"blue","sent_text":"#12345","received":"#1a2b3c80","received_text":"#a1b2c3"}},"groups":{{"palette":"rainbow","gradient":"aurora"}}}}}}"##
    );
    let current = current_of(&line);
    // The theme still serves.
    assert_eq!(current.theme.background, "#000000");
    let message = current.message();
    assert_eq!(
        message["look"],
        serde_json::json!({
            "sidebar_surface": "separate",
            "chat": {"received_text": "#a1b2c3"},
            "groups": {"gradient": "aurora"},
        })
    );
    // A family with a quote, a hash or an equals sign, an empty one, or one too long.
    for family in ["Mono\"", "Mono #1", "a=b", "   ", "m".repeat(MAX_FONT_FAMILY + 1).as_str()] {
        assert!(
            sanitize_look(&serde_json::json!({"terminal_font": {"family": family}})).is_none(),
            "{family}"
        );
    }
    assert!(sanitize_look(&serde_json::json!({"terminal_font": {"size": 3.9}})).is_none());
    // Nothing valid at all, or not an object: no `look`.
    assert!(sanitize_look(&serde_json::json!({"chrome_style": 3, "chat": {"sent": "red"}})).is_none());
    assert!(sanitize_look(&serde_json::json!("two-tone")).is_none());
    let none_valid = current_of(&format!(r##"{LINE_HEAD},"look":{{"hue":"x"}}}}"##));
    assert!(none_valid.message().get("look").is_none());
}

#[test]
fn appearance_without_look_is_the_message_from_before_it() {
    let older = current_of(&format!("{LINE_HEAD}}}"));
    assert_eq!(older.look, None);
    // What `message` built before `look` existed, byte for byte, apart from the `chat` this
    // theme (not Ghostty's own colors) adds.
    let without_chat = |current: &Current| {
        let mut message = current.message();
        message.as_object_mut().unwrap().remove("chat");
        message.to_string()
    };
    let before = serde_json::json!({"theme": older.theme, "wallpaper": Option::<WallpaperInfo>::None});
    assert_eq!(without_chat(&older), before.to_string());
    assert_eq!(
        without_chat(&older),
        r##"{"theme":{"accent":"neutral","background":"#000000","background_opacity":1.0,"foreground":"#ffffff","palette":["#000000","#111111","#222222","#333333","#444444","#555555","#666666","#777777"]},"wallpaper":null}"##
    );
    // An empty `look` from the app is the same message.
    let empty = current_of(&format!(r##"{LINE_HEAD},"look":{{}}}}"##));
    assert_eq!(empty.message().to_string(), older.message().to_string());
}

const GHOSTTY_DEFAULT_LINE: &str = r##"{"theme":{"background":"#282C34","foreground":"#FFFFFF","palette":["#1d1f21","#cc6666","#b5bd68","#f0c674","#81a2be","#b294bb","#8abeb7","#c5c8c6"]}"##;

fn wallpaper_info(tint_opacity: f64) -> WallpaperInfo {
    WallpaperInfo { id: "ab".repeat(32), bytes: 42, tint_opacity }
}

/// A Mac at its defaults (Ghostty's own colors, no picture, no bubble colors) sends no
/// `chat`: the phone keeps its stock chat, the message is the one from before `chat`.
#[test]
fn a_mac_at_its_defaults_sends_no_chat_look() {
    let current = current_of(&format!("{GHOSTTY_DEFAULT_LINE}}}"));
    assert_eq!(current.chat(), None);
    assert!(current.message().get("chat").is_none());
    // Look fields other than the bubble colors (window style, fonts) are no chat look either.
    let styled = current_of(&format!(
        r##"{GHOSTTY_DEFAULT_LINE},"look":{{"chrome_style":"two-tone","terminal_font":{{"size":13}}}}}}"##
    ));
    assert_eq!(styled.chat(), None);
}

/// A theme the person chose: the chat takes its colors, opaque (no picture).
#[test]
fn a_chosen_theme_is_the_chats_ground() {
    let current = current_of(&format!("{LINE_HEAD}}}"));
    assert_eq!(
        current.message()["chat"],
        serde_json::json!({"background": "#000000", "foreground": "#ffffff", "background_opacity": 1.0})
    );
    let mocha = Current { theme: sanitize(theme()).unwrap(), wallpaper: None, terminal: None, look: None };
    let chat = mocha.chat().unwrap();
    assert_eq!((chat.background.as_str(), chat.foreground.as_str()), ("#1e1e2e", "#cdd6f4"));
}

/// A picture on the Mac, even under Ghostty's own colors: the chat shows it under the theme's
/// color at the window's tint, as the Mac's window does.
#[test]
fn a_wallpaper_shows_behind_the_chat_under_the_windows_tint() {
    let mut current = current_of(&format!("{GHOSTTY_DEFAULT_LINE}}}"));
    current.wallpaper = Some((wallpaper_info(0.35), Bytes::from_static(b"\xFF\xD8\xFF")));
    let chat = current.chat().unwrap();
    assert_eq!(chat.background, "#282c34");
    assert_eq!(chat.background_opacity, 0.35);
    assert_eq!(chat.wallpaper.as_deref(), Some("ab".repeat(32).as_str()));
    assert_eq!(current.message()["chat"]["wallpaper"], current.message()["wallpaper"]["id"]);
}

/// Bubble colors picked on the Mac ride the chat look, even under Ghostty's own colors.
#[test]
fn picked_bubble_colors_ride_the_chat_look() {
    let current = current_of(&format!(
        r##"{GHOSTTY_DEFAULT_LINE},"look":{{"chat":{{"sent":"#0A84FF","sent_text":"#ffffff"}}}}}}"##
    ));
    let chat = current.chat().unwrap();
    assert_eq!(chat.background_opacity, 1.0);
    assert_eq!(chat.wallpaper, None);
    assert_eq!(
        current.message()["chat"]["bubbles"],
        serde_json::json!({"sent": "#0a84ff", "sent_text": "#ffffff"})
    );
}
