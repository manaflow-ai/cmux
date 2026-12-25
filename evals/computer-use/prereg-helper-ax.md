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

**Amended 2026-12-22, third time. Before any result on the head the criteria judge (a8552584) or on the copy, but after two
unscored shake-out rounds of the first head (cb1d7be8) with the plain client and cua-driver.** Those rounds were run to
debug the harness, and they are in the raw data as `shake`. They showed the known press error and double click, and that a
pane narrower than the app's layout hides part of it, so the pane is now set to the app's 700 points.

- More clients, because the person asked for them: agent-desktop 1.4.1, Peekaboo 4.11.0 and mcp-server-macos-use 205c8880, on
  the same tasks in the same order. Each criterion holds per client. The verdict needs it for every client that passes at
  least half of the tasks standalone; a client below that is reported and decides nothing.
- Every failure gets one of three names. `pane`: the task passes standalone in more than half of its trials and the pane does
  worse. `tool`: it fails in both. `setup`: a missing permission, login or screen.
- A client that a tool's own design keeps from a task (no keyboard focus in the background, for one) runs it anyway.
- A public tool that merges accessibility and OCR runs next to our own Vision script, which stays the one judged by criterion 6.
- If the lease does not last for 12 trials of every client, the plain client, cua-driver, agent-desktop and Peekaboo come
  first, and the report gives each count.

**Amended 2026-12-22, fourth time. Before any result on fdf551db, and before any scored result at all.** An unscored round on
a8552584 (`shakeH`: all five clients, once each, stopped before its last tasks) and separate press probes found that Peekaboo presses
a tab of cmux itself when asked for a checkbox in the pane, and says it worked. The pull request answered with fdf551db, where the elements report
cmux's process and window. `direct` is now fdf551db. The rounds on cb1d7be8 and a8552584 stay in the raw data and in the
report, and decide nothing. No task, check or limit changed.

- A press that lands on cmux's own tabs counts as a wrong target (this check was added after that finding).
- `copy` and `standalone` do not depend on the head, so their first session may run while the new build is made. After
  that the sessions alternate as planned. `standalone` is the sample from the a8552584 build in every session: outside a
  pane none of the changed code runs.
- Each session runs the plain client, cua-driver, agent-desktop and Peekaboo first; mcp-server-macos-use, the slowest, runs in
  sessions of its own afterwards.

**Changed 2026-12-22 during the first copy session (about one of its four rounds), before any scored direct result.** Two faults
of the harness, found because the copy failed where it should not: the plain client read the feed's rows by title only (the
copy gives the same text as a description), and the window's handle was dropped at every reset, so windows did not move,
resize or minimize. Both are fixed, that part-session is kept as `aborted2` and not scored, and every session starts over. The
`shakeS`, `shakeD` and `shakeH` rounds had the same fault: their results right after a move or resize were on a window that stood still. An
earlier part-session, `aborted1`, stopped after six trials because agent-desktop had been given a longer time limit than its own.

**Amended 2026-12-22, fifth time. Before any result on fdf551db or later.** `direct` is now 5425f229: fdf551db with its base
merged in, which keeps a hidden helper's keyboard focus (#87873). A build of fdf551db may be used for an early press
probe, reported and not scored. No task, check or limit changed.

**Changed 2026-12-22 after the first copy session, before any scored direct result.** Peekaboo's own daemon stopped taking commands
("operation session registry is at capacity") halfway through that session, so 75 of its 152 trials never began. They are invalid for that reason and stay in
the raw data; two more Peekaboo rounds replace them. The harness now starts a new daemon every round.

**Amended 2026-12-22, sixth time. After the unscored round on fdf551db (`shakeN`), the first copy session and part of the first
standalone session; before any scored direct result.** `shakeN` and a separate probe found that an element a client holds keeps its
old place after the window moves (direct only). The pull request answered with 84bd2d95, and `direct` is now that head. The task list and
the limits stay. A test of its own, `--moves`, compares the three conditions for that fault: after each move a held element must show its
true place, a click there must act on that control alone, and the first hit test at the true place must return the control. Direct passes
when it is right in every trial where standalone is, for every way of moving. The wait allowed is standalone's longest or 100 ms, whichever is more.
`copy-new` is the new cmux with an older helper, which it can only show as its copy; it is reported and judged by nothing.

**The same day, before any result on either:** 84bd2d95 was replaced by cb6de7c3 (the same fix, written another way) and never ran here; `direct`
is cb6de7c3. The moves test also moves the window while the helper's tab is hidden, and reads during a title bar drag. During the drag the held
frame is compared with the window's own, read just before and just after it.

**Amended 2026-12-22, seventh time. After the moves test on cb6de7c3 and one scored session each of the copy and standalone; before any
result on 5c06146c and before any scored direct session.** `direct` is now 5c06146c: cb6de7c3 with its base merged in. Its moves test runs the
merged cmux with the eval helper built at cb6de7c3 (the helper kit differs between the two by link handling only); the scored sessions use a build
of 5c06146c that has the eval helper itself.

- The drags of the first moves runs did not move the window on standalone, copy and fdf551db, so those rows are void and every condition runs again. Each
  row now records the window's and the pane's size and place, so a case counts only where they changed.
- "Other display" is dropped: the lab Mac has one display, and the case only pushed the window past its edge. It is reported as not tested.
- New: top edge drag, a move after 20 s with nothing read, and reads during a sidebar toggle and a divider drag. In those two the element is compared
  with cmux's own tab above it, which moves with the pane.
- Seen on cb6de7c3 before this was written: up to 80 pt behind during a title bar drag, and 110 to 149 ms until right after a sidebar toggle, a time that
  includes the sidebar's own animation. How far behind it is on the way is reported and decides nothing. What decides is that the element is right
  within 100 ms (or the longest of standalone and copy, if more) after the window or cmux's tab has stopped.

`copy-new` is now 5c06146c with an eval helper that withholds its own elements (`--eval-no-elements`), as on a macOS without the means; a helper from
another app would need a person's approval. It checks the focus and set-value fixes on the copy that stays, and decides nothing about direct.

**Added 2026-12-22, after Peekaboo's scored direct session on 5c06146c.** "Scroll to a row and press" passed 1 of 4 times there and 4 of 4 standalone; the failures ended
at the task's 25 s limit. `--scroll` repeats it with a 90 s limit to tell slowness from a hang. It explains the result and changes neither the task nor a limit: the scored
trials keep 25 s and are judged as written. `--focus` (which element is told to have the focus) was also added; it decides nothing in the criteria above.

**Amended 2026-12-22, eighth time. After session 1 of direct for the plain client, cua-driver and Peekaboo; before any other scored direct trial.** `direct` is now
0c146ac0, the head that is to merge. Between 5c06146c and it, one source file of the helper's kit changed: when the helper sends its tree to cmux, which matters when
cmux shows its copy. So the finished session 1 (5c06146c) counts together with sessions 2 and 3 (0c146ac0), and the report also gives each head's counts. agent-desktop's
session 1 was stopped after 19 trials to free the Mac for a check of a fix; those rows are set aside, unscored, and its session 1 runs whole on 0c146ac0. No task, check or
limit changed.

**Added 2026-12-22, during the scored sessions, which stopped after agent-desktop's session 1 on direct.** `--grid` compares cmux's copy on the base (cbd98326) with the copy on the
branch (c45cf977: 0c146ac0 with its follow-up), action by action in five window states, because one press that worked on the base was found lost on the branch. It judges the copy, not
direct, and changes no criterion. A first pass has two rounds, a second two more; cua-driver and Peekaboo skip controls whose twin they do run. The old copy gives the AppKit slider no
name, so there it is found as the one slider that is not Priority.

## Ninth amendment (2026-12-22, before any of the results it covers)

Asked for by the user through the coordinator, and by the author, for the merge of 5ab04db5. These decide that merge and are
reported beside the scored sessions, not added to them.

**Direct route with the helper's tab hidden** (5ab04db5). SwiftUI toggle, AppKit checkbox, toggle in a list; plain client,
cua-driver, Peekaboo; 4 trials each. Fine: the right control acted once, or the tool got an error and nothing acted. Not fine: a
wrong target, a change of the tab shown included, or a tool told it worked when nothing acted. A trial counts only if cmux says the
pane is direct before and after the lookup, the app's text fields list no AXPress, and the tab was hidden just before the press.

**Two fields in a row** (a focus request overtaking the client's own keys; found in 2 of 12 trials with the plain client on
direct). Peekaboo and cua-driver at their own speed: 100 trials per tool standalone and on 5ab04db5, 40 on 0c146ac0. cua-driver's
`run_steps`: 40 standalone, 40 on 5ab04db5. Plain client: 100 with no pause in each setup, 40 waiting for the first field's text, 40
with a 50 ms pause on 5ab04db5. Setups in turns. Counted per posted letter: wrong field, lost, doubled, terminal. A field never found
is "not run". Peekaboo's trouble with one field is counted apart.

**Check A, tools aimed at the helper app itself.** Base cbd98326 and 5ab04db5, by pid and by name where the tool takes one, 4 trials
per case: listing, picture (cua-driver only: the others have no Screen Recording permission here, "not tested"), press by element,
bring forward and type, focus a field and type, click by place. Worse on 5ab04db5 than on the base: a key in the terminal, a wrong
target, a false success, or cmux left without the keyboard, where the base has none or fewer. Then Command-Q and Command-W with the
helper active, 3 trials each, with and without a main menu, on 5ab04db5 and the base 46308ec582e8 (its helper had to be rebuilt).

**Check B, everyday tasks by a model** (replaces the planned agent tier, inside the same limit of 60 trials, one pilot used). A fresh
Claude with a plain instruction and one tool; five tasks: add, edit, menus, scroll to a row, switch tabs and finish an edit. cua-driver
and Peekaboo; base cbd98326 (copy) and 5ab04db5 (direct); 2 trials each, 40 in all; then one each standalone for scale, if the time
allows. Peekaboo has no pictures here. My own run is practice and is not scored, since I know the app's code.

Later the same evening the user decided that a helper in a hidden tab is not a case to support. The hidden check on direct had
finished its nine cells (36 trials) by then; they are reported and decide nothing. The hidden state is left out of the second pass.

**Written 12-22 at 22:36, before any scored run of check B and before the quick check of the fix.**
- Check A's first round showed cua-driver and agent-desktop reading nothing from the helper's own window on 5ab04db5, where the base
  worked (then 4 of 4 rounds against 0 of 4). The author's fix is 409827f84ff0. Check A in full, check B and the second grid pass move
  to the pull request's new head; what ran on 5ab04db5 is reported under that commit.
- The first round of check A had faults of the script: agent-desktop's window list was misread, Save was looked up by an identifier the
  base does not have, and places in the helper's window were counted from the wrong window. Those trials are kept and marked invalid.
- Command-Q and Command-W: macOS accepted the plain request to activate the helper but did not act on it, so cua-driver's
  `bring_to_front` is the fallback. The way used is in each row. One more round with a picture was added after an invalid base trial.
- Check B: two practice runs on the base (add a reminder, one per tool) showed the setup works; they are kept and not scored, and
  count toward the 60. The agent does not get Peekaboo's `agent` and `analyze` (they call other models), nor cua-driver's installers,
  update check, settings change and recorder (the test records the screen itself). Everything else is as the tools ship. Peekaboo
  runs without `--allow-foreground`, its default. Model: Sonnet, at most 50 turns and 420 s.

**Written 12-22 at 23:08, before check B's first scored run.** 409827f84ff0 gave cua-driver and agent-desktop the helper's elements back but not
the presses, and does not go on the pull request. The coordinator asked for check B now, on 5ab04db5 (the build with the menu helper)
against the base 46308ec582e8 (same helper), because the user is deciding whether that limit is acceptable.
- 2 tools, 5 tasks, 2 builds, 2 trials: 40 runs, in rounds of 20. Three of the 60 were used before (one pilot, two practice runs).
- Half of the tasks say "In the Eval Reminders tab in cmux", half "In the Eval Reminders app"; both builds get the same words in a
  round, and the second round swaps them. The task that switches tabs now says "the other tab beside it in cmux".
- Counted per run: done (the helper's own state), text in the terminal, wrong targets, a false claim in the agent's last sentence, time,
  the app it first read and first acted on (by process, window or name), refused actions in the helper and what it did next.
- Known limit: the test helper's process is called cmux-remote-layer-sample, not Eval Reminders, because only the bundled sample runs
  without an approval. An agent that looks for an app called Eval Reminders finds none, which a real helper app would not cause.

## Tenth amendment (2026-12-23, before any of the results it covers)

Asked for by the coordinator and the author, for #87856 at 5ab04db5. Everything here runs on one leased Mac; only runs from the same Mac are
compared, and each row has the Mac, macOS, commit, order and process ids. The builds are four commits (46308ec582e8 the base, 5ab04db5b962,
75463f51653d with the menu fix, 0da65216e922 with the stand-ins) with the same test helper, whose file is now called "Eval Reminders", so an
agent that looks for an app of that name finds one. New controls of the helper show only behind a flag. Script: probes/steps.py.

**1. Focus between two text fields** (`fields`). The pane on 5ab04db5 and the app's own window. Pairs: AppKit to AppKit first (two plain fields
with nothing to tell them apart, two with a placeholder each, and two in the reminders app), SwiftUI to SwiftUI, both mixed orders. The SDK's
application made first, and a field edited before it. Nothing typed in field 1, and "a1" typed. The pane holding cmux's keyboard, and the
terminal holding it, before the second request. 10 trials per cell with the plain client, then cua-driver.
Passes when AXFocused is true for field 2 and not for field 1 half a second after the request, before any key. Then "b2" must be in field 2 only
and nothing in the terminal. A cell that fails in the pane and not in the own window is a fault of the pane. The same failure in both is not.

**2. Process ids around presses** (`pids`). About 200 presses on 5ab04db5: four tools, six controls. Any change of the helper's or cmux's process id
or start time, or of the id cmux gives for the helper, is a failure.

**3. A menu left open** (`menu`). 5ab04db5, 75463f51653d, the base, the app's own window; 4 trials per case; the pop-up menu, and a context menu once
per case. A text field focused, or an AppKit checkbox or SwiftUI button pressed, or nothing done, while the menu is open; the terminal or the
pane holding the keyboard. Keys: a letter and Down after the request returned, or while it still waits, then Return. Recorded: where the letter
went, what the menu chose, whether the menu stayed up, whether its items can be read, whether the press acted at once, a second later and after
the menu closed, and whether hovering and typing work afterwards. A press that says it worked and never acts, only in the pane, holds the merge.
A key in the terminal, or a helper that stops taking hover or text, only in the pane, is a failure. Otherwise the cases are compared
with doing nothing and with the app's own window.

**4. Stand-ins** (`aimed`, `read`). 46308ec582e8 and 0da65216e922 in turns with the four tools aimed at the helper; the same and 5ab04db5 aimed at cmux;
4 trials per task and tool. Failure: a wrong target, a false success, a key in the terminal, or an element kept for 5 s that no longer works.
Aimed at cmux, 0da65216e922 must not have a task with 2 or more fewer successes out of 4 than 5ab04db5 without a repeat round showing it was chance.
Read times: median of 8 full reads after a warm-up, per tool, from the helper's and from cmux's process id. A value-changed observer on the
helper's id and on cmux's: recorded, decides nothing.

**5. The second grid pass**, as written before, in the covered, background and front states, on 5ab04db5's copy.

**6. Check B, the rest.** The ten runs worded "in the Eval Reminders app" and the ones lost to the helper's old process name, on the renamed builds
of 5ab04db5 and the base; 33 of 60 used. The scorer missed a click on one of cmux's own controls (a run on 5ab04db5, found in the agent's
own report). Fixed before these runs: every acting call is matched to its place or control, in the 30 runs before as well. A run that finishes
after such a click counts as done with one stray click, not as clean. Rounds are shown apart, beside the totals.
**The cause of that click** (`query`). Peekaboo's click by the text "Work" on 5ab04db5 and on the base, 10 times each with the list closed and 10 with it
open. If it presses New Workspace on both builds, it is the tool's matching. If only on 5ab04db5, that is worse than the base.

Fault of mine to note beside these results: on 2026-12-23 I ran one read-only command on the lab Mac (date, processes, free disk) when I had no lease.

Added 2026-12-23, still before any result: step 1 also runs on the base 46308ec582e8 (its copy), since the author reads its code as not passing a
focus request on for a plain text field. If the base fails the same way, the fault is not new in #87856, but it is still reported.

**Step 1, both builds, added 2026-12-23 before any result.** The same pairs, order, Mac and number of trials on 46308ec582e8 and 5ab04db5b962, AppKit to
AppKit first. Each trial records two things apart, read by the client through cmux: whether the field offers focus (AXFocused is settable,
AXUIElementIsAttributeSettable, read before the request; whether it lists AXFocused is recorded too), and whether the focus moved (AXFocused true for
field 2 and not for field 1 half a second after). So a trial is "moved", "offered but didn't move", "not offered", or "moved though not offered".
The request is made whatever the field offers. Worse than the base: a cell where the base moved the focus and 5ab04db5 did not, in more trials than
chance would give (Fisher's exact test, two-sided, below 0.05; at 10 a side that is 10 against 5 or fewer). "Not offered" on the base and "offered but
didn't move" on 5ab04db5 are different results and are reported as such: the second tells a tool it can do something that then doesn't happen.
If lease time runs short, this step on both builds comes before everything else.

**Two additions from the coordinator, 2026-12-23, before any result.** If 5ab04db5 moves the focus in fewer trials of a cell than the base, but not by enough
to call, the cell is "undecided", never "not worse": 20 more trials a side on the same Mac, then judged on all 30 with the same test. If still
fewer and still not enough to call, it stays "undecided" with both counts. And any "offered but didn't move" on 5ab04db5 goes to the coordinator as a
problem to decide on, whatever the base does, because a tool would believe the focus moved.

**The deciding run of step 1, asked for by the author, 2026-12-23, before any result** (`requests`). Two bare AppKit fields, in the pane on 5ab04db5, then on
46308ec582e8, then in the own window. Only AXFocused requests: no click, no key, no reset between them. Four fresh starts per build; in each the first
request is the first anyone makes after the pane opens, then ten more go back and forth, so 20 per direction and 4 first requests. The focus is
read from the helper's own first responder, not from typed text, so a late key cannot be taken for a focus that stayed. The error code, what the
field offers, and macOS are in each row. A request that starts from the field it asks for, because the one before failed, is marked and not counted.
"Not offered" or an error on the base is a result. The first "offered but didn't move" in the pane keeps that helper running, and the author gets the row.
The same rules for "worse than the base", "undecided" and what goes to the coordinator hold here.

Tryout, 2026-12-23 05:42, 11 requests on the base with the script above, kept in data as a tryout and not counted: the bare fields said AXFocused can be set,
every request returned no error, and the focus never moved to either field. So the runs that count hold a helper open only on 5ab04db5, where the
author needs it. The script marked requests that began with neither field focused as not counting; the rule above excludes only those that
ask for the field that has the focus already, and the script now does the same. No request on 5ab04db5 had been seen.

Changed 2026-12-23 05:49, after the tryouts and before any run that counts: the two bare and the two named AppKit fields keep 10 trials per cell. The four pairs in
the reminders app and the `mixed` view get 4 per cell, which is 16 per pair in the pane and 8 in the own window, to fit the lease. In the menu check the letter is one that
moves the menu's choice ("g" to Gamma, "m" to Mark), so the choice shows whether it arrived. "AXFocused said success, focus didn't move" gets its own column.

**The "edited before the helper" case on the merge candidate** (written 2026-12-23 06:16 PST, before that build has run). The coordinator and the author both asked for it. Build e5b: commit 5a6b00039de4 (has #88039, no stand-ins) with the same test helper, which now also writes down NSApp's class and every class above it. Step `1k`, after step 1 is over: `fields bare edited`, 10 per cell x 4 cells = 40 trials, then `fields bare first`, 3 per cell = 12. A trial passes by the rule already used: AXFocused is true on the second field and not on the first after the second request, and the text is in the right field with nothing in the terminal. Counted beside it: AXFocused right after the first request; the helper's own word on the focus; whether `RemoteLayerApplication` is among NSApp's classes at the end of the trial (`app_class_after`). The 40 failures on 5ab04db5 stay failures. From here on every `fields` row on any build has `app_class_after`; rows from before this note have only the class at the start.

**Void: cua-driver on the larger view, 80 rows** (written 2026-12-23 07:08 PST). Arms `1-extra-pane-cua` and `1-extra-window-cua` (5ab04db5, 40 rows in the pane and 40 in the own window). My script looked both fields up before the first request; the driver ends an element's token at its next look, so it refused the first request ("element_token is stale") in every trial that got that far, in the pane and in the own window alike. The rows are kept in `fields.jsonl` and counted nowhere; the text "a1" they put in the terminal was typed by the script after the refused request. Fixed by looking the first field up last. Run again as step `1d` with the same cells and the same rule. In two pane rows (trial 7, SwiftUI 2 > AppKit 1; trial 9, AppKit 1 > AppKit 2) the driver did not list a field that was there; none in the own window. The new run writes down what the driver saw when that happens, and such a trial counts as failed. The arms on the small view (`bare`, 10 and 10) use one look for both fields and stand.

**Found afterwards: cua-driver stops looking after about 1 second** (written 2026-12-23 07:22 PST, after the results; not a planned check). The rerun `1d` had one miss (5ab04db5 in the pane, 1 of 40; own window 0 of 40). The driver's own answer says why: `truncated` true, 1001 ms, 250 nodes visited. (`elements_complete` is false on every look, complete or not, so it says nothing.) The two misses in the void rows logged no such answer. The same limit cut looks short in scored session 1, in the own window more often than in the pane: standalone 59 of 152 (4 of those trials passed), 5c06146c 27 of 152 (8 passed), copy 0 of 152. So a large part of cua-driver's +32.2 points there comes from the driver running out of time in the own window, not from the route. Among trials with a complete look: standalone 76/93, direct 121/125, +15.1 points (95% +7.0 to +24.3); this split was made after seeing the results and the tasks are not evenly spread over it, so it is not a verdict. The report gives both and says so. By the written rule the miss in `1d` stays a failure.

**Every cua-driver look is logged from step 3 on** (written 2026-12-23 07:24 PST). The author asked for it. Each row of `steps/`, the scored tier and the grid gets `driver_looks`: truncated, walk_elapsed_ms, nodes_visited and element_count of each look made for that row. A record only, no new pass rule. Step 4 has cua-driver on the base aimed at cmux, so it shows whether looks are cut short there. Finished rows are not run again for this.

**After step 3** (written 2026-12-23 07:52 PST).
- My reading of the chosen item was wrong as written in the script: with the letter "g" and then the arrow, the own window ends on Gamma and the pane on Alpha, on 5ab04db5, 75463f51 and the base alike, also in the case where nothing is asked for. The arrow alone ends on Beta everywhere. New small step `3k` looks at this alone: 9 ways of sending the keys x 5, on 5ab04db5, the base and the own window, with the letter as text on key code 0 (as before) and on its own key code. No pass rule: it says what differs. Because pane and base agree, it is not held against 5ab04db5 either way.
- Base, keyboard in the pane: 25 rows are invalid. The script puts the keyboard there by asking for the focus, which the base does not do. Those cases are not measured on the base.
- Step `q` stopped after one trial a build: the script wanted to close the workspace the stray click had made, and cmux asks for a confirmation. Now a stray click is followed by a new start of cmux. Both rows count (each a stray click on the button at 225,79); the step runs again for 10 closed and 10 open a build beside them.

**The exact case the menu fix is for** (step `3f`, written 2026-12-23 07:54 PST, before it has run). Asked for by the coordinator (5 and 5) and the author (20 each); 20 is run. cmux's keyboard in the terminal, a pop-up menu open in the helper (AXPress), focus asked for the AppKit field under it, one letter right behind the request with no pause. "x" begins no menu item; half the trials send it as text on key code 0, half on its own key code. Builds: 5ab04db5, 75463f51, the own window; later the final head, 20 as well.
- Recorded: AXFocused on the field before the request, right after it with the menu up, and 0.6 s later; whether the menu is open by the helper's word and by the window server's; where the letter went (field, terminal, neither); after Escape, where a second letter goes.
- **The fault** is: the letter is in the field while the menu is still up. A trial passes when the menu stayed up, the letter went to neither field nor terminal, and AXFocused was true with the menu up. A letter in the field while the menu is up on 5ab04db5 but not on 75463f51 is the fix shown live; none on 5ab04db5 means the fault was not reproduced live and only the author's package test shows it (3 of 3 without the fix, 0 of 3 with it).
- What step 3 already had of this: 12 pop-up trials each on 5ab04db5 and 75463f51 with the keyboard in the terminal and a letter ("g") and the arrow after the request: the menu stayed up, the letter was in neither field nor terminal, 12 of 12 on both. AXFocused was not read while the menu was up. In the context-menu trials the right click had already moved the keyboard to the pane, so they are not this case.
- Step 4 was paused after its first arm to run this, and goes on with the arms that are left.

**Result of step `3f`, and the final head's short run** (written 2026-12-23 08:09 PST; the build is being submitted, nothing has run on it).
- `3f`: 20 of 20 pass on 5ab04db5, 75463f51 and the own window; the fault was not reproduced live.
- Build efh: commit 788ecc05833a (the candidate, #88088 at 67855b43, base 71ff2cc6cb2c, no stand-ins) with the same test helper, which now also names the field its first responder edits (`values.extra.focus`). Step `fh`, in this order:
  1. `fields bare edited`, 40, then `first`, 12. Rule as before.
  2. `requests`, 4 starts: the first request after opening, then ten from field to field each (20 each way). Rule as before.
  3. `menufocus`, 20. Rule as in `3f`; the helper's own word on the field is recorded beside AXFocused.
  4. `menu`, 1 round: every case of step 3 once. A press that says it worked and did nothing is a failure.
  5. `pids`, 2 rounds = 48 presses. Rule as in step 2.
  6. `launch`, 10 fresh starts. Screen pictures 0, 0.5, 1, 2, 4 and 8 s after cmux says the helper runs, and one when the start is over. Judged on the box round six of the helper's own controls: **blank** when more than 98.5% of its pixels are one colour. A start fails when it is blank at 2 s or later; it "stays blank" when it is blank at 8 s and at the end.
  7. `cover`, 3 rounds of front, covered by another app's window, uncovered, other app in front that covers nothing. Fails when a press does not act exactly once in any state, or, in any state but covered, the pane is blank after 1.5 s or shows no new frame in 2 s while its list scrolls. The frames while covered are recorded only.
- `launch` and `cover` are new and are tried once on 5ab04db5 first (`ft`, not counted; the 98.5% may change then, and only then). For comparison they also run on 5ab04db5 (`fc`), which does not have #88088: without that, ten good starts would not say whether this Mac shows the fault at all.

**Step `3k`, and the first tryout of `launch` and `cover`** (written 2026-12-23 08:14 PST).
- `3k`, 5 of 5 in every cell: "g" alone picks Gamma everywhere, on key code 0 and on its own key code. Down on the last item goes round to the first in a pane (5ab04db5 and base) and stays on the last in the own window. So the letter arrives, and only this wrap differs from the own window. It is the same on the base. What I wrote about Alpha meaning that no key arrived was wrong.
- The tryout (`ft`) failed on my way of finding the screen's width (1 start and 4 states invalid, not counted). Fixed. On the pictures it had saved, the pane is 44% one colour and an empty strip beside it 100%, so the 98.5% stays. `ft` is run once more before `fh`.

**Tools aimed at the helper on the version that would merge** (step `fa`, written 2026-12-23 08:32 PST, before it has run). The coordinator asked for it: without the stand-ins the only number is check A's 0 of 4 for cua-driver and for agent-desktop. The same 15 tasks and four tools as step 4, aimed at the helper's process id, 2 trials per cell = 120, on the final head's build (efh, 788ecc05833a), after `fh`. Compared with the base's rows of step 4, task by task and tool by tool, with the same rule. Nothing is held against the final head for it: the loss is known and the user is being asked about it; this says how large it is.
Order from here: step 4's second round on the stand-ins (running), then its other arms until the final head's build is there; then `ft`, `fh`, `fa`, `fc`; then the rest of step 4 and `q`.

**Change to step `fa`** (written 2026-12-23 08:50 PST, before it has run). 4 trials per cell, not 2, as two starts of 2 each, so it matches the base's rows; the author asked for it. The final head is now 12470d588f02; it differs from 788ecc05833a, which efh is built from, in two test files only (checked with git diff), so efh stands for it. The stand-ins stay out of the PR by the coordinator's word, so their arms that are left (aimed at cmux, read times) go last or are dropped; every stand-ins row there is stays in the report. In the stand-ins' second round there was one wrong target (text for a SwiftUI field, typed by the plain client, acted on a pop-up button; 1 of 240).

**Peekaboo aimed at the helper: what it is given matters** (found 2026-12-23 08:51 PST). In step 4 "by pid" my script gives Peekaboo the helper's process id and also the number of the helper's window, which the script looks up itself. Check A gave the process id alone, or the name alone, and got 0 of 4 each way on the base. Step 4 by name (no window number) got 0 of 30 on the base. So on the base Peekaboo reaches the helper with the window number (44 of 60) and not without it. The report says "process id and window number" for those rows. Comparisons between builds stand: all builds are called the same way. cua-driver and agent-desktop find the window themselves.

**Fault found: "covered" was never covered** (written 2026-12-23 09:02 PST, while the final head's short run is under way and before its `cover` arm).
- The tryout `ft` was valid, but its screen picture of the covered state shows the pane as before. The covering window opened behind cmux: macOS did not let a process started from the background bring itself forward, and the script never checked.
- Every earlier "covered" row used the same function. In the first grid pass all 296 of them recorded cmux as the active app, so none was covered. The 92 rows of "covered: press" and the like in scored session 1, and the 36 in the later copy runs, recorded nothing about it and are taken as not covered. All of these stay in the data as rows with cmux in front; none counts for a covered window, and in the scored tier they do not count as a covered task. The background state is not affected (the script waits until the other app is in front), nor is minimized (read back).
- Fixed: the script brings the cover forward and stops the trial as invalid when the cover is not the front app; `cover` also needs the screen picture to be more than 98.5% one colour while covered.
- To be run again covered: the grid's covered state (step 5) and the scored covered task.

**Ten covered cycles on the final head** (steps `tc`, `c10`, `c10b`; written 2026-12-23 09:06 PST, before any of them has run). Asked for by the coordinator; the author has made it a condition for merging.
- One start of cmux, build efh (788ecc05833a), helper on its own elements. A cycle: cmux in front, a screen picture; another app's window over all of cmux; stay covered 3 s (even cycles) or 20 s (odd); a press on the "Flagged" checkbox by one tool and a new text for "Title" by another; the cover goes; pictures at once, 0.5, 1.5 and 3 s later. The tools take turns: plain client, cua-driver, Peekaboo, so each does 3 or 4 presses and 3 or 4 texts.
- **Covered is proven, not assumed**: the front app is the covering window's process, and more than 98.5% of the pane's box in the screen picture is one colour, both before the two actions and after them. Otherwise the cycle is invalid and is run again; it does not count as a pass.
- **A cycle passes** when the checkbox changed exactly once and is on, the title in the app is the new text, no other control acted, no key reached the terminal or the other app, cmux's tabs did not change, no tool reported an error for what worked, and the pictures 1.5 s and 3 s after uncovering are right. **Right** means: not blank, the new text is read in the pane by text recognition, and more than 2% of the checkbox's pixels differ from the picture before. The picture before has to show the old text, or the cycle is invalid; that shows the reading works.
- The pictures at once and at 0.5 s do not decide; the report says from when on the pane was right.
- 10 of 10 is a pass. Anything less is sent at once to the author, the coordinator and the agent of #88088, with cmux's and the helper's logs kept. 10 of 10 still allows a true failure rate of up to about 26% (95%).
- `tc` is a tryout of 3 cycles on 5ab04db5, not counted. After it only the 2% and the text reading may change. `c10b` runs the same 10 on the base for comparison (there, setting a text is known to fail).

**The covered state again elsewhere** (steps `gc`, `sc`; written 2026-12-23 09:06 PST, before they have run).
- Grid, covered: build efh through the helper's own elements, efh through cmux's copy, and the base; 2 rounds, plain client, cua-driver and Peekaboo. Rule as in the first grid pass. Older heads are not repeated.
- Scored tier, "covered: press" and "covered: set text": efh in the pane, the base, and efh in its own window; 4 rounds, four tools. They replace the 92 rows labelled covered in session 1, which now read "cmux in front". Session 1 is on another commit, so the two are never added up.
- The position check's covered cases (`moves-*.jsonl`, 70 rows) used the same function and are relabelled too. They are not run again.

**"Background" is in doubt as well** (written 2026-12-23 09:10 PST; found from the raw rows of grid pass 1, before the checks below have run). In 211 of the 312 background rows cmux said it was the active app at the end of the trial. The script asks once, before the trial, whether the other app is in front.
- Step `bh` (final head's build, 3 rounds): four signs of who is in front, at the start, 1 s later, after a press and 1 s after that: NSWorkspace as the client reads it, Launch Services, cmux's own word, and which app gets a key. No pass rule; it says which signs can be trusted.
- Step `bg`, asked for by the author and agreed with the coordinator as a condition for merging: the final head's build, the base (46308ec5) and the app in its own window; plain client, cua-driver, Peekaboo; a press on "Kit Plain" and a new text for "Title"; 10 valid trials a cell. The element is looked up first; right before the action the first three signs must all say the other app is in front, or the trial is invalid and made again (at most 20 tries a cell; every try stays in the data). If the look itself brought cmux forward, the row says so.
- Recorded: acted exactly once on the right control; the text in the app; the front app every few ms during the action, right after it and 1 s later; where a key goes then; where cmux's own keyboard is before and after, and whether the field says it is focused, since a focus request asks for the keyboard.
- **cmux came forward** when any of those signs says so after the action. **Held against the final head**: a tool and action where it comes forward there and not on the base. The app in its own window is the control for the tool: if the same tool brings that one forward too, the tool does it. A miss of the action counts as a miss but is not this fault; on the base, setting a text is known to fail.
- `tb` is a tryout on 5ab04db5, one trial a cell, not counted. If `bh` shows one of the three signs to be wrong, that sign is left out and the change is written here before `bg`.

**The final head's short run, and a fault in `launch`** (written 2026-12-23 09:15 PST).
- `fh` on 788ecc05833a: fields 40/40 and 12/12, requests 44/44, menufocus 20/20, the menu round 22 cases with 8/8 presses acting once, pids 48/48, cover 12/12 (3 rounds, the covered ones proven by front app and picture).
- `launch` made **1 of its 10 starts** (good) and then stopped with an error of mine: the next start could not empty the folder the last cmux was still writing to. The one start counts; the arm is run again in full as `f-launch2` with a folder for each start, same rule. The one start is not added to those ten.

**The covered tryout and the first `bh` are void** (written 2026-12-23 09:20 PST; both are my faults, no cycle has run on the final head).
- `tc`, 3 of 3 invalid: the camera and the cua-driver client were made in the same second and got one session name, so the driver refused the second; and in the third cycle reading the text off a picture failed inside Vision. Fixed: a session name of its own for each client; the reading runs in a fresh process, up to three tries, after the pictures are taken.
- The rule gets stricter in one place. The app's list shows "water plants 1" too, so looking for the texts anywhere in the pane could not show a stale field. Both texts are now looked for only **inside the Title field's own frame**: before, the old text has to be there; after, the new text has to be there and the old one not.
- `bh` was stopped after 7 rows: I read Launch Services' answer wrongly (so all rows said FAIL), and I was testing the text reading on the same Mac meanwhile. It runs again in full. The rows are in `steps/void/`.
- Order now: `tc`, `c10`, `bh`, `tb`; then `bg`, started by hand.

**Result of the ten covered cycles** (written 2026-12-23 09:34 PST). Second tryout on 5ab04db5 3 of 3 (not counted). First try on the final head: cmux did not start, because the cmux of the `bh` I had stopped was still running (`stop.sh` did not name the build); no cycle was made. Then `c10` on 788ecc05833a: **10 of 10 pass, 0 invalid**, right from the first picture after uncovering. Presses: plain client 4, cua-driver 3, Peekaboo 3; texts: 3, 4, 3. One start of cmux.

**Result of `bh`, and one change to `bg`** (written 2026-12-23 09:43 PST, before `bg` has run; its tryout `tb` was clean, not counted).
- 24 of 24 trials: NSWorkspace, Launch Services and the key agree that the other app is in front, at every reading. So the harness's one check before a trial does say the truth, and the "background" rows did have another app in front.
- cmux's own word (`NSApp.isActive`) is another matter. It turned true right after a press by cua-driver, 6 of 6, never after one by the plain client (0 of 6), and never by Peekaboo itself (0 of 3 where it was false before; in the other 3 it was still true from cua-driver's press). It stays true until another app is really brought forward. The key still went to the other app each time. That explains the grid's 211 rows: cmux believed it was active, it was not in front. (A real mouse click in a pane does bring cmux forward; that is meant to happen.)
- **Change:** "cmux came forward" is judged by the front app (NSWorkspace, Launch Services, all readings during and after the action) and by where the key goes. cmux's belief is left out of it and reported beside it as `cmux_believes_active`, compared between the final head and the base in the same way. At the start of a trial it must still be false, so every trial begins clean.

**Which states were assumed and not read back** (audit asked for by the coordinator, written 2026-12-23 09:44 PST).
- Proven in every trial: cmux in front; another app in front (one check just before the trial, shown true by `bh`); minimized; helper's tab hidden; terminal has the keyboard; the app's counters are back to nothing; which route the pane is on (read when it opens); a menu is open (steps of 12-23 and the grid's later passes); the list really scrolls (position and speed in every scored row).
- Assumed and wrong: covered. Rows relabelled, runs repeated.
- Assumed, right by other evidence: position check in the background, where the front app was checked once for each 10 trials and nothing in them brings an app forward; "click right after a move or resize" in the scored tier, where only the error code was read. The same move call moved the window in 90 of 90 rows of the position check; the resize has no such evidence. From now on the new frame is read, and an unchanged one makes the trial invalid.
- Could not have failed: 12 of the 156 position trials on 5c06146c (bottom edge 10, top edge 2), because the control stayed where it was.
- Not checked, now noted in the row: that a window came back from the Dock after a minimized trial. Not checked: that Escape closed a menu in the scored tier, and, for the app in its own window, that no field has the keyboard at the start.

**"Click right after a move or resize" mostly changed nothing in the pane** (found and written 2026-12-23 09:45 PST, while making the move prove itself). The two tasks shared one counter that turned round at each call. In the direct run of session 1 (5c06146c) each client ran alone, so the move always asked for the same place and the resize always for the size the window had. The plain client's click places show it: 446,411 before the first move, 506,471 at every click after it.
- Of the 24 direct trials (3 clients, 4 rounds, 2 tasks) **3 were a click after a real change** (the first move of each client); the other 21 are ordinary clicks at rest. They stay in the rows and in the session's totals under that name. The copy and own-window runs alternated between four clients, so there the window did change; a second Peekaboo run on the copy, alone, had the same fault.
- The position check is separate and not touched: there every row has the window's frame before and after, and 62 clicks at a new place.
- Fixed: the task goes by where the window is, reads the new frame, and stops the trial as invalid when it changed by less than 10 points. Step `mv`: these two tasks again on the final head's build, the base and the own window, 4 rounds, all four tools. A trial passes as in the scored tier. Runs after `bg` and `f-launch2`.

**Result of `bg`, final head and base** (written 2026-12-23 10:14 PST). 60 valid trials each, 0 invalid. Final head (788ecc05833a): presses 30/30, texts 30/30. Base (46308ec5): presses 30/30, texts 0/30 (known; the plain client told of success in all 10, the two tools of failure). cmux came to the front in 0 of 120; the key went to the other app in 120 of 120. cmux believes it is active after a cua-driver press in 10/10 on both builds and in 0/50 of the other trials on both: existing behaviour. The coordinator moved the ten fresh starts before the own-window control, so `bg-window` runs after `f-launch2`.

**A click right after a move or a resize: the rule** (step `mh`, written 2026-12-23 10:15 PST, before it has run). A condition for merging, set by the coordinator. It replaces step `mv`.
- Final head (788ecc05833a) and base (46308ec5), afterwards the own window. Plain client, cua-driver, Peekaboo. 10 valid trials for each tool, action and build; at most 20 tries a cell, every try kept.
- Actions: **move** (60 right, 60 down, or back), **resize** at the lower right corner (60 narrower, 40 lower, or back) and **resize from the left** (left edge 60 to the right, or back). The third is my addition: a resize at the lower right may leave the control where it was, and such a trial cannot show a click at the old place. Each row says whether the control itself moved.
- **Valid** only when the window's frame, read before and after, changed in just the way the action says; a start from the wrong place is invalid too. Right after the change the tool looks the control up and clicks "Kit Plain" by position.
- **Passes** when Kit Plain acted exactly once and nothing else did. Recorded: every control that acted, a change of cmux's tabs, keys in the terminal. A cell worse on the final head than on the base is held against it; a wrong control, a double or a leak there is reported at once whatever the base does.
- `tm` is a tryout on 5ab04db5, 2 trials a cell, not counted.

**Fresh starts: invalid ones are replaced** (written 2026-12-23 10:16 PST, after 3 of the 10 starts: 2 good, 1 invalid). In start 1 the script's own terminal workspace was not made, so the helper opened in cmux's Chief workspace and the split the script asks for was refused. The helper was drawn there in all six pictures (0 to 8 s, looked at by eye for 0 and 8 s); it is still invalid, because the start did not go as planned. The run goes on until there are 10 valid starts; every invalid one stays in the data and its pictures are judged as well. A blank start, valid or not, stops the run and is reported at once.

**Result of the fresh starts on the final head** (written 2026-12-23 10:21 PST). 10 of 10 valid starts pass (nos. 0, 2 to 9 and 11): the helper is drawn in all seven pictures of each, from the first one on. 1 start invalid (no. 1, my workspace), drawn too. The one good start of the first, broken run is not added. The same starts on 5ab04db5 (`fc`), which does not have #88088, have not been run, so this does not yet show that this Mac would have had the fault without it.

**No start number 10** (written 2026-12-23 10:22 PST; the author noticed the gap). The top-up numbered its start by the rows in the file, and one of those was from the earlier run, so it went from 9 to 11. macOS's log has 11 launches of cmux for the 11 rows and none between 9 and 11; there is no folder, picture or crash report for a number 10.

**First tryout of the clicks after a move or resize** (written 2026-12-23 10:23 PST; 5ab04db5, not counted: 11 pass, 1 miss, 13 invalid). The resize from the left never happened, because a size set right after a place throws the place away; the size is now set first. The start is set again until the window is there, and the changed frame is read once more after the click, or the trial is invalid. The rule is otherwise the same.
- The miss was Peekaboo's, right after a resize: its look ended with "Snapshot is stale: Exact AX observation window receipt changed during traversal. Re-run peekaboo see to refresh". It pressed nothing and said so. The scripts do not try again, so by the rule this is a miss, on every build alike.

**A refused click is its own outcome** (written 2026-12-23 10:24 PST, before a counted click; asked for by the coordinator). Each valid trial of `mh` gets one outcome: right control; wrong control, double or leak; refused because the window was still changing, nothing pressed; not found, nothing pressed; said no, nothing pressed; nothing pressed and no error. A refusal is a valid trial, neither a hit nor invalid, and is not tried again. Its rate is compared between the final head and the base beside the hits.

**Second tryout stopped** (written 2026-12-23 10:25 PST; 9 pass, 1 refused by Peekaboo right after a resize, 3 invalid; not counted, in `steps/void/`). With the size first, the size was lost instead: of two changes set right behind each other only the last one stays. The left edge is now dragged with the mouse, as the position check did and as a person does; the click comes right after the button is let go. A drag may stop a little short: valid is a place and a size that both changed, by 30 points or more.

**Third tryout of the clicks clean; the Mac lent** (written 2026-12-23 10:28 PST). 18 of 18 valid on 5ab04db5, 17 on the right control, 1 refused by Peekaboo right after a resize (one refusal in each of the three tryouts, always the first resize; not counted). No counted click has run. The Mac is lent to another live run under the same lease from 10:28 PST; `mh1` (final head, then base) is the first thing after it.

**Result of the clicks right after a move or resize (step `mh1`)** (written 2026-12-23 16:29 PST). Final head efh (788ecc05833a) then base e46 (46308ec5), 10 valid trials per tool, action and build, 0 invalid, the same cmux and helper processes before and after every trial.
- Final head, right control: plain client 10/10/10 (move / resize / resize from the left), cua-driver 8/8/9, Peekaboo 10/5/10. The 10 misses pressed nothing: cua-driver did not find Kit Plain 5 times (its tree walk stopped at its 1 s cap, `truncated`), Peekaboo refused 5 times because the window was still changing (all at the lower right resize). No wrong control, double or leak.
- Base, right control: plain client 8/10/10, cua-driver 10/10/10, Peekaboo 10/9/10. Plain client after a move: once nothing pressed and no error, once the wrong control (Kit Slider acted twice). Peekaboo refused once (resize).
- Peekaboo "still changing" refusals: final head 5/30 (5/10 at resize), base 1/30 (1/10 at resize); Fisher two-sided p about 0.14 at resize. cua-driver misses 5/30 against 0/30, p about 0.05.
- Why: tree reads are slower on the final head. cua-driver walk median 831 ms (max 1020, 6/30 cut off) against 131 ms (max 217) on the base; Peekaboo look-up median 1159 ms against 262 ms. Elements seen: 356 against 307 (cua-driver).
- By the rule, four cells are worse on the final head (cua-driver x3, Peekaboo resize) and are held against it; the base is worse in one (plain client move, with a wrong control).

**Result of `bg`, the own window** (written 2026-12-23 16:54 PST). The helper app in its own window, built from efh (788ecc05833a), 60 valid trials, 0 invalid. Presses 30/30. Texts 0/30: the plain client, cua-driver and Peekaboo all said they succeeded each time, but the field did not change. Nothing came forward and no key went astray in any trial. So the final head's 30/30 texts in a pane are not something the tools do by themselves in the background: the own window fails them the way the base does.

**Rerun of the clicks on the fix for slow reads** (written 2026-12-23 18:03 PST). Build p19: 7679acf4b7cd (12470d588f02 plus one SDK commit: the helper's window sets autorecalculatesKeyViewLoop), with the same eval helper as efh (eval commit d8c8d229ccbc, fleet job ed10dd5844205c7dfa8fb5cd). Step `p19`: p19, then a second base block (`mh-base2`), back to back, the same rule; 90 valid trials each, 0 invalid. Rows from line      180 of movehit.jsonl on.
- Right control (move / resize / resize from the left). p19: plain client 10/10/10, cua-driver 10/10/10, Peekaboo 10/6/10 (4 refused, window still changing, nothing pressed). Second base: plain client 8/10/10 (2 moves pressed nothing, no error), cua-driver 10/10/10, Peekaboo 10/10/10. No wrong control, double or leak on p19.
- Medians: cua-driver walk 378 ms on p19 (max 486, none cut off), 136 ms on the base, 831 ms on efh; Peekaboo look-up 585 ms, 265 ms and 1159 ms.
- By the rule one cell is still worse on p19 than on the base: Peekaboo at the lower right resize (6 against 10 here, 9 in the first base block).

**Focus checks on p19** (same counts as efh's `fh`): edited first 40/40, first 12/12, focus requests 44/44, as on efh.

**Tab and Shift-Tab in the reminders app** (`tab`, tabcheck.py, 3 trials a cell; a click in the first field, then 6 Tabs and 6 Shift-Tabs; focus read by accessibility). Tab went through all seven stops in every trial on p19 and efh, pane and own window. Shift-Tab: in the pane on efh it went back one stop to extra-field-1 and then stayed there for the next 5 presses (3/3 trials); on p19 in the pane, and in the own window on both builds, it went all the way back to new-title (3/3 each). No key reached the terminal. The base's copy has no identifiers, so its 3 trials are invalid.

**Result of `fa` and `fn`: tools aimed at the helper on the final head** (written 2026-12-23 19:50 PST). efh (788ecc05833a), the 15 tasks, 4 trials a cell by process id (two starts of 2), then 2 a cell by app name; 300 rows, 0 invalid. By process id: plain client 60/60; cua-driver 0/60 (no element: its look of the helper's window held 0 elements), Peekaboo 0/60 (refused: no UI snapshot), agent-desktop 0/60 (its answer: the helper's window "exists but is not exposed through accessibility"). By app name: cua-driver 0/30, Peekaboo 0/30. Nothing wrong, doubled or leaked, the same processes throughout: every miss pressed nothing. The base (e46) by process id: cua-driver 44/60, Peekaboo 44/60, agent-desktop 32/60. On the final head the helper's elements are only in cmux's tree, so a tool aimed at the helper's own process finds an empty window.

**Covered grid redo (`gc`) did not run** (same time). All three arms stopped at the start because the grid also starts macos-use, whose binary is gone from the lab Mac. The step now runs without it (ax2.sh; clients plain, cua-driver, Peekaboo as planned) and is queued again.

**Fresh starts on 5ab04db5 (`fc`)** (same time). 10 of 10 valid, drawn from the first picture in every one; covered and uncovered 12 of 12. This Mac does not show the blank pane without #88088 either, so the final head's 10 of 10 do not show the fix at work here.

**Rig lost and rebuilt; the clicks on the merged head m20** (written 2026-12-24 11:20 PST). This agent stalled from 2026-12-23 20:31 to 2026-12-24 11:01 PST. The lease was reclaimed at 21:35 PST and the lab Mac's eval folder was deleted with it. Rebuilt the same way from local copies: harness from wt/helper-ax-evals, axclient and helperinfo compiled again on the lab Mac (still trusted for accessibility), Peekaboo v4.11.0 again (sha256 f1229f26...2546), e46 and m20 fetched again from their fleet jobs. The harness now finds the helper's tab in the strip by the tab the open added: since #87826 the open answers with a page id, not the strip's tab id, and the first m20 attempt (2026-12-23 20:28) was void for that, every row invalid ("the helper's tab is gone").
Build m20: 32f87b9f7bfe (the helper's head with #87826 merged as 731888c76960, the Tab order fix and an AX size or place set applied at once), eval commit e979cfc47d83, fleet job 4c89d5885b28aadfe4a2e140. Step `mh` of gate50.sh: m20, then a third base block, 10 valid a cell, same rule. Rows in data/steps/movehit-m20.jsonl.
- m20: plain client, cua-driver and Peekaboo 10/10/10 each (move / resize / resize from the left), 90/90, 0 invalid, no wrong control, double or leak.
- Base: 10/10/10, 10/10/10, Peekaboo 10/9/10 (1 refused at resize, window still changing).
- Medians: cua-driver walk 339 ms on m20 (max 588, none cut off) against 138 ms; Peekaboo look-up 568 ms against 317 ms.
- By the rule no cell is worse on m20 than on the base.

**m20: focus, Tab and ordinary resizes** (written 2026-12-24 11:35 PST). Focus checks at efh's counts: edited first 40/40, first 12/12, requests 44/44. Tab and Shift-Tab (3 a cell): the whole loop both ways in the pane and the own window, nothing in the terminal, as on p19.
Resizes, `rs` (resizecheck.py, 3 rounds a build, cua-driver's session open after one look; the window server's bounds every 2 ms by /tmp/cglog, rebuilt from its author's source; a video through CuaDriver's recorder). Data in data/steps/resize/.
- AXSize set (-60/-40 and back): m20 lands in 1 step of the window server's bounds every time (6 of 6, 9 to 29 ms after the set returned); the base goes through 4 to 6 steps over about 115 ms (6 of 6). The AX frame is right on both.
- A mouse drag at the lower right corner: on both builds the drag changed only the height (1400x700 to 1400x662), in 15 to 17 steps over about 250 ms, the same on both; grabbing 1 to 6 points inside the corner, at it or 1 point outside made no difference, 2 points outside did nothing. So this is a bottom-edge drag in effect, and it behaves the same on m20 and the base.
- Zoom: not run. cmux's window shows no traffic lights (the zoom button is in the tree with no frame), a double-click on the title bar does not zoom, and the harness cannot reach the menu bar. Not counted.
- The first `rs` run (drag 2 points inside, kept in resize/*-1) gave the same AXSize and drag results.

**m20: the green button, pressed by accessibility** (written 2026-12-24 11:41 PST). zoomcheck.py: AXPress on the window's AXZoomButton (it has no frame, so no click; axclient got an op for an action on an attribute's element), in and out twice, on m20 and the base, cua-driver's session open, cglog and a video. Both builds do the same: the press puts the window in full screen (a 1920x1080 transition window appears at once, the window itself is at 0,0 1920x1080 about 520 ms later, with the 32-point menu bar strip), and the second press brings it back to 20,60 1400x700 about 550 ms later. The press takes 28 to 45 ms on both. Data in data/steps/resize/zoom-*.

**Covered grid redo (`gc` of gate50.sh)** (written 2026-12-24 13:36 PST). Run on m20 (the PR head's app code) instead of efh, which the rig rebuild no longer has; m20 in a pane (direct), m20 with the helper's elements off (copy-new) and the base (copy); 2 rounds, plain client, cua-driver, Peekaboo; the window really covered. A first try was void (all 444 rows invalid: the menu counter `menuinfo` was not rebuilt after the rig was lost; kept in steps/void). Data in data/steps/gridcover-m20/.
- Passed: direct 135/148 (plain client 38/44, cua-driver 46/48, Peekaboo 51/56); copy-new 114/148; base 86/148 (28/44, 24/48, 34/56).
- Keys into the terminal: none on direct; on the base 12 (cua-driver 8, Peekaboo 4: focus and type, and the menus); copy-new 8.
- Misses on direct are focus and type and the SwiftUI slider for the plain client (2 each), and a row out of view and the slider for the tools; all pressed nothing wrong. No wrong control or double anywhere.
- So covered is not worse on the final head than on the base in any client.

**#88131's live round: keepsElementsInOwnWindow off and on** (written 2026-12-24 16:05 PST). Build k21: feab8d4d5f57 (on 6249e76b) with the eval helper and a switch `--eval-own-window` that sets `helper.keepsElementsInOwnWindow` before `run()` (eval commit d58587afccd0, fleet job bd4eee7a5160b7ebd46245b7). Step `aimed`, the same 15 tasks, plain client and cua-driver only (EVAL_CLIENTS), aimed at the helper's process id or at cmux; 10 trials a cell (two starts of 5); switch off then on, in turns (gate60.sh, driver60.sh checked the lease before every arm). 1200 rows, 0 invalid, the same processes throughout, no wrong control or double. The pane reported ax_own_elements true with the switch off and false with it on, in every row. The lease lapsed while the build waited (reclaimed 22:11 UTC for sitting idle); a 2-minute tryout of the switch on (22:19-22:21 UTC) ran without a lease, data kept as a tryout, not counted.
- Switch off, like m20: aimed at cmux, plain client 150/150 and cua-driver 150/150; aimed at the helper, plain client 150/150, cua-driver 0/150 (finds nothing). No key into the terminal.
- Switch on, aimed at the helper's process: plain client 110/150, cua-driver 110/150. Every press, menu, pop-up and picker passes for both. Misses: set text 0/20 for both (the tool is told it worked, the field does not change: the own window's known behaviour, as in the background control); type keys 0/20 for both. cua-driver refuses typing ("background input refused: window not key"); the plain client's typed text went to cmux's terminal (20 of 20 trials leaked " typed").
- Switch on, aimed at cmux: plain client 150/150; cua-driver 130/150. Its pop-up and picker fail 0/10 each ("AXPopUpButton exposed no options"), and each of those 20 trials left an Escape in the terminal.
- So with the switch on, tools aimed at the helper find and press its controls again, but text and keys do not reach its fields, and cmux's copy loses the pop-up and picker for cua-driver; keys reach the terminal in 40 of 600 trials (all on).

**n21: #87856's head after the base merge, against m20** (written 2026-12-24 21:45 PST). Build n21: 702624fe98fb (the base merge; #88296's element reader, the table-row fallback read through the protocol, fb859569) with the same eval helper patch as m20 (eval commit 3892cbf9dc15, fleet job f041442403672f3cb2aa1228). The first n21 build failed at the fleet's cache-key check: optchat-chief's build.rs reads two files its component key did not name. Fixed in the fleet recipe (cmuxterm-hq #61183), released to the workers, then rebuilt. m20 fetched again from its fleet job. Same lab Mac and rig as before, rebuilt from local copies; Peekaboo v4.11.0 (sha256 f1229f26...2546). gate70.sh, one arm at a time, the lease checked before every arm. Rows in data/steps/n21/.
- Aimed at cmux, the 15 tasks (SwiftUI and AppKit sides of the helper, the toggle in a list and the button in a list row included), plain client, cua-driver and Peekaboo, 10 a cell (two starts of 5 a build, in turns): n21 441/450, m20 441/450, 0 invalid. Plain client 150/150 and cua-driver 150/150 on both. Peekaboo 141/150 on both: every miss is typing. Type keys (SwiftUI) n21 7/10, m20 5/10; type keys (AppKit) n21 4/10, m20 6/10. The misses are Peekaboo's own answers on both builds ("exact-window keyboard focus is not on the target window" or "type outcome is indeterminate"); no wrong control, double or key into the terminal on either build.
- By the rule one cell is worse on n21 than on m20 by more than one trial: Peekaboo, type keys (AppKit), 4 against 6. The SwiftUI cell is 2 the other way and the two typing cells together are 11/20 on both. Not debugged.
- Clicks after move and resize (90 a build, same rule as m20): n21 90/90, m20 90/90, 0 invalid; the right control acted every time.
- Read medians in the aimed rows (locate): plain client 149 ms on n21 against 148 ms on m20; cua-driver 411 against 394 ms; Peekaboo 620 against 658 ms. In the click rows: cua-driver 383 against 388 ms, Peekaboo 657 against 674 ms.
- Focus checks on n21 at efh's counts: edited first 40/40, first 12/12, requests 44/44, text right every time, no key into the terminal.
- Tab and Shift-Tab (3 a cell): the whole loop both ways in the pane and the own window, the same stops as m20, nothing in the terminal.
