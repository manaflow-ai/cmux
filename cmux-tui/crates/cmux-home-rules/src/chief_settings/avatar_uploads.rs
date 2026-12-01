//! The person's own avatar uploads (`ChiefAvatarUploads.swift`): the folder-safe keys, the limits an
//! upload is checked against, the newest upload a folder holds, the stamp a new upload is named by and
//! which of two racing intents (an upload, a removal, a pick) wins. Reading headers, decoding, drawing
//! down and the files themselves stay in Swift.

use crate::ops::{self, OpError};
use serde::{Deserialize, Serialize};
use serde_json::Value;

/// The largest file taken at all.
pub const MAXIMUM_BYTES: i64 = 20 * 1024 * 1024;
/// The largest still taken, in pixels per side.
pub const MAXIMUM_PIXELS: i64 = 8192;
/// A still is kept drawn down to this many pixels per side.
pub const STILL_SIDE: i64 = 512;
/// A moving GIF is kept as it is, so it must already be small.
pub const MAXIMUM_GIF_BYTES: i64 = 512 * 1024;
/// The largest GIF canvas and frame, in pixels per side.
pub const MAXIMUM_GIF_PIXELS: i64 = 256;

const STILL_SUFFIX: &str = "-still.png";

/// The key of a Chief (`chief`) or an agent session (`agent`): the prefix, then the id with everything
/// but letters and digits percent-escaped, so it is one folder name.
pub fn key(kind: &str, id: &str) -> String {
    let prefix = if kind == "agent" { "agent-" } else { "chief-" };
    let mut key = String::from(prefix);
    let mut buffer = [0u8; 4];
    for character in id.chars() {
        if character.is_alphanumeric() {
            key.push(character);
        } else {
            for byte in character.encode_utf8(&mut buffer).bytes() {
                key.push_str(&format!("%{byte:02X}"));
            }
        }
    }
    key
}

/// Whether `key` is one [`key`] makes: letters, digits and percent escapes after its prefix.
pub fn is_key(key: &str) -> bool {
    ["chief-", "agent-"].iter().any(|prefix| {
        key.strip_prefix(prefix).is_some_and(|rest| {
            !rest.is_empty() && rest.chars().all(|c| c == '%' || c.is_ascii_alphanumeric())
        })
    })
}

#[derive(Deserialize, Default)]
#[serde(default, rename_all = "camelCase")]
struct LimitsRequest {
    bytes: i64,
    /// The file opens as an image of an accepted type with a readable header.
    readable: bool,
    width: i64,
    height: i64,
    /// The type is a GIF with more than one frame.
    animated: bool,
    /// The GIF canvas's larger side (0 when unreadable).
    canvas_side: i64,
    /// Each frame's larger side, null where its header was unreadable.
    frame_sides: Vec<Option<i64>>,
}

#[derive(Serialize, Default)]
#[serde(rename_all = "camelCase")]
struct LimitsReply {
    refusal: Option<&'static str>,
    /// The longest side the still is drawn down to.
    still_pixels: i64,
}

fn limits(request: &LimitsRequest) -> LimitsReply {
    let refuse = |why| LimitsReply { refusal: Some(why), still_pixels: 0 };
    if request.bytes <= 0 {
        return refuse("unreadable");
    }
    if request.bytes > MAXIMUM_BYTES {
        return refuse("tooLarge");
    }
    if !request.readable {
        return refuse("unreadable");
    }
    let side = request.width.max(request.height);
    if side > MAXIMUM_PIXELS {
        return refuse("tooManyPixels");
    }
    if request.animated {
        if request.bytes > MAXIMUM_GIF_BYTES {
            return refuse("gifTooLarge");
        }
        let frames_fit =
            request.frame_sides.iter().all(|s| s.is_some_and(|s| s <= MAXIMUM_GIF_PIXELS));
        if side > MAXIMUM_GIF_PIXELS || request.canvas_side > MAXIMUM_GIF_PIXELS || !frames_fit {
            return refuse("gifTooBig");
        }
    }
    LimitsReply { refusal: None, still_pixels: STILL_SIDE.min(side) }
}

#[derive(Deserialize, Default)]
#[serde(default)]
struct NamesRequest {
    names: Vec<String>,
}

#[derive(Serialize)]
struct Newest {
    still: String,
    stamp: String,
    /// The GIF's name when the folder holds it beside that still.
    gif: Option<String>,
}

/// The newest still a key's folder holds (names sort by their millisecond stamp) and its GIF.
fn newest(names: &[String]) -> Option<Newest> {
    let still = names.iter().filter(|name| name.ends_with(STILL_SUFFIX)).max()?.clone();
    let stamp = still[..still.len() - STILL_SUFFIX.len()].to_owned();
    let gif = format!("{stamp}.gif");
    let gif = names.contains(&gif).then_some(gif);
    Some(Newest { still, stamp, gif })
}

#[derive(Deserialize, Default)]
#[serde(default, rename_all = "camelCase")]
struct StampRequest {
    milliseconds: i64,
    suffix: String,
}

/// A new upload's stamp: milliseconds first (zero-padded to 13), so the newest sorts last.
fn stamp(milliseconds: i64, suffix: &str) -> String {
    let suffix: String = suffix.chars().take(8).collect::<String>().to_lowercase();
    format!("{milliseconds:013}-{suffix}")
}

#[derive(Deserialize, Default)]
#[serde(default)]
struct Pick {
    generation: i64,
    mascot: Option<String>,
}

#[derive(Deserialize, Default)]
#[serde(default, rename_all = "camelCase")]
struct PublishRequest {
    generation: i64,
    /// The key's newest removal's generation (0: none).
    removed_at: i64,
    /// The key's newest pick.
    pick: Option<Pick>,
    /// What the upload was stored worn over.
    worn_over: Option<String>,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct PublishReply {
    publish: bool,
    worn_over: Option<String>,
}

/// Whether a stored upload is shown, and over what: a removal asked for after it deletes it next in
/// the line, a pick asked for after it wins its marker.
fn publish(request: PublishRequest) -> PublishReply {
    if request.removed_at >= request.generation {
        return PublishReply { publish: false, worn_over: request.worn_over };
    }
    let worn_over = match request.pick {
        Some(pick) if pick.generation > request.generation => pick.mascot,
        _ => request.worn_over,
    };
    PublishReply { publish: true, worn_over }
}

#[derive(Deserialize, Default)]
#[serde(default)]
struct KeyRequest {
    kind: String,
    id: String,
    key: String,
}

pub(super) fn call(name: &str, request: &Value) -> Result<Value, OpError> {
    let request =
        if request.is_null() { Value::Object(Default::default()) } else { request.clone() };
    match name {
        "uploadKey" => {
            let request: KeyRequest = ops::parse(&request)?;
            ops::reply(&key(&request.kind, &request.id))
        }
        "uploadIsKey" => ops::reply(&is_key(&ops::parse::<KeyRequest>(&request)?.key)),
        "uploadLimits" => ops::reply(&limits(&ops::parse(&request)?)),
        "uploadNewest" => ops::reply(&newest(&ops::parse::<NamesRequest>(&request)?.names)),
        "uploadStamp" => {
            let request: StampRequest = ops::parse(&request)?;
            ops::reply(&stamp(request.milliseconds, &request.suffix))
        }
        "uploadPublish" => ops::reply(&publish(ops::parse(&request)?)),
        _ => Err(OpError::Unknown),
    }
}
