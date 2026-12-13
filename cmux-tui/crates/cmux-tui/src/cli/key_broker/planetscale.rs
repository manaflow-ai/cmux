//! PlanetScale as a `cmux keys` provider: connect a service token once, then mint short-lived,
//! least-role branch passwords with no person at a terminal (cmuxterm-hq#44852).
//!
//!     cmux keys connect planetscale --org ORG
//!         the service token as `ID:TOKEN`, from a no-echo prompt or stdin, never argv
//!     cmux keys mint planetscale --org ORG --database DB --branch BRANCH
//!         [--role reader|writer|readwriter] [--ttl 1h] --store SPEC [--store SPEC]
//!     cmux keys revoke ID                         deletes the password at PlanetScale
//!
//! Off by default: both commands refuse unless `CMUX_KEYS_PLANETSCALE=1`.
//!
//! The service token lives in the login Keychain (service `cmux-key-provider`, account
//! `planetscale/ORG`), like a Cloudflare bootstrap token. A password defaults to `reader` and one
//! hour; `admin` is never minted, and a password always expires (at most 7 days). A store gets three
//! names: PREFIX_USERNAME, PREFIX_PASSWORD and PREFIX_HOST. The audit records the password's id,
//! org, database, branch, role and expiry, never a value.

use std::time::Duration;

use serde_json::{Value, json};
use zeroize::Zeroizing;

use super::{
    AuditLock, Http, Paths, Sinks, Store, UsageError, WithStores, append_audit, now_secs,
    read_audit, requester, rfc3339, write_audit,
};

pub(super) const API: &str = "https://api.planetscale.com/v1";
/// The opt-in: PlanetScale minting is new and stays off until this is `1`.
pub(super) const FLAG: &str = "CMUX_KEYS_PLANETSCALE";
const DEFAULT_TTL: Duration = Duration::from_secs(3_600);
const MAX_TTL: Duration = Duration::from_secs(7 * 86_400);
pub(super) const USAGE: &str = "cmux keys connect planetscale --org ORG\n       \
cmux keys mint planetscale --org ORG --database DB --branch BRANCH [--role reader|writer|readwriter] [--ttl 1h] --store SPEC...\n       \
(PlanetScale: set CMUX_KEYS_PLANETSCALE=1)";

#[derive(Debug, PartialEq, Eq)]
pub(in crate::cli) enum Command {
    Connect { org: String },
    Mint(Mint),
}

#[derive(Debug, PartialEq, Eq)]
pub(in crate::cli) struct Mint {
    org: String,
    database: String,
    branch: String,
    role: Role,
    ttl: Duration,
    stores: Vec<Store>,
}

/// PlanetScale's password roles below `admin`, which this broker never mints.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(in crate::cli) enum Role {
    Reader,
    Writer,
    ReadWriter,
}

impl Role {
    fn api(self) -> &'static str {
        match self {
            Self::Reader => "reader",
            Self::Writer => "writer",
            Self::ReadWriter => "readwriter",
        }
    }
}

/// PlanetScale's org, database and branch names: 1 to 64 of `a-z0-9-_`.
fn valid_name(name: &str) -> bool {
    (1..=64).contains(&name.len())
        && name
            .chars()
            .all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || c == '-' || c == '_')
}

/// A service token as PlanetScale's `Authorization` header takes it: `ID:TOKEN`.
fn valid_service_token(token: &str) -> bool {
    token.split_once(':').is_some_and(|(id, secret)| {
        !id.is_empty()
            && !secret.is_empty()
            && token.len() <= 512
            && !token.chars().any(|c| c.is_whitespace() || c.is_control())
    })
}

/// `connect planetscale ...` or `mint planetscale ...`; `None` for any other words.
pub(super) fn parse(verb: &str, rest: &[String]) -> Option<Result<Command, UsageError>> {
    match (verb, rest) {
        ("connect", [provider, flags @ ..]) if provider == "planetscale" => Some(match flags {
            [flag, org] if flag == "--org" && valid_name(org) => {
                Ok(Command::Connect { org: org.clone() })
            }
            _ => Err(UsageError::new(format!("usage: {USAGE}"))),
        }),
        ("mint", [kind, flags @ ..]) if kind == "planetscale" => {
            Some(parse_mint(flags).map(Command::Mint))
        }
        _ => None,
    }
}

fn parse_mint(flags: &[String]) -> Result<Mint, UsageError> {
    let mut mint = Mint {
        org: String::new(),
        database: String::new(),
        branch: String::new(),
        role: Role::Reader,
        ttl: DEFAULT_TTL,
        stores: Vec::new(),
    };
    let mut it = flags.iter();
    while let Some(flag) = it.next() {
        let mut value =
            || it.next().cloned().ok_or_else(|| UsageError::new(format!("{flag} needs a value")));
        match flag.as_str() {
            "--org" => mint.org = value()?,
            "--database" => mint.database = value()?,
            "--branch" => mint.branch = value()?,
            "--role" => {
                mint.role = match value()?.as_str() {
                    "reader" => Role::Reader,
                    "writer" => Role::Writer,
                    "readwriter" => Role::ReadWriter,
                    "admin" => {
                        return Err(UsageError::new(
                            "--role admin is never minted: give reader, writer or readwriter",
                        ));
                    }
                    other => {
                        return Err(UsageError::new(format!(
                            "--role {other:?}: give reader, writer or readwriter"
                        )));
                    }
                }
            }
            "--ttl" => {
                mint.ttl = super::parse_ttl(&value()?)?;
                if mint.ttl > MAX_TTL {
                    return Err(UsageError::new("a PlanetScale password lives at most 7d"));
                }
            }
            "--store" => mint.stores.push(Store::parse(&value()?)?),
            other => return Err(UsageError::new(format!("unknown flag {other:?}\n{USAGE}"))),
        }
    }
    for (flag, name) in
        [("--org", &mint.org), ("--database", &mint.database), ("--branch", &mint.branch)]
    {
        if !valid_name(name) {
            return Err(UsageError::new(format!(
                "{flag} NAME is required: 1 to 64 of a-z, 0-9, - and _"
            )));
        }
    }
    if mint.stores.is_empty() {
        return Err(UsageError::new(
            "give at least one --store: a minted password that is stored nowhere is lost",
        ));
    }
    Ok(mint)
}

/// `Ok` when the opt-in is on; `env` reads the environment (tests pass their own).
pub(super) fn enabled(env: impl Fn(&str) -> Option<String>) -> Result<(), String> {
    if env(FLAG).as_deref() == Some("1") {
        Ok(())
    } else {
        Err(format!("PlanetScale keys are off by default: set {FLAG}=1 to use them"))
    }
}

/// One PlanetScale API call: its JSON body, or an error naming the status and PlanetScale's message.
fn call(
    http: &dyn Http,
    method: &str,
    path: &str,
    token: &str,
    body: Option<&Value>,
) -> Result<Value, (u16, String)> {
    let url = format!("{API}{path}");
    let (status, answer) =
        http.call_with_authorization(method, &url, token, body).map_err(|e| (0, e))?;
    if (200..300).contains(&status) {
        return Ok(answer);
    }
    let why = answer.get("message").and_then(Value::as_str).unwrap_or("");
    Err((status, format!("PlanetScale {method} {path}: HTTP {status} {why}")))
}

fn provider_account(org: &str) -> String {
    format!("planetscale/{org}")
}

pub(super) fn run(
    command: Command,
    paths: &Paths,
    http: &dyn Http,
    sinks: &dyn Sinks,
) -> Result<Value, String> {
    match command {
        Command::Connect { org } => {
            let token = sinks.read_provider_token("PlanetScale service token (ID:TOKEN)")?;
            if !valid_service_token(&token) {
                return Err("a PlanetScale service token is ID:TOKEN (Organization settings > Service tokens)".into());
            }
            // Proof the token reads this org's databases, the least a minting token needs.
            call(http, "GET", &format!("/organizations/{org}/databases"), &token, None).map_err(
                |(status, message)| match status {
                    401 | 403 | 404 => format!("{message}\nthe token cannot read org {org}'s databases: give it read_database and create_branch_password on the databases agents may use"),
                    _ => message,
                },
            )?;
            let account = provider_account(&org);
            sinks.save_provider_token(&account, &token)?;
            drop(token);
            let _lock = AuditLock::take(&paths.audit)?;
            let mut audit = read_audit(&paths.audit)?;
            let providers =
                audit.get_mut("providers").and_then(Value::as_array_mut).ok_or("bad audit")?;
            providers.retain(|p| !(p["provider"] == "planetscale" && p["account"] == org.as_str()));
            providers.push(json!({"provider": "planetscale", "account": org, "connected_at": rfc3339(now_secs()), "by": requester()}));
            write_audit(&paths.audit, &audit)?;
            Ok(
                json!({"connected": account, "next": "cmux keys mint planetscale --org ORG --database DB --branch BRANCH --store SPEC"}),
            )
        }
        Command::Mint(mint) => mint_password(mint, paths, http, sinks),
    }
}

fn mint_password(
    mint: Mint,
    paths: &Paths,
    http: &dyn Http,
    sinks: &dyn Sinks,
) -> Result<Value, String> {
    let audit = read_audit(&paths.audit)?;
    let connected = audit.get("providers").and_then(Value::as_array).is_some_and(|list| {
        list.iter().any(|p| p["provider"] == "planetscale" && p["account"] == mint.org.as_str())
    });
    if !connected {
        return Err(format!(
            "PlanetScale org {} is not connected: cmux keys connect planetscale --org {}",
            mint.org, mint.org
        ));
    }
    let token = sinks.provider_token(&provider_account(&mint.org))?;
    let base = format!(
        "/organizations/{}/databases/{}/branches/{}/passwords",
        mint.org, mint.database, mint.branch
    );
    let created_at = now_secs();
    let expires_at = created_at + mint.ttl.as_secs();
    let body = json!({
        "name": format!("cmux-keys-{}-{created_at}", mint.role.api()),
        "role": mint.role.api(),
        "ttl": mint.ttl.as_secs(),
    });
    let mut answer = call(http, "POST", &base, &token, Some(&body)).map_err(|(_, m)| m)?;
    let id = answer
        .get("id")
        .and_then(Value::as_str)
        .filter(|id| super::valid_key_id(id))
        .ok_or("PlanetScale's new password has no usable id")?
        .to_owned();
    let mut take = |field: &str| -> Result<Zeroizing<String>, String> {
        match answer.get_mut(field).map(Value::take) {
            Some(Value::String(v)) if !v.is_empty() => Ok(Zeroizing::new(v)),
            _ => Err(format!("PlanetScale's new password has no {field}")),
        }
    };
    let taken = (take("username"), take("plain_text"), take("access_host_url"));
    drop(answer);
    let revoke = || delete(http, &base, &token, &id);
    let (username, password, host) = match taken {
        (Ok(u), Ok(p), Ok(h)) => (u, p, h),
        (u, p, h) => {
            let missing = [u.err(), p.err(), h.err()].into_iter().flatten().collect::<Vec<_>>();
            let revoked = revoke();
            return Err(format!(
                "{}; the password {id} was {}",
                missing.join("; "),
                if revoked.is_ok() { "revoked" } else { "NOT revoked (cmux keys revoke it)" }
            ));
        }
    };
    let mut stored = Vec::new();
    for store in &mint.stores {
        for (suffix, value) in [("USERNAME", &username), ("PASSWORD", &password), ("HOST", &host)] {
            if let Err(message) = sinks.put(store, &store.name(suffix), value) {
                // A password stored only in part is no use and must not linger.
                let revoked = revoke();
                return Err(format!(
                    "{message}\nthe new password {id} was {}; already stored: {}",
                    if revoked.is_ok() { "revoked" } else { "NOT revoked (cmux keys revoke it)" },
                    if stored.is_empty() { "nothing".to_owned() } else { stored.join(", ") }
                ));
            }
            stored.push(store.label(suffix));
        }
    }
    drop((username, password, host));
    let record = json!({
        "id": id,
        "provider": "planetscale",
        "account": mint.org,
        "kind": "branch-password",
        "database": mint.database,
        "branch": mint.branch,
        "access": mint.role.api(),
        "created_at": rfc3339(created_at),
        "expires_at": rfc3339(expires_at),
        "expires_at_s": expires_at,
        "revoked_at": Value::Null,
    })
    .with_stores(stored, requester());
    append_audit(paths, &record, &id)?;
    Ok(json!({"minted": record}))
}

fn delete(http: &dyn Http, base: &str, token: &str, id: &str) -> Result<(), String> {
    match call(http, "DELETE", &format!("{base}/{id}"), token, None) {
        Ok(_) | Err((404, _)) => Ok(()),
        Err((_, message)) => Err(message),
    }
}

/// `cmux keys revoke ID` for a PlanetScale password: deletes it at PlanetScale, marks it revoked.
pub(super) fn revoke(key: &mut Value, http: &dyn Http, sinks: &dyn Sinks) -> Result<(), String> {
    let field = |name: &str| {
        key[name]
            .as_str()
            .map(str::to_owned)
            .ok_or_else(|| format!("the audit record has no {name}"))
    };
    let (org, database, branch, id) =
        (field("account")?, field("database")?, field("branch")?, field("id")?);
    let token = sinks.provider_token(&provider_account(&org))?;
    delete(
        http,
        &format!("/organizations/{org}/databases/{database}/branches/{branch}/passwords"),
        &token,
        &id,
    )?;
    key["revoked_at"] = json!(rfc3339(now_secs()));
    Ok(())
}

#[cfg(test)]
#[path = "planetscale_tests.rs"]
mod tests;
