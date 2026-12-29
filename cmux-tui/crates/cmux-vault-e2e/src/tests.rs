//! The whole path against an in-memory server shaped like cmux-platform's SealedVaultRoute.ts: the Mac turns the
//! vault on and imports a .env, the iPhone joins and is approved by its code, the Mac goes away, the iPhone seals to
//! a new machine, the machine opens its values; rotation, rollback, scopes, and that no value reaches the server in
//! the clear.

use std::cell::RefCell;
use std::collections::{BTreeMap, BTreeSet};

use serde_json::{Value, json};
use zeroize::Zeroizing;

use crate::client::{DeviceStore, Http, Vault, VaultRef};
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
                let id = body["id"].as_str().unwrap().to_owned();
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

// ── Differential parity & interleaved release benchmarks ────────────────────

mod perf_parity {
    use super::*;
    use base64::Engine as _;
    use base64::engine::general_purpose::{STANDARD, URL_SAFE, URL_SAFE_NO_PAD};
    use sha2::{Digest as _, Sha256};

    fn before_valid_name(name: &str) -> bool {
        const RESERVED: &[&str] = &[
            "PATH",
            "HOME",
            "USER",
            "LOGNAME",
            "SHELL",
            "IFS",
            "ENV",
            "BASH_ENV",
            "PROMPT_COMMAND",
            "PWD",
            "OLDPWD",
            "TERM",
            "HOSTNAME",
            "SHLVL",
            "TMPDIR",
            "LANG",
            "PS1",
            "PS2",
            "PS4",
            "CDPATH",
        ];
        const RESERVED_PREFIXES: &[&str] = &["CMUX_", "ACPMUX_", "LD_", "DYLD_", "BASH_FUNC_"];
        const REFUSED: &[&str] =
            &["CLAUDE_CODE_OAUTH_TOKEN", "ANTHROPIC_BASE_URL", "OPENAI_BASE_URL"];
        let mut bytes = name.bytes();
        let plain = name.len() <= 128
            && bytes.next().is_some_and(|b| b.is_ascii_alphabetic() || b == b'_')
            && bytes.all(|b| b.is_ascii_alphanumeric() || b == b'_');
        let upper = name.to_ascii_uppercase();
        plain
            && !RESERVED.contains(&upper.as_str())
            && !RESERVED_PREFIXES.iter().any(|p| upper.starts_with(p))
            && !REFUSED.contains(&upper.as_str())
    }

    fn before_scope_parse(text: &str) -> Option<Scope> {
        if text == "*" {
            return Some(Scope::All);
        }
        if let Some(repo) = text.strip_prefix("repo:") {
            let parts: Vec<&str> = repo.split('/').collect();
            let plain = |p: &&str| {
                !p.is_empty()
                    && p.len() <= 100
                    && *p != "."
                    && *p != ".."
                    && p.bytes().all(|b| b.is_ascii_alphanumeric() || b"-_.".contains(&b))
            };
            return (parts.len() == 2 && parts.iter().all(plain))
                .then(|| Scope::Repo(repo.to_ascii_lowercase()));
        }
        if let Some(vm) = text.strip_prefix("machine:") {
            return crate::is_vm(vm).then(|| Scope::Machine(vm.to_owned()));
        }
        None
    }

    fn before_b64_decode(text: &str) -> Option<Vec<u8>> {
        URL_SAFE_NO_PAD
            .decode(text)
            .or_else(|_| URL_SAFE.decode(text))
            .or_else(|_| STANDARD.decode(text))
            .ok()
    }

    fn before_item_id(vault: &str, name: &str, scope: &str) -> String {
        let mut buf = b"cmux vault-v1 id".to_vec();
        for field in [vault, name, scope] {
            let length = u16::try_from(field.len()).unwrap_or(u16::MAX);
            buf.extend_from_slice(&length.to_be_bytes());
            buf.extend_from_slice(field.as_bytes().get(..usize::from(length)).unwrap_or_default());
        }
        let digest = Sha256::digest(&buf);
        crate::b64::encode(digest.get(..16).unwrap_or_default())
    }

    fn before_safety_code(public_key: &[u8]) -> String {
        let mut hash = Sha256::new();
        hash.update(b"cmux vault-v1 code");
        hash.update(public_key);
        let digest = hash.finalize();
        let mut n: u64 = 0;
        for byte in digest.iter().take(5) {
            n = (n << 8) | u64::from(*byte);
        }
        let digits = n % 100_000_000;
        format!("{:04} {:04}", digits / 10_000, digits % 10_000)
    }

    fn before_same_code(code: &str, typed: &str) -> bool {
        let digits = |s: &str| s.chars().filter(char::is_ascii_digit).collect::<String>();
        let typed_digits = digits(typed);
        typed_digits.len() == 8 && typed_digits == digits(code)
    }

    fn before_dotenv_parse(text: &str) -> dotenv::Parsed {
        fn is_name(name: &str) -> bool {
            let mut bytes = name.bytes();
            bytes.next().is_some_and(|b| b.is_ascii_alphabetic() || b == b'_')
                && bytes.all(|b| b.is_ascii_alphanumeric() || b == b'_')
                && name.len() <= 128
        }
        fn closing_quote(s: &str) -> Option<usize> {
            let mut escaped = false;
            for (index, c) in s.char_indices() {
                match c {
                    '\\' if !escaped => escaped = true,
                    '"' if !escaped => return Some(index),
                    _ => escaped = false,
                }
            }
            None
        }
        fn unescape(s: &str) -> Zeroizing<String> {
            let mut out = Zeroizing::new(String::with_capacity(s.len()));
            let mut chars = s.chars();
            while let Some(c) = chars.next() {
                if c != '\\' {
                    out.push(c);
                    continue;
                }
                match chars.next() {
                    Some('n') => out.push('\n'),
                    Some('t') => out.push('\t'),
                    Some('r') => out.push('\r'),
                    Some(other) => out.push(other),
                    None => out.push('\\'),
                }
            }
            out
        }
        let mut out = dotenv::Parsed::default();
        let lines: Vec<&str> = text.lines().collect();
        let mut i = 0;
        while i < lines.len() {
            let number = i + 1;
            let raw = lines[i];
            i += 1;
            let line = raw.trim_start();
            if line.is_empty() || line.starts_with('#') {
                continue;
            }
            let line = line.strip_prefix("export ").map(str::trim_start).unwrap_or(line);
            let Some((name, rest)) = line.split_once('=') else {
                out.skipped_lines.push(number);
                continue;
            };
            let name = name.trim_end();
            if !is_name(name) {
                out.skipped_lines.push(number);
                continue;
            }
            let rest = rest.trim_start();
            let value = if let Some(body) = rest.strip_prefix('\'') {
                match body.find('\'') {
                    Some(end) => Zeroizing::new(body[..end].to_owned()),
                    None => {
                        out.skipped_lines.push(number);
                        continue;
                    }
                }
            } else if let Some(body) = rest.strip_prefix('"') {
                let mut joined = Zeroizing::new(body.to_owned());
                let mut closed = closing_quote(&joined);
                while closed.is_none() && i < lines.len() {
                    joined.push('\n');
                    joined.push_str(lines[i]);
                    i += 1;
                    closed = closing_quote(&joined);
                }
                match closed {
                    Some(end) => unescape(&joined[..end]),
                    None => {
                        out.skipped_lines.push(number);
                        continue;
                    }
                }
            } else {
                let end = rest.find(" #").unwrap_or(rest.len());
                Zeroizing::new(rest[..end].trim_end().to_owned())
            };
            if let Some(existing) = out.entries.iter_mut().find(|e| e.name == name) {
                existing.value = value;
            } else {
                out.entries.push(dotenv::Entry { name: name.to_owned(), value, line: number });
            }
        }
        out
    }

    fn before_render_env(
        existing: &str,
        previously_owned: &BTreeSet<String>,
        values: &BTreeMap<String, Zeroizing<String>>,
    ) -> Zeroizing<String> {
        let mut out = Zeroizing::new(String::new());
        for line in existing.lines() {
            if let Some(name) =
                line.strip_prefix("export ").and_then(|r| r.split_once('=')).map(|(n, _)| n)
                && (values.contains_key(name) || previously_owned.contains(name))
            {
                continue;
            }
            if line.starts_with("# cmux vault") {
                continue;
            }
            out.push_str(line);
            out.push('\n');
        }
        if !values.is_empty() {
            out.push_str(
                "# cmux vault (end to end encrypted, delivered by cmux host): names below\n",
            );
        }
        for (name, value) in values {
            if value.contains('\0') {
                continue;
            }
            out.push_str("export ");
            out.push_str(name);
            out.push('=');
            out.push_str(&format!("'{}'", value.replace('\'', "'\\''")));
            out.push('\n');
        }
        out
    }

    fn build_large_dotenv(n: usize) -> String {
        let mut s = String::from("# generated .env\n\n");
        for i in 0..n {
            match i % 5 {
                0 => s.push_str(&format!("API_KEY_{i}=sk-live-{i:06} # comment\n")),
                1 => s.push_str(&format!("export SECRET_{i}='literal-value-{i}'\n")),
                2 => s.push_str(&format!("ESCAPED_{i}=\"line1\\nline2\\t\\\"q\\\"\\\\{i}\"\n")),
                3 => s.push_str(&format!(
                    "MULTI_{i}=\"first line {i}\nsecond line \\\"ok\\\"\nthird line\"\n"
                )),
                _ => s.push_str(&format!("PLAIN_{i}=\"no-escapes-here-{i}\"\n")),
            }
        }
        // Duplicate overwrites at the end.
        for i in (0..n).step_by(7) {
            s.push_str(&format!("API_KEY_{i}=updated-{i}\n"));
        }
        s.push_str("BAD LINE WITHOUT EQUALS\n123BAD=nope\nUNCLOSED='abc\n");
        s
    }

    #[test]
    fn differential_parity_vault_hot_paths() {
        let names = [
            "",
            "1ABC",
            "A",
            "ANTHROPIC_API_KEY",
            "path",
            "PATH",
            "cmux_token",
            "CMUX_FOO",
            "acpmux_x",
            "ld_preload",
            "DYLD_INSERT_LIBRARIES",
            "bash_func_x",
            "claude_code_oauth_token",
            "OPENAI_BASE_URL",
            "MY_SECRET_123",
            "foo-bar",
            &"A".repeat(128),
            &"A".repeat(129),
        ];
        // Verify every single RESERVED, RESERVED_PREFIXES, and REFUSED name in both cases.
        for &r in crate::RESERVED.iter().chain(crate::REFUSED.iter()) {
            assert!(!crate::valid_name(r), "{r} must be refused");
            assert!(!crate::valid_name(&r.to_ascii_lowercase()), "{r} lowercase must be refused");
        }
        for &p in crate::RESERVED_PREFIXES {
            let sample = format!("{p}FOO");
            assert!(!crate::valid_name(&sample), "{sample} must be refused");
            assert!(
                !crate::valid_name(&sample.to_ascii_lowercase()),
                "{sample} lowercase must be refused"
            );
        }
        for n in names {
            assert_eq!(crate::valid_name(n), before_valid_name(n), "valid_name mismatch for {n:?}");
        }

        let scopes = [
            "*",
            "repo:Manaflow-AI/cmux",
            "repo:a/b/c",
            "repo:./x",
            "repo:../x",
            "repo:a/.",
            "repo:a/",
            "repo:/b",
            "machine:vm_1234567890abcdefghij",
            "machine:vm_short",
            "unknown:foo",
        ];
        for sc in scopes {
            assert_eq!(
                Scope::parse(sc),
                before_scope_parse(sc),
                "Scope::parse mismatch for {sc:?}"
            );
        }

        // Base64 parity across url-safe no-pad, url-safe padded, standard padded, invalid.
        let mut raw_samples: Vec<Vec<u8>> =
            vec![vec![], vec![0], vec![0xff, 0xfe], vec![0xfb, 0xff, 0xbf]];
        for len in 1..=35 {
            raw_samples.push((0..len).map(|i| ((i * 37 + 19) & 0xff) as u8).collect());
        }
        for raw in &raw_samples {
            for enc in [URL_SAFE_NO_PAD.encode(raw), URL_SAFE.encode(raw), STANDARD.encode(raw)] {
                assert_eq!(
                    crate::b64::decode(&enc),
                    before_b64_decode(&enc),
                    "b64::decode mismatch for {enc:?}"
                );
            }
        }
        for bad in ["!", "abc=", "a+b-c", "++++", "===a", "a_b/c=="] {
            assert_eq!(
                crate::b64::decode(bad),
                before_b64_decode(bad),
                "b64 bad mismatch for {bad:?}"
            );
        }

        // Crypto helpers parity.
        for seed in 0_u8..32 {
            let pk = [seed.wrapping_mul(17); 32];
            assert_eq!(crypto::safety_code(&pk), before_safety_code(&pk));
            assert_eq!(
                crypto::item_id("personal", &format!("KEY_{seed}"), "repo:manaflow-ai/cmux"),
                before_item_id("personal", &format!("KEY_{seed}"), "repo:manaflow-ai/cmux")
            );
        }
        for (c, t) in [
            ("1234 5678", "1234-5678"),
            ("1234 5678", "12345678"),
            ("1234 5678", "1234 567"),
            ("1234 5678", "1234 56789"),
            ("0000 0000", "0000-0000"),
            ("1234 567", "1234 567"),
        ] {
            assert_eq!(crypto::same_code(c, t), before_same_code(c, t));
        }

        // Dotenv differential parity (including multiline, unicode, escapes, >16 entries, duplicates, errors).
        let env_text = build_large_dotenv(80);
        let exp = before_dotenv_parse(&env_text);
        let got = dotenv::parse(&env_text);
        assert_eq!(got.skipped_lines, exp.skipped_lines);
        assert_eq!(got.entries.len(), exp.entries.len());
        for (g, e) in got.entries.iter().zip(exp.entries.iter()) {
            assert_eq!((&g.name, g.value.as_str(), g.line), (&e.name, e.value.as_str(), e.line));
        }

        // Render env parity.
        let existing =
            "export KEEP='a'\nexport OLD='gone'\n# cmux vault old\nexport SECRET_0='old'\n";
        let prev: BTreeSet<String> = ["OLD".to_owned(), "SECRET_0".to_owned()].into();
        let mut values = BTreeMap::new();
        values.insert("SECRET_0".to_owned(), Zeroizing::new("plain_val".to_owned()));
        values.insert("QUOTED".to_owned(), Zeroizing::new("it's a 'test'!".to_owned()));
        values.insert("HAS_NUL".to_owned(), Zeroizing::new("a\0b".to_owned()));
        assert_eq!(
            machine::render_env(existing, &prev, &values).as_str(),
            before_render_env(existing, &prev, &values).as_str()
        );
    }

    #[test]
    #[ignore]
    fn bench_vault_interleaved() {
        use std::hint::black_box;
        use std::time::Instant;

        let names = [
            "ANTHROPIC_API_KEY",
            "OPENAI_API_KEY",
            "STRIPE_SECRET_KEY",
            "DATABASE_URL",
            "PATH",
            "CMUX_HOME",
            "CLAUDE_CODE_OAUTH_TOKEN",
            "GITHUB_TOKEN",
        ];
        let env_text = build_large_dotenv(200);
        let pk = [0x42_u8; 32];
        let b64_std = STANDARD.encode([
            0xfb_u8, 0xff, 0xbf, 0x12, 0x34, 0x56, 0x78, 0x9a, 0xbc, 0xde, 0xf0, 0x11, 0x22, 0x33,
            0x44, 0x55, 0x66, 0x77, 0x88, 0x99, 0xaa, 0xbb, 0xcc, 0xdd, 0xee, 0xff, 0x01, 0x02,
            0x03, 0x04, 0x05, 0x06,
        ]);
        let mut render_vals = BTreeMap::new();
        for i in 0..60 {
            render_vals.insert(
                format!("SECRET_KEY_{i:02}"),
                Zeroizing::new(if i % 3 == 0 {
                    format!("val'with'quotes'{i}")
                } else {
                    format!("sk-prod-abcdef0123456789-{i}")
                }),
            );
        }
        let existing_env: String = (0..30).map(|i| format!("export KEEP_{i}='v{i}'\n")).collect();
        let prev_owned: BTreeSet<String> = (0..20).map(|i| format!("OLD_{i}")).collect();

        let run_interleaved =
            |name: &str, iters: usize, before: &dyn Fn() -> u64, after: &dyn Fn() -> u64| {
                for _ in 0..300 {
                    black_box(before());
                    black_box(after());
                }
                let rounds = 9;
                let mut b_ns = Vec::with_capacity(rounds);
                let mut a_ns = Vec::with_capacity(rounds);
                for r in 0..rounds {
                    if r % 2 == 0 {
                        let t0 = Instant::now();
                        let mut acc = 0_u64;
                        for _ in 0..iters {
                            acc ^= black_box(before());
                        }
                        black_box(acc);
                        b_ns.push(t0.elapsed().as_nanos() as f64 / iters as f64);

                        let t1 = Instant::now();
                        let mut acc2 = 0_u64;
                        for _ in 0..iters {
                            acc2 ^= black_box(after());
                        }
                        black_box(acc2);
                        a_ns.push(t1.elapsed().as_nanos() as f64 / iters as f64);
                    } else {
                        let t1 = Instant::now();
                        let mut acc2 = 0_u64;
                        for _ in 0..iters {
                            acc2 ^= black_box(after());
                        }
                        black_box(acc2);
                        a_ns.push(t1.elapsed().as_nanos() as f64 / iters as f64);

                        let t0 = Instant::now();
                        let mut acc = 0_u64;
                        for _ in 0..iters {
                            acc ^= black_box(before());
                        }
                        black_box(acc);
                        b_ns.push(t0.elapsed().as_nanos() as f64 / iters as f64);
                    }
                }
                b_ns.sort_by(f64::total_cmp);
                a_ns.sort_by(f64::total_cmp);
                let bm = b_ns[rounds / 2];
                let am = a_ns[rounds / 2];
                println!("BENCH {name}: before={bm:.1}ns after={am:.1}ns speedup={:.2}x", bm / am);
            };

        run_interleaved(
            "vault_e2e::valid_name(8_names)",
            50_000,
            &|| {
                let mut c = 0_u64;
                for n in black_box(&names) {
                    c += u64::from(before_valid_name(n));
                }
                c
            },
            &|| {
                let mut c = 0_u64;
                for n in black_box(&names) {
                    c += u64::from(crate::valid_name(n));
                }
                c
            },
        );
        run_interleaved(
            "vault_e2e::dotenv::parse(200_entries)",
            1_000,
            &|| before_dotenv_parse(black_box(&env_text)).entries.len() as u64,
            &|| dotenv::parse(black_box(&env_text)).entries.len() as u64,
        );
        run_interleaved(
            "vault_e2e::crypto::item_id",
            50_000,
            &|| {
                before_item_id(
                    black_box("personal"),
                    black_box("ANTHROPIC_API_KEY"),
                    black_box("repo:manaflow-ai/cmux"),
                )
                .len() as u64
            },
            &|| {
                crypto::item_id(
                    black_box("personal"),
                    black_box("ANTHROPIC_API_KEY"),
                    black_box("repo:manaflow-ai/cmux"),
                )
                .len() as u64
            },
        );
        run_interleaved(
            "vault_e2e::crypto::same_code",
            100_000,
            &|| u64::from(before_same_code(black_box("1234 5678"), black_box("1234-5678"))),
            &|| u64::from(crypto::same_code(black_box("1234 5678"), black_box("1234-5678"))),
        );
        run_interleaved(
            "vault_e2e::crypto::safety_code",
            50_000,
            &|| before_safety_code(black_box(&pk)).len() as u64,
            &|| crypto::safety_code(black_box(&pk)).len() as u64,
        );
        run_interleaved(
            "vault_e2e::b64::decode(standard)",
            50_000,
            &|| before_b64_decode(black_box(&b64_std)).map_or(0, |v| v.len() as u64),
            &|| crate::b64::decode(black_box(&b64_std)).map_or(0, |v| v.len() as u64),
        );
        let parsed_200 = dotenv::parse(&env_text);
        let kept_100: Vec<crate::client::ItemView> = (0..100)
            .map(|i| crate::client::ItemView {
                id: format!("id_{i}"),
                name: format!("API_KEY_{i}"),
                scope: "*".to_owned(),
                scope_label: "every machine".to_owned(),
                revision: 1,
                updated_at: 1,
                masked: crate::mask(""),
            })
            .collect();
        run_interleaved(
            "vault_e2e::client::preview(200x100)",
            2_000,
            &|| {
                let wire = Scope::All.wire();
                let mut c = 0_u64;
                for e in &parsed_200.entries {
                    let row = crate::client::PreviewRow {
                        name: e.name.clone(),
                        line: e.line,
                        keepable: before_valid_name(&e.name),
                        already_kept: kept_100.iter().any(|k| k.name == e.name && k.scope == wire),
                        masked: crate::mask(&e.value),
                    };
                    c += u64::from(row.already_kept);
                }
                c
            },
            &|| {
                let rows = crate::client::preview(
                    black_box(&parsed_200),
                    black_box(&kept_100),
                    &Scope::All,
                );
                rows.iter().filter(|r| r.already_kept).count() as u64
            },
        );
        run_interleaved(
            "vault_e2e::machine::render_env(60_vals)",
            5_000,
            &|| {
                before_render_env(
                    black_box(&existing_env),
                    black_box(&prev_owned),
                    black_box(&render_vals),
                )
                .len() as u64
            },
            &|| {
                machine::render_env(
                    black_box(&existing_env),
                    black_box(&prev_owned),
                    black_box(&render_vals),
                )
                .len() as u64
            },
        );
    }
}
