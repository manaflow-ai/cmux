//! Opening an app or a web page on a real iPhone with only the Bluetooth keyboard and pointer
//! ([`crate::bluetooth_hid`]), for a phone where `devicectl device process launch` is refused: that
//! service (`dtappserviced`) ships in the developer disk image, which iOS mounts only with
//! Developer Mode on. The bluetooth driver tries `devicectl` first (about a second) and replays
//! this plan when it is refused.
//!
//! The plan is the one the judge (scripts/iphone-use/judge) measured on iOS 27.2: from Home, tap
//! the Home screen's Search pill (Command-Space opens Spotlight only sometimes right after the
//! home gesture), Command-A and Delete clear the last query Spotlight keeps, type the app's name,
//! wait for the results to catch up, Return opens the top hit. Escape first closes a Spotlight that
//! came back with Home. A web page: Safari that way, then Command-L, the URL, Return.
//!
//! It is data: stages of timed reports the Swift driver writes in order, one helper write each.

use serde::Serialize;

use crate::bluetooth_hid::{self, HidInput, PlanError, PointerMode, Step};
use crate::keyboard_layout::Layout;

/// How far above the bottom edge the Home screen's Search pill sits (points; iOS 26 and 27, the
/// pill just above the dock: 772 of 932 on a 6.7-inch phone, the same distance on the others).
pub const SEARCH_PILL_FROM_BOTTOM: f64 = 160.0;
/// After the home gesture, for the Home screen to settle.
pub const HOME_SETTLE_MS: u32 = 900;
/// After Escape and after opening Spotlight, for its field to take the keyboard.
pub const SPOTLIGHT_SETTLE_MS: u32 = 600;
/// After typing the name, for the results to catch up (Return before then searches the web).
pub const RESULTS_SETTLE_MS: u32 = 1_000;
/// After Return, for the app to come up.
pub const APP_SETTLE_MS: u32 = 1_200;

/// One helper write and the wait after it.
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
pub struct Stage {
    pub steps: Vec<Step>,
    pub after_ms: u32,
}

/// The name Spotlight finds for an app: Apple's own apps by bundle id; any other target with no
/// dot is taken as the name itself. None for a bundle id this table does not know.
pub fn app_name(target: &str) -> Option<String> {
    let target = target.trim();
    if target.is_empty() {
        return None;
    }
    let known = match target {
        "com.apple.Preferences" => "Settings",
        "com.apple.mobilesafari" => "Safari",
        "com.apple.mobilenotes" => "Notes",
        "com.apple.mobilecal" => "Calendar",
        "com.apple.mobileslideshow" => "Photos",
        "com.apple.camera" => "Camera",
        "com.apple.mobilemail" => "Mail",
        "com.apple.MobileSMS" => "Messages",
        "com.apple.mobilephone" => "Phone",
        "com.apple.Maps" => "Maps",
        "com.apple.weather" => "Weather",
        "com.apple.mobiletimer" => "Clock",
        "com.apple.reminders" => "Reminders",
        "com.apple.calculator" => "Calculator",
        "com.apple.AppStore" => "App Store",
        "com.apple.DocumentsApp" => "Files",
        "com.apple.Health" => "Health",
        "com.apple.shortcuts" => "Shortcuts",
        "com.apple.MobileAddressBook" => "Contacts",
        "com.apple.Music" => "Music",
        "com.apple.podcasts" => "Podcasts",
        "com.apple.tv" => "TV",
        "com.apple.news" => "News",
        "com.apple.stocks" => "Stocks",
        "com.apple.VoiceMemos" => "Voice Memos",
        "com.apple.findmy" => "Find My",
        "com.apple.Passbook" => "Wallet",
        "com.apple.Translate" => "Translate",
        "com.apple.freeform" => "Freeform",
        "com.apple.mobileme.fmip1" => "Find My",
        _ if !target.contains('.') => target,
        _ => return None,
    };
    Some(known.to_owned())
}

struct Plan {
    screen: (f64, f64),
    mode: PointerMode,
    layout: Layout,
    stages: Vec<Stage>,
}

impl Plan {
    fn add(&mut self, inputs: &[HidInput], after_ms: u32) -> Result<(), PlanError> {
        let mut steps = Vec::new();
        for input in inputs {
            steps.extend(bluetooth_hid::plan(input, self.screen, self.mode, self.layout)?);
        }
        self.stages.push(Stage { steps, after_ms });
        Ok(())
    }

    fn open_app(&mut self, name: &str) -> Result<(), PlanError> {
        let (width, height) = self.screen;
        self.add(&[button("home")], HOME_SETTLE_MS)?;
        // A Spotlight that came back with Home closes; on the Home screen Escape does nothing.
        self.add(&[key("escape", &[])], SPOTLIGHT_SETTLE_MS)?;
        let pill = HidInput::Tap { x: width / 2.0, y: (height - SEARCH_PILL_FROM_BOTTOM).max(0.0) };
        self.add(&[pill], SPOTLIGHT_SETTLE_MS)?;
        // Spotlight keeps its last query: select it all, delete it, then type.
        self.add(
            &[key("a", &["command"]), key("delete", &[]), HidInput::Text { text: name.to_owned() }],
            RESULTS_SETTLE_MS,
        )?;
        self.add(&[key("return", &[])], APP_SETTLE_MS)
    }
}

fn button(name: &str) -> HidInput {
    HidInput::Button { button: name.to_owned() }
}

fn key(name: &str, modifiers: &[&str]) -> HidInput {
    HidInput::Key {
        key: name.to_owned(),
        modifiers: modifiers.iter().map(|m| (*m).to_owned()).collect(),
        repeat: 1,
    }
}

/// The stages that open `target` (a bundle id or an app's name) from wherever the phone is, typing
/// with the phone's keyboard `layout`.
pub fn launch(
    target: &str,
    screen: (f64, f64),
    mode: PointerMode,
    layout: Layout,
) -> Result<Vec<Stage>, PlanError> {
    let name = app_name(target).ok_or_else(|| {
        PlanError::Unsupported(format!("opening {target} without Developer Mode (give its name)"))
    })?;
    let mut plan = Plan { screen, mode, layout, stages: Vec::new() };
    plan.open_app(&name)?;
    Ok(plan.stages)
}

/// The stages that open `url` (http or https) in Safari, typing with the phone's keyboard `layout`.
pub fn open_url(
    url: &str,
    screen: (f64, f64),
    mode: PointerMode,
    layout: Layout,
) -> Result<Vec<Stage>, PlanError> {
    let lower = url.to_ascii_lowercase();
    if !(lower.starts_with("http://") || lower.starts_with("https://")) {
        return Err(PlanError::Unsupported(
            "opening a link that is not a web page without Developer Mode".to_owned(),
        ));
    }
    let mut plan = Plan { screen, mode, layout, stages: Vec::new() };
    plan.open_app("Safari")?;
    plan.add(&[key("l", &["command"])], SPOTLIGHT_SETTLE_MS)?;
    plan.add(&[HidInput::Text { text: url.to_owned() }, key("return", &[])], APP_SETTLE_MS)?;
    Ok(plan.stages)
}

#[cfg(test)]
#[path = "bluetooth_launch_tests.rs"]
mod tests;
