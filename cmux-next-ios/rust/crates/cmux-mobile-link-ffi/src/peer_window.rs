//! Whether the Mac this phone reached is inside the supported version window, as one typed
//! state the UI renders (hq docs/handbook/phone-cant-reach-the-mac.md, "Version skew"):
//! a Mac outside the window, or one missing a capability the phone needs, reads "Update
//! available"; a probe that got no answer reads "Reconnecting". Never a generic error,
//! never a spinner with no end. Swift reads the `version` service's reply and hands the
//! fields over; these are the rules.
//! Leo, 2026-11-29: "ok well we need to add better gracefulness for all our various version
//! changes like how rex laid out their designs and shit".

/// The oldest link protocol this phone runs well: 2 put control frames ahead of data, made any
/// frame count as life, stopped the reader stalling on one full channel and added `version`.
pub const PHONE_LINK_MIN: u32 = 2;
/// The newest link protocol this phone speaks (`LINK_PROTOCOL` in cmux-mobile-host).
pub const PHONE_LINK_MAX: u32 = 2;

/// What the phone learned from the Mac's `version` service.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct PeerWindowInput {
    /// The reply came. False: the probe timed out or the link dropped under it.
    pub answered: bool,
    /// The Mac closed `version` with `unknown_service`: a host from before link protocol 2.
    pub no_version_service: bool,
    /// The reply's `link`; nil when it had none (read as 1).
    pub link: Option<u32>,
    /// The reply's optional `link_min`: the oldest phone protocol that Mac still serves. A Mac
    /// that does not send it serves every older phone (an absent field picks the old behavior).
    pub link_min: Option<u32>,
    /// The reply's `capabilities`.
    pub capabilities: Vec<String>,
    /// What this screen cannot work without; one missing means the Mac needs an update.
    pub required: Vec<String>,
}

/// Which side an update fixes.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum PeerUpdateSide {
    Mac,
    Phone,
}

/// The Mac's place in the window.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum PeerWindowState {
    /// Inside the window; nothing to show.
    Compatible,
    /// Outside it, or missing `missing`: updating `side` fixes it. The link stays up for what
    /// still works.
    UpdateAvailable { side: PeerUpdateSide, missing: Vec<String> },
    /// The probe got no answer; the link redials and asks again.
    Reconnecting,
}

#[uniffi::export]
pub fn peer_window_resolve(input: PeerWindowInput) -> PeerWindowState {
    let PeerWindowInput { answered, no_version_service, link, link_min, capabilities, required } = input;
    if no_version_service {
        return PeerWindowState::UpdateAvailable { side: PeerUpdateSide::Mac, missing: Vec::new() };
    }
    if !answered {
        return PeerWindowState::Reconnecting;
    }
    if link_min.is_some_and(|min| min > PHONE_LINK_MAX) {
        return PeerWindowState::UpdateAvailable { side: PeerUpdateSide::Phone, missing: Vec::new() };
    }
    // A newer Mac without `link_min` keeps serving this phone: version equality never rejects
    // a peer inside the window.
    let missing: Vec<String> = required.into_iter().filter(|name| !capabilities.contains(name)).collect();
    if link.unwrap_or(1) < PHONE_LINK_MIN || !missing.is_empty() {
        return PeerWindowState::UpdateAvailable { side: PeerUpdateSide::Mac, missing };
    }
    PeerWindowState::Compatible
}

/// The status line for `state`; nil when compatible.
#[uniffi::export]
pub fn peer_window_line(state: PeerWindowState) -> Option<String> {
    match state {
        PeerWindowState::Compatible => None,
        PeerWindowState::UpdateAvailable { side: PeerUpdateSide::Mac, .. } => {
            Some("Update available: update cmux on this Mac".to_owned())
        }
        PeerWindowState::UpdateAvailable { side: PeerUpdateSide::Phone, .. } => {
            Some("Update available: update cmux on this iPhone".to_owned())
        }
        PeerWindowState::Reconnecting => Some("Reconnecting".to_owned()),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn reply(link: Option<u32>) -> PeerWindowInput {
        PeerWindowInput {
            answered: true,
            no_version_service: false,
            link,
            link_min: None,
            capabilities: vec!["removal-v1".into()],
            required: Vec::new(),
        }
    }

    fn mac(missing: &[&str]) -> PeerWindowState {
        PeerWindowState::UpdateAvailable {
            side: PeerUpdateSide::Mac,
            missing: missing.iter().map(|name| (*name).to_owned()).collect(),
        }
    }

    #[test]
    fn a_mac_inside_the_window_is_compatible() {
        assert_eq!(peer_window_resolve(reply(Some(2))), PeerWindowState::Compatible);
    }

    #[test]
    fn a_newer_mac_without_link_min_still_serves_this_phone() {
        assert_eq!(peer_window_resolve(reply(Some(PHONE_LINK_MAX + 3))), PeerWindowState::Compatible);
    }

    #[test]
    fn a_newer_mac_that_dropped_this_phone_asks_for_a_phone_update() {
        let input = PeerWindowInput { link: Some(5), link_min: Some(PHONE_LINK_MAX + 1), ..reply(None) };
        assert_eq!(
            peer_window_resolve(input),
            PeerWindowState::UpdateAvailable { side: PeerUpdateSide::Phone, missing: Vec::new() }
        );
    }

    #[test]
    fn an_old_mac_asks_for_a_mac_update() {
        assert_eq!(peer_window_resolve(reply(None)), mac(&[]));
        assert_eq!(peer_window_resolve(reply(Some(1))), mac(&[]));
        let gone = PeerWindowInput { answered: false, no_version_service: true, ..reply(None) };
        assert_eq!(peer_window_resolve(gone), mac(&[]));
    }

    #[test]
    fn a_missing_capability_names_itself() {
        let input =
            PeerWindowInput { required: vec!["removal-v1".into(), "needs-you-v1".into()], ..reply(Some(2)) };
        assert_eq!(peer_window_resolve(input), mac(&["needs-you-v1"]));
    }

    #[test]
    fn no_answer_is_reconnecting_not_an_error() {
        let input = PeerWindowInput { answered: false, ..reply(None) };
        assert_eq!(peer_window_resolve(input), PeerWindowState::Reconnecting);
        assert_eq!(peer_window_line(PeerWindowState::Reconnecting).as_deref(), Some("Reconnecting"));
    }

    #[test]
    fn every_state_but_compatible_has_a_line() {
        assert_eq!(peer_window_line(PeerWindowState::Compatible), None);
        assert!(peer_window_line(mac(&[])).unwrap().starts_with("Update available"));
    }

    #[test]
    fn the_window_matches_the_host() {
        // cmux-mobile-host's LINK_PROTOCOL; bump PHONE_LINK_MAX with it.
        let host = include_str!("../../cmux-mobile-host/src/services.rs");
        assert!(host.contains(&format!("pub const LINK_PROTOCOL: u32 = {PHONE_LINK_MAX};")));
    }
}
