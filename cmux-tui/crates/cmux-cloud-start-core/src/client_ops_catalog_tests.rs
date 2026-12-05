//! Every Cloud op the client names must be one the backend catalog knows, and
//! every op the Cloud start sends through the `cmux/cloud` app must also be in
//! that app's source manifest's `serves.ops`.
//!
//! Why (2026-12-01): cmux#69333 made the start send `cloud.machine.place`, a
//! literal in `create_flow.rs` and in a hand-written `impl Op` in
//! `cli/cloud_start_chat/direct.rs`. It added the op only to the bundled copy
//! of the manifest (`Packages/.../first-party/cloud/cmux-app.v2.json`); the
//! source (`first-party-apps/cloud/cmux-app.v2.json`) and the backend catalog
//! (`backend/catalog/cloud-operations.json`) never had it. Base autofix ran
//! `sync-app-runtime.sh`, the copy lost the entry, and the supervisor's
//! `admit_server_op` refused every Cloud create ("cmux/cloud has no op
//! cloud.machine.place"): the production start matrix went 0/32 and no test
//! noticed. This file is that class's detector: an op literal the client
//! writes by hand, outside the catalog-generated `cmux-cloud-wire` types.
//!
//! It reads source text, not values, so it covers every crate without
//! depending on them: `const NAME`/`const OP`/`const *_OP` string literals
//! equal to `"cloud.…"`, and, on the start's path, `<cmux_cloud_wire::XOp as
//! …>::NAME` references resolved through the generated index.

use std::collections::{BTreeMap, BTreeSet};
use std::path::{Path, PathBuf};

/// Ops the client names that the vendored catalog does not carry yet, each
/// served by cmux-platform directly (not through the `cmux/cloud` app). Adding
/// a line here needs the reason; removing one is the fix (vendor the op).
const KNOWN_UNCATALOGUED: &[(&str, &str)] = &[
    ("cloud.provider.gcp.get", "cli/cloud_provider.rs direct wire; CloudCore.ts serves it"),
    ("cloud.provider.gcp.set", "cli/cloud_provider.rs direct wire; CloudCore.ts serves it"),
    ("cloud.agent.record.read", "acpmux hub earned_events direct wire; CloudCore.ts serves it"),
    (
        "cloud.vm.machine.resize",
        "cmux-host cloud/machine_resize.rs direct wire as the machine's own vm install (#73916); \
         CloudDO.vmMachineResize serves it",
    ),
];

/// The Cloud start's paths: the ops these send go through the `cmux/cloud`
/// app, so its supervisor admits only what the manifest serves.
const START_PATHS: &[&str] = &[
    "cmux-tui/crates/cmux-cloud-start-core/src",
    "cmux-tui/crates/cmux-tui/src/cli/cloud_start_chat",
];

fn repo_root() -> PathBuf {
    let here = Path::new(env!("CARGO_MANIFEST_DIR"));
    here.ancestors()
        .find(|p| p.join("backend/catalog/cloud-operations.json").is_file())
        .expect("repo root holding backend/catalog/cloud-operations.json")
        .to_path_buf()
}

fn read_json(path: &Path) -> serde_json::Value {
    let text =
        std::fs::read_to_string(path).unwrap_or_else(|e| panic!("read {}: {e}", path.display()));
    serde_json::from_str(&text).unwrap_or_else(|e| panic!("parse {}: {e}", path.display()))
}

fn catalog_ops(root: &Path) -> BTreeSet<String> {
    let catalog = read_json(&root.join("backend/catalog/cloud-operations.json"));
    catalog["operations"].as_object().expect("catalog operations object").keys().cloned().collect()
}

fn served_ops(root: &Path) -> BTreeSet<String> {
    let manifest = read_json(&root.join("first-party-apps/cloud/cmux-app.v2.json"));
    manifest["serves"]["ops"]
        .as_array()
        .expect("first-party-apps/cloud/cmux-app.v2.json serves.ops")
        .iter()
        .filter_map(|v| v.as_str().map(str::to_owned))
        .collect()
}

/// `"cloud.machine.create" => visitor.visit::<CloudMachineCreateOp>()` lines of
/// the generated index: wire type name -> op.
fn generated_types(root: &Path) -> BTreeMap<String, String> {
    let path = root.join("cmux-tui/crates/cmux-cloud-wire/src/generated/index.rs");
    let text =
        std::fs::read_to_string(&path).unwrap_or_else(|e| panic!("read {}: {e}", path.display()));
    let mut out = BTreeMap::new();
    for line in text.lines() {
        let line = line.trim();
        let Some(rest) = line.strip_prefix('"') else { continue };
        let Some((op, tail)) = rest.split_once('"') else { continue };
        let Some(ty) = tail.split("visit::<").nth(1).and_then(|t| t.split('>').next()) else {
            continue;
        };
        out.insert(ty.to_owned(), op.to_owned());
    }
    out
}

fn is_test_source(path: &Path) -> bool {
    let s = path.to_string_lossy();
    s.ends_with("_tests.rs")
        || s.ends_with("/tests.rs")
        || s.contains("/tests/")
        || s.contains("/generated/")
        || s.contains("/target/")
}

fn rust_sources(dir: &Path, out: &mut Vec<PathBuf>) {
    let Ok(entries) = std::fs::read_dir(dir) else { return };
    for entry in entries.flatten() {
        let path = entry.path();
        if path.is_dir() {
            rust_sources(&path, out);
        } else if path.extension().is_some_and(|e| e == "rs") && !is_test_source(&path) {
            out.push(path);
        }
    }
}

/// A client-named op: where, and how it was written.
struct Named {
    op: String,
    at: String,
}

/// `const NAME|OP|*_OP: &str = "cloud.x.y"` (also `&'static str`), one per line.
fn literal_op(line: &str) -> Option<String> {
    let rest = line.trim_start().trim_start_matches("pub ").trim_start_matches("pub(crate) ");
    let rest = rest.trim_start_matches("pub(super) ").strip_prefix("const ")?;
    let (ident, rest) = rest.split_once(':')?;
    let ident = ident.trim();
    if !(ident == "NAME" || ident == "OP" || ident.ends_with("_OP")) {
        return None;
    }
    let value = rest.split_once('=')?.1.trim();
    let op = value.strip_prefix('"')?.split('"').next()?;
    let parts: Vec<&str> = op.split('.').collect();
    (parts.len() >= 3 && parts[0] == "cloud" && parts.iter().all(|p| !p.is_empty()))
        .then(|| op.to_owned())
}

/// `<cmux_cloud_wire::CloudMachineCreateOp as cmux_cloud_wire::Op>::NAME`.
fn referenced_op(line: &str, types: &BTreeMap<String, String>) -> Option<String> {
    if !line.contains("const NAME") {
        return None;
    }
    let ty = line.split("cmux_cloud_wire::").nth(1)?.split_whitespace().next()?;
    types.get(ty).cloned()
}

fn scan(root: &Path, dir: &str, types: Option<&BTreeMap<String, String>>) -> Vec<Named> {
    let mut files = Vec::new();
    rust_sources(&root.join(dir), &mut files);
    files.sort();
    let mut out = Vec::new();
    for file in files {
        let text = std::fs::read_to_string(&file).unwrap_or_default();
        let rel = file.strip_prefix(root).unwrap_or(&file).display().to_string();
        for (n, line) in text.lines().enumerate() {
            let found = literal_op(line).or_else(|| types.and_then(|t| referenced_op(line, t)));
            if let Some(op) = found {
                out.push(Named { op, at: format!("{rel}:{}", n + 1) });
            }
        }
    }
    out
}

#[test]
fn every_client_named_cloud_op_is_in_the_backend_catalog() {
    let root = repo_root();
    let catalog = catalog_ops(&root);
    let known: BTreeSet<&str> = KNOWN_UNCATALOGUED.iter().map(|(op, _)| *op).collect();
    let named = scan(&root, "cmux-tui/crates", None);
    assert!(
        named.iter().any(|n| n.op == "cloud.machine.create"),
        "the scan found no ops; its pattern broke"
    );
    let missing: Vec<String> = named
        .iter()
        .filter(|n| !catalog.contains(&n.op) && !known.contains(n.op.as_str()))
        .map(|n| format!("{} ({})", n.op, n.at))
        .collect();
    assert!(
        missing.is_empty(),
        "client code names Cloud ops the backend catalog (backend/catalog/cloud-operations.json) does not \
         know: {missing:?}. Vendor the op into the catalog (then use its generated cmux_cloud_wire type), \
         or, for an op cmux-platform serves on the direct wire only, add it to KNOWN_UNCATALOGUED with why."
    );
    let stale: Vec<&str> = known.iter().copied().filter(|op| catalog.contains(*op)).collect();
    assert!(stale.is_empty(), "now catalogued, drop from KNOWN_UNCATALOGUED: {stale:?}");
}

#[test]
fn every_op_the_cloud_start_sends_is_served_by_the_cloud_app_manifest_source() {
    let root = repo_root();
    let catalog = catalog_ops(&root);
    let served = served_ops(&root);
    let types = generated_types(&root);
    assert!(types.contains_key("CloudMachineCreateOp"), "generated index pattern broke");
    let named: Vec<Named> =
        START_PATHS.iter().flat_map(|dir| scan(&root, dir, Some(&types))).collect();
    // Value check too, so a rename of the consts cannot drop them from the scan.
    for op in
        [crate::create_flow::PLACE_OP, crate::create_flow::CREATE_OP, crate::create_flow::BOOT_OP]
    {
        assert!(named.iter().any(|n| n.op == op), "the scan missed {op} in create_flow.rs");
    }
    let mut missing = Vec::new();
    for n in &named {
        if !catalog.contains(&n.op) {
            missing
                .push(format!("{} not in backend/catalog/cloud-operations.json ({})", n.op, n.at));
        }
        if !served.contains(&n.op) {
            missing.push(format!(
                "{} not in first-party-apps/cloud/cmux-app.v2.json serves.ops ({})",
                n.op, n.at
            ));
        }
    }
    assert!(
        missing.is_empty(),
        "the Cloud start sends ops the cmux/cloud app cannot serve; its supervisor refuses them \
         (\"cmux/cloud has no op …\"): {missing:?}. Edit the SOURCE manifest (first-party-apps/), \
         not the bundled copy, which sync-app-runtime.sh rewrites."
    );
}

#[test]
fn literal_op_reads_the_shapes_the_client_writes() {
    assert_eq!(
        literal_op(r#"pub const PLACE_OP: &str = "cloud.machine.place";"#).as_deref(),
        Some("cloud.machine.place")
    );
    assert_eq!(
        literal_op(r#"    const NAME: &'static str = "cloud.machine.place";"#).as_deref(),
        Some("cloud.machine.place")
    );
    assert_eq!(literal_op(r#"pub const PLAN_REQUIRED_CODE: &str = "cloud.plan.required";"#), None);
    assert_eq!(literal_op(r#"pub const OP: &str = "cloud.x";"#), None);
}
