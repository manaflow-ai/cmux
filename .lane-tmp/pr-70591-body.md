Leo, 2026-11-29: "if they're not making progress or responsive in 10 minutes it de facto means there's some bulls\*\*\*... you need to assist or you need to start up more lanes"

Visual: none (compile fix only: two import lines change from internal to public; no view, layout or behavior changes)

**Break:** `ui shells build` on feat-cmux-next failed in run 46530075802: `macro expansion @Observable:1:54: error: cannot use protocol 'Observable' in a public or '@usableFromInline' conformance; 'Observation' was not imported publicly` (plus `CloudFrontedChats.swift:24:36` property access).

**Cause:** #70458 added `CloudFrontedChats.swift` with internal imports under `InternalImportsByDefault`. #70518 made `Foundation` public (the `:24:36` error), but `import Observation` is still internal, and `@Observable` on a `public final class` emits a public `Observation.Observable` conformance.

**Fix:** `public import Observation`, as `ClosedTabChanges.swift` and `TabStripModel.swift` in the same module already do. One line on top of #70518.

**Evidence:** `cmux-ci compile-check --ref 064e99d8e --package CmuxNext` passed (666 s, job 81db78ed165b0d19c2d5204f).

🤖 Generated with [Claude Code](https://claude.com/claude-code)
