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
        hub_namesakes: Some(1),
        phones,
    }
}

// An approved phone with Full access sees and controls this Mac with no prompt, once, at the
// scope it asked; nothing is stored, so the next request is decided again.
#[test]
fn an_approved_full_access_phone_is_allowed_once_at_the_scope_asked() {
    let mut r = request(Some("ios"), "Aziz's iPhone", vec![phone("Aziz's iPhone", Some(true))]);
    assert_eq!(r.why(), Why::ApprovedPhone);
    let a = r.answer().expect("allowed at once");
    assert_eq!((a.decision, a.scope, a.then_permission), (Decision::Once, Scope::Full, None));
    r.requested = Scope::View;
    let a = r.answer().expect("allowed at once");
    assert_eq!((a.decision, a.scope, a.then_permission), (Decision::Once, Scope::View, None));
    // A stored View Only is left as it is: the Full session is this request's alone.
    r.requested = Scope::Full;
    r.stored = Some(Access::View);
    let a = r.answer().expect("allowed at once");
    assert_eq!((a.decision, a.scope, a.then_permission), (Decision::Once, Scope::Full, None));
}

// Every other requester still gets the prompt.
#[test]
fn every_other_requester_still_asks() {
    let paired = || vec![phone("Aziz's iPhone", Some(true))];
    // The person turned the phone's Full access off, or this Mac could not read it.
    let off = request(Some("ios"), "Aziz's iPhone", vec![phone("Aziz's iPhone", Some(false))]);
    assert_eq!((off.why(), off.answer()), (Why::FullAccessOff, None));
    let unknown = request(Some("ios"), "Aziz's iPhone", vec![phone("Aziz's iPhone", None)]);
    assert_eq!((unknown.why(), unknown.answer()), (Why::FullAccessOff, None));
    // Another of the person's computers, or a viewer the hub does not list.
    for platform in [Some("macos"), Some("linux"), Some("windows"), None] {
        let machine = request(platform, "Aziz's iPhone", paired());
        assert_eq!((machine.why(), machine.answer()), (Why::NotAPhone, None));
    }
    // A phone of the account this Mac never paired, or an empty name.
    let stranger = request(Some("ios"), "Other iPhone", paired());
    assert_eq!((stranger.why(), stranger.answer()), (Why::NotPaired, None));
    assert_eq!(request(Some("ios"), "", vec![phone("", Some(true))]).why(), Why::NotPaired);
    // The person set this phone's Mac Screen access to Ask (or this Mac's access was not loaded).
    let mut asks = request(Some("ios"), "Aziz's iPhone", paired());
    asks.stored = Some(Access::Ask);
    assert_eq!((asks.why(), asks.answer()), (Why::PersonChoseAsk, None));
}

// Which phone asks must be certain: the name joins one hub device to one paired phone.
#[test]
fn a_shared_or_changed_name_asks() {
    // Two paired phones share the name, both with Full access.
    let twins = request(
        Some("ios"),
        "iPhone",
        vec![phone("iPhone", Some(true)), phone("iPhone", Some(true))],
    );
    assert_eq!((twins.why(), twins.answer()), (Why::NameShared, None));
    // Another of the account's hub devices has the name too, or the hub's count is unknown.
    for namesakes in [Some(2), Some(0), None] {
        let mut r = request(Some("ios"), "iPhone", vec![phone("iPhone", Some(true))]);
        r.hub_namesakes = namesakes;
        assert_eq!((r.why(), r.answer()), (Why::NameShared, None), "{namesakes:?}");
    }
    let mut missing = request(Some("ios"), "iPhone", vec![]);
    missing.hub_namesakes = None;
    assert_eq!(missing.why(), Why::NotPaired);
    // Whole names only: the pairing's 64 characters never stand for a longer hub name, and a
    // name that differs in case or ends early is another name.
    let long = "x".repeat(80);
    let r = request(Some("ios"), &long, vec![phone(&"x".repeat(64), Some(true))]);
    assert_eq!(r.why(), Why::NotPaired);
    for other in ["aziz's iphone", "Aziz's iPhon", "Aziz's iPhone "] {
        let r = request(Some("ios"), other, vec![phone("Aziz's iPhone", Some(true))]);
        assert_eq!(r.why(), Why::NotPaired, "{other}");
    }
}
