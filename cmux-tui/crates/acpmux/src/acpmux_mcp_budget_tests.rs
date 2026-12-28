//! What each tool's schema costs, against its server's byte budget (moved out of
//! `acpmux_mcp_tests.rs`, unchanged, to keep that file under its line budget).

use super::*;

/// Why the bloat was possible: nothing measured what a tool costs, so a description, a field
/// or a whole sub-schema could grow by a sentence per fix and nobody saw it. Codex sends every
/// schema on every turn, and Claude reads a result's `structuredContent` whole, so these bytes
/// are tokens. This fails when one tool's schema, or a server's whole list, goes past its
/// budget; `--nocapture` prints every size. A tool that needs more says why in its own budget.
#[test]
fn every_tool_schema_fits_its_byte_budget() {
    const PER_TOOL: usize = 3 * 1024;
    let mut over = Vec::new();
    for (server, list, budget) in [
        // 28 KiB at #55308 (11-24); the tools added since earn the rest: settings_ask (#56129,
        // #56432), look (#55387), team_listen (#53713), watch_add's time wakes (#55530) and
        // wrap_up's customize answers (#54952), 31.1 KiB in all on 11-25. machine_request (#56624,
        // 970 B) merged without that count: 32,836 B on 11-26, so its own text was cut to fit
        // (32,745 B). chat_history and the tools that grew while the test crate did not compile
        // came to 35,680 B on 11-29: cut to fit, the budget kept. machine_preview (12-01) cut
        // machine_request's text to fit. worktree_add (12-01, 429 B) found the list 2 B under
        // 32 KiB (32,766 B); no other tool's text was cut for it, so the budget grew by its size.
        // The list grew 6 B more on the base while it waited (12-02): worktree_add's own text was cut
        // by 8 B to fit, the budget kept. machine_resize (12-03, 519 B; Leo: "they shuold be able
        // to" resize their own VM): its own text cut to 519 B, the budget grew by its size.
        // workspace_roster (339 B) lets an agent find its neighbors and resolve a tab link.
        // move_chat (878 B) lets an agent move itself or another chat across paired Macs, auto,
        // local, or cloud with synchronous auth preflight and --after-turn self-move handoff.
        // chat_history batch/filter params (+399 B: fromSeq/toSeq, aroundSeq/window, seqs, kinds,
        // contains; +78 B prior drift on feat-cmux-next) replace 30+ sequential seq calls with 1.
        // last/info batch `names` param (+177 B) replaces N sequential session reads with 1 call.
        ("acpmux", tools(), 32 * 1024 + 429 + 519 + 339 + 878 + 78 + 399 + 177),
        ("cmux-subsessions", crate::subsession_mcp::tools(), 11 * 1024),
    ] {
        let mut total = 0;
        for tool in list.as_array().into_iter().flatten() {
            let bytes = tool.to_string().len();
            total += bytes;
            println!("SCHEMA {server} {} {bytes}", tool["name"].as_str().unwrap_or("?"));
            if bytes > PER_TOOL {
                over.push(format!("{server}/{}: {bytes} B > {PER_TOOL}", tool["name"]));
            }
        }
        println!("SCHEMA {server} TOTAL {total}");
        if total > budget {
            over.push(format!("{server}: {total} B of schemas > {budget}"));
        }
    }
    assert!(over.is_empty(), "tool schemas over budget (shorten them): {over:#?}");
}
