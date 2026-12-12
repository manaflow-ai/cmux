use super::*;
use std::cell::RefCell;

use crate::cli::key_broker::{self as broker, Command as BrokerCommand};

const SERVICE_TOKEN: &str = "svc-id:svc-secret";

fn words(text: &str) -> Vec<String> {
    text.split_whitespace().map(str::to_owned).collect()
}

/// One recorded call: method, path under the API, the Authorization header, body.
type Call = (String, String, String, Option<Value>);

/// Answers PlanetScale calls and records every call. Bearer calls are an error: PlanetScale's
/// service tokens are never sent as a bearer.
#[derive(Default)]
struct FakePlanetScale {
    calls: RefCell<Vec<Call>>,
    /// The new password's answer leaves this field out.
    omit: Option<&'static str>,
    deny_org: bool,
}

impl FakePlanetScale {
    fn paths(&self) -> Vec<String> {
        self.calls.borrow().iter().map(|(m, p, _, _)| format!("{m} {p}")).collect()
    }
}

impl Http for FakePlanetScale {
    fn call(&self, _: &str, url: &str, _: &str, _: Option<&Value>) -> Result<(u16, Value), String> {
        Err(format!("{url}: sent as a bearer"))
    }

    fn call_with_authorization(
        &self,
        method: &str,
        url: &str,
        authorization: &str,
        body: Option<&Value>,
    ) -> Result<(u16, Value), String> {
        let path = url.strip_prefix(API).ok_or("not PlanetScale")?.to_owned();
        self.calls.borrow_mut().push((
            method.into(),
            path.clone(),
            authorization.into(),
            body.cloned(),
        ));
        let passwords = "/organizations/acme/databases/next/branches/main/passwords";
        match (method, path.as_str()) {
            ("GET", "/organizations/acme/databases") if self.deny_org => {
                Ok((403, json!({"code": "forbidden", "message": "Forbidden"})))
            }
            ("GET", "/organizations/acme/databases") => Ok((200, json!({"data": []}))),
            ("POST", p) if p == passwords => {
                let mut answer = json!({
                    "id": "pw123",
                    "username": "user-value",
                    "plain_text": "password-value",
                    "access_host_url": "host-value",
                });
                if let (Some(field), Some(fields)) = (self.omit, answer.as_object_mut()) {
                    fields.remove(field);
                }
                Ok((201, answer))
            }
            ("DELETE", p) if p == format!("{passwords}/pw123") => Ok((204, Value::Null)),
            _ => Ok((404, json!({"message": "Not Found"}))),
        }
    }
}

#[derive(Default)]
struct FakeSinks {
    put: RefCell<Vec<(String, String)>>,
    saved: RefCell<Vec<(String, String)>>,
    asked: RefCell<Vec<String>>,
    /// Every put after this many succeed fails.
    fail_after: Option<usize>,
}

impl Sinks for FakeSinks {
    fn provider_token(&self, account: &str) -> Result<Zeroizing<String>, String> {
        assert_eq!(account, "planetscale/acme");
        Ok(Zeroizing::new(SERVICE_TOKEN.into()))
    }
    fn save_provider_token(&self, account: &str, token: &str) -> Result<(), String> {
        self.saved.borrow_mut().push((account.into(), token.into()));
        Ok(())
    }
    fn read_bootstrap(&self) -> Result<Zeroizing<String>, String> {
        Err("the Cloudflare prompt is not PlanetScale's".into())
    }
    fn read_provider_token(&self, label: &str) -> Result<Zeroizing<String>, String> {
        self.asked.borrow_mut().push(label.into());
        Ok(Zeroizing::new(SERVICE_TOKEN.into()))
    }
    fn put(&self, _: &Store, name: &str, value: &str) -> Result<(), String> {
        if self.fail_after.is_some_and(|n| self.put.borrow().len() >= n) {
            return Err("gh refused".into());
        }
        self.put.borrow_mut().push((name.into(), value.into()));
        Ok(())
    }
}

fn parsed(text: &str) -> Command {
    match broker::parse(&words(text)) {
        Ok(BrokerCommand::PlanetScale(command)) => command,
        other => panic!("{text:?} parsed to {other:?}"),
    }
}

fn parse_error(text: &str) -> String {
    match broker::parse(&words(text)) {
        Err(error) => error.0,
        Ok(other) => panic!("{text:?} parsed to {other:?}"),
    }
}

const MINT: &str = "mint planetscale --org acme --database next --branch main --store gh-secret:manaflow-ai/cmux:NEXT_DB";

fn connected(dir: &tempfile::TempDir) -> Paths {
    let paths = Paths { audit: dir.path().join("keys.json") };
    run(
        parsed("connect planetscale --org acme"),
        &paths,
        &FakePlanetScale::default(),
        &FakeSinks::default(),
    )
    .unwrap();
    paths
}

#[test]
fn the_flag_is_off_unless_it_is_exactly_one() {
    assert!(enabled(|_| None).unwrap_err().contains("CMUX_KEYS_PLANETSCALE=1"));
    assert!(enabled(|_| Some("0".into())).is_err());
    assert!(enabled(|_| Some("true".into())).is_err());
    assert!(enabled(|name| (name == FLAG).then(|| "1".into())).is_ok());
}

#[test]
fn mint_defaults_to_a_reader_for_an_hour() {
    let Command::Mint(mint) = parsed(MINT) else { panic!("not a mint") };
    assert_eq!(mint.role, Role::Reader);
    assert_eq!(mint.ttl, Duration::from_secs(3_600));
    assert_eq!(
        (mint.org.as_str(), mint.database.as_str(), mint.branch.as_str()),
        ("acme", "next", "main")
    );
    let Command::Mint(mint) = parsed(&format!("{MINT} --role readwriter --ttl 2d")) else {
        panic!("not a mint")
    };
    assert_eq!(mint.role, Role::ReadWriter);
    assert_eq!(mint.ttl, Duration::from_secs(2 * 86_400));
}

#[test]
fn mint_refuses_admin_long_lives_and_no_store() {
    assert!(parse_error(&format!("{MINT} --role admin")).contains("never minted"));
    assert!(parse_error(&format!("{MINT} --role owner")).contains("reader, writer or readwriter"));
    assert!(parse_error(&format!("{MINT} --ttl 8d")).contains("at most 7d"));
    assert!(
        parse_error("mint planetscale --org acme --database next --branch main")
            .contains("--store")
    );
    assert!(
        parse_error("mint planetscale --org acme --branch main --store vault:NEXT_DB")
            .contains("--database")
    );
    assert!(
        parse_error(
            "mint planetscale --org Acme/x --database next --branch main --store vault:NEXT_DB"
        )
        .contains("--org")
    );
    // The token is never an argument.
    assert!(parse_error("connect planetscale --org acme svc-id:svc-secret").contains("usage"));
}

#[test]
fn connect_checks_the_token_and_keeps_it_in_the_keychain_only() {
    let dir = tempfile::tempdir().unwrap();
    let paths = Paths { audit: dir.path().join("keys.json") };
    let http = FakePlanetScale::default();
    let sinks = FakeSinks::default();
    let answer = run(parsed("connect planetscale --org acme"), &paths, &http, &sinks).unwrap();
    assert_eq!(answer["connected"], "planetscale/acme");
    assert_eq!(sinks.asked.borrow().as_slice(), ["PlanetScale service token (ID:TOKEN)"]);
    assert_eq!(http.calls.borrow()[0].2, SERVICE_TOKEN, "the raw ID:TOKEN header");
    assert_eq!(*sinks.saved.borrow(), [("planetscale/acme".to_owned(), SERVICE_TOKEN.to_owned())]);
    let audit = std::fs::read_to_string(&paths.audit).unwrap();
    assert!(audit.contains("\"planetscale\"") && !audit.contains("svc-secret"));
}

#[test]
fn connect_refuses_a_token_that_cannot_read_the_org() {
    let dir = tempfile::tempdir().unwrap();
    let paths = Paths { audit: dir.path().join("keys.json") };
    let sinks = FakeSinks::default();
    let http = FakePlanetScale { deny_org: true, ..FakePlanetScale::default() };
    let error = run(parsed("connect planetscale --org acme"), &paths, &http, &sinks).unwrap_err();
    assert!(error.contains("HTTP 403") && error.contains("read_database"), "{error}");
    assert!(sinks.saved.borrow().is_empty());
}

#[test]
fn mint_needs_a_connected_org() {
    let dir = tempfile::tempdir().unwrap();
    let paths = Paths { audit: dir.path().join("keys.json") };
    let error =
        run(parsed(MINT), &paths, &FakePlanetScale::default(), &FakeSinks::default()).unwrap_err();
    assert!(error.contains("cmux keys connect planetscale --org acme"), "{error}");
}

#[test]
fn mint_asks_for_the_role_and_ttl_and_stores_three_names() {
    let dir = tempfile::tempdir().unwrap();
    let paths = connected(&dir);
    let http = FakePlanetScale::default();
    let sinks = FakeSinks::default();
    let answer =
        run(parsed(&format!("{MINT} --role writer --ttl 30m")), &paths, &http, &sinks).unwrap();
    let (method, path, authorization, body) = http.calls.borrow()[0].clone();
    assert_eq!((method.as_str(), authorization.as_str()), ("POST", SERVICE_TOKEN));
    assert_eq!(path, "/organizations/acme/databases/next/branches/main/passwords");
    let body = body.unwrap();
    assert_eq!((body["role"].as_str(), body["ttl"].as_u64()), (Some("writer"), Some(1_800)));
    assert_eq!(
        *sinks.put.borrow(),
        [
            ("NEXT_DB_USERNAME".to_owned(), "user-value".to_owned()),
            ("NEXT_DB_PASSWORD".to_owned(), "password-value".to_owned()),
            ("NEXT_DB_HOST".to_owned(), "host-value".to_owned()),
        ]
    );
    let minted = &answer["minted"];
    assert_eq!((minted["id"].as_str(), minted["access"].as_str()), (Some("pw123"), Some("writer")));
    let audit = std::fs::read_to_string(&paths.audit).unwrap();
    for value in ["user-value", "password-value", "host-value", "svc-secret"] {
        assert!(!audit.contains(value) && !answer.to_string().contains(value), "{value} leaked");
    }
}

#[test]
fn a_password_stored_in_part_is_deleted() {
    let dir = tempfile::tempdir().unwrap();
    let paths = connected(&dir);
    let http = FakePlanetScale::default();
    let sinks = FakeSinks { fail_after: Some(1), ..FakeSinks::default() };
    let error = run(parsed(MINT), &paths, &http, &sinks).unwrap_err();
    assert!(error.contains("pw123 was revoked") && error.contains("NEXT_DB_USERNAME"), "{error}");
    assert_eq!(
        http.paths().last().unwrap(),
        "DELETE /organizations/acme/databases/next/branches/main/passwords/pw123"
    );
    assert!(!std::fs::read_to_string(&paths.audit).unwrap().contains("pw123"));
}

#[test]
fn a_password_answer_without_its_value_is_deleted() {
    let dir = tempfile::tempdir().unwrap();
    let paths = connected(&dir);
    let http = FakePlanetScale { omit: Some("plain_text"), ..FakePlanetScale::default() };
    let sinks = FakeSinks::default();
    let error = run(parsed(MINT), &paths, &http, &sinks).unwrap_err();
    assert!(error.contains("no plain_text") && error.contains("revoked"), "{error}");
    assert!(sinks.put.borrow().is_empty());
    assert!(http.paths().last().unwrap().starts_with("DELETE "));
}

#[test]
fn revoke_deletes_a_planetscale_password_by_its_audit_record() {
    let dir = tempfile::tempdir().unwrap();
    let paths = connected(&dir);
    let http = FakePlanetScale::default();
    let sinks = FakeSinks::default();
    run(parsed(MINT), &paths, &http, &sinks).unwrap();
    let answer = broker::run(
        broker::parse(&words("revoke pw123")).unwrap(),
        &paths,
        &http,
        &sinks,
        &broker::local::tests::MemoryVault::default(),
    )
    .unwrap();
    assert_eq!(answer["revoked"], "pw123");
    assert_eq!(
        http.paths().last().unwrap(),
        "DELETE /organizations/acme/databases/next/branches/main/passwords/pw123"
    );
    let audit = read_audit(&paths.audit).unwrap();
    assert!(audit["keys"][0]["revoked_at"].is_string());
}
