//! Catalog-driven argument parsing: flags come from the op's params
//! (`--add-labels x` for `add_labels`), the positional param takes the first
//! bare word, omitted generated ids are derived by the owner from the key.

use std::fmt::Write as _;
use std::io::Read;

use cmux_tasks_core::catalog::{Entry, Param, Ty};
use serde_json::{Map, Value, json};

#[derive(Debug, Default)]
pub struct Global {
    pub json: bool,
    pub team: Option<String>,
    pub data: Option<std::path::PathBuf>,
    pub key: Option<String>,
    pub key_prefix: Option<String>,
    pub help: bool,
    /// `task watch`: stop after this many events.
    pub count: Option<u64>,
    /// `task watch`: stop after this many seconds.
    pub timeout: Option<u64>,
}

/// Split global flags from the rest.
pub fn split_global(args: &[String]) -> Result<(Global, Vec<String>), String> {
    let mut global = Global::default();
    let mut rest = Vec::with_capacity(args.len());
    let mut iter = args.iter();
    while let Some(arg) = iter.next() {
        let split_flag = arg.strip_prefix("--").map(|s| s.split_once('='));
        let mut take_val = |name: &str, inline: Option<&str>| -> Result<String, String> {
            if let Some(v) = inline {
                return Ok(v.to_owned());
            }
            iter.next().cloned().ok_or_else(|| format!("--{name} needs a value"))
        };
        match arg.as_str() {
            "--json" => global.json = true,
            "-h" | "--help" => global.help = true,
            _ => match split_flag {
                Some(Some(("team", v))) => global.team = Some(v.to_owned()),
                Some(None) if arg == "--team" => global.team = Some(take_val("team", None)?),
                Some(Some(("data", v))) => global.data = Some(v.into()),
                Some(None) if arg == "--data" => global.data = Some(take_val("data", None)?.into()),
                Some(Some(("idempotency-key", v))) => global.key = Some(v.to_owned()),
                Some(None) if arg == "--idempotency-key" => {
                    global.key = Some(take_val("idempotency-key", None)?);
                }
                Some(Some(("key-prefix", v))) => global.key_prefix = Some(v.to_owned()),
                Some(None) if arg == "--key-prefix" => {
                    global.key_prefix = Some(take_val("key-prefix", None)?);
                }
                Some(Some(("count", v))) => {
                    global.count = Some(v.parse().map_err(|_| "--count takes a number")?);
                }
                Some(None) if arg == "--count" => {
                    global.count = Some(
                        take_val("count", None)?.parse().map_err(|_| "--count takes a number")?,
                    );
                }
                Some(Some(("timeout", v))) => {
                    global.timeout = Some(v.parse().map_err(|_| "--timeout takes seconds")?);
                }
                Some(None) if arg == "--timeout" => {
                    global.timeout = Some(
                        take_val("timeout", None)?
                            .parse()
                            .map_err(|_| "--timeout takes seconds")?,
                    );
                }
                _ => rest.push(arg.clone()),
            },
        }
    }
    Ok((global, rest))
}

fn flag_name(param: &Param) -> String {
    param.name.replace('_', "-")
}

/// Zero-alloc check whether `param_name` (snake_case) matches CLI `cli_flag` (kebab-case).
#[inline]
fn flag_matches(param_name: &str, cli_flag: &str) -> bool {
    let a = param_name.as_bytes();
    let b = cli_flag.as_bytes();
    a.len() == b.len() && a.iter().zip(b).all(|(&pa, &pb)| pa == pb || (pa == b'_' && pb == b'-'))
}

fn read_stdin() -> Result<String, String> {
    let mut text = String::new();
    std::io::stdin().read_to_string(&mut text).map_err(|e| format!("stdin: {e}"))?;
    Ok(text)
}

fn convert(param: &Param, raw: &str) -> Result<Value, String> {
    Ok(match param.ty {
        Ty::Str | Ty::TaskRef | Ty::Id { .. } => {
            if raw == "-" && matches!(param.name, "description" | "body" | "prompt") {
                json!(read_stdin()?)
            } else if let Some(path) = raw
                .strip_prefix('@')
                .filter(|_| matches!(param.name, "description" | "body" | "prompt"))
            {
                json!(
                    std::fs::read_to_string(path)
                        .map_err(|e| format!("--{} {path}: {e}", flag_name(param)))?
                )
            } else {
                Value::String(raw.to_owned())
            }
        }
        Ty::Bool => match raw {
            "true" | "yes" | "1" => Value::Bool(true),
            "false" | "no" | "0" => Value::Bool(false),
            _ => return Err(format!("--{} takes true or false", flag_name(param))),
        },
        Ty::U32 | Ty::U64 => {
            json!(raw.parse::<u64>().map_err(|_| format!("--{} takes a number", flag_name(param)))?)
        }
        Ty::I64 => {
            json!(raw.parse::<i64>().map_err(|_| format!("--{} takes a number", flag_name(param)))?)
        }
        Ty::Enum(values) => {
            if let Some(&matched) = values.iter().find(|&&v| flag_matches(v, raw)) {
                Value::String(matched.to_owned())
            } else {
                return Err(format!("--{} takes one of: {}", flag_name(param), values.join(", ")));
            }
        }
        Ty::Json => {
            let text = if raw == "-" {
                read_stdin()?
            } else if let Some(path) = raw.strip_prefix('@') {
                std::fs::read_to_string(path)
                    .map_err(|e| format!("--{} {path}: {e}", flag_name(param)))?
            } else {
                return serde_json::from_str(raw)
                    .map_err(|e| format!("--{}: {e}", flag_name(param)));
            };
            serde_json::from_str(&text).map_err(|e| format!("--{}: {e}", flag_name(param)))?
        }
    })
}

/// Build the op params from the words after the CLI path.
pub fn params(entry: &Entry, words: &[String]) -> Result<Value, String> {
    let mut out = Map::new();
    let mut iter = words.iter();
    while let Some(word) = iter.next() {
        if let Some(flag) = word.strip_prefix("--") {
            let (name, inline) = match flag.split_once('=') {
                Some((n, v)) => (n, Some(v)),
                None => (flag, None),
            };
            let param = entry
                .params
                .iter()
                .find(|p| flag_matches(p.name, name))
                .ok_or_else(|| format!("unknown flag --{name} for `{}`", entry.cli))?;
            let raw = match (param.ty, inline) {
                (_, Some(v)) => v,
                (Ty::Bool, None) => "true",
                (_, None) => iter
                    .next()
                    .map(String::as_str)
                    .ok_or_else(|| format!("--{name} needs a value"))?,
            };
            let value = convert(param, raw)?;
            if param.repeated {
                // The positional word stores one value, not an array: a
                // flag for the same param after it is a second value.
                match out.entry(param.name).or_insert_with(|| Value::Array(Vec::new())) {
                    Value::Array(values) => values.push(value),
                    _ => return Err(format!("--{name} given twice")),
                }
            } else if out.insert(param.name.to_owned(), value).is_some() {
                return Err(format!("--{name} given twice"));
            }
        } else {
            let param = entry
                .params
                .iter()
                .find(|p| p.positional && !out.contains_key(p.name))
                .ok_or_else(|| format!("unexpected argument `{word}` for `{}`", entry.cli))?;
            out.insert(param.name.to_owned(), convert(param, word)?);
        }
    }
    for param in entry.params {
        if out.contains_key(param.name) {
            continue;
        }
        // Generated ids stay omitted: the owner derives them from the
        // idempotency key, so retrying with the printed key replays.
        if matches!(param.ty, Ty::Id { generate: true, .. }) {
            continue;
        }
        if param.required {
            let shown = if param.positional {
                param.name.to_uppercase()
            } else {
                format!("--{}", flag_name(param))
            };
            return Err(format!("`{}` needs {shown}", entry.cli));
        }
    }
    Ok(Value::Object(out))
}

/// Help text for one op, generated from its params.
pub fn usage(entry: &Entry) -> String {
    let mut out = String::with_capacity(256);
    out.push_str("cmux ");
    out.push_str(entry.cli);
    if let Some(p) = entry.params.iter().find(|p| p.positional) {
        out.push(' ');
        out.push_str(&p.name.to_uppercase());
    }
    let _ = writeln!(out, " [flags]\n  {}", entry.docs);
    for p in entry.params.iter().filter(|p| !p.positional) {
        out.push_str("  --");
        for b in p.name.bytes() {
            out.push(if b == b'_' { '-' } else { char::from(b) });
        }
        match p.ty {
            Ty::Bool => {}
            Ty::Enum(values) => {
                out.push(' ');
                for (i, v) in values.iter().enumerate() {
                    if i > 0 {
                        out.push('|');
                    }
                    out.push_str(v);
                }
            }
            Ty::U32 | Ty::U64 | Ty::I64 => out.push_str(" N"),
            Ty::Json => out.push_str(" JSON|@FILE|-"),
            _ => out.push_str(" VALUE"),
        }
        out.push_str("  ");
        out.push_str(p.doc);
        if p.repeated {
            out.push_str(" (repeatable)");
        }
        if p.required && !matches!(p.ty, Ty::Id { generate: true, .. }) {
            out.push_str(" (required)");
        }
        out.push('\n');
    }
    out
}
