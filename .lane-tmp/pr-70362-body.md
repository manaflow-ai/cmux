Fixes the NOW base red "workflow:Forum two-owner run (staging)" on feat-cmux-next. It had been red about 11 h with no owner.

Leo: "if they're not making progress or responsive in 10 minutes it de facto means there's some bulls\*\*\* ... you need to assist or you need to start up more lanes"

Base-red-sig: client-session: HTTP 409 "cloud.machine.paused"
Base-red-job: Forum two-owner run (staging) / run

**Cause.** Run 46485712574 failed at "B's machine mints its own credential" with client-session HTTP 409 `cloud.machine.paused`. B's machine was running at 18:34:49. The provider then lost A's create (a 503 from `resizeVm`), and the retry kept B idle about 7 minutes. B is a brand-new team, so its `cloud.idlePause` is on, and the platform paused B's machine.

**Fix (at the cause).**
- Once each machine is running, set `cloud.machine.idle_policy.set idle_seconds: 0` on it, as wake-echo already does in cloud-journey.ts.
- Before the mint step, start a machine that is paused anyway (and wait out `pausing`), then re-mint its exec.
- From #70568 (fix lane for the NOW row): reuse each owner's Stack token for 4 min and retry a sign-in HTTP 429 with 5/10/20/40 s backoff, so the machine deletes don't hit Stack sign-in 429 (run 46522889340).

**Evidence.** The PR run 46515602128 passed all 23 steps: both machines minted, the ask, receipt and record were read back, and both machines were deleted.

🤖 Generated with [Claude Code](https://claude.com/claude-code)
