//! The whole path against an in-memory server shaped like cmux-platform's SealedVaultRoute.ts: the Mac turns the
//! vault on and imports a .env, the iPhone joins and is approved by its code, the Mac goes away, the iPhone seals to
//! a new machine, the machine opens its values; rotation, rollback, scopes, and that no value reaches the server in
//! the clear.

use std::cell::{Cell, RefCell};
use std::collections::{BTreeMap, BTreeSet};

use serde_json::{Value, json};
use zeroize::Zeroizing;

use crate::client::{
    BASE, DEVICE_HEADER, DeviceRecord, DeviceStore, Http, Identity, Vault, VaultRef,
};
use crate::crypto::{self, DeviceKey, Sealed};
use crate::{Scope, dotenv, machine};

#[derive(Default)]
struct Server {
    epoch: u64,
    devices: Vec<Value>,
    wraps: BTreeMap<String, Value>,
    items: BTreeMap<String, Value>,
    deliveries: BTreeMap<String, Vec<Value>>,
    machines: Vec<(String, Vec<u8>)>,
    /// Every body the server was sent, to check no value went in the clear.
    seen: Vec<String>,
    /// Refuse the next approve (a failure in the middle of an upgrade).
    refuse_approve: bool,
    /// The most devices a vault holds (0: the route's 64).
    device_limit: usize,
    /// Apply the next rotation and answer it stale, as when another device's identical rotation landed first.
    rotated_by_another: bool,
    /// Refuse this many rotations (503).
    refuse_rotate: u32,
    /// Refuse the next device removal (503).
    refuse_delete: bool,
    /// Whether some wrap of the current vault key was X25519 (SealedVault.ts `legacyWrapped`).
    legacy_wrapped: bool,
    /// Answer as a server from before `legacyWrapped` (no such field).
    hides_legacy: bool,
}

fn refused(status: u16, code: &str) -> Result<(u16, Value), String> {
    Ok((status, json!({"error": {"code": code, "message": code}})))
}

fn decoded_len(value: &Value) -> usize {
    value.as_str().and_then(crate::b64::decode).map_or(0, |b| b.len())
}

/// SealedVault.ts `encFitsKey`: an `enc` of the suite the device's key is.
fn enc_fits(public_key: &Value, enc: &Value) -> bool {
    matches!((decoded_len(public_key), decoded_len(enc)), (32, 32) | (1667, 1665))
}

impl Server {
    fn device(&self, id: &str) -> Option<&Value> {
        self.devices.iter().find(|d| d["id"] == id)
    }

    fn active(&self, id: Option<&str>) -> bool {
        id.and_then(|id| self.device(id)).is_some_and(|d| d["state"] == "active")
    }
}

/// The route's size checks (cmux-platform SealedVaultRoute.ts): a public key of 32 (vault-v1) or 1667 bytes
/// (vault-v2: 0x0051 and MLKEM1024-P384's 1665), an `enc` of 32 or 1665.
fn sized(value: &Value, sizes: [usize; 2]) -> bool {
    value.as_str().and_then(crate::b64::decode).is_some_and(|b| sizes.contains(&b.len()))
}

fn invalid() -> Result<(u16, Value), String> {
    Ok((400, json!({"error": {"code": "validation.invalid", "message": "size"}})))
}

struct Fake<'s>(&'s RefCell<Server>);

impl Http for Fake<'_> {
    fn send(
        &self,
        method: &str,
        path: &str,
        headers: &[(&str, &str)],
        body: Option<&Value>,
    ) -> Result<(u16, Value), String> {
        let mut s = self.0.borrow_mut();
        if let Some(body) = body {
            s.seen.push(body.to_string());
        }
        let device = headers
            .iter()
            .find(|(k, _)| *k == crate::client::DEVICE_HEADER)
            .map(|(_, v)| (*v).to_owned());
        let (route, _query) = path.split_once('?').unwrap_or((path, ""));
        let rest = route.strip_prefix(crate::client::BASE).unwrap_or(route);
        let parts: Vec<&str> = rest.split('/').filter(|p| !p.is_empty()).collect();
        let ok = |v: Value| Ok((200, v));
        match (method, parts.as_slice()) {
            ("GET", []) => {
                let wrap = device.as_ref().and_then(|d| s.wraps.get(d).cloned());
                let mut answer = json!({"vault": "personal", "epoch": s.epoch, "devices": s.devices, "items": s.items.values().collect::<Vec<_>>()});
                if let Some(wrap) = wrap.filter(|_| s.active(device.as_deref())) {
                    answer["wrap"] = wrap;
                }
                if !s.hides_legacy {
                    answer["legacyWrapped"] = json!(s.legacy_wrapped);
                }
                ok(answer)
            }
            ("POST", ["devices"]) => {
                let body = body.unwrap();
                if !sized(&body["publicKey"], [32, 1667])
                    || body.get("wrap").is_some_and(|w| !sized(&w["enc"], [32, 1665]))
                {
                    return invalid();
                }
                let id = body["id"].as_str().unwrap().to_owned();
                if let Some(existing) = s.device(&id) {
                    // A retry of the same enrollment answers the same device.
                    if existing["publicKey"] == body["publicKey"] && body.get("wrap").is_none() {
                        return ok(json!({"device": id}));
                    }
                    return refused(409, "vault.device.exists");
                }
                // A pre-quantum key does not join a vault whose active devices are all post-quantum.
                let actives: Vec<usize> = s
                    .devices
                    .iter()
                    .filter(|d| d["state"] == "active")
                    .map(|d| decoded_len(&d["publicKey"]))
                    .collect();
                if decoded_len(&body["publicKey"]) == 32
                    && !actives.is_empty()
                    && !actives.contains(&32)
                {
                    return refused(409, "vault.device.legacy_key");
                }
                if body.get("wrap").is_some_and(|w| !enc_fits(&body["publicKey"], &w["enc"])) {
                    return refused(400, "vault.wrap.suite");
                }
                let limit = if s.device_limit == 0 { 64 } else { s.device_limit };
                if s.devices.len() >= limit {
                    return Ok((
                        409,
                        json!({"error": {"code": "vault.device.limit", "message": "a vault holds at most 64 devices"}}),
                    ));
                }
                let empty = !s.devices.iter().any(|d| d["state"] == "active") && s.items.is_empty();
                let active = empty && body.get("wrap").is_some();
                if active && body["wrap"]["epoch"].as_u64() != Some(s.epoch + 1) {
                    return Ok((
                        409,
                        json!({"error": {"code": "vault.epoch.stale", "message": "the first device's wrap is for the next epoch"}}),
                    ));
                }
                if active {
                    s.epoch += 1;
                    s.wraps.insert(id.clone(), body["wrap"].clone());
                    s.legacy_wrapped = decoded_len(&body["wrap"]["enc"]) == 32;
                }
                s.devices.push(json!({"id": id, "kind": body["kind"], "label": body["label"], "publicKey": body["publicKey"], "state": if active {"active"} else {"pending"}, "createdAt": 1}));
                ok(json!({"device": id}))
            }
            ("POST", ["devices", target, "approve"]) => {
                let body = body.unwrap();
                if !sized(&body["enc"], [32, 1665]) {
                    return invalid();
                }
                if std::mem::take(&mut s.refuse_approve) {
                    return Ok((
                        503,
                        json!({"error": {"code": "vault.unavailable", "message": "try again"}}),
                    ));
                }
                if !s.active(device.as_deref()) {
                    return refused(403, "vault.device.not_active");
                }
                let Some(target_device) = s.device(target).cloned() else {
                    return refused(404, "vault.device.not_found");
                };
                if target_device["state"] != "pending" {
                    return refused(409, "vault.device.not_pending");
                }
                if !enc_fits(&target_device["publicKey"], &body["enc"]) {
                    return refused(400, "vault.wrap.suite");
                }
                if body["epoch"].as_u64() != Some(s.epoch) {
                    return refused(409, "vault.epoch.stale");
                }
                s.legacy_wrapped |= decoded_len(&body["enc"]) == 32;
                s.wraps.insert(
                    (*target).to_owned(),
                    json!({"epoch": body["epoch"], "enc": body["enc"], "ct": body["ct"]}),
                );
                for d in &mut s.devices {
                    if d["id"] == *target {
                        d["state"] = json!("active");
                    }
                }
                ok(json!({}))
            }
            ("DELETE", ["devices", target]) => {
                if std::mem::take(&mut s.refuse_delete) {
                    return refused(503, "vault.unavailable");
                }
                if s.device(target).is_none() {
                    return refused(404, "vault.device.not_found");
                }
                s.devices.retain(|d| d["id"] != *target);
                s.wraps.remove(*target);
                ok(json!({}))
            }
            ("PUT", ["items", id]) => {
                let body = body.unwrap();
                let current = s.items.get(*id).map_or(0, |i| i["revision"].as_u64().unwrap());
                if body["expectedRevision"].as_u64() != Some(current) {
                    return Ok((
                        409,
                        json!({"error": {"code": "vault.item.conflict", "message": "moved"}}),
                    ));
                }
                let mut item = body.clone();
                item["id"] = json!(id);
                item["updatedAt"] = json!(2);
                s.items.insert((*id).to_owned(), item);
                ok(json!({}))
            }
            ("DELETE", ["items", id]) => {
                s.items.remove(*id);
                ok(json!({}))
            }
            ("POST", ["rotate"]) => {
                let body = body.unwrap();
                let wraps = body["wraps"].as_array().unwrap();
                if wraps.iter().any(|w| !sized(&w["enc"], [32, 1665])) {
                    return invalid();
                }
                if s.refuse_rotate > 0 {
                    s.refuse_rotate -= 1;
                    return refused(503, "vault.unavailable");
                }
                if !s.active(device.as_deref()) {
                    return refused(403, "vault.device.not_active");
                }
                if body["fromEpoch"].as_u64() != Some(s.epoch) {
                    return refused(409, "vault.epoch.stale");
                }
                if body["epoch"].as_u64() != Some(s.epoch + 1) {
                    return invalid();
                }
                // Every item as it is now, and a wrap for every active device and only those.
                let have: BTreeSet<(String, u64)> = s
                    .items
                    .values()
                    .map(|i| {
                        (i["id"].as_str().unwrap().to_owned(), i["revision"].as_u64().unwrap())
                    })
                    .collect();
                let next: BTreeSet<(String, u64)> = body["items"]
                    .as_array()
                    .unwrap()
                    .iter()
                    .map(|i| {
                        (i["id"].as_str().unwrap().to_owned(), i["revision"].as_u64().unwrap())
                    })
                    .collect();
                if have != next {
                    return refused(409, "vault.rotate.items");
                }
                let active: BTreeSet<&str> = s
                    .devices
                    .iter()
                    .filter(|d| d["state"] == "active")
                    .map(|d| d["id"].as_str().unwrap())
                    .collect();
                let wrapped: BTreeSet<&str> =
                    wraps.iter().map(|w| w["device"].as_str().unwrap()).collect();
                if active != wrapped || wrapped.len() != wraps.len() {
                    return refused(409, "vault.rotate.devices");
                }
                if wraps.iter().any(|w| {
                    !enc_fits(
                        &s.device(w["device"].as_str().unwrap()).unwrap()["publicKey"],
                        &w["enc"],
                    )
                }) {
                    return refused(400, "vault.wrap.suite");
                }
                s.legacy_wrapped = wraps.iter().any(|w| decoded_len(&w["enc"]) == 32);
                s.epoch = body["epoch"].as_u64().unwrap();
                s.items.clear();
                for item in body["items"].as_array().unwrap() {
                    let mut item = item.clone();
                    item["updatedAt"] = json!(3);
                    s.items.insert(item["id"].as_str().unwrap().to_owned(), item);
                }
                s.wraps.clear();
                for wrap in body["wraps"].as_array().unwrap() {
                    s.wraps.insert(wrap["device"].as_str().unwrap().to_owned(), wrap.clone());
                }
                if std::mem::take(&mut s.rotated_by_another) {
                    return Ok((
                        409,
                        json!({"error": {"code": "vault.epoch.stale", "message": "moved"}}),
                    ));
                }
                ok(json!({}))
            }
            ("GET", ["machines"]) => {
                let machines: Vec<Value> = s
                    .machines
                    .iter()
                    .map(|(id, key)| {
                        let delivered: Vec<Value> = s.deliveries.get(id).cloned().unwrap_or_default().iter().map(|d| json!({"name": d["name"], "revision": d["revision"]})).collect();
                        json!({"id": id, "name": "m", "state": "running", "daemonKey": crate::b64::encode(key), "delivered": delivered})
                    })
                    .collect();
                ok(json!({"machines": machines}))
            }
            ("PUT", ["machines", _, "delivery"])
                if body.unwrap()["items"]
                    .as_array()
                    .unwrap()
                    .iter()
                    .any(|i| !sized(&i["enc"], [32, 1665])) =>
            {
                invalid()
            }
            ("PUT", ["machines", vm, "delivery"]) => {
                s.deliveries
                    .insert((*vm).to_owned(), body.unwrap()["items"].as_array().unwrap().clone());
                ok(json!({}))
            }
            _ => Ok((404, json!({"error": {"code": "route.not_found", "message": "no"}}))),
        }
    }
}

#[derive(Default)]
struct Store {
    record: RefCell<Option<DeviceRecord>>,
    /// Refuse every save (a locked Keychain).
    refuse_save: Cell<bool>,
}

impl DeviceStore for Store {
    fn load(&self) -> Result<Option<DeviceRecord>, String> {
        Ok(self.record.borrow().clone())
    }
    fn save(&self, record: &DeviceRecord) -> Result<(), String> {
        if self.refuse_save.get() {
            return Err("the store is locked".to_owned());
        }
        *self.record.borrow_mut() = Some(record.clone());
        Ok(())
    }
}

fn clock() -> u64 {
    thread_local!(static T: RefCell<u64> = const { RefCell::new(1_000) });
    T.with(|t| {
        *t.borrow_mut() += 1;
        *t.borrow()
    })
}

fn vault<'a>(http: &'a Fake<'a>, store: &'a Store, kind: &str) -> Vault<'a, Fake<'a>, Store> {
    Vault {
        http,
        store,
        vault: VaultRef::personal(),
        kind: kind.to_owned(),
        label: kind.to_owned(),
        now_ms: clock,
    }
}

const VM: &str = "vm_abcdefghij0123456789";
const DOTENV: &str = "# a comment\nexport OPENAI_API_KEY=sk-test-openai-123456\nSTRIPE_KEY=\"sk_live_with\\\"quote\"\nPLAIN = spaced value # tail\nnot a line\nMULTI=\"one\ntwo\"\n";

fn machine_open(
    server: &RefCell<Server>,
    daemon: &DeviceKey,
) -> BTreeMap<String, Zeroizing<String>> {
    machine_open_in(server, daemon, "personal")
}

fn machine_open_in(
    server: &RefCell<Server>,
    daemon: &DeviceKey,
    vault: &str,
) -> BTreeMap<String, Zeroizing<String>> {
    let items: Vec<Value> = server
        .borrow()
        .deliveries
        .get(VM)
        .cloned()
        .unwrap_or_default()
        .into_iter()
        .map(|mut i| {
            i["vault"] = json!(vault);
            i
        })
        .collect();
    let (answered, delivered, refused) =
        machine::parse_answer(&json!({"machine": VM, "items": items})).unwrap();
    assert_eq!(refused, 0);
    let (values, _, applied) = machine::open_all(
        daemon.private_bytes(),
        VM,
        &answered,
        &delivered,
        &machine::State::default(),
    );
    assert!(applied.refused.is_empty(), "{:?}", applied.refused);
    values
}

#[test]
fn mac_imports_phone_joins_machine_gets_values_with_mac_gone() {
    let server = RefCell::new(Server::default());
    let http = Fake(&server);
    let (mac_store, phone_store) = (Store::default(), Store::default());
    let mac = vault(&http, &mac_store, "mac");
    assert_eq!(mac.status().unwrap().state, "off");
    assert_eq!(mac.enroll().unwrap().state, "active");

    let parsed = dotenv::parse(DOTENV);
    assert_eq!(parsed.skipped_lines, vec![5]);
    let names: Vec<&str> = parsed.entries.iter().map(|e| e.name.as_str()).collect();
    assert_eq!(names, ["OPENAI_API_KEY", "STRIPE_KEY", "PLAIN", "MULTI"]);
    assert_eq!(parsed.entries[1].value.as_str(), "sk_live_with\"quote");
    assert_eq!(parsed.entries[2].value.as_str(), "spaced value");
    assert_eq!(parsed.entries[3].value.as_str(), "one\ntwo");
    // The person ticks two of the four.
    let picked: Vec<(&str, &Scope, &str)> = parsed
        .entries
        .iter()
        .filter(|e| e.name == "OPENAI_API_KEY" || e.name == "STRIPE_KEY")
        .map(|e| (e.name.as_str(), &Scope::All, e.value.as_str()))
        .collect();
    mac.set_many(&picked).unwrap();
    let only_here = Scope::Machine(VM.to_owned());
    mac.set("OPENAI_API_KEY", &only_here, "sk-machine-specific-999").unwrap();

    let phone = vault(&http, &phone_store, "iphone");
    let joined = phone.enroll().unwrap();
    assert_eq!(joined.state, "pending");
    assert!(phone.sync().is_err(), "a pending device holds no key");
    let wrong = mac.approve("0000 0000");
    assert_eq!(wrong.unwrap_err().code, "vault.no_such_code");
    mac.approve(joined.safety_code.as_deref().unwrap()).unwrap();
    assert_eq!(phone.status().unwrap().state, "active");

    // The Mac is off from here on. A machine is made from the phone.
    let daemon = DeviceKey::generate().unwrap();
    server.borrow_mut().machines.push((VM.to_owned(), daemon.public_bytes().to_vec()));
    let rows = phone.sync().unwrap();
    assert_eq!(rows[0].outcome, "delivered");
    assert_eq!(rows[0].names, ["OPENAI_API_KEY", "STRIPE_KEY"]);
    assert_eq!(phone.sync().unwrap()[0].outcome, "current");

    let values = machine_open(&server, &daemon);
    assert_eq!(values["OPENAI_API_KEY"].as_str(), "sk-machine-specific-999", "machine scope wins");
    assert_eq!(values["STRIPE_KEY"].as_str(), "sk_live_with\"quote");

    let env = machine::render_env("export DELIVERED_BY_MAC='x'\n", &BTreeSet::new(), &values);
    assert!(env.contains("export DELIVERED_BY_MAC='x'\n"));
    assert!(env.contains("export STRIPE_KEY='sk_live_with\"quote'\n"));

    // Nothing the server was sent holds a value.
    for body in &server.borrow().seen {
        for secret in
            ["sk-test-openai-123456", "sk_live_with", "sk-machine-specific-999", "spaced value"]
        {
            assert!(!body.contains(secret), "a value reached the server");
        }
    }
}

#[test]
fn removing_a_device_rotates_and_old_key_opens_nothing_new() {
    let server = RefCell::new(Server::default());
    let http = Fake(&server);
    let (a_store, b_store) = (Store::default(), Store::default());
    let a = vault(&http, &a_store, "mac");
    a.enroll().unwrap();
    a.set("TOKEN_ONE", &Scope::All, "value-one-12345").unwrap();
    let b = vault(&http, &b_store, "cli");
    let code = b.enroll().unwrap().safety_code.unwrap();
    a.approve(&code).unwrap();
    let b_id = b.status().unwrap().device_id.unwrap();
    assert_eq!(a.remove_device(&b_id).unwrap(), 2);
    assert!(b.set("TOKEN_TWO", &Scope::All, "value-two-12345").is_err());
    // A still reads and writes under the new epoch, and the item it re-sealed still delivers.
    a.set("TOKEN_TWO", &Scope::All, "value-two-12345").unwrap();
    let daemon = DeviceKey::generate().unwrap();
    server.borrow_mut().machines.push((VM.to_owned(), daemon.public_bytes().to_vec()));
    a.sync().unwrap();
    let values = machine_open(&server, &daemon);
    assert_eq!(values["TOKEN_ONE"].as_str(), "value-one-12345");
    assert_eq!(values["TOKEN_TWO"].as_str(), "value-two-12345");
}

#[test]
fn a_moved_or_rolled_back_ciphertext_does_not_open() {
    let key = crypto::VaultKey::generate().unwrap();
    let at = crypto::ItemPlace {
        vault: "personal",
        item_id: "i1",
        name: "A",
        scope: "*",
        revision: 5,
        epoch: 1,
    };
    let sealed = crypto::seal_item(&key, &at, b"secret-value").unwrap();
    assert_eq!(crypto::open_item(&key, &at, &sealed).unwrap().as_slice(), b"secret-value");
    for moved in [
        crypto::ItemPlace { name: "B", ..at.clone() },
        crypto::ItemPlace { scope: "repo:a/b", ..at.clone() },
        crypto::ItemPlace { revision: 4, ..at.clone() },
        crypto::ItemPlace { vault: "team:team_x", ..at.clone() },
    ] {
        assert!(crypto::open_item(&key, &moved, &sealed).is_err());
    }
    let daemon = DeviceKey::generate().unwrap();
    let d = crypto::seal_delivery(daemon.public_bytes(), VM, "A", 7, b"v").unwrap();
    assert!(
        crypto::open_delivery(daemon.private_bytes(), "vm_other0000000000000000", "A", 7, &d)
            .is_err()
    );
    assert!(crypto::open_delivery(daemon.private_bytes(), VM, "A", 6, &d).is_err());

    // The machine refuses a lower revision than one it holds.
    let state =
        machine::State { revisions: [("A".to_owned(), 9)].into(), owned: ["A".to_owned()].into() };
    let item = machine::Delivered {
        vault: "personal".into(),
        name: "A".into(),
        revision: 7,
        sealed: Sealed { enc: d.enc, ct: d.ct },
    };
    let (values, next, applied) =
        machine::open_all(daemon.private_bytes(), VM, VM, &[item], &state);
    assert!(values.is_empty());
    assert_eq!(applied.refused, vec![("A".to_owned(), "vault.rollback")]);
    assert_eq!(applied.removed, vec!["A".to_owned()]);
    assert_eq!(next.revisions["A"], 9);
}

#[test]
fn render_env_drops_names_the_vault_no_longer_owns_and_quotes() {
    let previously: BTreeSet<String> = ["OLD".to_owned()].into();
    let values: BTreeMap<String, Zeroizing<String>> =
        [("NEW".to_owned(), Zeroizing::new("it's".to_owned()))].into();
    let out = machine::render_env("export OLD='gone'\nexport KEEP='mac'\n", &previously, &values);
    assert_eq!(
        out.as_str(),
        "export KEEP='mac'\n# cmux vault (end to end encrypted, delivered by cmux host): names below\nexport NEW='it'\\''s'\n"
    );
}

#[test]
fn scopes_and_names() {
    assert_eq!(Scope::parse("repo:Manaflow-AI/cmux"), Some(Scope::Repo("manaflow-ai/cmux".into())));
    assert_eq!(Scope::parse("machine:vm_abc"), None);
    assert_eq!(Scope::parse("repo:../x"), None);
    assert!(crate::valid_name("ANTHROPIC_API_KEY"));
    assert!(!crate::valid_name("CLAUDE_CODE_OAUTH_TOKEN"));
    assert!(!crate::valid_name("PATH"));
    assert!(!crate::valid_name("CMUX_X"));
    assert!(crypto::same_code("1234 5678", "1234-5678"));
    assert!(!crypto::same_code("1234 5678", "1234 567"));
    let entry = &dotenv::parse("A=very-secret-value\n").entries[0];
    assert!(!format!("{entry:?}").contains("very-secret"));
}

#[test]
fn a_vault_emptied_of_devices_takes_a_new_first_device_at_the_next_epoch() {
    let server = RefCell::new(Server::default());
    let http = Fake(&server);
    let (a_store, c_store) = (Store::default(), Store::default());
    let a = vault(&http, &a_store, "cli");
    assert_eq!(a.enroll().unwrap().state, "active");
    a.set("TOKEN_ONE", &Scope::All, "value-one-12345").unwrap();
    assert_eq!(a.remove("TOKEN_ONE", None).unwrap(), 1);
    let a_id = a.status().unwrap().device_id.unwrap();
    // Every device removed through the routes (vault-e2e.ts's reset): the vault keeps epoch 1.
    http.send(
        "DELETE",
        &format!("{}/devices/{a_id}?vault=personal", crate::client::BASE),
        &[],
        None,
    )
    .unwrap();
    let c = vault(&http, &c_store, "cli");
    let status = c.enroll().unwrap();
    assert_eq!(status.state, "active");
    assert_eq!(status.epoch, 2);
    c.set("TOKEN_TWO", &Scope::All, "value-two-12345").unwrap();
    let daemon = DeviceKey::generate().unwrap();
    server.borrow_mut().machines.push((VM.to_owned(), daemon.public_bytes().to_vec()));
    c.sync().unwrap();
    assert_eq!(machine_open(&server, &daemon)["TOKEN_TWO"].as_str(), "value-two-12345");
}

/// A device made by cmux before vault-v2: its store holds an X25519 key.
fn legacy_store(id: &str) -> Store {
    let key = DeviceKey::generate_x25519().unwrap();
    let store = Store::default();
    *store.record.borrow_mut() =
        Some(DeviceRecord { current: Identity::new(id, key.private_bytes()), previous: None });
    store
}

/// The store's current identity.
fn stored(store: &Store) -> (String, DeviceKey) {
    let record = store.record.borrow();
    let current = &record.as_ref().unwrap().current;
    (current.id.clone(), DeviceKey::from_private(&current.private_key).unwrap())
}

/// The id of the store's previous identity, if any.
fn previous(store: &Store) -> Option<String> {
    store.record.borrow().as_ref().unwrap().previous.as_ref().map(|i| i.id.clone())
}

/// What a cmux before vault-v2 did on `cmux vault on`: enroll with the stored X25519 key, the first device of an
/// empty vault with its own wrap of a new vault key. Answers the status.
fn enroll_as_before(server: &RefCell<Server>, store: &Store, vault: &str) -> u16 {
    let (id, key) = stored(store);
    let (first, epoch) = {
        let s = server.borrow();
        (!s.devices.iter().any(|d| d["state"] == "active") && s.items.is_empty(), s.epoch + 1)
    };
    let mut body = json!({"vault": vault, "id": id, "kind": "mac", "label": "old", "publicKey": crate::b64::encode(key.public_bytes())});
    if first {
        let vk = crypto::VaultKey::generate().unwrap();
        let w = crypto::wrap_key(&vk, vault, &id, key.public_bytes(), epoch).unwrap();
        body["wrap"] = json!({"epoch": epoch, "enc": crate::b64::encode(&w.enc), "ct": crate::b64::encode(&w.ct)});
    }
    Fake(server)
        .send("POST", &format!("{BASE}/devices"), &[(DEVICE_HEADER, &id)], Some(&body))
        .unwrap()
        .0
}

/// What a cmux before vault-v2 did on approve: wrap the vault key to the target's v1 key (today's approve refuses).
fn approve_as_before(server: &RefCell<Server>, approver: &Store, target: &Store) {
    let (aid, akey) = stored(approver);
    let (tid, tkey) = stored(target);
    let (epoch, wrap) = {
        let s = server.borrow();
        let w = &s.wraps[&aid];
        let bytes = |k: &str| crate::b64::decode(w[k].as_str().unwrap()).unwrap();
        (w["epoch"].as_u64().unwrap(), Sealed { enc: bytes("enc"), ct: bytes("ct") })
    };
    let vk = crypto::unwrap_key(&akey, "personal", &aid, epoch, &wrap).unwrap();
    let w = crypto::wrap_key(&vk, "personal", &tid, tkey.public_bytes(), epoch).unwrap();
    let body = json!({"vault": "personal", "epoch": epoch, "enc": crate::b64::encode(&w.enc), "ct": crate::b64::encode(&w.ct)});
    let (status, _) = Fake(server)
        .send(
            "POST",
            &format!("{BASE}/devices/{tid}/approve"),
            &[(DEVICE_HEADER, &aid)],
            Some(&body),
        )
        .unwrap();
    assert_eq!(status, 200);
}

fn enc_len(server: &RefCell<Server>, device: &str) -> usize {
    let s = server.borrow();
    crate::b64::decode(s.wraps[device]["enc"].as_str().unwrap()).unwrap().len()
}

/// A machine on `server` with a new key: the values sync delivers to it.
fn deliver(
    server: &RefCell<Server>,
    vault: &Vault<'_, Fake<'_>, Store>,
) -> BTreeMap<String, Zeroizing<String>> {
    let daemon = DeviceKey::generate_x25519().unwrap();
    {
        let mut s = server.borrow_mut();
        s.machines = vec![(VM.to_owned(), daemon.public_bytes().to_vec())];
        s.deliveries.clear();
    }
    assert_eq!(vault.sync().unwrap()[0].outcome, "delivered");
    machine_open_in(server, &daemon, &vault.vault.0)
}

#[test]
fn upgrade_moves_a_lone_v1_device_to_post_quantum_and_rotates() {
    let server = RefCell::new(Server::default());
    let http = Fake(&server);
    let store = legacy_store("dev_oldmac");
    let mac = vault(&http, &store, "mac");
    assert_eq!(enroll_as_before(&server, &store, "personal"), 200);
    assert_eq!(mac.status().unwrap().post_quantum, Some(false));
    assert!(!mac.status().unwrap().devices[0].post_quantum);
    assert_eq!(enc_len(&server, "dev_oldmac"), 32);
    assert!(server.borrow().legacy_wrapped);
    mac.set("OPENAI_API_KEY", &Scope::All, "sk-test-upgrade-1").unwrap();
    let before = server.borrow().epoch;

    let up = mac.upgrade().unwrap();
    assert_eq!(up.outcome, "upgraded");
    assert!(up.rotated);
    assert_eq!(up.epoch, before + 1);
    assert!(up.legacy_devices.is_empty());
    assert_eq!(up.previous_left, None);
    let id = up.device_id.unwrap();
    assert_ne!(id, "dev_oldmac");

    // The store holds the new v2 identity and keeps the old one; the server lists only the new one, with a v2 wrap
    // at the new epoch, every item re-sealed at that epoch, and no X25519 wrap of the current key.
    let (stored_id, key) = stored(&store);
    assert_eq!((stored_id.as_str(), key.private_bytes().len()), (id.as_str(), 34));
    assert_eq!(previous(&store).as_deref(), Some("dev_oldmac"));
    let status = mac.status().unwrap();
    assert_eq!((status.state.as_str(), status.post_quantum), ("active", Some(true)));
    assert_eq!(status.devices.len(), 1);
    assert!(status.devices[0].post_quantum && status.devices[0].this_device);
    assert_eq!(enc_len(&server, &id), 1665);
    assert!(!server.borrow().legacy_wrapped);
    assert!(server.borrow().items.values().all(|i| i["epoch"].as_u64() == Some(before + 1)));

    // The value still reaches a machine.
    assert_eq!(deliver(&server, &mac)["OPENAI_API_KEY"].as_str(), "sk-test-upgrade-1");

    // Again: nothing to do.
    let again = mac.upgrade().unwrap();
    assert_eq!(
        (again.outcome.as_str(), again.rotated, again.epoch),
        ("current", false, before + 1)
    );
    for body in &server.borrow().seen {
        assert!(!body.contains("sk-test-upgrade-1"), "a value reached the server");
    }
}

#[test]
fn the_last_v1_device_to_upgrade_rotates_and_approve_refuses_a_v1_key() {
    let server = RefCell::new(Server::default());
    let http = Fake(&server);
    let (mac_store, phone_store) = (legacy_store("dev_oldmac"), legacy_store("dev_oldphone"));
    let mac = vault(&http, &mac_store, "mac");
    let phone = vault(&http, &phone_store, "iphone");
    enroll_as_before(&server, &mac_store, "personal");
    enroll_as_before(&server, &phone_store, "personal");
    let code = phone.status().unwrap().safety_code.unwrap();
    // Today's approve refuses to wrap the vault key to a pre-quantum key...
    assert_eq!(mac.approve(&code).unwrap_err().code, "vault.legacy_device");
    // ...which an older cmux did.
    approve_as_before(&server, &mac_store, &phone_store);
    assert_eq!(phone.status().unwrap().state, "active");
    mac.set("TOKEN_ONE", &Scope::All, "value-one-12345").unwrap();
    let epoch = server.borrow().epoch;

    let first = mac.upgrade().unwrap();
    assert_eq!(first.outcome, "upgraded");
    assert!(!first.rotated, "a v1 device would take the new key");
    assert_eq!(first.epoch, epoch);
    let legacy: Vec<&str> = first.legacy_devices.iter().map(|d| d.id.as_str()).collect();
    assert_eq!(legacy, ["dev_oldphone"]);

    let last = phone.upgrade().unwrap();
    assert_eq!(last.outcome, "upgraded");
    assert!(last.rotated);
    assert_eq!(last.epoch, epoch + 1);
    assert!(last.legacy_devices.is_empty());
    let status = mac.status().unwrap();
    assert_eq!(status.devices.len(), 2);
    assert!(status.devices.iter().all(|d| d.post_quantum && d.state == "active"));
    for d in &status.devices {
        assert_eq!(enc_len(&server, &d.id), 1665);
    }

    // Both read and write at the new epoch; the old identities are gone from the vault.
    phone.set("TOKEN_TWO", &Scope::All, "value-two-12345").unwrap();
    let values = deliver(&server, &mac);
    assert_eq!(values["TOKEN_ONE"].as_str(), "value-one-12345");
    assert_eq!(values["TOKEN_TWO"].as_str(), "value-two-12345");
    assert!(server.borrow().wraps.keys().all(|k| !k.starts_with("dev_old")));
}

#[test]
fn a_pending_v1_device_asks_again_with_a_post_quantum_key() {
    let server = RefCell::new(Server::default());
    let http = Fake(&server);
    let (mac_store, phone_store) = (legacy_store("dev_oldmac"), legacy_store("dev_oldphone"));
    let mac = vault(&http, &mac_store, "mac");
    let phone = vault(&http, &phone_store, "iphone");
    enroll_as_before(&server, &mac_store, "personal");
    enroll_as_before(&server, &phone_store, "personal");
    let old_code = phone.status().unwrap().safety_code.unwrap();
    assert_eq!(phone.status().unwrap().state, "pending");
    // The Mac moves; a pending device takes no wrap, so the Mac is the last active v1 device and rotates.
    assert!(mac.upgrade().unwrap().rotated);
    assert_eq!(mac.approve(&old_code).unwrap_err().code, "vault.legacy_device");

    let up = phone.upgrade().unwrap();
    assert_eq!((up.outcome.as_str(), up.rotated), ("upgraded", false));
    let status = phone.status().unwrap();
    assert_eq!((status.state.as_str(), status.post_quantum), ("pending", Some(true)));
    let new_code = status.safety_code.unwrap();
    assert_ne!(new_code, old_code);
    assert!(status.devices.iter().all(|d| d.id != "dev_oldphone"), "the old request is gone");
    mac.approve(&new_code).unwrap();
    assert_eq!(phone.status().unwrap().state, "active");
    assert_eq!(enc_len(&server, &phone.status().unwrap().device_id.unwrap()), 1665);
}

#[test]
fn a_v1_device_joins_a_post_quantum_vault_with_a_post_quantum_key() {
    let server = RefCell::new(Server::default());
    let http = Fake(&server);
    let (mac_store, phone_store) = (Store::default(), legacy_store("dev_oldphone"));
    let mac = vault(&http, &mac_store, "mac");
    assert_eq!(mac.enroll().unwrap().post_quantum, Some(true), "a new device is post-quantum");
    // The server refuses an older cmux's X25519 key in a vault whose active devices are all post-quantum...
    assert_eq!(enroll_as_before(&server, &phone_store, "personal"), 409);
    // ...and today's `on` asks with a post-quantum key, keeping the old one for the vaults that list it.
    let joined = vault(&http, &phone_store, "iphone").enroll().unwrap();
    assert_eq!((joined.state.as_str(), joined.post_quantum), ("pending", Some(true)));
    assert_eq!(previous(&phone_store).as_deref(), Some("dev_oldphone"));
    mac.approve(joined.safety_code.as_deref().unwrap()).unwrap();
}

#[test]
fn an_upgrade_that_fails_midway_keeps_the_old_identity_working() {
    let server = RefCell::new(Server::default());
    let http = Fake(&server);
    let store = legacy_store("dev_oldmac");
    let mac = vault(&http, &store, "mac");
    enroll_as_before(&server, &store, "personal");
    mac.set("TOKEN_ONE", &Scope::All, "value-one-12345").unwrap();
    server.borrow_mut().refuse_approve = true;
    assert_eq!(mac.upgrade().unwrap_err().code, "vault.unavailable");
    // The store holds the new identity and keeps the old one; this vault still acts as the old one.
    let new_id = stored(&store).0;
    assert_eq!(previous(&store).as_deref(), Some("dev_oldmac"));
    let status = mac.status().unwrap();
    assert_eq!(status.device_id.as_deref(), Some("dev_oldmac"));
    assert_eq!((status.state.as_str(), status.post_quantum), ("active", Some(false)));
    mac.set("TOKEN_TWO", &Scope::All, "value-two-12345").unwrap();
    // The new device it asked for waits, unapproved; the next run finishes the move with the same id.
    assert_eq!(status.devices.iter().filter(|d| d.state == "pending").count(), 1);
    let up = mac.upgrade().unwrap();
    assert_eq!((up.outcome.as_str(), up.rotated), ("upgraded", true));
    assert_eq!(up.device_id.as_deref(), Some(new_id.as_str()));
    assert_eq!(server.borrow().devices.len(), 1, "no device left behind");
    assert_eq!(deliver(&server, &mac)["TOKEN_TWO"].as_str(), "value-two-12345");
}

#[test]
fn a_store_that_cannot_save_stops_the_move_before_the_server() {
    let server = RefCell::new(Server::default());
    let http = Fake(&server);
    let store = legacy_store("dev_oldmac");
    let mac = vault(&http, &store, "mac");
    enroll_as_before(&server, &store, "personal");
    let sent = server.borrow().seen.len();
    store.refuse_save.set(true);
    assert_eq!(mac.upgrade().unwrap_err().code, "vault.device_store");
    assert_eq!(server.borrow().seen.len(), sent, "nothing was sent");
    assert_eq!(server.borrow().devices.len(), 1);
    assert_eq!((stored(&store).0.as_str(), previous(&store)), ("dev_oldmac", None));
    store.refuse_save.set(false);
    assert!(mac.upgrade().unwrap().rotated);
}

#[test]
fn a_removal_that_fails_is_reported_and_the_next_run_finishes_it() {
    let server = RefCell::new(Server::default());
    let http = Fake(&server);
    let store = legacy_store("dev_oldmac");
    let mac = vault(&http, &store, "mac");
    enroll_as_before(&server, &store, "personal");
    server.borrow_mut().refuse_delete = true;
    let up = mac.upgrade().unwrap();
    assert_eq!(up.previous_left.as_deref(), Some("dev_oldmac"));
    let legacy: Vec<&str> = up.legacy_devices.iter().map(|d| d.id.as_str()).collect();
    assert_eq!(legacy, ["dev_oldmac"]);
    assert!(!up.rotated, "the old key is still active");
    let again = mac.upgrade().unwrap();
    assert_eq!((again.previous_left, again.rotated), (None, true));
    assert_eq!(server.borrow().devices.len(), 1);
}

#[test]
fn a_rotation_that_fails_is_owed_until_a_sync_lands_it() {
    let server = RefCell::new(Server::default());
    let http = Fake(&server);
    let store = legacy_store("dev_oldmac");
    let mac = vault(&http, &store, "mac");
    enroll_as_before(&server, &store, "personal");
    mac.set("TOKEN_ONE", &Scope::All, "value-one-12345").unwrap();
    let epoch = server.borrow().epoch;
    server.borrow_mut().refuse_rotate = 1;
    assert_eq!(mac.upgrade().unwrap_err().code, "vault.unavailable");
    // Moved, not rotated: the server still says an X25519 wrap of the current key was made.
    assert_eq!(server.borrow().epoch, epoch);
    assert!(server.borrow().legacy_wrapped);
    assert_eq!(mac.status().unwrap().post_quantum, Some(true));
    // The next sync rotates first, then delivers; the one after has nothing owed.
    assert_eq!(deliver(&server, &mac)["TOKEN_ONE"].as_str(), "value-one-12345");
    assert_eq!(server.borrow().epoch, epoch + 1);
    assert!(!server.borrow().legacy_wrapped);
    mac.sync().unwrap();
    assert_eq!(server.borrow().epoch, epoch + 1);
}

#[test]
fn a_v1_device_an_older_cmux_removes_leaves_a_rotation_the_next_sync_lands() {
    let server = RefCell::new(Server::default());
    let http = Fake(&server);
    let (mac_store, phone_store) = (legacy_store("dev_oldmac"), legacy_store("dev_oldphone"));
    let mac = vault(&http, &mac_store, "mac");
    enroll_as_before(&server, &mac_store, "personal");
    enroll_as_before(&server, &phone_store, "personal");
    approve_as_before(&server, &mac_store, &phone_store);
    mac.set("TOKEN_ONE", &Scope::All, "value-one-12345").unwrap();
    assert!(!mac.upgrade().unwrap().rotated);
    let epoch = server.borrow().epoch;
    // The phone's older cmux removes the phone itself, which never rotated.
    let path = format!("{BASE}/devices/dev_oldphone?vault=personal");
    assert_eq!(
        http.send("DELETE", &path, &[(DEVICE_HEADER, "dev_oldphone")], None).unwrap().0,
        200
    );
    assert_eq!(deliver(&server, &mac)["TOKEN_ONE"].as_str(), "value-one-12345");
    assert_eq!(server.borrow().epoch, epoch + 1);
    assert!(!server.borrow().legacy_wrapped);
}

#[test]
fn two_devices_moving_at_once_both_end_post_quantum() {
    let server = RefCell::new(Server::default());
    let http = Fake(&server);
    let (mac_store, phone_store) = (legacy_store("dev_oldmac"), legacy_store("dev_oldphone"));
    let mac = vault(&http, &mac_store, "mac");
    let phone = vault(&http, &phone_store, "iphone");
    enroll_as_before(&server, &mac_store, "personal");
    enroll_as_before(&server, &phone_store, "personal");
    approve_as_before(&server, &mac_store, &phone_store);
    mac.set("TOKEN_ONE", &Scope::All, "value-one-12345").unwrap();
    let epoch = server.borrow().epoch;
    // The Mac stops after its new device asked to join; the phone moves all the way meanwhile.
    server.borrow_mut().refuse_approve = true;
    assert!(mac.upgrade().is_err());
    let phone_up = phone.upgrade().unwrap();
    assert!(!phone_up.rotated, "the Mac's old key is still active");
    // A rotation between the two (the phone's person rotates) moves the epoch under the Mac's pending device.
    phone.rotate().unwrap();
    let mac_up = mac.upgrade().unwrap();
    assert!(mac_up.rotated);
    assert_eq!(mac_up.epoch, epoch + 2);
    let status = phone.status().unwrap();
    assert_eq!(status.devices.len(), 2);
    assert!(status.devices.iter().all(|d| d.post_quantum && d.state == "active"));
    for d in &status.devices {
        assert_eq!(enc_len(&server, &d.id), 1665);
    }
    assert_eq!(deliver(&server, &phone)["TOKEN_ONE"].as_str(), "value-one-12345");
}

#[test]
fn one_identity_serves_two_vaults_and_each_moves_on_its_own() {
    let (personal, team) = (RefCell::new(Server::default()), RefCell::new(Server::default()));
    let (p_http, t_http) = (Fake(&personal), Fake(&team));
    let store = legacy_store("dev_oldmac");
    let mac_p = vault(&p_http, &store, "mac");
    let mac_t =
        Vault { vault: VaultRef("team:team_abc".to_owned()), ..vault(&t_http, &store, "mac") };
    enroll_as_before(&personal, &store, "personal");
    enroll_as_before(&team, &store, "team:team_abc");
    mac_p.set("TOKEN_P", &Scope::All, "value-personal-1").unwrap();
    mac_t.set("TOKEN_T", &Scope::All, "value-team-1").unwrap();

    // The move runs in the team vault only.
    let up = mac_t.upgrade().unwrap();
    assert!(up.rotated);
    let new_id = up.device_id.unwrap();

    // The personal vault still lists the old id: it keeps working with the old key.
    let status = mac_p.status().unwrap();
    assert_eq!(status.device_id.as_deref(), Some("dev_oldmac"));
    assert_eq!((status.state.as_str(), status.post_quantum), ("active", Some(false)));
    mac_p.set("TOKEN_P2", &Scope::All, "value-personal-2").unwrap();
    let values = deliver(&personal, &mac_p);
    assert_eq!(values["TOKEN_P"].as_str(), "value-personal-1");
    assert_eq!(values["TOKEN_P2"].as_str(), "value-personal-2");

    // Then it moves too, to the same new identity.
    let up = mac_p.upgrade().unwrap();
    assert_eq!((up.outcome.as_str(), up.rotated), ("upgraded", true));
    assert_eq!(up.device_id.as_deref(), Some(new_id.as_str()));
    assert_eq!(mac_p.status().unwrap().post_quantum, Some(true));
    assert_eq!(deliver(&personal, &mac_p)["TOKEN_P2"].as_str(), "value-personal-2");
    assert_eq!(deliver(&team, &mac_t)["TOKEN_T"].as_str(), "value-team-1");
}

#[test]
fn an_upgrade_run_for_a_vault_without_this_device_leaves_the_others_working() {
    let (personal, other) = (RefCell::new(Server::default()), RefCell::new(Server::default()));
    let (p_http, o_http) = (Fake(&personal), Fake(&other));
    let store = legacy_store("dev_oldmac");
    let mac_p = vault(&p_http, &store, "mac");
    let mac_o =
        Vault { vault: VaultRef("team:team_other".to_owned()), ..vault(&o_http, &store, "mac") };
    enroll_as_before(&personal, &store, "personal");
    mac_p.set("TOKEN_P", &Scope::All, "value-personal-1").unwrap();

    let up = mac_o.upgrade().unwrap();
    assert_eq!((up.outcome.as_str(), up.rotated), ("upgraded", false));
    assert!(other.borrow().devices.is_empty());
    assert_eq!(mac_p.status().unwrap().state, "active");
    assert_eq!(deliver(&personal, &mac_p)["TOKEN_P"].as_str(), "value-personal-1");
    assert!(mac_p.upgrade().unwrap().rotated);
}

#[test]
fn upgrade_without_a_device_key_makes_none() {
    let server = RefCell::new(Server::default());
    let http = Fake(&server);
    let store = Store::default();
    let up = vault(&http, &store, "cli").upgrade().unwrap();
    assert_eq!(up.outcome, "off");
    assert!(store.record.borrow().is_none());
    assert!(server.borrow().devices.is_empty());
}

#[test]
fn a_full_vault_refuses_the_move_and_says_what_to_do() {
    let server = RefCell::new(Server { device_limit: 1, ..Server::default() });
    let http = Fake(&server);
    let store = legacy_store("dev_oldmac");
    let mac = vault(&http, &store, "mac");
    enroll_as_before(&server, &store, "personal");
    let refused = mac.upgrade().unwrap_err();
    assert_eq!(refused.code, "vault.device.limit");
    assert!(refused.message.contains("remove-device"), "{}", refused.message);
    let status = mac.status().unwrap();
    assert_eq!(
        (status.device_id.as_deref(), status.state.as_str()),
        (Some("dev_oldmac"), "active")
    );
    // With room again, the move goes through.
    server.borrow_mut().device_limit = 2;
    assert_eq!(mac.upgrade().unwrap().outcome, "upgraded");
    assert_eq!(server.borrow().devices.len(), 1);
}

#[test]
fn a_rotation_another_device_landed_first_counts_as_done() {
    let server = RefCell::new(Server::default());
    let http = Fake(&server);
    let store = legacy_store("dev_oldmac");
    let mac = vault(&http, &store, "mac");
    enroll_as_before(&server, &store, "personal");
    mac.set("TOKEN_ONE", &Scope::All, "value-one-12345").unwrap();
    let epoch = server.borrow().epoch;
    server.borrow_mut().rotated_by_another = true;
    let up = mac.upgrade().unwrap();
    assert_eq!((up.outcome.as_str(), up.rotated, up.epoch), ("upgraded", true, epoch + 1));
    assert_eq!(deliver(&server, &mac)["TOKEN_ONE"].as_str(), "value-one-12345");
}

#[test]
fn a_server_without_the_flag_rotates_right_after_the_move_only() {
    let server = RefCell::new(Server { hides_legacy: true, ..Server::default() });
    let http = Fake(&server);
    let store = legacy_store("dev_oldmac");
    let mac = vault(&http, &store, "mac");
    enroll_as_before(&server, &store, "personal");
    mac.set("TOKEN_ONE", &Scope::All, "value-one-12345").unwrap();
    let epoch = server.borrow().epoch;
    assert!(mac.upgrade().unwrap().rotated);
    assert_eq!(deliver(&server, &mac)["TOKEN_ONE"].as_str(), "value-one-12345");
    assert_eq!(server.borrow().epoch, epoch + 1);
}
