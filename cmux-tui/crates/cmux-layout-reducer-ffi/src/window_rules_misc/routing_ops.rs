//! The `window_notification_routing_*` ops: a notification strip press's mouse-up, drag and hold rules,
//! which views a pass shows, and the approval, pet-reply and web-click routing (the app's
//! `NotificationCenterService` rules).

use cmux_window_rules::notification_routing;
use serde::Deserialize;
use serde_json::{Value, json};

use super::{read, value};
use crate::ERR_INVALID;

/// The facts of a `window_notification_routing_*` op (each op reads the fields it needs).
#[derive(Deserialize, Default)]
#[serde(rename_all = "camelCase", default)]
struct RoutingFacts {
    dragged: bool,
    down: (f64, f64),
    at: (f64, f64),
    distance: f64,
    target_current: bool,
    pane_ready: bool,
    synthetic: bool,
    left_button_down: bool,
    any_holds: bool,
    press_active: bool,
    all: Vec<String>,
    holds: Vec<String>,
    previous: Vec<String>,
    delivered: bool,
    app_active: bool,
    shown: bool,
    focused: bool,
    approval: notification_routing::ApprovalFacts,
    marker: Option<(i64, bool)>,
    id: i64,
    banner: String,
    always: bool,
    hands_wired: bool,
    answered: bool,
    reply: notification_routing::ReplyFacts,
    order: Vec<String>,
    limit: Option<usize>,
}

pub(super) fn respond(operation: &[u8], request: &[u8]) -> Result<Value, i32> {
    let answer = match operation {
        // A strip press's mouse-up, drag and hold rules (the app's `NotificationCenterService+StripPress`).
        b"window_notification_routing_press_drags" => {
            let f: RoutingFacts = read(request)?;
            json!({ "dragged": notification_routing::press_drags(f.dragged, f.down, f.at, f.distance) })
        }
        b"window_notification_routing_press_release" => {
            let f: RoutingFacts = read(request)?;
            value(notification_routing::press_release(
                f.dragged,
                f.down,
                f.at,
                f.distance,
                f.target_current,
                f.pane_ready,
            ))?
        }
        b"window_notification_routing_press_resolves_at_once" => {
            let f: RoutingFacts = read(request)?;
            json!({ "atOnce": notification_routing::press_resolves_at_once(f.synthetic, f.left_button_down) })
        }
        b"window_notification_routing_holds_end" => {
            let f: RoutingFacts = read(request)?;
            json!({ "ends": notification_routing::holds_end(f.any_holds, f.press_active) })
        }
        b"window_notification_routing_view_pass" => {
            let f: RoutingFacts = read(request)?;
            value(notification_routing::view_pass(&f.all, &f.holds, &f.previous))?
        }
        b"window_notification_routing_alert_settles" => {
            let f: RoutingFacts = read(request)?;
            json!({ "settles": notification_routing::alert_settles(f.delivered), "waitMs": notification_routing::PROGRAM_ALERT_WAIT_MS })
        }
        b"window_notification_routing_seen" => {
            let f: RoutingFacts = read(request)?;
            value(notification_routing::seen(f.app_active, f.shown, f.focused))?
        }
        b"window_notification_routing_approval" => {
            let f: RoutingFacts = read(request)?;
            json!({
                "applies": notification_routing::approval_applies(f.approval),
                "stillUnread": notification_routing::approval_still_unread(f.marker, f.id),
                "route": notification_routing::approval_route(&f.banner, f.always, f.hands_wired),
                "step": notification_routing::approval_step(f.answered),
            })
        }
        b"window_notification_routing_pet_reply" => {
            let f: RoutingFacts = read(request)?;
            json!({ "allowed": notification_routing::pet_reply_allowed(f.reply) })
        }
        b"window_notification_routing_web_click_added" => {
            let f: RoutingFacts = read(request)?;
            let (order, evicted) = notification_routing::web_click_added(
                &f.order,
                &f.banner,
                f.limit.unwrap_or(notification_routing::WEB_CLICK_LIMIT),
            );
            json!({ "order": order, "evicted": evicted })
        }
        _ => return Err(ERR_INVALID),
    };
    Ok(answer)
}
