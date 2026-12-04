//! What `cmux mcp serve` keeps of the v2 catalog for its whole life. Every agent runs one
//! server, so what the catalog leaves allocated is paid once per agent: parsed into one
//! tree, the ~1 MB catalog held ~17 MB of heap in each (about 160 servers on one Mac held
//! ~2.7 GB). The probe runs in a fresh copy of this test binary, so no other test has
//! filled the catalog first, and counts only its own thread's allocations
//! ([`crate::heap_profile::test_heap`]).

use super::*;

const PROBE_ENV: &str = "CMUX_TEST_MCP_RETAINED_PROBE";
const PROBE_LINE: &str = "retained bytes: ";
/// The index and the tool list: a few hundred small entries, far under one parsed tree.
const MAX_RETAINED: isize = 1 << 20;

/// Run only as the child of `listing_every_v2_tool_keeps_no_parsed_catalog`.
#[test]
fn retained_probe() {
    if std::env::var_os(PROBE_ENV).is_none() {
        return;
    }
    crate::heap_profile::test_heap::thread_start();
    let listed: Vec<Value> = v2_tools::tools().iter().map(|tool| tool.descriptor_json()).collect();
    let schemas: Vec<Value> = v2_tools::tools().iter().map(|tool| tool.input_schema()).collect();
    assert!(!listed.is_empty() && listed.len() == schemas.len());
    drop((listed, schemas));
    let retained = crate::heap_profile::test_heap::thread_stop();
    println!("{PROBE_LINE}{retained}");
}

#[test]
fn listing_every_v2_tool_keeps_no_parsed_catalog() {
    let probed = crate::heap_profile::test_heap::probe(
        &format!("{}::retained_probe", module_path!()),
        PROBE_ENV,
        PROBE_LINE,
    );
    let retained = probed.first().copied().unwrap_or_else(|| panic!("no count in {probed:?}"));
    assert!(
        retained < MAX_RETAINED,
        "listing every v2 tool left {retained} bytes allocated (at most {MAX_RETAINED}): the \
         catalog must stay an index of raw slices, not a parsed tree"
    );
}
