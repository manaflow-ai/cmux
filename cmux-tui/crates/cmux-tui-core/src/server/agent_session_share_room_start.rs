//! Starting a daemon's link share bridge, and naming the build in links and invites.

use std::sync::Arc;

use serde_json::Value;

use super::super::ShareState;
use super::{DEFAULT_APP_SCHEME, Timing, abandon_share, delete, expired, host, shares, view};
use crate::mux::Mux;

/// Names the build in every `invite_url` of an answer (an invite's, and each listed share's), the way a link's
/// `url` does, so an invite made by a DEV, tagged or RC build opens in that build.
pub(in crate::server) fn name_app_in_invites(answer: &mut Value, app_query: &str) {
    if app_query.is_empty() {
        return;
    }
    let name = |value: &mut Value| {
        if let Some(Value::String(url)) = value.get_mut("invite_url") {
            url.push_str(app_query);
        }
    };
    name(answer);
    if let Some(Value::Array(shares)) = answer.get_mut("shares") {
        shares.iter_mut().for_each(name);
    }
}

pub fn set_link_share_app_scheme(mux: &Arc<Mux>, scheme: Option<&str>) {
    let scheme =
        scheme.filter(|s| *s != DEFAULT_APP_SCHEME && super::super::link::is_cmux_scheme(s));
    *shares(mux).bridge.app_scheme.lock().unwrap_or_else(|e| e.into_inner()) =
        scheme.map(str::to_owned);
}

pub fn start_link_share_bridge(mux: &Arc<Mux>, room: Option<&str>) {
    let shares = shares(mux);
    if !shares.bridge.configure(room, Timing::default()) {
        eprintln!("cmux-tui: the link share room is invalid; link creation is disabled");
    }
    shares.serve(mux);
    let Some(directory) = mux.session_state_directory() else { return };
    let bridged = shares.with(Some(directory.as_path()), |all, _| {
        let mut changed = false;
        for share in all.iter_mut().filter(|s| s.state == ShareState::Provisioning) {
            let bridged = share.room.is_some();
            abandon_share(share, bridged);
            changed = true;
        }
        let ids = all
            .iter()
            // Each active share gets its host socket again, each queued DELETE resumes.
            .filter(|s| (s.state == ShareState::Active && s.room.is_some()) || s.delete_queued())
            .map(|s| s.share_id.clone());
        Ok((ids.collect::<Vec<_>>(), changed))
    });
    for id in bridged.unwrap_or_default() {
        match view(mux, &id) {
            Some(v) if v.delete => delete(mux, &id, None),
            Some(v) if v.state == ShareState::Active => host(mux, &id),
            _ => {}
        }
    }
    expired(shares);
    shares.settle(mux);
}
