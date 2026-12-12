use super::*;

fn facts(json: &str) -> PageColorFacts {
    serde_json::from_str(json).expect("facts parse")
}

fn near(a: Rgb, b: Rgb) -> bool {
    let d = |x: u8, y: u8| x.abs_diff(y) <= 1;
    d(a.0, b.0) && d(a.1, b.1) && d(a.2, b.2)
}

#[test]
fn an_opaque_html_background_is_the_page_color() {
    let f = facts(
        r#"{"html":[13,17,23,1],"html_image":false,"body":[255,255,255,1],"theme":null,"dark":false}"#,
    );
    assert_eq!(resolve(&f), Rgb(13, 17, 23), "html wins over body");
}

#[test]
fn a_transparent_html_takes_the_body_background() {
    let f = facts(
        r#"{"html":[0,0,0,0],"html_image":false,"body":[250,240,230,1],"theme":[255,0,0,1],"dark":false}"#,
    );
    assert_eq!(
        resolve(&f),
        Rgb(250, 240, 230),
        "body propagates to the canvas, before theme-color"
    );
}

#[test]
fn an_html_background_image_keeps_the_body_color_off_the_canvas() {
    let f = facts(
        r#"{"html":[0,0,0,0],"html_image":true,"body":[20,20,20,1],"theme":null,"dark":false}"#,
    );
    assert_eq!(
        resolve(&f),
        Rgb(255, 255, 255),
        "no propagation: the canvas shows the scheme color"
    );
}

#[test]
fn a_page_with_no_canvas_color_takes_its_theme_color() {
    let f = facts(
        r#"{"html":[0,0,0,0],"html_image":false,"body":[0,0,0,0],"theme":[30,35,39,1],"dark":false}"#,
    );
    assert_eq!(resolve(&f), Rgb(30, 35, 39));
    // theme-color's alpha is ignored, as browsers ignore it.
    let f =
        facts(r#"{"html":null,"html_image":false,"body":null,"theme":[30,35,39,0.2],"dark":true}"#);
    assert_eq!(resolve(&f), Rgb(30, 35, 39));
}

#[test]
fn a_page_with_no_color_at_all_takes_its_schemes_canvas_color() {
    let light = facts(
        r#"{"html":[0,0,0,0],"html_image":false,"body":[0,0,0,0],"theme":null,"dark":false}"#,
    );
    assert_eq!(resolve(&light), Rgb(255, 255, 255));
    let dark =
        facts(r#"{"html":[0,0,0,0],"html_image":false,"body":[0,0,0,0],"theme":null,"dark":true}"#);
    assert_eq!(resolve(&dark), Rgb(0x12, 0x12, 0x12));
    // Before <body> exists (an early report): html alone.
    let early =
        facts(r#"{"html":[0,0,0,0],"html_image":false,"body":null,"theme":null,"dark":true}"#);
    assert_eq!(resolve(&early), Rgb(0x12, 0x12, 0x12));
}

#[test]
fn a_translucent_background_is_blended_over_the_schemes_canvas_color() {
    let f =
        facts(r#"{"html":[0,0,0,0.5],"html_image":false,"body":null,"theme":null,"dark":false}"#);
    assert!(near(resolve(&f), Rgb(128, 128, 128)), "{:?}", resolve(&f));
    let f = facts(
        r#"{"html":[0,0,0,0],"html_image":false,"body":[255,255,255,0.25],"theme":null,"dark":true}"#,
    );
    // 0.25 * 255 + 0.75 * 18 = 77.25
    assert!(near(resolve(&f), Rgb(77, 77, 77)), "{:?}", resolve(&f));
}

#[test]
fn background_formats_lowercase_hex_and_refuses_what_does_not_parse() {
    assert_eq!(
        background(
            r#"{"html":[171,205,239,1],"html_image":false,"body":null,"theme":null,"dark":false}"#
        ),
        Some("#abcdef".to_string())
    );
    assert_eq!(background("null"), None, "a page script that failed");
    assert_eq!(background("not json"), None);
    assert_eq!(background(r#"{"html":"red"}"#), None);
    // Out-of-range numbers clamp.
    assert_eq!(
        background(
            r#"{"html":[300,-4,128.4,7],"html_image":false,"body":null,"theme":null,"dark":false}"#
        ),
        Some("#ff0080".to_string())
    );
}
