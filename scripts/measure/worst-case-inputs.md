# Worst-case inputs for fast paths

Leo, 2026-12-15: "there's more wrt optimizing and good code and verification".

Every fast path keeps its pathological inputs in a bench, so a change that falls back to the slow
path (or a rewrite that never left it) reads as a regression. One row per input, self-contained:
what it is, where it runs, the command, and the bound it must stay under. Rows are appended by the
lane that adds the fast path; keep them sorted by area.

| Area | Fast path (PR) | Worst-case input | Bench row / command | Bound (fast path) | Reference (old code) |
|---|---|---|---|---|---|
| webviews | SealedPages zero-stringify (#84175) | one sealed page whose note is a 3 MB plain string, note + get | `webview_caches.sealed.note_3mb_plain`; `cd webviews && bun bench/webview-caches-worst-case.bench.ts` | p50 < 50 ms | `SealedPagesReference` (sealedPages.reference.ts), same bench |
| webviews | SealedPages zero-stringify (#84175) | the same 3 MB as newlines and quotes (each char escapes in JSON: 6 MB written, past the 4 MB page cap, so not kept on either side) | `webview_caches.sealed.note_3mb_escaped`; same command | p50 < 50 ms | same bench |
| webviews | SealedPages slice by binary search (#84175) | one page of 10,000 events, noted then sliced 10 below its end | `webview_caches.sealed.page_10k_events`; same command | p50 < 50 ms (fleet Linux 2026-12-15: 10.0 ms; reference 28.3 ms) | same bench |
| webviews | SealedPages shape index (#84175) | 10,000 kept pages of one shape, a slice only the oldest page holds (scan passes every other page) | `webview_caches.sealed.pages_10k_slice`; same command | p50 < 5 ms (fleet Linux 2026-12-15: 0.36 ms; reference 0.65 ms) | same bench |
| webviews | PresetApprovalFold two-pointer merge (#84048) | 5,000 records of one preset and digest (2,500 requests, 2,500 decisions) in shuffled seq order; each record re-reconciles the key, so the whole history is O(n^2) even on the fast path | `webview_caches.preset.approvals_5k`; same command | p50 < 5 s (fleet Linux 2026-12-15: 1.33 s) | `PresetApprovalFoldReference` at 1,000 records: 0.39 s (at 10,000: 310 s vs 9.7 s fast) |
