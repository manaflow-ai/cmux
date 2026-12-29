//! Screenshots (`Page.captureScreenshot`).

use super::driver::Inner;
use crate::protocol::{DriverError, timeout_of};
use cmux_json::JsonSet as _;
use serde_json::{Value, json};
use std::time::Instant;

/// A tab's turn to capture: one screenshot or PDF of a tab at a time.
/// Chromium answers overlapping `Page.captureScreenshot` calls of one page
/// with the wrong region (a clipped capture changes the page's emulation
/// while it runs; parity 32 got another part of the page). The turn ends
/// when this is dropped.
pub(super) struct CaptureTurn<'a> {
    inner: &'a Inner,
    target_id: String,
}

impl Drop for CaptureTurn<'_> {
    fn drop(&mut self) {
        if let Some(tab) = self.inner.lock().tabs.get_mut(&self.target_id) {
            tab.capturing = false;
        }
        self.inner.changed.notify_all();
    }
}

impl Inner {
    /// Waits (until `deadline`) for the tab's other capture to end, then
    /// takes the turn.
    pub(super) fn capture_turn(
        &self,
        target_id: &str,
        deadline: Instant,
    ) -> Result<CaptureTurn<'_>, DriverError> {
        self.wait_for_mut(target_id, deadline, "the tab's other capture", |tab| {
            (!tab.capturing).then(|| {
                tab.capturing = true;
                Ok(())
            })
        })?;
        Ok(CaptureTurn { inner: self, target_id: target_id.to_owned() })
    }

    pub(super) fn screenshot(&self, params: &Value) -> Result<Value, DriverError> {
        let session = self.session(params)?;
        let deadline = Instant::now().checked_add(timeout_of(params)).unwrap_or_else(Instant::now);
        let _turn = self.capture_turn(&session.target_id, deadline)?;
        let format = match params.get("format").and_then(Value::as_str) {
            None | Some("png") => "png",
            Some("jpeg") => "jpeg",
            Some("webp") => "webp",
            Some(other) => {
                return Err(DriverError::invalid(format!(
                    "format: expected png, jpeg or webp, got {other:?}"
                )));
            }
        };
        let mut args = json!({"format": format, "fromSurface": true});
        if format != "png"
            && let Some(quality) = params.get("quality").and_then(Value::as_f64)
        {
            let q = format!("{:.0}", quality.clamp(0.0, 100.0).trunc()).parse::<i64>().unwrap_or(0);
            args.set("quality", json!(q));
        }
        let mut size: Option<(f64, f64)> = None;
        if let Some(clip) = params.get("clip").filter(|clip| clip.is_object()) {
            let read = |name: &str| clip.get(name).and_then(Value::as_f64).unwrap_or(0.0);
            let (width, height) = (read("width"), read("height"));
            if width <= 0.0 || height <= 0.0 {
                return Err(DriverError::invalid("clip: width and height must be positive"));
            }
            // CDP clips are in document coordinates; the protocol's are viewport ones.
            let metrics =
                self.send_until(&session, "Page.getLayoutMetrics", json!({}), deadline)?;
            let viewport = metrics.get("cssVisualViewport");
            let page_x =
                viewport.and_then(|v| v.get("pageX")).and_then(Value::as_f64).unwrap_or(0.0);
            let page_y =
                viewport.and_then(|v| v.get("pageY")).and_then(Value::as_f64).unwrap_or(0.0);
            args.set("clip", json!({"x": read("x") + page_x, "y": read("y") + page_y, "width": width, "height": height, "scale": 1}));
            size = Some((width, height));
        } else if params.get("fullPage").and_then(Value::as_bool) == Some(true) {
            let metrics =
                self.send_until(&session, "Page.getLayoutMetrics", json!({}), deadline)?;
            let content = metrics.get("cssContentSize");
            let width =
                content.and_then(|c| c.get("width")).and_then(Value::as_f64).unwrap_or(0.0).ceil();
            let height =
                content.and_then(|c| c.get("height")).and_then(Value::as_f64).unwrap_or(0.0).ceil();
            args.set("clip", json!({"x": 0, "y": 0, "width": width, "height": height, "scale": 1}));
            args.set("captureBeyondViewport", json!(true));
            size = Some((width, height));
        }
        let shot = self.send_until(&session, "Page.captureScreenshot", args, deadline)?;
        let data = shot
            .get("data")
            .and_then(Value::as_str)
            .ok_or_else(|| DriverError::invalid("Page.captureScreenshot returned no data"))?;
        let (width, height) = png_size(data)
            .map(|(w, h)| (f64::from(w), f64::from(h)))
            .or(size)
            .unwrap_or_else(|| {
                self.lock()
                    .tabs
                    .get(&session.target_id)
                    .map(|tab| tab.viewport)
                    .unwrap_or((0.0, 0.0))
            });
        Ok(json!({"base64": data, "width": width, "height": height}))
    }
}

/// Width and height from a base64 PNG's IHDR chunk (bytes 16..24), without
/// decoding the whole image.
pub(super) fn png_size(base64: &str) -> Option<(u32, u32)> {
    let prefix = base64.as_bytes().get(..32)?;
    let (chunks, _) = prefix.as_chunks::<4>();
    let mut bytes = [0u8; 24];
    for (out, &chunk) in bytes.chunks_exact_mut(3).zip(chunks) {
        let mut acc: u32 = 0;
        for c in chunk {
            let v = match c {
                b'A'..=b'Z' => c.wrapping_sub(b'A'),
                b'a'..=b'z' => c.wrapping_sub(b'a').wrapping_add(26),
                b'0'..=b'9' => c.wrapping_sub(b'0').wrapping_add(52),
                b'+' => 62,
                b'/' => 63,
                _ => return None,
            };
            acc = (acc << 6) | u32::from(v);
        }
        let [_, b0, b1, b2] = acc.to_be_bytes();
        out.copy_from_slice(&[b0, b1, b2]);
    }
    if bytes.get(..8) != Some(&[0x89, b'P', b'N', b'G', 0x0d, 0x0a, 0x1a, 0x0a][..])
        || bytes.get(12..16) != Some(b"IHDR".as_slice())
    {
        return None;
    }
    let width = u32::from_be_bytes(bytes.get(16..20)?.try_into().ok()?);
    let height = u32::from_be_bytes(bytes.get(20..24)?.try_into().ok()?);
    Some((width, height))
}

#[cfg(test)]
#[path = "capture_tests.rs"]
mod tests;
