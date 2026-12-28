//! The answers of the Cloud actions someone reads: a person sees `text` in a
//! sheet (its title is the app's), a CLI, MCP or script run gets `text` and
//! `fields` as `action.run`'s result. `text` none: the app's own words for
//! "nothing" (no ports, no previews, no forwards).

use std::fmt::Write as _;

use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

use crate::args::PortNames;
use crate::{Fields, Said, time};

/// What an action found.
#[derive(Clone, Debug, Default, PartialEq, Serialize)]
pub struct Answer {
    /// None: the app's localized "nothing here" for this answer.
    pub text: Option<String>,
    pub copyable: bool,
    pub fields: Fields,
}

fn object(value: Value) -> Fields {
    match value {
        Value::Object(map) => map,
        _ => Fields::new(),
    }
}

fn answer(text: impl Into<String>, fields: Fields) -> Answer {
    Answer { text: Some(text.into()), copyable: true, fields }
}

fn get<'a>(record: &'a Value, name: &str) -> Option<&'a str> {
    record.get(name).and_then(Value::as_str)
}

fn count_fields(count: usize) -> Fields {
    let mut fields = Fields::new();
    fields.insert("count".to_owned(), Value::from(count));
    fields
}

/// The facts an answer is made of, by kind (`kind`, camel case), as the Cloud API returned them.
#[derive(Clone, Debug, Deserialize)]
#[serde(tag = "kind", rename_all = "camelCase")]
pub enum Found {
    /// `cloud files-list`: `[{kind, name, size}]`.
    #[serde(rename_all = "camelCase")]
    FilesList {
        path: String,
        entries: Vec<Value>,
    },
    /// `cloud file-read`: utf8 text, else base64.
    #[serde(rename_all = "camelCase")]
    FileRead {
        path: String,
        text: Option<String>,
        data_base64: String,
        size: Option<i64>,
    },
    #[serde(rename_all = "camelCase")]
    FileStat {
        path: String,
        file_kind: String,
        size: Option<i64>,
        mode: Option<u32>,
    },
    /// `cloud prepare-scp`'s endpoint.
    #[serde(rename_all = "camelCase")]
    Scp {
        host: String,
        port: i64,
        username: String,
        host_public_key: String,
        expires_at_unix: i64,
    },
    Domains {
        items: Vec<Value>,
    },
    Publications {
        items: Vec<Value>,
    },
    ApiKeys {
        items: Vec<Value>,
    },
    Networks {
        items: Vec<Value>,
    },
    /// The daemon's listening ports.
    #[serde(rename_all = "camelCase")]
    Ports {
        machine_id: String,
        ports: Vec<i64>,
    },
    /// `cloud port-list`'s forwards (`cloud.port.list`'s records).
    #[serde(rename_all = "camelCase")]
    PortList {
        machine_id: String,
        forwards: Vec<Value>,
    },
    /// `cloud machine-tools`: the probe's run.
    #[serde(rename_all = "camelCase")]
    Tools {
        machine_id: String,
        exit_code: i64,
        stdout: String,
    },
}

/// The answer of `found`.
pub fn of(found: &Found) -> Answer {
    match found {
        Found::FilesList { path, entries } => {
            let text = if entries.is_empty() {
                "(empty)".to_owned()
            } else {
                let mut out = String::with_capacity(entries.len().saturating_mul(32));
                for (i, entry) in entries.iter().enumerate() {
                    if i > 0 {
                        out.push('\n');
                    }
                    out.push(if get(entry, "kind") == Some("directory") { 'd' } else { '-' });
                    out.push(' ');
                    out.push_str(get(entry, "name").unwrap_or(""));
                    if let Some(size) = entry.get("size").and_then(Value::as_i64) {
                        let _ = write!(out, " {size} bytes");
                    }
                }
                out
            };
            let mut fields = Fields::new();
            fields.insert("path".to_owned(), Value::String(path.clone()));
            fields.insert("count".to_owned(), Value::from(entries.len()));
            answer(text, fields)
        }
        Found::FileRead { path, text, data_base64, size } => {
            let mut fields = Fields::new();
            fields.insert("path".to_owned(), Value::String(path.clone()));
            fields.insert(
                "encoding".to_owned(),
                Value::String(if text.is_some() { "utf8" } else { "base64" }.to_owned()),
            );
            if text.is_none() {
                fields.insert("data_base64".to_owned(), Value::String(data_base64.clone()));
            }
            if let Some(size) = size {
                fields.insert("size".to_owned(), Value::from(*size));
            }
            Answer {
                text: Some(text.clone().unwrap_or_else(|| data_base64.clone())),
                copyable: true,
                fields,
            }
        }
        Found::FileStat { path, file_kind, size, mode } => {
            let mut body = String::with_capacity(64usize.saturating_add(file_kind.len()));
            let _ = write!(body, "kind: {file_kind}");
            let mut fields = Fields::new();
            fields.insert("path".to_owned(), Value::String(path.clone()));
            fields.insert("kind".to_owned(), Value::String(file_kind.clone()));
            if let Some(size) = size {
                let _ = write!(body, "\nsize: {size} bytes");
                fields.insert("size".to_owned(), Value::from(*size));
            }
            if let Some(mode) = mode {
                let octal = format!("{mode:o}");
                let _ = write!(body, "\nmode: {octal}");
                fields.insert("mode".to_owned(), Value::String(octal));
            }
            Answer { text: Some(body), copyable: true, fields }
        }
        Found::Scp { host, port, username, host_public_key, expires_at_unix } => {
            let mut body = String::with_capacity(
                96usize
                    .saturating_add(host.len())
                    .saturating_add(username.len())
                    .saturating_add(host_public_key.len()),
            );
            let _ = write!(
                body,
                "host: {host}\nport: {port}\nuser: {username}\nhost key: {host_public_key}\nexpires: {}",
                time::described(*expires_at_unix)
            );
            let mut fields = Fields::new();
            fields.insert("host".to_owned(), Value::String(host.clone()));
            fields.insert("port".to_owned(), Value::from(*port));
            fields.insert("user".to_owned(), Value::String(username.clone()));
            fields.insert("host_key".to_owned(), Value::String(host_public_key.clone()));
            fields.insert("expires_at".to_owned(), Value::from(*expires_at_unix));
            answer(body, fields)
        }
        Found::Domains { items } => {
            let text = if items.is_empty() {
                "(none)".to_owned()
            } else {
                let mut out = String::with_capacity(items.len().saturating_mul(64));
                for (i, d) in items.iter().enumerate() {
                    if i > 0 {
                        out.push('\n');
                    }
                    let name = get(d, "hostname").or_else(|| get(d, "id")).unwrap_or("(unnamed)");
                    let verification = get(d, "verificationState").unwrap_or("unknown");
                    let certificate = get(d, "certificateState").unwrap_or("unknown");
                    let _ = write!(
                        out,
                        "{name} (verification: {verification}, certificate: {certificate})"
                    );
                }
                out
            };
            answer(text, count_fields(items.len()))
        }
        Found::Publications { items } => {
            let text = if items.is_empty() {
                "(none)".to_owned()
            } else {
                let mut out = String::with_capacity(items.len().saturating_mul(48));
                for (i, p) in items.iter().enumerate() {
                    if i > 0 {
                        out.push('\n');
                    }
                    let name = get(p, "hostname").or_else(|| get(p, "id")).unwrap_or("(unnamed)");
                    let state = get(p, "state").unwrap_or("unknown");
                    let _ = write!(out, "{name} ({state}");
                    if let Some(mode) = get(p, "accessMode") {
                        let _ = write!(out, ", access: {mode}");
                    }
                    out.push(')');
                }
                out
            };
            answer(text, count_fields(items.len()))
        }
        Found::ApiKeys { items } => {
            let text = if items.is_empty() {
                "(none)".to_owned()
            } else {
                let mut out = String::with_capacity(items.len().saturating_mul(40));
                for (i, k) in items.iter().enumerate() {
                    if i > 0 {
                        out.push('\n');
                    }
                    let _ = write!(
                        out,
                        "{} {} (…{})",
                        get(k, "id").unwrap_or(""),
                        get(k, "name").unwrap_or(""),
                        get(k, "hint").unwrap_or("")
                    );
                }
                out
            };
            answer(text, count_fields(items.len()))
        }
        Found::Networks { items } => {
            let mut out = String::with_capacity(items.len().saturating_mul(40));
            for (i, n) in items.iter().enumerate() {
                if i > 0 {
                    out.push('\n');
                }
                let _ = write!(
                    out,
                    "{} ({}) {}",
                    get(n, "id").unwrap_or(""),
                    get(n, "scope").unwrap_or(""),
                    get(n, "cidr").unwrap_or("")
                );
            }
            answer(out, count_fields(items.len()))
        }
        Found::Ports { machine_id, ports } => {
            let mut text_buf = String::with_capacity(ports.len().saturating_mul(6));
            let mut csv_buf = String::with_capacity(ports.len().saturating_mul(6));
            for (i, &p) in ports.iter().enumerate() {
                if i > 0 {
                    text_buf.push('\n');
                    csv_buf.push(',');
                }
                let start = text_buf.len();
                let _ = write!(text_buf, "{p}");
                if let Some(num) = text_buf.get(start..) {
                    csv_buf.push_str(num);
                }
            }
            let mut fields = Fields::new();
            fields.insert("machine_id".to_owned(), Value::String(machine_id.clone()));
            fields.insert("ports".to_owned(), Value::String(csv_buf));
            Answer {
                text: (!ports.is_empty()).then_some(text_buf),
                copyable: !ports.is_empty(),
                fields,
            }
        }
        Found::PortList { machine_id, forwards } => {
            let mut forward_values = Vec::with_capacity(forwards.len());
            let mut lines = String::with_capacity(forwards.len().saturating_mul(32));
            for record in forwards {
                let f = forward_fields(record);
                if let (Some(port), Some(url)) =
                    (f.get("port").and_then(Value::as_i64), f.get("url").and_then(Value::as_str))
                {
                    if !lines.is_empty() {
                        lines.push('\n');
                    }
                    let _ = write!(lines, "{port} -> {url}");
                }
                forward_values.push(Value::Object(f));
            }
            let mut fields = Fields::new();
            fields.insert("machine_id".to_owned(), Value::String(machine_id.clone()));
            fields.insert("forwards".to_owned(), Value::Array(forward_values));
            Answer { text: (!lines.is_empty()).then_some(lines), copyable: true, fields }
        }
        Found::Tools { machine_id, exit_code, stdout } => {
            let mut fields = Fields::new();
            fields.insert("machine_id".to_owned(), Value::String(machine_id.clone()));
            fields.insert("exit_code".to_owned(), Value::from(*exit_code));
            answer(stdout.clone(), fields)
        }
    }
}

/// A forward record of `cloud.port.list` / `cloud.port.forward` as result fields.
#[allow(
    clippy::cast_possible_truncation,
    reason = "ports arrive as JSON numbers; a whole port number converts exactly"
)]
pub fn forward_fields(record: &Value) -> Fields {
    let mut fields = Fields::new();
    if let Some(machine) = get(record, "machine") {
        fields.insert("machine_id".to_owned(), Value::String(machine.to_owned()));
    }
    if let Some(port) = record.get("port").and_then(Value::as_f64) {
        fields.insert("port".to_owned(), Value::from(port as i64));
    }
    if let Some(local) = record.get("localPort").and_then(Value::as_f64) {
        let local = local as i64;
        fields.insert("local_port".to_owned(), Value::from(local));
        fields.insert("url".to_owned(), Value::String(format!("http://127.0.0.1:{local}/")));
    }
    for name in ["state", "reason"] {
        if let Some(value) = get(record, name) {
            fields.insert(name.to_owned(), Value::String(value.to_owned()));
        }
    }
    fields
}

/// `cloud port-forward`'s answer: the forward, whose `url` is the text. A forward with no local
/// port is refused.
pub fn forward(record: &Value, names: &PortNames) -> Result<Answer, Said> {
    let fields = forward_fields(record);
    let url = fields
        .get("url")
        .and_then(Value::as_str)
        .ok_or_else(|| names.said("portFailed", &["no local port"]))?;
    Ok(Answer { text: Some(url.to_owned()), copyable: true, fields })
}

/// The platform's share link of a port (`url`, `linkId`, `expiresAt`).
#[derive(Clone, Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct ShareLink {
    pub url: String,
    pub link_id: String,
    pub expires_at: i64,
}

/// `cloud machine-link`: the machine's target and address (its text: the address, else the
/// target); with a port, its private URL and the platform's share `link`, whose URL is the text.
/// A port on a machine whose provider opens no port links, or with no link to give, is refused
/// as `noLink` with the machine and port named.
pub fn machine_link(
    names: &PortNames,
    ipv4: Option<&str>,
    allows_ports: bool,
    link: Option<&ShareLink>,
) -> Result<Answer, Said> {
    let machine_id = names.id.as_str();
    let mut target = String::with_capacity("machine:".len().saturating_add(machine_id.len()));
    target.push_str("machine:");
    target.push_str(machine_id);
    let mut fields = object(json!({"machine_id": machine_id, "target": target}));
    let Some(port) = names.port else {
        if let Some(address) = ipv4 {
            fields.insert("address".to_owned(), Value::String(address.to_owned()));
        }
        let text = ipv4.map_or(target, str::to_owned);
        return Ok(Answer { text: Some(text), copyable: true, fields });
    };
    machine_link_port(names, allows_ports)?;
    let link = link.ok_or_else(|| names.said("portNoLink", &[]))?;
    fields.insert("port".to_owned(), Value::from(port));
    if let Some(address) = ipv4 {
        fields.insert("private_url".to_owned(), Value::String(format!("http://{address}:{port}")));
    }
    fields.insert("url".to_owned(), Value::String(link.url.clone()));
    fields.insert("linkId".to_owned(), Value::String(link.link_id.clone()));
    fields.insert("expiresAt".to_owned(), Value::from(link.expires_at));
    Ok(Answer { text: Some(link.url.clone()), copyable: true, fields })
}

/// Whether `machine-link --port` may ask the platform for a share link: only on a machine whose
/// provider opens port links (else `portNoLink`). The app asks before it makes the link.
pub fn machine_link_port(names: &PortNames, allows_ports: bool) -> Result<(), Said> {
    if allows_ports { Ok(()) } else { Err(names.said("portNoLink", &[])) }
}

const FLAG_URL: u8 = 1 << 0;
const FLAG_HOST: u8 = 1 << 1;
const FLAG_IPV6: u8 = 1 << 2;

#[allow(
    clippy::indexing_slicing,
    clippy::arithmetic_side_effects,
    reason = "compile-time const table construction over 0..128 ASCII range"
)]
const fn build_url_char_table() -> [u8; 128] {
    let mut table = [0u8; 128];
    let mut b = 0u8;
    while b < 128 {
        let mut flags = 0u8;
        let is_alnum = b.is_ascii_alphanumeric();
        if is_alnum
            || matches!(
                b,
                b'-' | b'.'
                    | b'_'
                    | b'~'
                    | b':'
                    | b'/'
                    | b'?'
                    | b'#'
                    | b'['
                    | b']'
                    | b'@'
                    | b'!'
                    | b'$'
                    | b'&'
                    | b'\''
                    | b'('
                    | b')'
                    | b'*'
                    | b'+'
                    | b','
                    | b';'
                    | b'='
                    | b'%'
            )
        {
            flags |= FLAG_URL;
        }
        if is_alnum
            || matches!(
                b,
                b'-' | b'.'
                    | b'_'
                    | b'~'
                    | b'!'
                    | b'$'
                    | b'&'
                    | b'\''
                    | b'('
                    | b')'
                    | b'*'
                    | b'+'
                    | b','
                    | b';'
                    | b'='
                    | b'%'
            )
        {
            flags |= FLAG_HOST;
        }
        if b.is_ascii_hexdigit() || b == b':' || b == b'.' {
            flags |= FLAG_IPV6;
        }
        table[b as usize] = flags;
        b += 1;
    }
    table
}

const URL_CHAR_FLAGS: [u8; 128] = build_url_char_table();

/// Whether a platform share link may be handed out: a URL as the app's URL parser reads one
/// (RFC 3986 characters only, every `%` escape whole, a host that is a name or a closed IPv6
/// literal, a numeric port), `https`, with no user or password.
pub fn share_link_ok(url: &str) -> bool {
    let bytes = url.as_bytes();
    if bytes.len() < 9
        || !bytes.get(..8).is_some_and(|prefix| prefix.eq_ignore_ascii_case(b"https://"))
    {
        return false;
    }
    let Some(rest) = url.get(8..) else {
        return false;
    };
    // Single pass over `rest`: validate RFC 3986 characters and `%XX` escapes,
    // and locate the end of authority simultaneously.
    let rest_bytes = rest.as_bytes();
    let mut authority_end = rest_bytes.len();
    let mut i = 0usize;
    while let Some(&b) = rest_bytes.get(i) {
        if (URL_CHAR_FLAGS.get(usize::from(b)).copied().unwrap_or(0) & FLAG_URL) == 0 {
            return false;
        }
        if b == b'%' {
            let valid_escape = rest_bytes
                .get(i.saturating_add(1)..i.saturating_add(3))
                .is_some_and(|hex| hex.iter().all(u8::is_ascii_hexdigit));
            if !valid_escape {
                return false;
            }
        }
        if authority_end == rest_bytes.len() && matches!(b, b'/' | b'?' | b'#') {
            authority_end = i;
        }
        i = i.saturating_add(1);
    }

    let Some(authority) = rest.get(..authority_end) else {
        return false;
    };
    if authority.as_bytes().contains(&b'@') {
        return false;
    }
    let (host, port, is_ipv6_literal) = if let Some(literal) = authority.strip_prefix('[') {
        let Some((inside, after)) = literal.split_once(']') else { return false };
        let inside_bytes = inside.as_bytes();
        let mut has_colon = false;
        for &b in inside_bytes {
            if (URL_CHAR_FLAGS.get(usize::from(b)).copied().unwrap_or(0) & FLAG_IPV6) == 0 {
                return false;
            }
            if b == b':' {
                has_colon = true;
            }
        }
        if !has_colon {
            return false;
        }
        let port = match after {
            "" => None,
            _ => match after.strip_prefix(':') {
                Some(port) => Some(port),
                None => return false,
            },
        };
        (inside, port, true)
    } else {
        match authority.split_once(':') {
            Some((host, port)) => (host, Some(port), false),
            None => (authority, None, false),
        }
    };
    let host_ok = !host.is_empty()
        && (is_ipv6_literal
            || host.bytes().all(|b| {
                (URL_CHAR_FLAGS.get(usize::from(b)).copied().unwrap_or(0) & FLAG_HOST) != 0
            }));
    host_ok && port.is_none_or(|port| !port.is_empty() && port.bytes().all(|b| b.is_ascii_digit()))
}

/// What `cmux vm tools` runs: the login shell, where each common tool is (or "missing"), and the
/// zsh and gh versions.
pub const TOOLS_PROBE: &str = concat!(
    "printf 'shell: '; printf '%s\\n' \"$SHELL\"; ",
    "for tool in zsh git gh htop btop node bun python3; do if command -v \"$tool\" >/dev/null 2>&1; then printf '%-8s %s\\n' \"$tool\" \"$(command -v \"$tool\")\"; else printf '%-8s missing\\n' \"$tool\"; fi; done; ",
    "zsh --version 2>/dev/null || true; ",
    "gh --version 2>/dev/null | head -n 1 || true"
);

#[cfg(test)]
#[path = "answers/tests.rs"]
mod tests;
