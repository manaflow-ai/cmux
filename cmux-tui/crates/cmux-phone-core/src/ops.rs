//! The JSON door: one request with an `op` field, one reply. Failures the app
//! shows come back as `{"error": KIND, ...}` replies; only a request that does
//! not decode is an `Err`.
use serde::{Deserialize, Serialize};
use std::borrow::Cow;

use crate::devices::{PhoneDevice, PhoneDeviceId, PhoneMode};
use crate::ops_recording::dispatch_recording_and_replica;
use crate::ops_wire::{encode, encode_one, find_op, touches, unreadable};
use crate::recording::PhoneInput;
use crate::{android, devices, input, log_tail, recording, service, uiautomator};

/// Why the request itself could not be read.
#[derive(Debug)]
pub struct BadRequest(pub serde_json::Error);

pub(crate) fn decode<'a, T: Deserialize<'a>>(bytes: &'a [u8]) -> Result<T, BadRequest> {
    serde_json::from_slice(bytes).map_err(BadRequest)
}

#[derive(Deserialize)]
struct OutputReq<'a> {
    #[serde(borrow)]
    output: Cow<'a, str>,
}

#[derive(Deserialize)]
struct IdReq<'a> {
    #[serde(borrow)]
    id: Cow<'a, str>,
}

#[derive(Deserialize)]
struct ViewPointReq {
    screen: (f64, f64),
    view: (f64, f64),
    point: (f64, f64),
}

fn dispatch(op: &str, request: &[u8]) -> Option<Result<Vec<u8>, BadRequest>> {
    Some(match op {
        // `xcrun simctl list devices --json` output.
        "simctl_devices" => {
            let OutputReq { output } = match decode(request) {
                Ok(r) => r,
                Err(e) => return Some(Err(e)),
            };
            match devices::simctl_devices(output.as_bytes()) {
                Ok(list) => encode_one("devices", &list),
                Err(devices::Unreadable(what)) => unreadable(&what),
            }
        }
        // `xcrun devicectl list devices --json-output` file contents.
        "devicectl_devices" => {
            let OutputReq { output } = match decode(request) {
                Ok(r) => r,
                Err(e) => return Some(Err(e)),
            };
            match devices::devicectl_devices(output.as_bytes()) {
                Ok(list) => encode_one("devices", &list),
                Err(devices::Unreadable(what)) => unreadable(&what),
            }
        }
        // Parses a phone id ("sim:UDID").
        "phone_id" => {
            let IdReq { id } = match decode(request) {
                Ok(r) => r,
                Err(e) => return Some(Err(e)),
            };
            encode_one("id", &PhoneDeviceId::parse(&id))
        }
        "capability_names" => {
            #[derive(Deserialize)]
            struct Req {
                bits: u64,
            }
            let Req { bits } = match decode(request) {
                Ok(r) => r,
                Err(e) => return Some(Err(e)),
            };
            encode_one("names", &devices::capability_names(bits))
        }
        // `adb devices -l` output.
        "adb_devices" => {
            let OutputReq { output } = match decode(request) {
                Ok(r) => r,
                Err(e) => return Some(Err(e)),
            };
            encode_one("devices", &android::adb_devices(&output))
        }
        // `emulator -list-avds` output.
        "avd_names" => {
            let OutputReq { output } = match decode(request) {
                Ok(r) => r,
                Err(e) => return Some(Err(e)),
            };
            encode_one("names", &android::avd_names(&output))
        }
        // `adb emu avd name` output.
        "avd_name" => {
            let OutputReq { output } = match decode(request) {
                Ok(r) => r,
                Err(e) => return Some(Err(e)),
            };
            encode_one("name", &android::avd_name(&output))
        }
        "avd_display_name" => {
            #[derive(Deserialize)]
            struct Req<'a> {
                #[serde(borrow)]
                avd: Cow<'a, str>,
            }
            let Req { avd } = match decode(request) {
                Ok(r) => r,
                Err(e) => return Some(Err(e)),
            };
            encode_one("name", &android::display_name(&avd))
        }
        "usb_model" => {
            #[derive(Deserialize)]
            struct Req {
                entry: android::AdbEntry,
            }
            let Req { entry } = match decode(request) {
                Ok(r) => r,
                Err(e) => return Some(Err(e)),
            };
            encode_one("model", &android::usb_model(&entry))
        }
        // `wm density` output.
        "pixels_per_dp" => {
            let OutputReq { output } = match decode(request) {
                Ok(r) => r,
                Err(e) => return Some(Err(e)),
            };
            encode_one("pixels_per_dp", &android::pixels_per_dp(&output))
        }
        // `wm size` output, the rotation (`settings get system user_rotation`) and
        // the density; answers the screen in dp.
        "screen_points" => {
            #[derive(Deserialize)]
            struct Req<'a> {
                #[serde(borrow)]
                size_output: Cow<'a, str>,
                #[serde(borrow)]
                density_output: Cow<'a, str>,
                #[serde(default, borrow)]
                rotation: Option<Cow<'a, str>>,
            }
            #[derive(Serialize)]
            struct Rep {
                height: f64,
                pixels_per_dp: f64,
                width: f64,
            }
            let Req { size_output, density_output, rotation } = match decode(request) {
                Ok(r) => r,
                Err(e) => return Some(Err(e)),
            };
            let Some(size) = android::wm_size(&size_output) else {
                return Some(unreadable("the screen size"));
            };
            let Some(scale) = android::pixels_per_dp(&density_output) else {
                return Some(unreadable("the screen density"));
            };
            let (width, height) = android::screen_points(size, scale, rotation.as_deref());
            encode(&Rep { height, pixels_per_dp: scale, width })
        }
        // `cmd uimode night` output.
        "night_mode" => {
            let OutputReq { output } = match decode(request) {
                Ok(r) => r,
                Err(e) => return Some(Err(e)),
            };
            Ok(if android::night_mode_is_dark(&output) {
                br#"{"dark":true}"#.to_vec()
            } else {
                br#"{"dark":false}"#.to_vec()
            })
        }
        "free_emulator_port" => {
            #[derive(Deserialize)]
            struct Req<'a> {
                #[serde(borrow)]
                serials: Vec<Cow<'a, str>>,
            }
            let Req { serials } = match decode(request) {
                Ok(r) => r,
                Err(e) => return Some(Err(e)),
            };
            encode_one("port", &android::free_emulator_port(serials.iter().map(Cow::as_ref)))
        }
        "android_input_calls" => {
            #[derive(Deserialize)]
            struct Req {
                input: android::AndroidInput,
                emulator: bool,
                scale: f64,
            }
            #[derive(Serialize)]
            struct ErrRep<'a> {
                error: &'static str,
                what: &'a str,
            }
            let Req { input, emulator, scale } = match decode(request) {
                Ok(r) => r,
                Err(e) => return Some(Err(e)),
            };
            match android::input_calls(&input, emulator, scale) {
                Ok(calls) => encode_one("calls", &calls),
                Err(android::Unsupported { what }) => {
                    encode(&ErrRep { error: "unsupported", what: &what })
                }
            }
        }
        "key_strokes" => {
            #[derive(Deserialize)]
            struct Req<'a> {
                #[serde(borrow)]
                text: Cow<'a, str>,
            }
            let Req { text } = match decode(request) {
                Ok(r) => r,
                Err(e) => return Some(Err(e)),
            };
            encode_one("strokes", &input::strokes(&text))
        }
        "mac_key_usage" => {
            #[derive(Deserialize)]
            struct Req {
                code: u16,
            }
            let Req { code } = match decode(request) {
                Ok(r) => r,
                Err(e) => return Some(Err(e)),
            };
            encode_one("usage", &input::usage_for_mac_key_code(code))
        }
        "tap" => {
            #[derive(Deserialize)]
            struct Req {
                screen: (f64, f64),
                point: (f64, f64),
            }
            let Req { screen, point } = match decode(request) {
                Ok(r) => r,
                Err(e) => return Some(Err(e)),
            };
            touches(input::tap(screen, point))
        }
        "swipe" => {
            #[derive(Deserialize)]
            struct Req {
                screen: (f64, f64),
                from: (f64, f64),
                to: (f64, f64),
                seconds: f64,
            }
            let Req { screen, from, to, seconds } = match decode(request) {
                Ok(r) => r,
                Err(e) => return Some(Err(e)),
            };
            touches(input::swipe(screen, from, to, seconds))
        }
        "drawn_rect" => {
            #[derive(Deserialize)]
            struct Req {
                screen: (f64, f64),
                view: (f64, f64),
            }
            let Req { screen, view } = match decode(request) {
                Ok(r) => r,
                Err(e) => return Some(Err(e)),
            };
            encode_one("rect", &input::drawn_rect(screen, view))
        }
        "device_point" => {
            let ViewPointReq { screen, view, point } = match decode(request) {
                Ok(r) => r,
                Err(e) => return Some(Err(e)),
            };
            encode_one("point", &input::device_point(screen, view, point))
        }
        "normalized_view_point" => {
            let ViewPointReq { screen, view, point } = match decode(request) {
                Ok(r) => r,
                Err(e) => return Some(Err(e)),
            };
            encode_one("point", &input::normalized_view_point(screen, view, point))
        }
        "log_tail" => {
            #[derive(Deserialize)]
            struct Req<'a> {
                #[serde(borrow)]
                ndjson: Cow<'a, str>,
                limit: usize,
            }
            let Req { ndjson, limit } = match decode(request) {
                Ok(r) => r,
                Err(e) => return Some(Err(e)),
            };
            encode_one("lines", &log_tail::log_tail(ndjson.as_bytes(), limit))
        }
        "uiautomator_tree" => {
            #[derive(Deserialize)]
            struct Req<'a> {
                #[serde(borrow)]
                output: Cow<'a, str>,
                pixels_per_point: f64,
            }
            let Req { output, pixels_per_point } = match decode(request) {
                Ok(r) => r,
                Err(e) => return Some(Err(e)),
            };
            match uiautomator::parse(&output, pixels_per_point) {
                Ok(root) => encode_one("root", &root),
                Err(uiautomator::Unreadable) => unreadable("the UI Automator dump"),
            }
        }
        // What a phone of `mode` can do (`live_input`: SimulatorKit's HID
        // loaded; `android`: the Android SDK found).
        "capabilities" => {
            #[derive(Deserialize)]
            struct Req {
                mode: PhoneMode,
                #[serde(default)]
                live_input: bool,
                #[serde(default)]
                android: bool,
            }
            #[derive(Serialize)]
            struct Rep {
                bits: u64,
                names: Vec<&'static str>,
            }
            let Req { mode, live_input, android } = match decode(request) {
                Ok(r) => r,
                Err(e) => return Some(Err(e)),
            };
            let bits = service::capabilities(mode, live_input, android);
            encode(&Rep { bits, names: devices::capability_names(bits) })
        }
        // An input's kind and the capability bit it needs; with `capabilities`,
        // whether it may go to the phone `id`.
        "input_check" => {
            #[derive(Deserialize)]
            struct Req<'a> {
                input: PhoneInput,
                #[serde(borrow)]
                id: Cow<'a, str>,
                capabilities: u64,
            }
            #[derive(Serialize)]
            struct OkRep {
                allowed: bool,
                kind: &'static str,
                needs: u64,
            }
            #[derive(Serialize)]
            struct ErrRep {
                allowed: bool,
                error: &'static str,
                kind: &'static str,
                mode: PhoneMode,
                needs: u64,
                what: &'static str,
            }
            let Req { input, id, capabilities } = match decode(request) {
                Ok(r) => r,
                Err(e) => return Some(Err(e)),
            };
            let Some(id) = PhoneDeviceId::parse(&id) else {
                return Some(unreadable("the phone id"));
            };
            let kind = recording::kind(&input);
            let needs = recording::required_capability(&input);
            match service::check_input(&input, id.mode, capabilities) {
                Ok(()) => encode(&OkRep { allowed: true, kind, needs }),
                Err(refused) => encode(&ErrRep {
                    allowed: false,
                    error: "unsupported",
                    kind,
                    mode: refused.mode,
                    needs,
                    what: refused.what,
                }),
            }
        }
        // A drag on the still frame (0...1 units) as a tap or swipe.
        "touch_input" => {
            #[derive(Deserialize)]
            struct Req {
                screen: (f64, f64),
                from: (f64, f64),
                to: (f64, f64),
                seconds: f64,
            }
            let Req { screen, from, to, seconds } = match decode(request) {
                Ok(r) => r,
                Err(e) => return Some(Err(e)),
            };
            encode_one("input", &service::touch_input(screen, from, to, seconds))
        }
        // The phone a command uses when none is named.
        "default_device" => {
            #[derive(Deserialize)]
            struct Req {
                #[serde(default)]
                recording: Option<PhoneDevice>,
                devices: Vec<PhoneDevice>,
            }
            let Req { recording, devices } = match decode(request) {
                Ok(r) => r,
                Err(e) => return Some(Err(e)),
            };
            match service::default_device(recording.as_ref(), &devices) {
                Some(device) => encode_one("device", &device),
                None => Ok(br#"{"error":"unknown_device","id":"(none)"}"#.to_vec()),
            }
        }
        // A log command's argv as one shell line.
        "shell_line" => {
            #[derive(Deserialize)]
            struct Req<'a> {
                #[serde(borrow)]
                argv: Vec<Cow<'a, str>>,
            }
            let Req { argv } = match decode(request) {
                Ok(r) => r,
                Err(e) => return Some(Err(e)),
            };
            encode_one("line", &service::shell_line_refs(&argv))
        }
        // The still frame's file name for a phone id.
        "frame_file" => {
            let IdReq { id } = match decode(request) {
                Ok(r) => r,
                Err(e) => return Some(Err(e)),
            };
            encode_one("file", &service::frame_file(&id))
        }
        _ => return dispatch_recording_and_replica(op, request),
    })
}

/// Answers one JSON request.
pub fn respond(request: &[u8]) -> Result<Vec<u8>, BadRequest> {
    if let Some(op) = find_op(request)
        && let Some(result) = dispatch(op, request)
    {
        return result;
    }
    #[derive(Deserialize)]
    struct OpField {
        op: String,
    }
    let OpField { op } = decode(request)?;
    if let Some(result) = dispatch(&op, request) {
        return result;
    }
    #[derive(Deserialize)]
    #[serde(tag = "op")]
    enum UnknownOp {}
    let _: UnknownOp = decode(request)?;
    Ok(Vec::new())
}
