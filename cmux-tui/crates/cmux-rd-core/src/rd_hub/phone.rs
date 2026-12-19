//! A Screen Sharing request from a phone this Mac approved (cmux-next-ios SECURITY.md, T45,
//! "Screen Sharing from an approved phone"): an approved phone has the Mac app's rights, so its
//! request to see or control this Mac is answered at once, without the approval prompt, and
//! remembered as the prompt's Allow is (the hub's Always at Full Control, which Settings > Devices
//! lists and the person can lower or remove). Every other request still asks the person.
//!
//! The hub admits only devices signed in to this Mac's own account, and says which platform each
//! registered as; the phone's hub record and its pairing here hold different keys, so the two join
//! by the name the phone gives both (`DeviceInstanceName`). A name the request shares with no
//! paired phone asks, and so does any paired phone of that name whose Full access the person
//! turned off or this Mac could not read.

use super::access::{Access, Answer, ApprovalChoice, Scope};
use serde::{Deserialize, Serialize};

/// A phone this Mac paired (Allow iPhone Connections on), with its Full access switch
/// (Settings > Devices; `None` when acpmux's record of it could not be read).
#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
pub struct PairedPhone {
    pub name: String,
    #[serde(default)]
    pub full_access: Option<bool>,
}

/// One pending request as the host sees it.
#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
pub struct PhoneRequest {
    /// The scope the viewer asked for.
    pub requested: Scope,
    /// The viewer's name, as the hub sent it.
    #[serde(default)]
    pub viewer_name: String,
    /// The viewer's platform as the hub lists it (`ios`, `macos`, `linux`, `windows`); `None`
    /// when the hub does not list the viewer.
    #[serde(default)]
    pub viewer_platform: Option<String>,
    /// The access this Mac stored for the viewer (`None`: no row, the hub's own-device default).
    #[serde(default)]
    pub stored: Option<Access>,
    /// The phones this Mac paired.
    #[serde(default)]
    pub phones: Vec<PairedPhone>,
}

/// Why a request is answered at once or asks the person.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum Why {
    /// A phone this Mac paired, with Full access on: allowed at once.
    ApprovedPhone,
    /// Another of the person's computers, or a device the hub does not list as a phone.
    NotAPhone,
    /// No phone of that name is paired with this Mac.
    NotPaired,
    /// The person turned Full access off for that phone, or it could not be read.
    FullAccessOff,
    /// The person set this device's Mac Screen access to Ask in Settings > Devices.
    PersonChoseAsk,
}

/// The longest name a pairing keeps (`MobileHostPairRequest.name`).
const NAME_CHARS: usize = 64;

fn same_name(a: &str, b: &str) -> bool {
    !a.is_empty() && a.chars().take(NAME_CHARS).eq(b.chars().take(NAME_CHARS))
}

impl PhoneRequest {
    /// Why this request is answered at once, or asks.
    pub fn why(&self) -> Why {
        if self.viewer_platform.as_deref() != Some("ios") {
            return Why::NotAPhone;
        }
        let paired: Vec<&PairedPhone> =
            self.phones.iter().filter(|p| same_name(&p.name, &self.viewer_name)).collect();
        if paired.is_empty() {
            return Why::NotPaired;
        }
        if paired.iter().any(|p| p.full_access != Some(true)) {
            return Why::FullAccessOff;
        }
        if self.stored == Some(Access::Ask) {
            return Why::PersonChoseAsk;
        }
        Why::ApprovedPhone
    }

    /// What the hub is told at once (the prompt's Allow at Full Control, so moving from View to
    /// Full does not ask again), or `None`: the prompt asks the person.
    pub fn answer(&self) -> Option<Answer> {
        (self.why() == Why::ApprovedPhone)
            .then(|| ApprovalChoice::AlwaysFull.answer(self.requested))
    }
}

#[cfg(test)]
#[path = "phone_tests.rs"]
mod tests;
