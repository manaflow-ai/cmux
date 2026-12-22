# Helper panes: the accessibility route, criteria written before any result

Written 2026-12-22, before the first trial in a pane. Known from other people's runs at that time: a client saw a
press of an AppKit button answer -25205 although it worked, and a click by position toggle a checkbox twice.

**Question.** Can an outside automation tool drive an app in a cmux pane as well as the same app in its own window?

**Conditions.** One reminders app (`fixtures/helper-reminders`), the same source in all three:
`direct` (cmux#87856 head cb1d7be8), `copy` (its base cbd98326), `standalone` (the direct build's binary, own window).

**Trials.** Tool tier: every task, both clients, 4 rounds in each of 3 sessions per condition (n = 12 per task, client
and condition), sessions interleaved direct, copy, standalone. The task order is the same everywhere.

**Success.** The app's own state file decides, never the client's reply: the expected control acted exactly once (a
text or slider change: at least once, ending on the right value), no other control acted, and nothing reached the
terminal or recorder window. A reply that says "failed" when the app did act is counted on its own (`false error`),
as is a reply that says "done" when it did not (`false success`).

**Direct is good enough to be the default when all of these hold**

1. Zero wrong-target actions, zero double actions, zero leaked keys and zero hangs in direct, on every task where
   standalone has none.
2. Tool tier success: direct minus standalone is not below -5 points, and the lower end of its 95% interval
   (Newcombe) is above -10 points, per client.
3. No single task that standalone passes at least 11 of 12 times and direct passes 6 or fewer, except popovers, which
   the pane documents as not shown.
4. False errors and false successes: direct no more than 2 points above standalone, per client.
5. Median action time in direct at most twice standalone's, or within 20 ms of it.
6. AX plus OCR: match rate within 3 points of standalone, median position error at most 2 points when still, click hit
   rate within 5 points when still and within 10 points while scrolling.

Better than the copy: a higher tool tier success for each client. The agent tier is exploratory (18 or fewer trials a
condition cannot show a small difference); it is reported and decides nothing by itself.

**Invalid trials.** Only when a precondition fails before the action: the app is not running, the reset is not
confirmed, or a system alert is in front. An invalid trial stays in the raw data with its reason and is not scored.
A trial that fails after the action started is a failure, whatever the cause.

**Changes.** Any change to a task or a check after the first pane result is listed in the report with its reason, and
every condition is run again for that task.

**Amended 2026-12-22 after a standalone-only pilot, still before any pane result.** Setting a text field's value in the
app's own window shows the text but the app is never told (AppKit's behaviour, all pilot tries), so every "set text"
task fails there. Criteria 2 and 4 are therefore judged both with and without the "set text" tasks, and the worse
result counts: a lead there must not hide a loss elsewhere.

**Amended 2026-12-22, second time, still before any pane result.** The pull request moved to a8552584, which fixes the
false press error seen by others. `direct` is now that head, and the criteria are judged on it. The first head,
cb1d7be8, runs one session (4 rounds) as `direct-first`, reported beside it and judged by nothing.
