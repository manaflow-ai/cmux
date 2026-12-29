//! Zero-DOM fast paths for hot `screen_*` FFI operations.

use cmux_rd_screen::cursor_shape::{self, CursorShape, CursorShapeDelivery};
use cmux_rd_screen::demand::{self, Quality, ViewerDemand};
use cmux_rd_screen::geometry::{Rect, Size};
use cmux_rd_screen::quality::{self, Degradation};

use crate::fast_json::{
    FastOutcome, ObjScanner, parse_bool, parse_f64, parse_i64, parse_opt_i64, parse_plain_str,
    push_f64, push_i64, push_opt_i64, push_opt_json_str,
};

pub(crate) fn try_write(operation: &str, request: &[u8], out: &mut Vec<u8>) -> FastOutcome {
    match operation {
        "screen_demand_report" => screen_demand_report(request, out),
        "screen_demand_fit" => screen_demand_fit(request, out),
        "screen_cursor_caps" => screen_cursor_caps(request, out),
        "screen_cursor_drawable" => screen_cursor_drawable(request, out),
        "screen_cursor_prepare" => screen_cursor_prepare(request, out),
        "screen_cursor_finish" => screen_cursor_finish(request, out),
        "screen_quality_encoding" => screen_quality_encoding(request, out),
        _ => FastOutcome::Fallback,
    }
}

#[inline]
fn parse_quality(raw: &[u8]) -> Option<Quality> {
    match raw {
        b"\"auto\"" => Some(Quality::Auto),
        b"\"smooth\"" => Some(Quality::Smooth),
        b"\"low\"" => Some(Quality::Low),
        b"\"medium\"" => Some(Quality::Medium),
        b"\"high\"" => Some(Quality::High),
        _ => None,
    }
}

fn screen_cursor_drawable(request: &[u8], out: &mut Vec<u8>) -> FastOutcome {
    let Some(mut scanner) = ObjScanner::new(request) else {
        return FastOutcome::Fallback;
    };
    let mut has_id = false;
    let mut has_png = false;
    let mut w: Option<f64> = None;
    let mut h: Option<f64> = None;
    let mut hx: Option<f64> = None;
    let mut hy: Option<f64> = None;
    let mut pw: Option<f64> = None;
    let mut ph: Option<f64> = None;
    loop {
        let Ok(next) = scanner.next_field() else {
            return FastOutcome::Fallback;
        };
        let Some((key, raw)) = next else { break };
        match key {
            "id" if !has_id => {
                if parse_plain_str(raw).is_none() {
                    return FastOutcome::Fallback;
                }
                has_id = true;
            }
            "png" if !has_png => {
                if parse_plain_str(raw).is_none() {
                    return FastOutcome::Fallback;
                }
                has_png = true;
            }
            "w" if w.is_none() => {
                let Some(val) = parse_f64(raw) else {
                    return FastOutcome::Fallback;
                };
                w = Some(val);
            }
            "h" if h.is_none() => {
                let Some(val) = parse_f64(raw) else {
                    return FastOutcome::Fallback;
                };
                h = Some(val);
            }
            "hx" if hx.is_none() => {
                let Some(val) = parse_f64(raw) else {
                    return FastOutcome::Fallback;
                };
                hx = Some(val);
            }
            "hy" if hy.is_none() => {
                let Some(val) = parse_f64(raw) else {
                    return FastOutcome::Fallback;
                };
                hy = Some(val);
            }
            "pw" if pw.is_none() => {
                let Some(val) = parse_f64(raw) else {
                    return FastOutcome::Fallback;
                };
                pw = Some(val);
            }
            "ph" if ph.is_none() => {
                let Some(val) = parse_f64(raw) else {
                    return FastOutcome::Fallback;
                };
                ph = Some(val);
            }
            _ => return FastOutcome::Fallback,
        }
    }
    if !has_id || !has_png {
        return FastOutcome::Fallback;
    }
    let (Some(w), Some(h), Some(hx), Some(hy), Some(pw), Some(ph)) = (w, h, hx, hy, pw, ph) else {
        return FastOutcome::Fallback;
    };
    let shape = CursorShape { id: String::new(), png: String::new(), w, h, hx, hy, pw, ph };
    out.extend_from_slice(if shape.is_drawable() {
        b"{\"drawable\":true}"
    } else {
        b"{\"drawable\":false}"
    });
    FastOutcome::Written
}

fn screen_cursor_caps(request: &[u8], out: &mut Vec<u8>) -> FastOutcome {
    let Some(mut scanner) = ObjScanner::new(request) else {
        return FastOutcome::Fallback;
    };
    let mut t: Option<&str> = None;
    let mut s: Option<Option<&str>> = None;
    loop {
        let Ok(next) = scanner.next_field() else {
            return FastOutcome::Fallback;
        };
        let Some((key, raw)) = next else { break };
        match key {
            "t" if t.is_none() => {
                let Some(val) = parse_plain_str(raw) else {
                    return FastOutcome::Fallback;
                };
                t = Some(val);
            }
            "s" if s.is_none() => {
                if raw == b"null" {
                    s = Some(None);
                } else {
                    let Some(val) = parse_plain_str(raw) else {
                        return FastOutcome::Fallback;
                    };
                    s = Some(Some(val));
                }
            }
            _ => return FastOutcome::Fallback,
        }
    }
    let Some(t) = t else {
        return FastOutcome::Fallback;
    };
    let s = s.flatten();
    let pointers = cursor_shape::viewer_draws_pointers(t, s);
    let shapes = cursor_shape::viewer_draws_cursor_shapes(t, s);
    out.extend_from_slice(match (pointers, shapes) {
        (true, true) => b"{\"pointers\":true,\"shapes\":true}",
        (true, false) => b"{\"pointers\":true,\"shapes\":false}",
        (false, true) => b"{\"pointers\":false,\"shapes\":true}",
        (false, false) => b"{\"pointers\":false,\"shapes\":false}",
    });
    FastOutcome::Written
}

fn screen_demand_report(request: &[u8], out: &mut Vec<u8>) -> FastOutcome {
    let Some(mut scanner) = ObjScanner::new(request) else {
        return FastOutcome::Fallback;
    };
    let mut demand: Option<ViewerDemand> = None;
    let mut long_edge: Option<i64> = None;
    let mut display_long_edge: Option<i64> = None;
    let mut pinch: Option<bool> = None;
    let mut now: Option<f64> = None;
    loop {
        let Ok(next) = scanner.next_field() else {
            return FastOutcome::Fallback;
        };
        let Some((key, raw)) = next else { break };
        match key {
            "demand" if demand.is_none() => {
                let Ok(val) = serde_json::from_slice::<ViewerDemand>(raw) else {
                    return FastOutcome::Fallback;
                };
                demand = Some(val);
            }
            "longEdge" if long_edge.is_none() => {
                let Some(val) = parse_i64(raw) else {
                    return FastOutcome::Fallback;
                };
                long_edge = Some(val);
            }
            "displayLongEdge" if display_long_edge.is_none() => {
                let Some(val) = parse_i64(raw) else {
                    return FastOutcome::Fallback;
                };
                display_long_edge = Some(val);
            }
            "pinch" if pinch.is_none() => {
                let Some(val) = parse_bool(raw) else {
                    return FastOutcome::Fallback;
                };
                pinch = Some(val);
            }
            "now" if now.is_none() => {
                let Some(val) = parse_f64(raw) else {
                    return FastOutcome::Fallback;
                };
                now = Some(val);
            }
            _ => return FastOutcome::Fallback,
        }
    }
    let (Some(long_edge), Some(display_long_edge), Some(now)) = (long_edge, display_long_edge, now)
    else {
        return FastOutcome::Fallback;
    };
    let mut demand = demand.unwrap_or_default();
    let changed = demand.report(long_edge, display_long_edge, pinch.unwrap_or(false), now);
    out.extend_from_slice(if changed {
        b"{\"changed\":true,\"demand\":{\"cap\":"
    } else {
        b"{\"changed\":false,\"demand\":{\"cap\":"
    });
    push_opt_i64(out, demand.cap);
    out.extend_from_slice(b",\"lastChange\":");
    match demand.last_change {
        Some(change) => {
            out.extend_from_slice(b"{\"at\":");
            if push_f64(out, change.at).is_err() {
                return FastOutcome::Fallback;
            }
            out.extend_from_slice(if change.raised {
                b",\"raised\":true}"
            } else {
                b",\"raised\":false}"
            });
        }
        None => out.extend_from_slice(b"null"),
    }
    out.extend_from_slice(b",\"pending\":");
    match demand.pending {
        Some(pending) => {
            out.extend_from_slice(b"{\"cap\":");
            push_opt_i64(out, pending.cap);
            out.extend_from_slice(b",\"since\":");
            if push_f64(out, pending.since).is_err() {
                return FastOutcome::Fallback;
            }
            out.push(b'}');
        }
        None => out.extend_from_slice(b"null"),
    }
    out.extend_from_slice(b"}}");
    FastOutcome::Written
}

fn parse_size_fast(raw: &[u8]) -> Option<Size> {
    let mut scanner = ObjScanner::new(raw)?;
    let mut w: Option<f64> = None;
    let mut h: Option<f64> = None;
    while let Some((key, val)) = scanner.next_field().ok()? {
        match key {
            "w" if w.is_none() => w = Some(parse_f64(val)?),
            "h" if h.is_none() => h = Some(parse_f64(val)?),
            _ => return None,
        }
    }
    Some(Size { w: w?, h: h? })
}

fn screen_demand_fit(request: &[u8], out: &mut Vec<u8>) -> FastOutcome {
    let Some(mut scanner) = ObjScanner::new(request) else {
        return FastOutcome::Fallback;
    };
    let mut size: Option<Size> = None;
    let mut cap: Option<Option<i64>> = None;
    let mut demand: Option<Option<i64>> = None;
    let mut quality: Option<Quality> = None;
    let mut scales: Option<bool> = None;
    loop {
        let Ok(next) = scanner.next_field() else {
            return FastOutcome::Fallback;
        };
        let Some((key, raw)) = next else { break };
        match key {
            "size" if size.is_none() => {
                let Some(val) = parse_size_fast(raw) else {
                    return FastOutcome::Fallback;
                };
                size = Some(val);
            }
            "cap" if cap.is_none() => {
                let Some(val) = parse_opt_i64(raw) else {
                    return FastOutcome::Fallback;
                };
                cap = Some(val);
            }
            "demand" if demand.is_none() => {
                let Some(val) = parse_opt_i64(raw) else {
                    return FastOutcome::Fallback;
                };
                demand = Some(val);
            }
            "quality" if quality.is_none() => {
                let Some(val) = parse_quality(raw) else {
                    return FastOutcome::Fallback;
                };
                quality = Some(val);
            }
            "scales" if scales.is_none() => {
                let Some(val) = parse_bool(raw) else {
                    return FastOutcome::Fallback;
                };
                scales = Some(val);
            }
            _ => return FastOutcome::Fallback,
        }
    }
    let (Some(size), Some(quality), Some(scales)) = (size, quality, scales) else {
        return FastOutcome::Fallback;
    };
    let capture = demand::capture_cap(demand.flatten(), quality, scales);
    let fitted = demand::fit(size, cap.flatten());
    out.extend_from_slice(b"{\"captureCap\":");
    push_opt_i64(out, capture);
    out.extend_from_slice(b",\"size\":{\"h\":");
    if push_f64(out, fitted.h).is_err() {
        return FastOutcome::Fallback;
    }
    out.extend_from_slice(b",\"w\":");
    if push_f64(out, fitted.w).is_err() {
        return FastOutcome::Fallback;
    }
    out.extend_from_slice(b"}}");
    FastOutcome::Written
}

fn screen_quality_encoding(request: &[u8], out: &mut Vec<u8>) -> FastOutcome {
    let Some(mut scanner) = ObjScanner::new(request) else {
        return FastOutcome::Fallback;
    };
    let mut quality: Option<Quality> = None;
    let mut source_width: Option<i64> = None;
    let mut source_height: Option<i64> = None;
    let mut host_maximum: Option<Option<i64>> = None;
    let mut viewer_maximum: Option<Option<i64>> = None;
    loop {
        let Ok(next) = scanner.next_field() else {
            return FastOutcome::Fallback;
        };
        let Some((key, raw)) = next else { break };
        match key {
            "quality" if quality.is_none() => {
                let Some(val) = parse_quality(raw) else {
                    return FastOutcome::Fallback;
                };
                quality = Some(val);
            }
            "sourceWidth" if source_width.is_none() => {
                let Some(val) = parse_i64(raw) else {
                    return FastOutcome::Fallback;
                };
                source_width = Some(val);
            }
            "sourceHeight" if source_height.is_none() => {
                let Some(val) = parse_i64(raw) else {
                    return FastOutcome::Fallback;
                };
                source_height = Some(val);
            }
            "hostMaximum" if host_maximum.is_none() => {
                let Some(val) = parse_opt_i64(raw) else {
                    return FastOutcome::Fallback;
                };
                host_maximum = Some(val);
            }
            "viewerMaximum" if viewer_maximum.is_none() => {
                let Some(val) = parse_opt_i64(raw) else {
                    return FastOutcome::Fallback;
                };
                viewer_maximum = Some(val);
            }
            _ => return FastOutcome::Fallback,
        }
    }
    let Some(quality) = quality else {
        return FastOutcome::Fallback;
    };
    let fps = quality::frame_rate(quality, host_maximum.flatten(), viewer_maximum.flatten());
    let enc =
        quality::encoding(quality, source_width.unwrap_or(0), source_height.unwrap_or(0), fps);
    let degradation = match enc.degradation {
        Degradation::MaintainResolution => b"\"maintainResolution\"".as_slice(),
        Degradation::MaintainFramerate => b"\"maintainFramerate\"".as_slice(),
        Degradation::Disabled => b"\"disabled\"".as_slice(),
    };
    out.extend_from_slice(b"{\"encoding\":{\"degradation\":");
    out.extend_from_slice(degradation);
    out.extend_from_slice(b",\"maxBitrate\":");
    push_i64(out, enc.max_bitrate);
    out.extend_from_slice(b",\"maxFramerate\":");
    push_i64(out, enc.max_framerate);
    out.extend_from_slice(b",\"minBitrate\":");
    push_opt_i64(out, enc.min_bitrate);
    out.extend_from_slice(b",\"scaleDown\":");
    if push_f64(out, enc.scale_down).is_err() {
        return FastOutcome::Fallback;
    }
    out.extend_from_slice(b"},\"frameRate\":");
    push_i64(out, fps);
    out.push(b'}');
    FastOutcome::Written
}

fn screen_cursor_finish(request: &[u8], out: &mut Vec<u8>) -> FastOutcome {
    let Some(mut scanner) = ObjScanner::new(request) else {
        return FastOutcome::Fallback;
    };
    let mut delivery: Option<CursorShapeDelivery> = None;
    let mut delivered: Option<bool> = None;
    loop {
        let Ok(next) = scanner.next_field() else {
            return FastOutcome::Fallback;
        };
        let Some((key, raw)) = next else { break };
        match key {
            "delivery" if delivery.is_none() => {
                let Ok(val) = serde_json::from_slice::<CursorShapeDelivery>(raw) else {
                    return FastOutcome::Fallback;
                };
                delivery = Some(val);
            }
            "delivered" if delivered.is_none() => {
                let Some(val) = parse_bool(raw) else {
                    return FastOutcome::Fallback;
                };
                delivered = Some(val);
            }
            _ => return FastOutcome::Fallback,
        }
    }
    let Some(delivered) = delivered else {
        return FastOutcome::Fallback;
    };
    let mut delivery = delivery.unwrap_or_default();
    let shape = delivery.finish(delivered);
    out.extend_from_slice(b"{\"delivery\":");
    if serde_json::to_writer(&mut *out, &delivery).is_err() {
        return FastOutcome::Fallback;
    }
    out.extend_from_slice(b",\"shape\":");
    if push_opt_json_str(out, shape.as_deref()).is_err() {
        return FastOutcome::Fallback;
    }
    out.push(b'}');
    FastOutcome::Written
}

fn screen_cursor_prepare(request: &[u8], out: &mut Vec<u8>) -> FastOutcome {
    let Some(mut scanner) = ObjScanner::new(request) else {
        return FastOutcome::Fallback;
    };
    let mut delivery: Option<CursorShapeDelivery> = None;
    let mut read: Option<Option<CursorShape>> = None;
    let mut display: Option<Rect> = None;
    loop {
        let Ok(next) = scanner.next_field() else {
            return FastOutcome::Fallback;
        };
        let Some((key, raw)) = next else { break };
        match key {
            "delivery" if delivery.is_none() => {
                let Ok(val) = serde_json::from_slice::<CursorShapeDelivery>(raw) else {
                    return FastOutcome::Fallback;
                };
                delivery = Some(val);
            }
            "read" if read.is_none() => {
                if raw == b"null" {
                    read = Some(None);
                } else {
                    let Ok(val) = serde_json::from_slice::<CursorShape>(raw) else {
                        return FastOutcome::Fallback;
                    };
                    read = Some(Some(val));
                }
            }
            "display" if display.is_none() => {
                let Ok(val) = serde_json::from_slice::<Rect>(raw) else {
                    return FastOutcome::Fallback;
                };
                display = Some(val);
            }
            _ => return FastOutcome::Fallback,
        }
    }
    let Some(display) = display else {
        return FastOutcome::Fallback;
    };
    let mut delivery = delivery.unwrap_or_default();
    let read = read.flatten();
    let text = delivery.prepare(read.as_ref(), display);
    out.extend_from_slice(b"{\"delivery\":");
    if serde_json::to_writer(&mut *out, &delivery).is_err() {
        return FastOutcome::Fallback;
    }
    out.extend_from_slice(b",\"text\":");
    if push_opt_json_str(out, text.as_deref()).is_err() {
        return FastOutcome::Fallback;
    }
    out.push(b'}');
    FastOutcome::Written
}
