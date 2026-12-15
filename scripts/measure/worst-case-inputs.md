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
| webviews | SealedPages slice by binary search (#84175) | one page of 10,000 events, noted then sliced 10 below its end | `webview_caches.sealed.page_10k_events`; same command | p50 < 50 ms | same bench |
| webviews | SealedPages shape index (#84175) | 10,000 kept pages of one shape, a slice only the oldest page holds (scan passes every other page) | `webview_caches.sealed.pages_10k_slice`; same command | p50 < 5 ms | same bench |
| webviews | PresetApprovalFold two-pointer merge (#84048) | 5,000 requests and 5,000 decisions of one preset and digest in shuffled seq order | `webview_caches.preset.approvals_5k`; same command | p50 < 500 ms | `PresetApprovalFoldReference` (presetApproval.reference.ts), same bench |
