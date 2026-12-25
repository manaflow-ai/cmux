//! Screenshots the CLI writes to `--out`: a browser page's and a helper pane's.

use base64::Engine as _;
use base64::engine::general_purpose::STANDARD as BASE64;
use serde_json::json;

use super::super::{AppCommand, parse, run};
use super::{args, fake_app, global_for};

// `cmux browser … screenshot`: the PNG lands at --out whether the app sends it
// inline or only as its own file, --out naming that file leaves it whole, and
// bad image data fails.
#[test]
fn a_screenshot_is_written_to_out_and_bad_image_data_fails() {
    let png = [0x89, b'P', b'N', b'G', 0, 1];
    let response = json!({ "id": 1, "ok": true, "result": {
        "tab": "tab_01ab", "png_base64": BASE64.encode(png), "width": 1, "height": 1 } });
    let (socket, app) = fake_app(vec![response]);
    let dir = std::env::temp_dir()
        .join(format!("cmux-shot-{}", super::super::super::command::random_prefixed("t").unwrap()));
    let out = dir.join("nested").join("shot.png");
    let command = parse(&args(&[
        "browser",
        "page",
        "screenshot",
        "--selector",
        "#hero",
        "--out",
        out.to_str().unwrap(),
    ]))
    .unwrap()
    .unwrap();
    assert_eq!(run(&global_for(&socket), command), 0);
    assert_eq!(std::fs::read(&out).unwrap(), png);
    let connections = app.join().unwrap();
    assert_eq!(connections[0][0]["method"], "browser.page.screenshot");
    assert_eq!(connections[0][0]["params"]["selector"], "#hero");

    // A large PNG comes only as the app's file, which --out copies.
    let saved = dir.join("app.png");
    std::fs::create_dir_all(&dir).unwrap();
    std::fs::write(&saved, png).unwrap();
    let response = json!({ "id": 1, "ok": true, "result": {
        "tab": "tab_01ab", "path": saved.to_str().unwrap(), "width": 1, "height": 1 } });
    let (socket, app) = fake_app(vec![response.clone()]);
    let copy = dir.join("copy.png");
    let command =
        AppCommand::Screenshot { params: json!({}), out: Some(copy.to_str().unwrap().to_owned()) };
    assert_eq!(run(&global_for(&socket), command), 0);
    assert_eq!(std::fs::read(&copy).unwrap(), png);
    app.join().unwrap();

    // --out naming the app's own file leaves it whole.
    let (socket, app) = fake_app(vec![response]);
    let command =
        AppCommand::Screenshot { params: json!({}), out: Some(saved.to_str().unwrap().to_owned()) };
    assert_eq!(run(&global_for(&socket), command), 0);
    assert_eq!(std::fs::read(&saved).unwrap(), png);
    app.join().unwrap();
    let _ = std::fs::remove_dir_all(&dir);

    let broken = json!({ "id": 1, "ok": true, "result": { "png_base64": "not base64!" } });
    let (socket, app) = fake_app(vec![broken]);
    let command = AppCommand::Screenshot { params: json!({}), out: Some("-".into()) };
    assert_eq!(run(&global_for(&socket), command), 3);
    app.join().unwrap();
    assert!(
        parse(&args(&["browser", "page", "screenshot", "--selector", "#a", "--full-page"]))
            .is_err()
    );
}

/// `cmux helper shot`: the PNG the app sends lands where `--out` says, byte for byte; an app
/// error (a caller outside cmux, a helper that sent no picture) fails the command with its code
/// and writes nothing.
#[test]
fn a_helper_shot_is_written_to_out_and_a_refusal_writes_nothing() {
    let png = [0x89, b'P', b'N', b'G', 0, 2];
    let response = json!({ "id": 1, "ok": true, "result": {
        "tab": "rl_1", "png_base64": BASE64.encode(png), "width": 2, "height": 1, "size": [1, 0.5] } });
    let (socket, app) = fake_app(vec![response]);
    let dir = std::env::temp_dir().join(format!(
        "cmux-helper-shot-{}",
        super::super::super::command::random_prefixed("t").unwrap()
    ));
    let out = dir.join("pane.png");
    let command =
        parse(&args(&["helper", "shot", "rl_1", "--out", out.to_str().unwrap()])).unwrap().unwrap();
    assert_eq!(run(&global_for(&socket), command), 0);
    assert_eq!(std::fs::read(&out).unwrap(), png);
    let connections = app.join().unwrap();
    assert_eq!(connections[0][0]["method"], "remoteLayer.shot");
    assert_eq!(connections[0][0]["params"]["tab"], "rl_1");

    let refused = json!({ "id": 1, "ok": false, "error": { "code": "outside_cmux",
        "message": "cmux shows a pane's picture only to programs started inside cmux: run `cmux helper shot` from a cmux terminal" } });
    let (socket, app) = fake_app(vec![refused]);
    let other = dir.join("other.png");
    let command = parse(&args(&["helper", "shot", "rl_1", "--out", other.to_str().unwrap()]))
        .unwrap()
        .unwrap();
    assert_ne!(run(&global_for(&socket), command), 0);
    assert!(!other.exists(), "a refusal writes no file");
    app.join().unwrap();
    let _ = std::fs::remove_dir_all(&dir);
}
