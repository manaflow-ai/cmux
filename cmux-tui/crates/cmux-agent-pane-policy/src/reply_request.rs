//! The contract of Swift `AgentPaneReplyRequest` (AgentPaneReplyRequest.swift): the page's
//! requests for what a reply links to, each with fixed param keys, length caps and value
//! shapes. Every value comes from untrusted reply text. The host still builds the URLs
//! (`webURL`, `githubItemURL` keep Foundation's `URL` parse), the composer items
//! (`AgentPaneComposerCopyItem.list`) and the upload stage (`AgentPaneRequest.uploadStage`):
//! this answers the case and its checked values, or null for a request that breaks the contract.
//!
//! JSON is read the way `JSONSerialization` plus Swift's `as?` casts read it: `as? Bool` is a
//! bool or a number exactly 0 or 1; a number check refuses a bool; `String` equality is
//! canonical equivalence (NFC).

use crate::page_request::is_uuid;
use serde_json::{Map, Value, json};
use unicode_normalization::UnicodeNormalization;
use unicode_segmentation::UnicodeSegmentation;

/// Most paths or URLs in one `link.inspect`: the page asks for every reply's chips at once.
pub const MAXIMUM_INSPECT: usize = 64;
/// Longest URL any method takes.
pub const MAXIMUM_URL: usize = 2048;
/// Longest path (Swift `AgentPaneReplyPaths.maximumLength`).
pub const MAXIMUM_PATH: usize = 4096;
/// Longest `data:` image the viewer actions take: base64 of `AgentPaneImageCopies.maximumBytes`.
pub const MAXIMUM_IMAGE_SOURCE: usize = (32 << 20) / 3 * 4 + 64;
/// Longest image name (alt text) kept: a longer one is cut, not refused.
pub const MAXIMUM_IMAGE_NAME: usize = 512;
/// Most frames one `video.frames` picks (Swift `AgentPaneVideoInfo.maximumPicked`).
pub const MAXIMUM_PICKED: usize = 16;
/// Longest composer Copy text (Swift `AgentPaneComposerCopyItem.maximumText`).
pub const MAXIMUM_COMPOSER_TEXT: usize = 8 << 20;
/// Longest browser id.
const MAXIMUM_BROWSER_ID: usize = 64;

/// Each method's exact param keys (all required, except as each method says).
pub const KNOWN_PARAMS: [(&str, &[&str]); 26] = [
    ("link.inspect", &["paths", "urls"]),
    ("link.openPath", &["path", "line"]),
    ("image.load", &["src", "auto"]),
    ("media.load", &["src"]),
    ("video.info", &["src"]),
    ("video.probes", &["src"]),
    ("video.transcript", &["src"]),
    ("video.frames", &["src", "times"]),
    ("video.quickLook", &["src"]),
    ("browser.list", &[]),
    ("browser.openIn", &["url", "browserId"]),
    ("image.reveal", &["src", "name", "path"]),
    ("image.openInPane", &["src", "name"]),
    ("image.copy", &["src", "name"]),
    ("image.save", &["src", "name"]),
    ("image.quickLook", &["src", "name"]),
    ("image.drag", &["src", "name"]),
    ("file.drag", &["path"]),
    ("pr.inspect", &["url", "cached"]),
    ("link.preview", &["path"]),
    ("composer.copy", &["text", "items"]),
    ("composer.copy.begin", &["name", "size", "batchToken", "batch"]),
    ("composer.copy.chunk", &["token", "offset", "data"]),
    ("composer.copy.finish", &["token"]),
    ("composer.copy.cancel", &["token"]),
    ("composer.copy.staged", &["text", "items", "order"]),
];

/// `{"params": {method: [key]}}`, the host's table of methods and their keys.
pub fn table() -> Value {
    let params: Map<String, Value> =
        KNOWN_PARAMS.iter().map(|(method, keys)| ((*method).to_owned(), json!(keys))).collect();
    json!({"params": params})
}

/// `name` cut to at most [`MAXIMUM_IMAGE_NAME`] UTF-8 bytes, on a grapheme boundary.
pub fn image_name(name: &str) -> String {
    if name.len() <= MAXIMUM_IMAGE_NAME {
        return name.to_owned();
    }
    let mut end = 0;
    for grapheme in name.graphemes(true) {
        if end + grapheme.len() > MAXIMUM_IMAGE_NAME {
            break;
        }
        end += grapheme.len();
    }
    name[..end].to_owned()
}

/// Swift `as? Bool` on a `JSONSerialization` value.
fn as_bool(value: &Value) -> Option<bool> {
    match value {
        Value::Bool(b) => Some(*b),
        Value::Number(n) => match n.as_f64() {
            Some(f) if f == 0.0 => Some(false),
            Some(f) if f == 1.0 => Some(true),
            _ => None,
        },
        _ => None,
    }
}

/// A JSON number (never a bool) that is a whole number within `range`.
fn whole(value: &Value, range: std::ops::RangeInclusive<f64>) -> Option<i64> {
    let f = match value {
        Value::Number(n) => n.as_f64()?,
        _ => return None,
    };
    #[allow(
        clippy::cast_possible_truncation,
        reason = "f is whole and within range, so the cast is exact"
    )]
    (f.fract() == 0.0 && range.contains(&f)).then_some(f as i64)
}

fn clean(text: &str, limit: usize) -> bool {
    text.len() <= limit && !text.as_bytes().contains(&0)
}

/// The request for `method` and `params` (null: none), or None when they break the contract.
pub fn parse(method: &str, params: Option<&Map<String, Value>>) -> Option<Value> {
    let (_, known) = KNOWN_PARAMS.iter().find(|(name, _)| *name == method)?;
    let empty = Map::new();
    let params = params.unwrap_or(&empty);
    if !params.keys().all(|key| known.contains(&key.as_str())) {
        return None;
    }
    let text = |key: &str, limit: usize| -> Option<String> {
        params
            .get(key)?
            .as_str()
            .filter(|value| !value.is_empty() && clean(value, limit))
            .map(str::to_owned)
    };
    let list = |key: &str, limit: usize| -> Option<Vec<String>> {
        let Some(raw) = params.get(key) else { return Some(Vec::new()) };
        let values = raw.as_array().filter(|values| values.len() <= MAXIMUM_INSPECT)?;
        let mut out: Vec<String> = Vec::new();
        let mut seen: Vec<String> = Vec::new();
        for value in values {
            let value = value.as_str().filter(|v| !v.is_empty() && clean(v, limit))?;
            let canonical: String = value.nfc().collect();
            if !seen.contains(&canonical) {
                seen.push(canonical);
                out.push(value.to_owned());
            }
        }
        Some(out)
    };
    let src = |limit: usize| text("src", limit);
    let request = match method {
        "link.inspect" => json!({"case": "inspect", "paths": list("paths", MAXIMUM_PATH)?,
                                 "urls": list("urls", MAXIMUM_URL)?}),
        "link.openPath" => {
            let path = text("path", MAXIMUM_PATH)?;
            let line = match params.get("line") {
                None => Value::Null,
                Some(value) => json!(whole(value, 1.0..=10_000_000.0)?),
            };
            json!({"case": "openPath", "path": path, "line": line})
        }
        "image.load" => {
            let src = src(MAXIMUM_URL)?;
            let auto = match params.get("auto") {
                None => false,
                Some(value) => as_bool(value)?,
            };
            json!({"case": "loadImage", "src": src, "auto": auto})
        }
        "media.load" => json!({"case": "loadMedia", "src": src(MAXIMUM_URL)?}),
        "video.frames" => {
            let src = src(MAXIMUM_PATH)?;
            let raw = params.get("times")?.as_array()?;
            if !(1..=MAXIMUM_PICKED).contains(&raw.len()) {
                return None;
            }
            let times = raw
                .iter()
                .map(|value| whole(value, 0.0..=86_400_000.0))
                .collect::<Option<Vec<_>>>()?;
            json!({"case": "videoFrames", "src": src, "times": times})
        }
        "video.info" | "video.probes" | "video.transcript" | "video.quickLook" => {
            let case = match method {
                "video.info" => "videoInfo",
                "video.probes" => "videoProbes",
                "video.transcript" => "videoTranscript",
                _ => "quickLookVideo",
            };
            json!({"case": case, "src": src(MAXIMUM_PATH)?})
        }
        "browser.list" => json!({"case": "listBrowsers"}),
        "browser.openIn" => json!({"case": "openIn", "url": text("url", MAXIMUM_URL)?,
                                   "browserId": text("browserId", MAXIMUM_BROWSER_ID)?}),
        "file.drag" => json!({"case": "dragFile", "path": text("path", MAXIMUM_PATH)?}),
        "image.reveal" | "image.openInPane" | "image.copy" | "image.save" | "image.quickLook"
        | "image.drag" => {
            // `src` is the image itself; the name may be empty (an image without alt text).
            let src = src(MAXIMUM_IMAGE_SOURCE).filter(|src| src.starts_with("data:"))?;
            let name = params.get("name")?.as_str().filter(|name| !name.as_bytes().contains(&0))?;
            let name = image_name(name);
            let case = match method {
                "image.openInPane" => "openImageInPane",
                "image.copy" => "copyImage",
                "image.save" => "saveImage",
                "image.quickLook" => "quickLookImage",
                "image.drag" => "dragImage",
                _ => {
                    let path = match params.get("path") {
                        None => Value::Null,
                        Some(_) => json!(text("path", MAXIMUM_PATH)?),
                    };
                    return Some(
                        json!({"case": "revealImage", "src": src, "name": name, "path": path}),
                    );
                }
            };
            json!({"case": case, "src": src, "name": name})
        }
        "pr.inspect" => {
            let url = text("url", MAXIMUM_URL)?;
            let cached = match params.get("cached") {
                None => false,
                Some(value) => as_bool(value)?,
            };
            json!({"case": "inspectPullRequest", "url": url, "cached": cached})
        }
        "link.preview" => json!({"case": "previewPath", "path": text("path", MAXIMUM_PATH)?}),
        "composer.copy" => {
            // The text may be empty (a selection of attachments only); both keys are required.
            let text =
                params.get("text")?.as_str().filter(|text| clean(text, MAXIMUM_COMPOSER_TEXT))?;
            params.get("items")?;
            json!({"case": "copyComposer", "text": text})
        }
        "composer.copy.staged" => {
            let text = params.get("text")?.as_str().filter(|text| is_uuid(text))?;
            params.get("items")?;
            let order = match params.get("order") {
                None => Value::Null,
                Some(value) => json!(value.as_str().filter(|order| is_uuid(order))?),
            };
            json!({"case": "copyStagedComposer", "text": text, "order": order})
        }
        "composer.copy.begin"
        | "composer.copy.chunk"
        | "composer.copy.finish"
        | "composer.copy.cancel" => {
            let stage = method.replace("composer.copy.", "chat.upload.");
            json!({"case": "stageComposer", "method": stage})
        }
        _ => return None,
    };
    Some(request)
}

/// The `reply_request` op: `{method, params?}` to `{"request": case|null}`; `{"table": true}`
/// to [`table`]. None: a bad shape.
pub fn call(request: &Value) -> Option<Value> {
    if request.get("table").and_then(Value::as_bool) == Some(true) {
        return Some(table());
    }
    let method = request.get("method")?.as_str()?;
    let params = match request.get("params") {
        None | Some(Value::Null) => None,
        Some(Value::Object(params)) => Some(params),
        Some(_) => return Some(json!({"request": null})),
    };
    Some(json!({"request": parse(method, params)}))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn parsed(method: &str, params: Value) -> Option<Value> {
        parse(method, params.as_object())
    }

    #[test]
    fn an_unknown_key_or_method_is_refused() {
        assert!(parsed("link.openPath", json!({"path": "/a", "x": 1})).is_none());
        assert!(parsed("nope", json!({})).is_none());
        assert_eq!(parsed("browser.list", json!({})), Some(json!({"case": "listBrowsers"})));
        assert_eq!(
            call(&json!({"table": true})).unwrap()["params"]["link.preview"],
            json!(["path"])
        );
        assert_eq!(
            call(&json!({"method": "link.preview", "params": 3})),
            Some(json!({"request": null}))
        );
    }

    #[test]
    fn inspect_dedupes_by_canonical_equivalence_and_caps() {
        let request = parsed("link.inspect", json!({"paths": ["/é", "/e\u{301}", "/b"]})).unwrap();
        assert_eq!(request["paths"], json!(["/é", "/b"]));
        assert_eq!(request["urls"], json!([]));
        let many: Vec<String> = (0..65).map(|i| format!("/{i}")).collect();
        assert!(parsed("link.inspect", json!({"paths": many})).is_none());
        assert!(parsed("link.inspect", json!({"paths": [""]})).is_none());
        assert!(parsed("link.inspect", json!({"paths": ["a\u{0}"]})).is_none());
    }

    #[test]
    fn numbers_refuse_bools_and_fractions() {
        assert_eq!(parsed("link.openPath", json!({"path": "/a", "line": 3.0})).unwrap()["line"], 3);
        assert!(parsed("link.openPath", json!({"path": "/a", "line": true})).is_none());
        assert!(parsed("link.openPath", json!({"path": "/a", "line": 0})).is_none());
        assert!(parsed("link.openPath", json!({"path": "/a", "line": 1.5})).is_none());
        assert_eq!(
            parsed("video.frames", json!({"src": "/v", "times": [0, 1000]})).unwrap()["times"],
            json!([0, 1000])
        );
        assert!(parsed("video.frames", json!({"src": "/v", "times": []})).is_none());
        assert!(parsed("video.frames", json!({"src": "/v", "times": [86_400_001]})).is_none());
    }

    #[test]
    fn bools_read_as_swift_reads_them() {
        assert_eq!(parsed("image.load", json!({"src": "https://a/b.png"})).unwrap()["auto"], false);
        assert_eq!(parsed("image.load", json!({"src": "x", "auto": 1})).unwrap()["auto"], true);
        assert!(parsed("image.load", json!({"src": "x", "auto": "yes"})).is_none());
        assert!(parsed("pr.inspect", json!({"url": "u", "cached": "yes"})).is_none());
    }

    #[test]
    fn images_need_data_and_cut_their_names() {
        assert!(parsed("image.copy", json!({"src": "https://a", "name": ""})).is_none());
        let long = "é".repeat(400);
        let request = parsed("image.copy", json!({"src": "data:x", "name": long})).unwrap();
        assert_eq!(request["name"].as_str().unwrap().len(), 512);
        let reveal = parsed("image.reveal", json!({"src": "data:x", "name": "n"})).unwrap();
        assert_eq!(reveal["path"], Value::Null);
        assert!(
            parsed("image.reveal", json!({"src": "data:x", "name": "n", "path": ""})).is_none()
        );
    }

    #[test]
    fn composer_requests() {
        assert!(parsed("composer.copy", json!({"text": "", "items": 0})).is_some());
        assert!(parsed("composer.copy", json!({"text": "x"})).is_none());
        let uuid = "6F9619FF-8B86-D011-B42D-00C04FC964FF";
        assert!(parsed("composer.copy.staged", json!({"text": uuid, "items": 0})).is_some());
        assert!(
            parsed("composer.copy.staged", json!({"text": uuid, "items": 0, "order": "x"}))
                .is_none()
        );
        assert_eq!(
            parsed("composer.copy.chunk", json!({})).unwrap()["method"],
            "chat.upload.chunk"
        );
    }
}
