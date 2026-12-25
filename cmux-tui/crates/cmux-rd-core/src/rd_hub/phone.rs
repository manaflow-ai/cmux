//! A Screen Sharing request from a phone this Mac approved (cmux-next-ios SECURITY.md, T45,
//! "Screen Sharing from an approved phone"): an approved phone has the Mac app's rights, so its
//! request to see or control this Mac is allowed at once, once, at the scope it asked. Nothing is
//! stored: the next request is decided again, so a phone whose Full access goes off, or that is
//! removed, asks from then on, and an access the person stored (View Only) stays as it was.
//! Every other request still asks the person.
//!
//! The hub admits only devices signed in to this Mac's own account, and says which platform each
//! registered as; the phone's hub record and its pairing here hold different keys (the hub's
//! `viewerKeyFingerprint` matches nothing the pairing stores), so the two join by the name the
//! phone gives both (`DeviceInstanceName`), compared whole: the hub refuses a name over 100
//! characters and never shortens one, and the pairing keeps 64, so a longer name asks. Any doubt
//! asks: a name another of the account's hub devices also has, a name no paired phone or more than
//! one has, or a paired phone of that name whose Full access is off or could not be read.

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
    /// How many of the account's hub devices carry `viewer_name` (`None`: unknown).
    #[serde(default)]
    pub hub_namesakes: Option<u32>,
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
    /// Another hub device of the account, or another paired phone, has the same name (or the
    /// hub's count is unknown): which phone asks is not certain.
    NameShared,
    /// The person turned Full access off for that phone, or it could not be read.
    FullAccessOff,
    /// The person set this device's Mac Screen access to Ask in Settings > Devices.
    PersonChoseAsk,
}

impl PhoneRequest {
    /// Why this request is answered at once, or asks.
    pub fn why(&self) -> Why {
        if self.viewer_platform.as_deref() != Some("ios") {
            return Why::NotAPhone;
        }
        let named = |p: &&PairedPhone| !p.name.is_empty() && p.name == self.viewer_name;
        let paired: Vec<&PairedPhone> = self.phones.iter().filter(named).collect();
        let [phone] = paired.as_slice() else {
            return if paired.is_empty() { Why::NotPaired } else { Why::NameShared };
        };
        if self.hub_namesakes != Some(1) {
            return Why::NameShared;
        }
        if phone.full_access != Some(true) {
            return Why::FullAccessOff;
        }
        if self.stored == Some(Access::Ask) {
            return Why::PersonChoseAsk;
        }
        Why::ApprovedPhone
    }

    /// What the hub is told at once (Allow Once at the scope asked: nothing is stored, so every
    /// request is decided again), or `None`: the prompt asks the person.
    pub fn answer(&self) -> Option<Answer> {
        (self.why() == Why::ApprovedPhone).then(|| ApprovalChoice::Once.answer(self.requested))
    }
}

#[cfg(test)]
#[path = "phone_tests.rs"]
mod tests;
