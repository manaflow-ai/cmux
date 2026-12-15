use super::*;
use serde_json::json;
use std::sync::{Arc, Mutex as StdMutex};

const PIN: &str = "pinned@example.com";
const OTHER: &str = "other@example.com";
const THIRD: &str = "third@example.com";

fn sign_in(email: &str, access: &str) -> Vec<u8> {
    json!({"token": {"access_token": access}, "auth_method": "consumer", "id_token_email": email})
        .to_string()
        .into_bytes()
}

fn none_out(_: &str) -> bool {
    false
}

#[test]
fn a_refresh_by_another_account_puts_the_pinned_one_back() {
    let saved = vec![PIN.to_owned()];
    assert_eq!(decide(Some(PIN), PIN, &saved, &mut none_out), Action::Save);
    assert_eq!(decide(Some(OTHER), PIN, &saved, &mut none_out), Action::Restore(PIN.into()));
    // A pinned account never signed in here has no copy to put back.
    assert_eq!(decide(Some(OTHER), PIN, &[], &mut none_out), Action::Keep);
    assert_eq!(decide(None, PIN, &saved, &mut none_out), Action::Keep);
}

#[test]
fn an_account_with_no_quota_left_is_never_chosen() {
    let saved = vec![OTHER.to_owned(), PIN.to_owned(), THIRD.to_owned()];
    // Pinned out: the first saved account with quota left, not the one just written.
    let mut pin_and_other_out = |a: &str| a == PIN || a == OTHER;
    assert_eq!(
        decide(Some(OTHER), PIN, &saved, &mut pin_and_other_out),
        Action::Restore(THIRD.into())
    );
    assert_eq!(decide(Some(THIRD), PIN, &saved, &mut pin_and_other_out), Action::Save);
    // Every account out: leave the sign-in alone and refuse.
    assert_eq!(decide(Some(OTHER), PIN, &saved, &mut |_| true), Action::Refuse);
    // The pinned one resets: back on it.
    assert_eq!(decide(Some(THIRD), PIN, &saved, &mut none_out), Action::Restore(PIN.into()));
}

#[test]
fn usage_with_an_empty_gemini_bucket_is_exhausted_until_its_reset() {
    let bucket = |f: f64, at: &str| json!({"remaining_fraction": f, "reset_time": at});
    let usage = |weekly: f64| {
        json!({"command": {"data": {"groups": [
            {"name": "Gemini Models", "buckets": [
                bucket(weekly, "2026-12-12T09:00:00Z"), bucket(0.4, "2026-12-08T12:00:00Z")]},
            {"name": "Claude and GPT models", "buckets": [bucket(0.0, "2026-12-09T05:00:00Z")]}
        ]}}})
    };
    let until = exhausted_until(&usage(0.0)).expect("used up");
    let want = chrono::DateTime::parse_from_rfc3339("2026-12-12T09:00:00Z").unwrap();
    assert_eq!(until, SystemTime::from(want.with_timezone(&chrono::Utc)));
    assert_eq!(exhausted_until(&usage(0.47)), None, "an empty Claude bucket is not Gemini's");
    assert_eq!(exhausted_until(&json!({"status": "SUCCESS"})), None);
}

struct FakeProbe(Arc<StdMutex<Vec<String>>>);
impl QuotaProbe for FakeProbe {
    fn probe(&mut self, sign_in: &[u8]) -> Option<SystemTime> {
        let email = email_of(sign_in)?;
        let out = self.0.lock().unwrap().contains(&email);
        out.then(|| SystemTime::now() + Duration::from_secs(3600))
    }
}

struct FakeKeychain(Arc<StdMutex<Vec<String>>>);
impl Keychain for FakeKeychain {
    fn write(&mut self, sign_in: &[u8]) {
        self.0.lock().unwrap().push(email_of(sign_in).unwrap_or_default());
    }
}

#[test]
fn the_guard_undoes_another_accounts_refresh_and_follows_quota() {
    let home = tempfile::tempdir().unwrap();
    let acpmux = tempfile::tempdir().unwrap();
    std::fs::write(acpmux.path().join("config.json"), json!({CONFIG_KEY: PIN}).to_string())
        .unwrap();
    let out = Arc::new(StdMutex::new(Vec::new()));
    let keychain = Arc::new(StdMutex::new(Vec::new()));
    let mut guard = Guard::new(home.path().to_owned(), acpmux.path());
    guard.probe = Box::new(FakeProbe(out.clone()));
    guard.keychain = Box::new(FakeKeychain(keychain.clone()));
    let file = guard.token_file();
    std::fs::create_dir_all(file.parent().unwrap()).unwrap();
    let mut chosen = chosen();
    let read = || email_of(&std::fs::read(&file).unwrap());

    // Signed in on the pinned account: its copy is kept.
    std::fs::write(&file, sign_in(PIN, "a1")).unwrap();
    assert_eq!(guard.reconcile(), Action::Save);
    assert_eq!(chosen.borrow_and_update().as_deref(), Some(PIN));
    // A refresh on the same account: saved again, never undone.
    std::fs::write(&file, sign_in(PIN, "a2")).unwrap();
    assert_eq!(guard.reconcile(), Action::Save);
    // Another agy's refresh writes another account: the pinned one goes back, keychain too.
    std::fs::write(&file, sign_in(OTHER, "b1")).unwrap();
    assert_eq!(guard.reconcile(), Action::Restore(PIN.into()));
    assert_eq!(read().as_deref(), Some(PIN));
    assert_eq!(*keychain.lock().unwrap(), vec![PIN.to_owned()]);
    let restored = std::fs::read(&file).unwrap();
    assert!(String::from_utf8_lossy(&restored).contains("a2"), "the newest pinned copy");

    // A session whose agent started while the file named the other account must restart.
    std::fs::write(&file, sign_in(OTHER, "b2")).unwrap();
    STARTED.lock().unwrap().get_or_insert_with(HashMap::new).insert("s-other".into(), OTHER.into());
    STARTED.lock().unwrap().get_or_insert_with(HashMap::new).insert("s-pin".into(), PIN.into());
    assert!(started_elsewhere("s-other", PIN));
    assert!(!started_elsewhere("s-pin", PIN));

    // The pinned account runs out: the other account (quota left) is kept, and announced.
    out.lock().unwrap().push(PIN.to_owned());
    guard.quota.clear();
    assert_eq!(guard.reconcile(), Action::Save);
    assert_eq!(chosen.borrow_and_update().as_deref(), Some(OTHER));
    assert!(started_elsewhere("s-pin", OTHER), "the pinned account's sessions move off it");
    assert!(refused("antigravity").is_ok());

    // Both out: nothing is switched and a new Antigravity session is refused.
    out.lock().unwrap().push(OTHER.to_owned());
    guard.quota.clear();
    assert_eq!(guard.reconcile(), Action::Refuse);
    assert_eq!(read().as_deref(), Some(OTHER));
    assert!(refused("antigravity").unwrap_err().contains("out of Gemini quota"));
    assert!(refused("claude").is_ok(), "only Antigravity starts are refused");

    // The pinned one resets: it goes back in, new sessions start again.
    out.lock().unwrap().clear();
    guard.quota.clear();
    assert_eq!(guard.reconcile(), Action::Restore(PIN.into()));
    assert_eq!(read().as_deref(), Some(PIN));
    assert!(refused("antigravity").is_ok());
}
