//! CI guard: fails when the daemon protocol changed in a way that can break
//! an older or newer peer and no compat rule covers it.
//!
//! Run from `cmux-tui/`:
//!
//! ```text
//! cargo run -p cmux-api-compat --bin api-compat-check --locked            # check
//! cargo run -p cmux-api-compat --bin api-compat-check --locked -- --write # refresh the snapshot
//! ```
//!
//! `--write` refuses while a breaking change lacks a rule.
//!
//! `--acpmux` checks acpmux's protocol instead (`crates/acpmux/spec/`: the IR
//! `acpmux-protocol.json`, the rules `acpmux-abi.compat.json`, the snapshot
//! `acpmux-abi.surface.json`), from the committed IR, so it needs no acpmux
//! build. acpmux's own `protocol::tests::protocol_abi_breaks_have_rules` runs
//! the same check on the registry it was built from.
//!
//! `--registry` checks `spec/api-registry.json` instead: one row per daemon
//! surface, its method counts and name digest recomputed from its spec, and
//! no method-list spec left without a row (`cmux_api_compat::registry`).
//! With `--write` it rewrites the counts and digests.

use std::path::PathBuf;
use std::process::ExitCode;

use cmux_api_compat::Schema;
use cmux_api_compat::coverage::{Snapshot, Verdict, check, surface_from_sdk_schema};
use cmux_api_compat::fixtures::{Fixtures, check_fixtures};

const HELP: &str = "\
How to fix: add a revision to spec/api-compat.json with one rule per break
(rename, move, add, remove, retype, rename_value, fill; paths are JSON pointers
on the message line, results sit under /data). Then run
  cargo run -p cmux-api-compat --bin api-compat-check --locked -- --write";

fn main() -> ExitCode {
    let mut root = PathBuf::from(".");
    let mut write = false;
    let mut acpmux = false;
    let mut registry = false;
    let mut args = std::env::args().skip(1);
    while let Some(arg) = args.next() {
        match arg.as_str() {
            "--write" => write = true,
            "--acpmux" => acpmux = true,
            "--registry" => registry = true,
            "--root" => root = args.next().map(PathBuf::from).unwrap_or(root),
            other => {
                eprintln!(
                    "unknown argument {other}; usage: api-compat-check [--root DIR] [--write] [--acpmux | --registry]"
                );
                return ExitCode::from(2);
            }
        }
    }
    let result = if registry {
        run_registry(&root, write)
    } else if acpmux {
        run_acpmux(&root, write)
    } else {
        run(&root, write)
    };
    match result {
        Ok(code) => code,
        Err(error) => {
            eprintln!("api-compat-check: {error}");
            ExitCode::from(2)
        }
    }
}

fn run(root: &std::path::Path, write: bool) -> Result<ExitCode, Box<dyn std::error::Error>> {
    let spec = root.join("spec");
    let sdk: serde_json::Value =
        serde_json::from_slice(&std::fs::read(spec.join("sdk-schema.json"))?)?;
    let compat = Schema::from_json(&std::fs::read(spec.join("api-compat.json"))?)?;
    let snapshot_path = spec.join("api-compat.surface.json");
    let surface = surface_from_sdk_schema(&sdk);
    let snapshot: Snapshot = serde_json::from_slice(&std::fs::read(&snapshot_path)?)?;
    let fixtures: Fixtures =
        serde_json::from_slice(&std::fs::read(spec.join("api-compat-fixtures.json"))?)?;
    let fixture_problems = check_fixtures(&compat, &fixtures);
    if !fixture_problems.is_empty() {
        eprintln!("api-compat-check: spec/api-compat-fixtures.json does not match the rules:");
        for problem in &fixture_problems {
            eprintln!("  - {problem}");
        }
        eprintln!(
            "Every rule needs a fixture case crossing it in both directions; the cross-version matrix replays them."
        );
        return Ok(ExitCode::FAILURE);
    }
    match check(&snapshot, &surface, &compat) {
        Verdict::Clean => {
            println!("api-compat-check: protocol surface matches revision {}", compat.current());
            Ok(ExitCode::SUCCESS)
        }
        Verdict::Uncovered(missing) => {
            eprintln!(
                "api-compat-check: {} breaking protocol change(s) without a compat rule:",
                missing.len()
            );
            for item in &missing {
                eprintln!("  - {item}");
            }
            eprintln!("{HELP}");
            Ok(ExitCode::FAILURE)
        }
        Verdict::StaleSnapshot { breaks } => {
            if write {
                let fresh = Snapshot { revision: compat.current(), surface };
                let mut bytes = serde_json::to_vec_pretty(&fresh)?;
                bytes.push(b'\n');
                std::fs::write(&snapshot_path, bytes)?;
                println!(
                    "api-compat-check: snapshot refreshed at revision {} ({} covered break(s))",
                    compat.current(),
                    breaks.len()
                );
                Ok(ExitCode::SUCCESS)
            } else {
                eprintln!(
                    "api-compat-check: the protocol changed and every break is covered, but spec/api-compat.surface.json is stale."
                );
                eprintln!(
                    "  cargo run -p cmux-api-compat --bin api-compat-check --locked -- --write"
                );
                Ok(ExitCode::FAILURE)
            }
        }
    }
}

fn run_acpmux(root: &std::path::Path, write: bool) -> Result<ExitCode, Box<dyn std::error::Error>> {
    let spec = root.join("crates/acpmux/spec");
    let ir: serde_json::Value =
        serde_json::from_slice(&std::fs::read(spec.join("acpmux-protocol.json"))?)?;
    let outcome = cmux_api_compat::json_schema::check_files(
        &ir,
        &spec.join("acpmux-abi.surface.json"),
        &spec.join("acpmux-abi.compat.json"),
        write,
    )?;
    if outcome.ok {
        println!("api-compat-check --acpmux: {}", outcome.message);
        Ok(ExitCode::SUCCESS)
    } else {
        eprintln!("api-compat-check --acpmux: {}", outcome.message);
        Ok(ExitCode::FAILURE)
    }
}

fn run_registry(
    root: &std::path::Path,
    write: bool,
) -> Result<ExitCode, Box<dyn std::error::Error>> {
    let path = root.join("spec/api-registry.json");
    let mut registry: serde_json::Value = serde_json::from_slice(&std::fs::read(&path)?)?;
    let problems = cmux_api_compat::registry::check(&mut registry, &root.join(".."), write);
    if !problems.is_empty() {
        for problem in &problems {
            eprintln!("api-registry: {problem}");
        }
        eprintln!(
            "How to fix: add or fix the row in spec/api-registry.json, then run\n  cargo run -p cmux-api-compat --bin api-compat-check --locked -- --registry --write"
        );
        return Ok(ExitCode::FAILURE);
    }
    if write {
        std::fs::write(&path, format!("{}\n", serde_json::to_string_pretty(&registry)?))?;
        println!("api-registry: wrote {}", path.display());
    } else {
        println!("api-registry: clean");
    }
    Ok(ExitCode::SUCCESS)
}
