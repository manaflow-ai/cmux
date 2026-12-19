use super::*;
use crate::rd_hub::access::Decision;

fn phone(name: &str, full_access: Option<bool>) -> PairedPhone {
    PairedPhone { name: name.to_owned(), full_access }
}

fn request(platform: Option<&str>, name: &str, phones: Vec<PairedPhone>) -> PhoneRequest {
    PhoneRequest {
        requested: Scope::Full,
        viewer_name: name.to_owned(),
        viewer_platform: platform.map(str::to_owned),
        stored: None,
        phones,
    }
}

// An approved phone with Full access sees and controls this Mac with no prompt, remembered as
// the prompt's Allow at Full Control (a View request stores Full, so Full never asks again).
#[test]
fn an_approved_full_access_phone_is_allowed_at_once() {
    let mut r = request(Some("ios"), "Aziz's iPhone", vec![phone("Aziz's iPhone", Some(true))]);
    assert_eq!(r.why(), Why::ApprovedPhone);
    let a = r.answer().expect("allowed at once");
    assert_eq!((a.decision, a.scope, a.then_permission), (Decision::Always, Scope::Full, None));
    r.requested = Scope::View;
    let a = r.answer().expect("allowed at once");
    assert_eq!(
        (a.decision, a.scope, a.then_permission),
        (Decision::Always, Scope::View, Some(Access::Full))
    );
    // View Only remembered from an earlier Allow does not hold it back from Full Control.
    r.requested = Scope::Full;
    r.stored = Some(Access::View);
    assert_eq!(r.why(), Why::ApprovedPhone);
}

// Every other requester still gets the prompt.
#[test]
fn every_other_requester_still_asks() {
    let paired = || vec![phone("Aziz's iPhone", Some(true))];
    // The person turned the phone's Full access off, or this Mac could not read it.
    let off = request(Some("ios"), "Aziz's iPhone", vec![phone("Aziz's iPhone", Some(false))]);
    assert_eq!((off.why(), off.answer()), (Why::FullAccessOff, None));
    let unknown = request(Some("ios"), "Aziz's iPhone", vec![phone("Aziz's iPhone", None)]);
    assert_eq!(unknown.answer(), None);
    // Two paired phones share the name and one has Full access off: ask.
    let twins = request(
        Some("ios"),
        "iPhone",
        vec![phone("iPhone", Some(true)), phone("iPhone", Some(false))],
    );
    assert_eq!(twins.why(), Why::FullAccessOff);
    // Another of the person's computers, or a viewer the hub does not list.
    for platform in [Some("macos"), Some("linux"), Some("windows"), None] {
        let machine = request(platform, "Aziz's iPhone", paired());
        assert_eq!((machine.why(), machine.answer()), (Why::NotAPhone, None));
    }
    // A phone of the account this Mac never paired, or an empty name.
    let stranger = request(Some("ios"), "Other iPhone", paired());
    assert_eq!((stranger.why(), stranger.answer()), (Why::NotPaired, None));
    assert_eq!(request(Some("ios"), "", vec![phone("", Some(true))]).why(), Why::NotPaired);
    // The person set this phone's Mac Screen access to Ask.
    let mut asks = request(Some("ios"), "Aziz's iPhone", paired());
    asks.stored = Some(Access::Ask);
    assert_eq!((asks.why(), asks.answer()), (Why::PersonChoseAsk, None));
}

// The pairing keeps 64 characters of a name; the hub keeps more.
#[test]
fn a_long_name_joins_on_the_characters_the_pairing_keeps() {
    let long = "x".repeat(80);
    let r = request(Some("ios"), &long, vec![phone(&"x".repeat(64), Some(true))]);
    assert_eq!(r.why(), Why::ApprovedPhone);
}
