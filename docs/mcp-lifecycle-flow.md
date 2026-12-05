# MCP servers: the lifecycle flow (add, sign in, fail, remove)

Part 8 of the lifecycle-flows audit. Leo, 2026-11-30: "there's prob a lot more lifecycle flows we
need to audit and just have down pat for everybody".

The design is in [chief-mcp-hub.md](chief-mcp-hub.md). This page is the walk: each step, what the
person sees, and the test that keeps it working. The hub's state lives in Rust
(`Native/OptChat/optchat-chief/src/mcp_hub/`). Settings > MCP Servers (Swift model
`SettingsMcpServers.swift`, web card `McpServersCard.tsx`) shows that state through
`optchat-chief integrations --json list | signin NAME | remove NAME`.

## Steps

| Step | Who starts it | What the person sees | Test |
|---|---|---|---|
| Add a stdio server | the chief (`mcp add`) | the row in MCP Servers: `connected` | `tests/mcp_hub.rs` `chief_adds_a_stdio_server_and_calls_a_tool_in_the_same_turn` |
| Add an HTTP server | the chief | `connected` (GET stream events) | `streamable_http_server_with_get_stream_events` |
| Browser (OAuth) sign-in | add, or Settings > Sign In | a cmux tab opens the service's page; the row says it's waiting | `oauth_sign_in_then_the_server_connects_and_wakes_the_chief` |
| Device-code sign-in (GitHub's kind) | add, or Settings > Sign In | a cmux tab opens the device page; the row reads "Enter the code WDJB-MJHT on the page in the cmux tab." | `device_code_sign_in_shows_the_code_then_connects_and_wakes_the_chief` (hub record), `settings_reads_a_device_sign_in_page_and_code_from_the_hub_not_the_prose` (unit), `mcpServers.test.tsx` "a device-code sign-in shows the code", `SettingsMcpServersTests.aDeviceSignInCarriesItsCodeToTheRow` |
| Signed in | the hub | the row turns `connected`; the chief wakes with "[mcp NAME] signed in" | as above |
| Token rejected | the server (401) | refreshed once, quietly; only a failed refresh asks to sign in again | `a_rejected_token_is_refreshed_once_before_asking_for_a_sign_in`, `a_token_revoked_mid_session_*` |
| Refused API key | the server | "bad key", not a sign-in loop | `a_refused_key_is_a_bad_key_not_a_sign_in` |
| Unsafe target | add | refused before anything runs | `unsafe_targets_are_refused_before_anything_runs` |
| Stdio binary missing | add, or reconnect | the row turns `failed` with the start error, within 10 s | `a_local_server_that_cannot_run_fails_with_its_own_reason_and_settings_shows_it` (#70839) |
| Crashes on start | add, or reconnect | `failed`, with the last lines the server printed (secrets masked) | as above |
| Never answers | add, or reconnect | `failed`: "the server did not answer within 60 s; it said: ..." | `a_local_server_that_never_answers_fails_within_its_bound_and_says_the_bound` (#70839) |
| Drops mid-session | the server | `failed` with its reason; Retry while it is still broken stays `failed`; Retry once fixed reconnects | `a_server_that_drops_mid_session_comes_back_or_settings_shows_why_and_retry_fixes_it` (#70839) |
| Remove | the chief, or Settings > Remove (asks once more) | the row goes, for every chief | `a_server_one_chief_connects_is_there_for_every_chief_and_removal_goes_everywhere`, `settings_lists_and_removes_saved_servers_through_the_cli`, `mcpServers.test.tsx` Remove |

## Bugs found and fixed

| Bug | Cause | Fix |
|---|---|---|
| Settings > Sign In on a device-code server (GitHub) opened nothing and never showed the code | Settings scraped the page from the agent-facing prose, looking for a line that starts with `https://`. The device prose names the page mid-sentence, so `page` came out empty. | The hub keeps `SignInPage { page, code }` per waiting sign-in; `integrations signin` emits both from that record; Swift carries `code` into the row; the web row shows it (`settingsWindow.mcpServers.waitingCode`, 21 locales). |

## Not yet covered

- Settings has no Retry button on a failed local row yet; the RC freeze holds new buttons. The chief's
  reconnect is the Retry today.
- A walk on a fresh profile on a fleet Mac (`cmux app try`), with screenshots and a video, has not
  been recorded yet.
