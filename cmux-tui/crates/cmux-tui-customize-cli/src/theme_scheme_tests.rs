use super::*;

fn args(words: &[&str]) -> Vec<String> {
    words.iter().map(|w| (*w).to_owned()).collect()
}

#[test]
fn parses_each_verb() {
    assert_eq!(
        parse(&args(&["import", "x.yaml", "--name", "Mine", "--replace"])).unwrap(),
        Request::Import {
            file: "x.yaml".into(),
            name: Some("Mine".into()),
            from: None,
            replace: true
        }
    );
    assert_eq!(
        parse(&args(&["export", "Nord", "--format", "iterm2"])).unwrap(),
        Request::Export { name: "Nord".into(), format: SchemeFormat::Iterm2, output: None }
    );
    assert_eq!(
        parse(&args(&["export", "Nord"])).unwrap(),
        Request::Export { name: "Nord".into(), format: SchemeFormat::Base16, output: None }
    );
    assert!(matches!(
        parse(&args(&["from-image", "w.png", "--appearance", "light"])).unwrap(),
        Request::FromImage {
            appearance: Some(Appearance::Light),
            format: SchemeFormat::Ghostty,
            ..
        }
    ));
    assert!(parse(&args(&["convert", "x.yaml"])).is_err(), "convert needs --to");
    assert!(parse(&args(&["export", "Nord", "--format", "png"])).is_err());
    assert!(parse(&args(&["import"])).is_err());
    assert!(parse(&args(&["nope"])).is_err());
}

#[test]
fn a_vscode_theme_imports_as_a_scheme_not_a_cmux_theme_file() {
    assert_eq!(
        parse(&args(&["convert", "t.json", "--from", "vscode", "--to", "ghostty"])).unwrap(),
        Request::Convert {
            file: "t.json".into(),
            from: Some(SchemeFormat::VsCode),
            to: SchemeFormat::Ghostty,
            output: None
        }
    );
    assert!(USAGE.contains("VS Code"));
    let dir = tempfile::tempdir().unwrap();
    // `name` and `colors` are a cmux theme file's keys too: the dotted
    // VS Code color keys send it to the scheme importer.
    let vscode = dir.path().join("harbor.json");
    std::fs::write(
        &vscode,
        "// comment\n{\"name\": \"Harbor\", \"colors\": {\"editor.background\": \"#101010\",},}\n",
    )
    .unwrap();
    let file = vscode.to_string_lossy().into_owned();
    assert!(theme_file_request(&args(&["import", &file])).is_none());
    let Request::Import { file, from, .. } = parse(&args(&["import", &file])).unwrap() else {
        panic!("not an import");
    };
    assert_eq!(from, None);
    let scheme = read_scheme(&file, None).unwrap();
    assert_eq!(scheme.background.to_hex(), 0x101010);
    assert_eq!(default_name(&scheme, &file), "Harbor");
}

#[test]
fn an_imported_file_is_named_by_its_scheme_then_its_file() {
    let mut scheme = Scheme::from_theme_input(&cmux_theme_tokens::ThemeInput::GHOSTTY_DEFAULT);
    assert_eq!(default_name(&scheme, Path::new("/x/tokyo-night.yaml")), "tokyo-night");
    assert_eq!(default_name(&scheme, Path::new("/x/Nord")), "Nord");
    scheme.name = Some("Tokyo Night".into());
    assert_eq!(default_name(&scheme, Path::new("/x/tokyo-night.yaml")), "Tokyo Night");
}

#[test]
fn a_png_decodes_to_rgb() {
    let mut bytes = Vec::new();
    {
        let mut encoder = png::Encoder::new(&mut bytes, 2, 1);
        encoder.set_color(png::ColorType::Rgb);
        encoder.set_depth(png::BitDepth::Eight);
        let mut writer = encoder.write_header().unwrap();
        writer.write_image_data(&[1, 2, 3, 4, 5, 6]).unwrap();
    }
    assert_eq!(decode_png(&bytes).unwrap(), (2, 1, 3, vec![1, 2, 3, 4, 5, 6]));
}

#[test]
fn new_parses_two_colors() {
    assert!(matches!(
        parse(&args(&["new", "--canvas", "#101418", "--accent", "7aa2f7", "--name", "t"])).unwrap(),
        Request::New { appearance: None, format: SchemeFormat::Ghostty, .. }
    ));
    assert!(parse(&args(&["new", "--canvas", "#101418"])).is_err(), "needs --accent");
    assert!(parse(&args(&["new", "--accent", "#fff"])).is_err(), "needs --canvas");
    assert!(parse(&args(&["new", "--canvas", "nope", "--accent", "#fff"])).is_err());
}

#[test]
fn new_writes_a_readable_theme_file() {
    let dir = std::env::temp_dir().join(format!("cmux-theme-new-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    for (canvas, appearance) in [("#101418", "dark"), ("#fafafa", "light")] {
        let out = dir.join(format!("{appearance}.conf"));
        let request = parse(&args(&[
            "new",
            "--canvas",
            canvas,
            "--accent",
            "#7aa2f7",
            "--output",
            out.to_str().unwrap(),
        ]))
        .unwrap();
        let global = GlobalArgs::default();
        assert_eq!(run(&global, request), 0);
        let text = std::fs::read_to_string(&out).unwrap();
        let scheme = Scheme::parse(&text, "t", Some(SchemeFormat::Ghostty)).unwrap();
        assert_eq!(scheme.palette.len(), 16);
        assert!(scheme.foreground.contrast(scheme.background) >= 4.5, "{text}");
        assert!(scheme.accent.is_some() && scheme.selection_background.is_some(), "{text}");
    }
    std::fs::remove_dir_all(&dir).ok();
}

#[test]
fn decode_png_expands_grayscale_and_grayscale_alpha_with_exact_parity() {
    // 1-channel Grayscale (13x5 -> tests both 4-pixel chunks and remainder)
    let mut g_png = Vec::new();
    let g_raw: Vec<u8> = (0..(13 * 5)).map(|i| (i * 7) as u8).collect();
    {
        let mut enc = png::Encoder::new(&mut g_png, 13, 5);
        enc.set_color(png::ColorType::Grayscale);
        enc.set_depth(png::BitDepth::Eight);
        enc.write_header().unwrap().write_image_data(&g_raw).unwrap();
    }
    let (w, h, ch, data) = decode_png(&g_png).unwrap();
    assert_eq!((w, h, ch), (13, 5, 3));
    let expected_g: Vec<u8> = g_raw.iter().flat_map(|&g| [g, g, g]).collect();
    assert_eq!(data, expected_g);

    // 2-channel GrayscaleAlpha (13x5 -> tests both 4-pixel 8-byte chunks and remainder)
    let mut ga_png = Vec::new();
    let ga_raw: Vec<u8> = (0..(13 * 5 * 2)).map(|i| (i * 11) as u8).collect();
    {
        let mut enc = png::Encoder::new(&mut ga_png, 13, 5);
        enc.set_color(png::ColorType::GrayscaleAlpha);
        enc.set_depth(png::BitDepth::Eight);
        enc.write_header().unwrap().write_image_data(&ga_raw).unwrap();
    }
    let (w, h, ch, data) = decode_png(&ga_png).unwrap();
    assert_eq!((w, h, ch), (13, 5, 4));
    let expected_ga: Vec<u8> =
        ga_raw.chunks_exact(2).flat_map(|p| [p[0], p[0], p[0], p[1]]).collect();
    assert_eq!(data, expected_ga);
}
