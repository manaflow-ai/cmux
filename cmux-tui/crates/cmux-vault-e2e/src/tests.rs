//! The whole path against an in-memory server shaped like cmux-platform's SealedVaultRoute.ts: the Mac turns the
//! vault on and imports a .env, the iPhone joins and is approved by its code, the Mac goes away, the iPhone seals to
//! a new machine, the machine opens its values; rotation, rollback, scopes, and that no value reaches the server in
//! the clear.

use std::cell::RefCell;
use std::collections::{BTreeMap, BTreeSet};

use serde_json::{Value, json};
use zeroize::Zeroizing;

use crate::client::{BASE, DEVICE_HEADER, DeviceStore, Http, Vault, VaultRef};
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
                let wrap = device.and_then(|d| s.wraps.get(&d).cloned());
                let mut answer = json!({"vault": "personal", "epoch": s.epoch, "devices": s.devices, "items": s.items.values().collect::<Vec<_>>()});
                if let Some(wrap) = wrap {
                    answer["wrap"] = wrap;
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
                let approver_active = s.devices.iter().any(|d| {
                    Some(d["id"].as_str().unwrap()) == device.as_deref() && d["state"] == "active"
                });
                let target_pending =
                    s.devices.iter().any(|d| d["id"] == *target && d["state"] == "pending");
                if !approver_active || !target_pending {
                    return Ok((
                        409,
                        json!({"error": {"code": "vault.device.not_pending", "message": "no"}}),
                    ));
                }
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
                if body["wraps"].as_array().unwrap().iter().any(|w| !sized(&w["enc"], [32, 1665])) {
                    return invalid();
                }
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
struct Store(RefCell<Option<(String, Vec<u8>)>>);

impl DeviceStore for Store {
    fn load(&self) -> Result<Option<(String, Zeroizing<Vec<u8>>)>, String> {
        Ok(self.0.borrow().as_ref().map(|(id, k)| (id.clone(), Zeroizing::new(k.clone()))))
    }
    fn save(&self, id: &str, private_key: &[u8]) -> Result<(), String> {
        *self.0.borrow_mut() = Some((id.to_owned(), private_key.to_vec()));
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
    let items: Vec<Value> = server
        .borrow()
        .deliveries
        .get(VM)
        .cloned()
        .unwrap_or_default()
        .into_iter()
        .map(|mut i| {
            i["vault"] = json!("personal");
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
    Store(RefCell::new(Some((id.to_owned(), key.private_bytes().to_vec()))))
}

fn stored(store: &Store) -> (String, DeviceKey) {
    let (id, key) = store.0.borrow().clone().unwrap();
    (id, DeviceKey::from_private(&key).unwrap())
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

#[test]
fn upgrade_moves_a_lone_v1_device_to_post_quantum_and_rotates() {
    let server = RefCell::new(Server::default());
    let http = Fake(&server);
    let store = legacy_store("dev_oldmac");
    let mac = vault(&http, &store, "mac");
    assert_eq!(mac.enroll().unwrap().state, "active");
    assert_eq!(mac.status().unwrap().post_quantum, Some(false));
    assert!(!mac.status().unwrap().devices[0].post_quantum);
    assert_eq!(enc_len(&server, "dev_oldmac"), 32);
    mac.set("OPENAI_API_KEY", &Scope::All, "sk-test-upgrade-1").unwrap();
    let before = server.borrow().epoch;

    let up = mac.upgrade().unwrap();
    assert_eq!(up.outcome, "upgraded");
    assert!(up.rotated);
    assert_eq!(up.epoch, before + 1);
    assert!(up.legacy_devices.is_empty());
    let id = up.device_id.unwrap();
    assert_ne!(id, "dev_oldmac");

    // The store holds the new v2 identity; the server lists only it, with a v2 wrap at the new epoch, and every
    // item re-sealed at that epoch.
    let (stored_id, key) = stored(&store);
    assert_eq!((stored_id.as_str(), key.private_bytes().len()), (id.as_str(), 34));
    let status = mac.status().unwrap();
    assert_eq!((status.state.as_str(), status.post_quantum), ("active", Some(true)));
    assert_eq!(status.devices.len(), 1);
    assert!(status.devices[0].post_quantum && status.devices[0].this_device);
    assert_eq!(enc_len(&server, &id), 1665);
    assert!(server.borrow().items.values().all(|i| i["epoch"].as_u64() == Some(before + 1)));

    // The value still reaches a machine.
    let daemon = DeviceKey::generate_x25519().unwrap();
    server.borrow_mut().machines.push((VM.to_owned(), daemon.public_bytes().to_vec()));
    assert_eq!(mac.sync().unwrap()[0].outcome, "delivered");
    assert_eq!(machine_open(&server, &daemon)["OPENAI_API_KEY"].as_str(), "sk-test-upgrade-1");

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
    mac.enroll().unwrap();
    let code = phone.enroll().unwrap().safety_code.unwrap();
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

    // Both read and write at the new epoch; the old identities are gone.
    let daemon = DeviceKey::generate_x25519().unwrap();
    server.borrow_mut().machines.push((VM.to_owned(), daemon.public_bytes().to_vec()));
    phone.set("TOKEN_TWO", &Scope::All, "value-two-12345").unwrap();
    mac.sync().unwrap();
    let values = machine_open(&server, &daemon);
    assert_eq!(values["TOKEN_ONE"].as_str(), "value-one-12345");
    assert_eq!(values["TOKEN_TWO"].as_str(), "value-two-12345");
    assert!(server.borrow().wraps.keys().all(|k| !k.starts_with("dev_old")));
}

#[test]
fn a_pending_v1_device_asks_again_with_a_post_quantum_key() {
    let server = RefCell::new(Server::default());
    let http = Fake(&server);
    let (mac_store, phone_store) = (Store::default(), legacy_store("dev_oldphone"));
    let mac = vault(&http, &mac_store, "mac");
    let phone = vault(&http, &phone_store, "iphone");
    assert_eq!(mac.enroll().unwrap().post_quantum, Some(true), "a new device is post-quantum");
    let old_code = phone.enroll().unwrap().safety_code.unwrap();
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
fn an_upgrade_that_fails_midway_keeps_the_old_identity_working() {
    let server = RefCell::new(Server::default());
    let http = Fake(&server);
    let store = legacy_store("dev_oldmac");
    let mac = vault(&http, &store, "mac");
    mac.enroll().unwrap();
    mac.set("TOKEN_ONE", &Scope::All, "value-one-12345").unwrap();
    server.borrow_mut().refuse_approve = true;
    assert_eq!(mac.upgrade().unwrap_err().code, "vault.unavailable");
    // Still the old identity, still active, still reading.
    assert_eq!(stored(&store).0, "dev_oldmac");
    let status = mac.status().unwrap();
    assert_eq!((status.state.as_str(), status.post_quantum), ("active", Some(false)));
    mac.set("TOKEN_TWO", &Scope::All, "value-two-12345").unwrap();
    // The new device it asked for waits, unapproved; the next run finishes the move.
    assert_eq!(status.devices.iter().filter(|d| d.state == "pending").count(), 1);
    let up = mac.upgrade().unwrap();
    assert_eq!((up.outcome.as_str(), up.rotated), ("upgraded", true));
    let daemon = DeviceKey::generate_x25519().unwrap();
    server.borrow_mut().machines.push((VM.to_owned(), daemon.public_bytes().to_vec()));
    mac.sync().unwrap();
    assert_eq!(machine_open(&server, &daemon)["TOKEN_TWO"].as_str(), "value-two-12345");
}

#[test]
fn upgrade_without_a_device_key_makes_none() {
    let server = RefCell::new(Server::default());
    let http = Fake(&server);
    let store = Store::default();
    let up = vault(&http, &store, "cli").upgrade().unwrap();
    assert_eq!(up.outcome, "off");
    assert!(store.0.borrow().is_none());
    assert!(server.borrow().devices.is_empty());
}

#[test]
fn a_full_vault_refuses_the_move_and_says_what_to_do() {
    let server = RefCell::new(Server { device_limit: 1, ..Server::default() });
    let http = Fake(&server);
    let store = legacy_store("dev_oldmac");
    let mac = vault(&http, &store, "mac");
    mac.enroll().unwrap();
    let refused = mac.upgrade().unwrap_err();
    assert_eq!(refused.code, "vault.device.limit");
    assert!(refused.message.contains("remove-device"), "{}", refused.message);
    assert_eq!(stored(&store).0, "dev_oldmac");
    assert_eq!(mac.status().unwrap().state, "active");
    // With room again, the move goes through.
    server.borrow_mut().device_limit = 2;
    assert_eq!(mac.upgrade().unwrap().outcome, "upgraded");
}

#[test]
fn a_rotation_another_device_landed_first_counts_as_done() {
    let server = RefCell::new(Server::default());
    let http = Fake(&server);
    let store = legacy_store("dev_oldmac");
    let mac = vault(&http, &store, "mac");
    mac.enroll().unwrap();
    mac.set("TOKEN_ONE", &Scope::All, "value-one-12345").unwrap();
    let epoch = server.borrow().epoch;
    server.borrow_mut().rotated_by_another = true;
    let up = mac.upgrade().unwrap();
    assert_eq!((up.outcome.as_str(), up.rotated, up.epoch), ("upgraded", true, epoch + 1));
    let daemon = DeviceKey::generate_x25519().unwrap();
    server.borrow_mut().machines.push((VM.to_owned(), daemon.public_bytes().to_vec()));
    mac.sync().unwrap();
    assert_eq!(machine_open(&server, &daemon)["TOKEN_ONE"].as_str(), "value-one-12345");
}
