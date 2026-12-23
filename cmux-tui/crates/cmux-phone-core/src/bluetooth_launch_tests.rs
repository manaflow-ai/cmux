use super::*;
use crate::bluetooth_hid::plan;
use crate::bluetooth_hid::{COMMAND, POINTER_MAX, keyboard};
use crate::keyboard_layout::Layout;

const SCREEN: (f64, f64) = (430.0, 932.0);

fn has_key(stage: &Stage, modifiers: u8, usage: u8) -> bool {
    stage.steps.iter().any(|step| step.report == keyboard(modifiers, &[usage]))
}

/// The keys `stage` types, as text (letters, digits and a few signs; shift reports upper case).
fn typed(stage: &Stage) -> String {
    let mut text = String::new();
    for step in &stage.steps {
        let report = &step.report;
        if report.len() != 10 || report[1] != bluetooth_hid::KEYBOARD_REPORT {
            continue;
        }
        let (shift, usage) = (report[2] & 0x02 != 0, report[4]);
        let ch = match usage {
            0x04..=0x1D => char::from(b'a' + (usage - 0x04)),
            0x1E..=0x26 => char::from(b'1' + (usage - 0x1E)),
            0x27 => '0',
            0x37 => '.',
            0x38 => '/',
            0x2C => ' ',
            0x33 if shift => ':',
            _ => continue,
        };
        text.push(if shift { ch.to_ascii_uppercase() } else { ch });
    }
    text
}

#[test]
fn launch_goes_home_opens_search_clears_types_the_name_and_returns() {
    let stages =
        launch("com.apple.Preferences", SCREEN, PointerMode::default(), Layout::Us).unwrap();
    assert_eq!(stages.len(), 5);
    // Home: the home gesture, then the Home screen settles.
    let home = plan(
        &HidInput::Button { button: "home".into() },
        SCREEN,
        PointerMode::default(),
        Layout::Us,
    );
    assert_eq!(stages[0].steps, home.unwrap());
    assert_eq!(stages[0].after_ms, HOME_SETTLE_MS);
    // Escape closes a Spotlight that came back.
    assert!(has_key(&stages[1], 0, 0x29));
    // The Search pill: centred, 160 points above the bottom edge.
    let press = stages[2].steps.iter().find(|step| step.report[2] == 1).expect("a press");
    let x = u16::from_le_bytes([press.report[6], press.report[7]]);
    let y = u16::from_le_bytes([press.report[8], press.report[9]]);
    assert_eq!(x, (f64::from(POINTER_MAX) * 0.5).round() as u16);
    assert_eq!(y, (f64::from(POINTER_MAX) * (772.0 / 932.0)).round() as u16);
    // Command-A, Delete, the name; then the results catch up before Return.
    assert!(has_key(&stages[3], COMMAND, 0x04));
    assert!(has_key(&stages[3], 0, 0x2A));
    assert_eq!(typed(&stages[3]), "aSettings");
    assert_eq!(stages[3].after_ms, RESULTS_SETTLE_MS);
    assert!(has_key(&stages[4], 0, 0x28));
}

#[test]
fn every_stage_fits_one_helper_write() {
    let mut all = launch("Calculator", SCREEN, PointerMode::default(), Layout::Us).unwrap();
    all.extend(
        open_url("https://example.com/a", SCREEN, PointerMode::default(), Layout::Us).unwrap(),
    );
    for stage in all {
        let wait: u32 = stage.steps.iter().map(|step| step.after_ms).sum();
        // cmux_computer_use::iphone_bluetooth: at most 15 s and 4000 reports per write.
        assert!(wait <= 15_000, "{wait}");
        assert!(stage.steps.len() <= 4_000);
        assert!(stage.steps.iter().all(|step| step.report.len() <= 16));
    }
}

#[test]
fn open_url_opens_safari_then_the_address_bar() {
    let stages =
        open_url("https://example.com", SCREEN, PointerMode::default(), Layout::Us).unwrap();
    assert_eq!(stages.len(), 7);
    assert_eq!(typed(&stages[3]), "aSafari");
    assert!(has_key(&stages[5], COMMAND, 0x0F), "Command-L");
    assert_eq!(typed(&stages[6]), "https://example.com");
    assert!(has_key(&stages[6], 0, 0x28));
}

#[test]
fn names_come_from_bundle_ids_or_are_the_target_itself() {
    assert_eq!(app_name("com.apple.mobilenotes").as_deref(), Some("Notes"));
    assert_eq!(app_name("com.apple.mobilesafari").as_deref(), Some("Safari"));
    assert_eq!(app_name(" Voice Memos ").as_deref(), Some("Voice Memos"));
    assert_eq!(app_name("com.example.unknown"), None);
    assert_eq!(app_name(""), None);
    let refused =
        launch("com.example.unknown", SCREEN, PointerMode::default(), Layout::Us).unwrap_err();
    assert!(matches!(refused, PlanError::Unsupported(_)));
    let refused = open_url("tel:123", SCREEN, PointerMode::default(), Layout::Us).unwrap_err();
    assert!(matches!(refused, PlanError::Unsupported(_)));
}

#[test]
fn letter_and_digit_keys_have_their_us_keys() {
    let usage = |name: &str| bluetooth_hid::key_usage(name, Layout::Us);
    assert_eq!(usage("a"), Some(0x04));
    assert_eq!(usage("z"), Some(0x1D));
    assert_eq!(usage("1"), Some(0x1E));
    assert_eq!(usage("0"), Some(0x27));
    assert_eq!(usage("A"), None);
    assert_eq!(usage("ab"), None);
}

/// On a French (AZERTY) phone the U.S. chords pressed Command-Q for Command-A and typed the app's
/// name with a and q swapped: the shortcut letters and the name follow the phone's layout.
#[test]
fn a_french_phone_gets_its_own_letters() {
    assert_eq!(bluetooth_hid::key_usage("a", Layout::Fr), Some(0x14));
    assert_eq!(bluetooth_hid::key_usage("1", Layout::Fr), Some(0x1E), "digits: the digit row");
    let stages = launch("Maps", SCREEN, PointerMode::default(), Layout::Fr).unwrap();
    assert!(has_key(&stages[3], COMMAND, 0x14), "Command-A on AZERTY");
    assert!(has_key(&stages[3], 0, 0x14), "the a of Maps");
    assert!(!has_key(&stages[3], 0, 0x04), "no q");
    let page = open_url("https://example.com", SCREEN, PointerMode::default(), Layout::De).unwrap();
    assert!(page.iter().any(|stage| has_key(stage, COMMAND, 0x0F)), "Command-L");
}

#[test]
fn the_op_answers_stages_or_why_not() {
    let ask = |request: serde_json::Value| -> serde_json::Value {
        let reply = crate::respond(request.to_string().as_bytes()).unwrap_or_default();
        serde_json::from_slice(&reply).unwrap_or_default()
    };
    let launch = ask(serde_json::json!({
        "op": "bluetooth_hid_launch_plan", "target": "com.apple.Preferences", "screen": [430, 932]
    }));
    let stages = launch["stages"].as_array().expect("stages");
    assert_eq!(stages.len(), 5);
    assert_eq!(stages[0]["after_ms"], HOME_SETTLE_MS);
    assert!(stages[0]["steps"][0]["report"].as_str().unwrap().starts_with("a102"));
    let url = ask(serde_json::json!({
        "op": "bluetooth_hid_launch_plan", "url": "https://example.com", "screen": [430, 932]
    }));
    assert_eq!(url["stages"].as_array().map(Vec::len), Some(7));
    let unknown = ask(serde_json::json!({
        "op": "bluetooth_hid_launch_plan", "target": "com.example.x", "screen": [430, 932]
    }));
    assert_eq!(unknown["error"], "unsupported");
    let nothing = ask(serde_json::json!({"op": "bluetooth_hid_launch_plan", "screen": [430, 932]}));
    assert_eq!(nothing["error"], "unsupported");
    // A French phone's language: Command-A is the U.S. Q key (report a1 01, Command, 0, 0x14).
    let french = ask(serde_json::json!({
        "op": "bluetooth_hid_launch_plan", "target": "Maps", "screen": [430, 932],
        "language": "fr-FR", "locale": "fr_FR"
    }));
    let reports: Vec<&str> = french["stages"][3]["steps"]
        .as_array()
        .map(|steps| steps.iter().filter_map(|step| step["report"].as_str()).collect())
        .unwrap_or_default();
    assert!(reports.contains(&"a1010800140000000000"), "{reports:?}");
}

/// The plan request carries the phone's language: z is the U.S. Y key on a German phone, the U.S.
/// Z key without a language, and the refusal names the layout it assumed.
#[test]
fn the_plan_types_with_the_phone_language() {
    let ask = |request: serde_json::Value| -> serde_json::Value {
        let reply = crate::respond(request.to_string().as_bytes()).unwrap_or_default();
        serde_json::from_slice(&reply).unwrap_or_default()
    };
    let first = |language: Option<&str>| -> String {
        let mut request = serde_json::json!({
            "op": "bluetooth_hid_plan", "input": {"kind": "text", "text": "z"}, "screen": [430, 932]
        });
        if let Some(language) = language {
            request["language"] = language.into();
        }
        ask(request)["steps"][0]["report"].as_str().unwrap_or_default().to_owned()
    };
    assert_eq!(first(Some("de-DE")), "a10100001c0000000000");
    assert_eq!(first(None), "a10100001d0000000000");
    assert_eq!(first(Some("en-US")), "a10100001d0000000000");
    let refused = ask(serde_json::json!({
        "op": "bluetooth_hid_plan", "input": {"kind": "text", "text": "a<b"}, "screen": [430, 932],
        "language": "de-DE"
    }));
    assert_eq!(refused["error"], "unsupported");
    assert!(refused["what"].as_str().unwrap_or_default().contains("German layout"), "{refused}");
}
