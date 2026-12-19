# nightly.yml notes (frozen: a new note is its own file in [`docs/ci/nightly-workflow-notes/`](nightly-workflow-notes/README.md))

Long comments moved out of `.github/workflows/nightly.yml` to keep it under GitHub's workflow file size limit
(tests/test_ci_workflow_file_size.py). Each note's line in the workflow reads `# Why: docs/ci/nightly-workflow-notes.md#note-N`.

## note-1

build-sign-notarize-nightly, the notarize step's timeout:

Main and RC wait at most 40m (usually a few minutes). Published nightly-next waits 20m: an Accepted build is stapled and published by this run, and one still in Apple's queue is handed to a later nightly-next run through the recovery artifact below, which publishes the newest Accepted build. Nightly-next runs one at a time, so a longer wait held every newer build behind one stalled submission (submission 5912557e stayed In Progress for over 90m on 2026-10-14). The step budget is far above the wait, so the DMG's pending state is always written before a timeout, and a slow DMG is handed off. Outside notary tests, the DMG that ships is a second DMG built around the app stapled from the first ticket, with its own submission and the same wait (CMUX_STAPLE_APP_IN_DMG); a slow second DMG is handed off the same way (the next run continues the accepted first one).

## note-2

refresh-test-compilation-cache, its runner matrix:

Match the admission job's runner and Xcode. The cache key carries the toolchain and the build paths, so a mismatch is a miss, not a wrong hit. Pull requests are what restore this seed, so track the runner the admission job picks for `pull_request`, not the merge-queue one. On the 6 vCPU macOS 26 pool, use its 12 vCPU sibling: same image and Xcode, no pull-request queue (see seed-derived-data.yml). Nightly seeds no macOS 15 pool: no nightly job runs on macOS 15.

## note-3

publish-nightly, the Chromium runtime pack and R2 upload:

The nightly-next track writes only its own bucket prefix with its own scoped token (release-next secrets), after the guard has checked every appcast enclosure and object key. It never receives CF_R2_* . Chromium on demand: the pack the app's pin names goes up before the appcast that offers the app. A recovered build from another run has no pack artifact here, so this fails and nothing is offered. A republished build follows its source (steps.source.outputs.cef), not the switch.

## note-4

build-sign-notarize-nightly, the job's timeout:

Sparkle delta generation runs after the full publication in a separate best-effort lane, so it cannot delay the first update users can install. A cx-f58x notary test waits up to 160 minutes for Apple (52c6c12d took over 90) because it has no recovery hand-off.

## note-5

republish-nightly-deltas, why it is its own job:

This job is separate from publish-nightly so the feed can advance first. On nightly-next its delta uploads are serialized in their own group, never publish-nightly's: GitHub replaces a group's pending job with a newly queued one, so a shared group let one run's deltas cancel another run's waiting publish. Its only feed write is a compare-and-swap on the bytes read (write-feed --same-build: only while the live feed serves this build), so a newer publish in between makes it a no-op. The classic and RC tracks replace release feeds with no compare-and-swap, so they keep publish-nightly's lock.

## note-6

build-nightly-app, the unsigned app upload's timeout and chunking:

A stalled upload once held the Mac 39 min (run 40460194731): 10 min, then one retry that replaces a partial upload. upload-artifact sends 8 MB blocks 5 at a time by default: the 413 MB app took 92-211 s (2-4.5 MB/s, a block every 3-17 s; runs 41430382728-41444184160) and the signers wait on this job's end. 32 at a time, as ci-macos.yml's product upload; same bytes.

## note-7

the signing jobs' Set up Node step:

Provide node/npm explicitly. The build/sign/notarize job can land on a self-hosted macOS runner (the iOS-CI minis match the same label) that has no npm on PATH, so `npm install --global create-dmg` failed with "npm: command not found" and turned nightly red. setup-node makes the job self-sufficient on any runner instead of assuming a preinstalled npm.

## note-8

the ranged artifact downloads on the signing Mac (`(parallel)` steps):

download-artifact reads an artifact's blob over one stream: 7m06s for the prepared app, 8m20s for publish-nightly's variants and 4m20s for the dSYMs (run 43300596948), 5m57s for the deltas job's DMG (run 43318988406), each while the job held the whole signing Mac. The `(parallel)` step reads it first through scripts/ci/download-run-artifact.py, in parallel ranges checked against the artifact's sha256 digest; the download-artifact step after it is the fallback. Each has its own timeout-minutes, so a range trickling under the stall bound cannot outlast the job, which would cancel it and skip the fallback (Codex review of #42332). The sign job takes the signing control's copy of the script first, because an unsigned resume builds an older tree. publish-nightly has actions: read so github.token can list the run's artifacts. The gh-based signing-inputs step keeps the job's timeout: its gh calls wait through rate limits (tests/test_gh_budget_wait.py).

## note-9

build-nightly-inputs (the job):

The web bundles and the third-party notices of a cmux-next nightly, built on Linux beside build-nightly-app instead of on its serial path (0.7 to 2.7 min each on the Mac). Neither needs macOS: the bundles are bun and node output, and the notices come from `cargo tree --target <apple triple>` and the Cargo.lock files. It starts with build-nightly-app, from the same resolved build commit, and uploads the bundles first: the Mac installs them right before xcodebuild, after its own checkout, helper starts and Chromium fetch. build-nightly-app takes each hand-off only when it matches its own checkout (nightly_inputs.py) and otherwise builds it itself, so it never waits on this job and a failure here costs only the time it would have saved. No secrets: it uploads two artifacts that the same run reads.

## note-10

build-nightly-app, Mark the kept Release DerivedData built (dedicated nightly-next builder):

cmux-next ships THIRD_PARTY_LICENSES.md for exactly what this nightly bundles: the daemon, app host and Cloud server come from this tree (pin-cmux-tui.sh tree mode), so the notices do too, with exact closures from `cargo tree`. build-nightly-inputs generates them on Linux beside this job; they are taken when generated at this commit, else generated here as before. The Release build copied the committed file; bundle-notices replaces that copy with this tree's. The sign job verifies the bundle against scripts/cmux-next/notices/bundle-map.json. The dedicated builder's next build may build on this DerivedData only after this one finished (nightly_build_state.py); a build that failed or was cancelled leaves it unmarked, so the next one starts clean.

## note-12

sign-release-notes (the job):

Keep one open issue per failed publication boundary. A stale channel tag leaves the assets, release metadata, and feeds available, so the incident must say that explicitly instead of claiming installs stopped updating. R114 changelog (cmux-next track only): signed release notes for the in-app changelog. The content-signing environment (main, feat-cmux-next, nightly-next) holds only the Ed25519 content key; this job never sees the Sparkle key or R2 credentials. publish-release-notes uploads the result with release-next's scoped R2 token after the appcasts are live. !cancelled(): an ordinary publication skips recover-nightly-next-notarization, and GitHub skips a job with no status check below any skipped job (cx-urd.28).

## note-13

build-nightly-app, Set up Bun (cmux-next web bundles):

The cmux-next web bundles (agent pane, pages, Activity, webviews app) are built from this commit's sources, never taken from a committed copy (cx-vn5). build-nightly-inputs builds them on Linux beside this job with the same --force build; they are installed here, right before the Release build, only when their source key is this checkout's (nightly_inputs.py). Otherwise, or when that job has not uploaded them yet, this step builds them as before: it never waits. Nothing earlier reads them: optchat-chief compiles in the committed inspector page (build-web-bundles.sh only checks that page in-tree).

## note-14

publish-nightly, Read the Dev ring switch live:

Last check before the first write to the release or the feed. On nightly-next, NIGHTLY_NEXT_WRITER read live must be mac or unset: none and linux stand down; anything else, empty or unreadable refuses. A recovered build is checked again against the live feed: it must contain NIGHTLY_LEGACY_REQUIRED_COMMITS and descend from the commit the NEXT feed serves. A refusal publishes nothing and is not a failure. NIGHTLY_NEXT_DEV_RING read live with the same token (vars.* is the run's start-time snapshot, and a re-run keeps it): scripts/ci/nightly_next_dev_ring.sh.

## note-15

nightly-next-one, Read whether the kept Zig package cache is complete / Install compilation dependencies:

The Mac keeps ~/.cache/zig between jobs. "Cache Zig packages" restored 647 MB over it in 69-81 s on every run (runs 43390156751, 43395323737), so the one job skips the restore once a source archive of the same key completed with that cache: "Build the cmux-next source archive" runs `zig build --fetch=all` for Ghostty and ghostty-next into it, and "Mark the kept Zig package cache complete" then writes the key (scripts/ci/nightly-steps/zig-cache-kept.sh). Skipping a restore removes no package; a package missing since then is seeded from our mirror by zig-fetch-all.sh, as on any cache miss. The one job's "Install compilation dependencies" (scripts/ci/nightly-steps/one-job-compile-deps.sh) installs ghostty-next's Zig only when "Install Zig" has not already published CMUX_VT_ZIG (20 s per run).

The restore is restore-only (actions/cache/restore). Its post-job save ran on every run whose Mac had no marker for the key: 169 MB at about 2 MB/s, 15-74 s after publication on the signer Mac (runs 47521795528, 47542281950, 47549413613), into the repository's 10 GB Actions cache (9.3 GB in use on 2026-12-05). The entry saved at 18:07Z was gone two hours later, and every restore in those runs missed both the key and the `zig-packages-` prefix, so no run read what the save wrote. A miss costs nothing: the source archive's zig-fetch-all.sh seeds the packages from our mirror (it seeded 0 of 0 there, all 82 already on the Mac).

## note-16

resolve-nightly-cmux-tui-client, Leave the build slot to a newer nightly-next push:

A loop retry (nightly_next_loop_retry) always leaves the slot when nightly-next moved past its commit: the newer push's run waits in the same group and builds the head (run 43395323737 waited 19 min behind retry 43395284047 of the older c31b2b678, dispatched 18 s before the push). It runs before any build job starts, so no started build is left. A push run leaves a moved head at once only with vars.NIGHTLY_NEXT_SUPERSEDE_SKIP == '1'.

Latest wins at the slot: a stale run reads nightly-next once, with no wait (2026-11-25, "no slot handoff waits": run 45562645699 sat 6.2 min polling), and leaves only if a newer commit is already promoted. A stale run is a loop retry (it rebuilds a commit that just failed) or a push run that sat 5 min or more in the group behind another build. Main's rolling rule counts a run in this step as no holder (LEAVE_SLOT_STEP in scripts/ci/nightly_next_rolling.py), so the finished build's tick or the 5-minute cron promotes the newest buildable commit, and this run leaves to it. If nothing is promoted in that time, it builds its own commit. A fresh push run never waits. Push run 43558081148 of a22a4eb1 (2026-11-14) waited 23 min behind another build, then built the old head beside 20 newer commits and failed. Its retry 43560964857 built a22a4eb1 again: 60.9 min from landing to the feed. tests/test_nightly_next_single_loop.py.

Latest wins at nightly-next-one's slot too (2026-11-14). With the one job on, resolve's check runs before the slot (nightly-next-one-push), and a push run P2(C) may then wait ~30 min there while D and E land; admitted, it built C. So nightly-next-one's first step after the whole-Mac claim, "Leave the push slot to a newer nightly-next push", runs the same script with IN_SLOT=1: a run that waited YIELD_STALE_MINUTES or more at the slot (since its resolve job ended), while feat-cmux-next has commits after its own, waits up to YIELD_MINUTES for the tick's promotion. Main's tick counts a run in that step as building nothing (nightly_next_rolling.LEAVE_ONE_STEP), so it promotes the newest buildable commit; that push's nightly-next-one queues behind this running one (no pending job is replaced), and this run leaves: it sets LEFT_SLOT=1 in the job's env, every later build and publish step has `!env.LEFT_SLOT` in its `if` (cleanup steps still run), the job ends green with output left=true, and published-build and attest-nightly-remote-daemon skip. Nothing is cancelled. A run admitted at once builds at once. tests/test_nightly_next_push_slot_at_build.py.

No wait at nightly-next-one's slot (2026-11-19). The signing Mac waited in that step for the tick's next pass: of 83.0 Mac-minutes held by 29 nightly-next runs that published no feed, 63.5 were in "Leave the push slot to a newer nightly-next push" (run 44014825385: 24.7 min, partly gh_budget_wait.sh's hour-long rate-limit wait). Leo: "if i wait for the nightly then i might as well just update to the thing". Now a stale run at the slot whose head has not moved asks main's tick at once (gh workflow run nightly-next-tick.yml, bounded, fail-open) and leaves with pending=true (output left_pending). wake-nightly-next-tick, on a nightly-only mini, then dispatches the loop's retry of that commit (scripts/ci/nightly-steps/slot-left-retry.sh) unless nightly-next already moved; the retry's resolve step leaves to the promotion, or builds the commit after YIELD_MINUTES, off the signing Mac. Main's tick counts that retry of its own head as no holder while a newer commit waits (nightly_next_rolling.retry_of). The loop's last retry (2) asks the tick and builds at once. Every gh call in the step is bounded (GH_CALL_SECONDS, 30 s) and never waits through a rate limit (GH_BUDGET_WAIT_MAX_SECONDS=0); an unanswered read keeps the slot and builds. tests/test_nightly_next_push_slot_at_build.py.

## note-17

nightly-next-one, Start the third-party notices / Finish the third-party notices:

The notices read no build output (git fetches of the pinned crates' sources, cargo tree): 95-134 s after the Release build in runs 43390156751 and 43395323737. The one job starts them after cargo is installed (scripts/ci/nightly-steps/app-third-party-notices.sh start), writing outside the checkout into the hand-off the notices step takes ($RUNNER_TEMP/nightly-inputs/notices, nightly_inputs.py install-notices), and joins them before that step. A failed background run packs no hand-off: the notices step then generates them itself, as before. tests/test_nightly_background_steps.py.

## note-18

nightly-next-one (the job):

nightly-next on one Mac, end to end (Leo, 2026-11-12: "Why isn't it just like the single machine does the thing end to end?"). With vars.NIGHTLY_NEXT_ONE_JOB unset or set to on, decide sets one_job and the split jobs skip. Setting it to off selects the split path. The one job compiles warm, prepares, signs, notarizes, verifies and writes the feed in one workspace, with the split jobs' own steps (YAML aliases, or a copy where the one job differs: note-15) and no artifact between them. tests/test_nightly_next_one_job.py.

## note-19

The workflow-level concurrency group and nightly-next's push slot:

Each lane has its own group and a newer run replaces only a pending one; an in-flight nightly always finishes. nightly-next has its own group: sharing main's (#18150) let every main push replace the pending nightly-next run (run 37579667979), so it starved. Scheduled and manual cache seeds use different groups, so a tick never cancels a manual refresh. A nightly-next push shares one group (nightly-build-nightly-next-push): one run builds and the newest pushed head waits, and GitHub replaces a waiting run (never a started one) with a newer push, so only the newest head is built and signed. Leo, 2026-11-05, when 25 run-scoped nightlies queued behind the one signer: "why do multiple merges even build the nightlies anyway?". Other nightly-next runs (dispatches) stay run-scoped, except the loop's own retry of a failed run (nightly_next_loop_retry), which takes the push group's pending place like a push; the release/feed writers keep their own groups below. A loop run holds the group through publish and the GitHub release (the next run's decide reads its body and tag), then dispatch-published-in sends the deltas, notes, reel and PR comments to a run-scoped run (nightly_next_post_publish). Holding the group through that whole tail made the newest head wait about 79 min per cycle: 172 of 198 push runs were replaced while pending in 26 h (2026-11-07). With the one job on (vars.NIGHTLY_NEXT_ONE_JOB), the push slot is nightly-next-one's own group (nightly-next-one-push) and the run is run-scoped here: the GitHub release, dSYMs and the dispatch after the feed held this group 5-10 min more, and the next landing waited 22.1 and 23.9 min from landing to run created (holders 43581845419 and 43605506661). The next run's notes start from the live feed's published source, which nightly-next-one writes (publish-prepare-release-notes.sh), not from that tail's release body.

The push slot at nightly-next-one (2026-11-14). With the one job on (vars.NIGHTLY_NEXT_ONE_JOB), a push run and the loop's retry are run-scoped at the workflow level, and nightly-next-one takes its own group, nightly-next-one-push (cancel-in-progress false): one loop run builds and publishes at a time and the newest waits. The workflow-level push group held a loop run through its whole post-feed tail (published-build, keep-published-dsyms, publish-nightly-next-github, dispatch-published-in), 5-10 min after the feed write, and the next landing waited behind it: holder 43581845419 (feed 10:09:17Z, ended 10:19:08Z) delayed 43584856901, holder 43605506661 (feed 14:57:49Z, ended 15:02:43Z) delayed 43608103300, 22.1 and 23.9 min from landing to run created. With the one job off the split jobs keep the workflow-level push group, as before, and so do they with it on while vars.NIGHTLY_NEXT_SUBMISSIONS_PAUSED or vars.NIGHTLY_NEXT_NOTARY_PAUSED is 1: decide then leaves one_job false and builds the split jobs, which nightly-next-one-push does not serialize. The group reads exactly the variables decide's one_job reads (tests/test_nightly_next_push_slot_at_build.py reads oneJob from decide's script).

Nothing is cancelled: GitHub replaces only a pending job of the group, and main's tick promotes nothing while a loop run's nightly-next-one is queued, pending or building, or while a loop run with no job yet is pending (nightly_next_feed_watch.run_holds_group on main), so at most one loop run ever waits at the slot. Its tail holds nothing. wake-nightly-next-tick asks main's tick as soon as nightly-next-one ends, since the tick's workflow_run trigger fires only when the whole run ends.

The next run's decide can now read the release body and tag before the previous run's tail rewrote them, so the notes and PR-comment span start from the live feed's newest cmux:sourceCommit instead (publish-prepare-release-notes.sh, nightly_version.py published-source): nightly-next-one writes the feed before it ends, and the feed's compare-and-swap only moves to a descendant source. nightly-next-one outputs that commit as published_sha, which the published-build record prefers over decide's. tests/test_nightly_next_push_slot_at_build.py.

## note-20

build-nightly-app, Checkout build ref (warm nightly-next builder):

A kept workspace: fetch only new objects (actions/checkout's depth-1 fetch resent the tree, 118 s in run 39440747033) and keep the three Rust target dirs.

actions/checkout's own URL, no .git: on a mismatch a later checkout on this slot deletes the workspace.

A slot whose git store was deleted fetched all of history from GitHub (jobs 132417366047, 132487716521: about 2.6 GiB in 267 s and 278 s); glaeda's job-completed hook linked it to the mini's mirror only after the job. Borrow a healthy mirror here, before the fetch, so it sends only what the mirror lacks. The checks and the record are glaeda's (mirror_identity, same_mirror in scripts/glaeda-cmux-runner-hook): the record comes first, since a slot that lists the mirror without one is wiped at job-started; no birth time (it then matches on the inode, and job-completed adds it).

The negotiation tells the server what the workspace has only through refs; a detached HEAD alone makes it send the whole tree.

Each try has its own limit and git's low-speed abort, and a failed try's partial pack and locks are removed before the next (scripts/ci/git_fetch_retry.py). Run 40466772597 hung here for 62 min, then died with "early EOF". Measured on owned minis (25 runs, 2026-10-26/27): 0-6 s warm, 194 s at most cold, so 600 s per try, 3 tries. The kept clone holds an earlier build, so the helper comes from the workflow commit, into RUNNER_TEMP where the checkout and clean below cannot remove it: from the local objects, else raw.githubusercontent.com (bounded), else the clone's own copy.

No helper: one try, with git's own low-speed abort, so a stall still ends in about a minute.

One runner can have the builder and the signing label, so the signer or a deltas job may have left this clone sparse; checkout and reset then keep its files out of the tree (run 42833135477: "Select Xcode", .xcode-version missing). Take the setting out of both config files (a full actions/checkout leaves .git/config's `true` in force) and the skip-worktree bits out of the index. Not `git sparse-checkout disable`: it first writes the old tree.

Go writes its module cache read-only; a clone whose acpmux build ran before tailnet-go.sh set -modcacherw still has one, and git clean cannot remove it (run 42940891027: "failed to remove .build/go-path/pkg/mod/...: Permission denied").

A hosted runner starts with clean submodules; drop what earlier runs left.

Each fetch adds a pack and gc.auto is off: fold them past 40.

## note-21

publish-nightly-next-github (the job):

cmux NEXT's GitHub release copy, after the feed went live from R2 (publish-nightly), in one job nothing waits on. It uploads the build's immutable assets first: no concurrency group, so no run's uploads are ever replaced, and they may wait out GitHub's rate limits as long as they need. Then, only while this build is the live feed's newest, it writes the release's mutable state: the rolling DMG name, the feed copy, the body with the cmux-published-sha marker and the nightly-next tag. Each of those writes runs still-newest just before it writes, inside the release names lease (one writer at a time across runs: on nightly-next it runs in the loop run, and in run-scoped manual runs that may overlap it), so no older build moves them back. It stays in the loop run, holding the push group: the next run's decide reads the body and tag (published_sha), so the dispatched tail (cross_run) never runs it. They were a job of their own until run 42018687632: its second whole-Mac claim, set-up and variant download let the deltas job take cmux15 first, and the names moved 40 min after the feed. It holds the release App key, so it runs on an ephemeral GitHub-hosted VM in release-next, as publish-release-notes already does with the same key, never on a mini a pull request job can reach. Leo, 2026-11-08, on moving it off the signer: "no. if this is still a good idea, we can still do it." (the override of Lawrence's owned-minis rule for this one job, tests/test_nightly_owned_minis_only.HOSTED_LOOP_JOBS). On cmux15 it held the whole signing Mac 289-406 s a build after queueing 79-412 s behind keep-published-dsyms (runs 42547726872, 42552327203, 42555458535, 42563930397); hosted it starts beside keep-published-dsyms.

## note-22

published-build and the PR comments:

Each PR in this nightly-next build gets a "Shipped in" line, in one comment that release.yml also writes for stable releases (scripts/ci/published_in_comments.py). The span is the one the release body's "PRs in this build" list uses (the previous published commit to this build's), first-parent, so main's PRs arriving through a sync merge are not claimed. No secrets; a comment failure never fails the nightly. The published build that the jobs after the feed describe (scripts/ci/nightly_published_build.py). It runs in the run that published, passing that run's own jobs through, and in a dispatched tail run (nightly_next_post_publish), reading the checked source run's record (cross_run). run_tail says where the rest of the tail (deltas, notes, reel, PR comments) runs: false only in a nightly-next loop run (a push or the loop's retry), which keeps the GitHub release and dSYMs and then dispatches the rest (dispatch-published-in), so the push group's newest head starts once the release is written (Leo, 2026-11-06: "when it finishes, it starts another one, like the latest one at that present moment"). Main, RC and run-scoped manual nightly-next runs hold no push group and keep the whole tail in-run.


## note-23

build-nightly-ghostty-cli-helper's runner:

The helper builds with the Zig the Ghostty submodule pins (0.16.0) and links against the macOS 26 SDK: the universal build and its lipo check pass on an owned macOS 26 mini (Xcode 26.6, SDK 26.5). The old Zig 0.15.2 link failure that pinned this job to macOS 15 is gone. Zig on Linux has no macOS SDK. The all-nightly reservation admits fresh and reused helpers; otherwise only a reused helper (resolve-nightly-ghostty-cli-helper) leaves this job on Linux, for the source archive. A fresh helper takes an owned pool (main's trusted pool on attempt 1 of a push or schedule; nightly-next: pick-nightly-build-runner's `helper` pick made for this attempt, an idle owned Mac but never the dedicated builder, else its moving Blacksmith label); a re-run of failed jobs keeps the older pick and takes Blacksmith macOS 26, so a rescue re-run leaves a busy mini. Not CI_NIGHTLY_NEXT_BUILD_RUNNER: it holds every attempt on its label, and a trusted NEXT runner admits only build-nightly-app. Never a hosted Mac past the fork branch, never macOS 15. glaeda sizes it light at its measured cores.

## note-24

retry-nightly-next, the loop's retry:

The nightly-next loop's retry (Leo, 2026-11-06: one nightly at a time, the newest head next; a failed run is retried at the newest commit, not at its own). When this run built and failed to publish, and nightly-next still points at its commit, it asks for one more run of the push group: GitHub keeps that group's one pending place for the newest arrival, so a push that lands meanwhile takes it instead and nothing waits beside the loop. The retry builds again from scratch: a dispatch runs at the head when it is dispatched, so a push that lands between the check and the dispatch (and loses its pending place to the retry) is still the commit the retry builds; resuming this run's unsigned app would publish the older commit for it. At most two retries in a row. When feat-cmux-next has moved past the failed commit, there is no retry of it: the job asks main's tick to promote the newest buildable commit instead, whose push run builds it (run 45589863477 retried 92c8d92d9, whose source the tip had already fixed, while 6c8931ce2 waited). Only a failed commit that is still the tip, likely a flake, is retried as itself.

## note-25

keep-published-dsyms:

A published nightly-next build's dSYMs, kept on R2. Nothing needs it and it continues on error, so it never delays a publication. The dSYMs come from the run that compiled the published binary (its build number is that run's id and attempt). A rerun repairs a missing object; an existing one (exit 75 from --write-once) counts as kept. A loop run keeps it in the run that published, as the GitHub release. It runs on the dedicated one-job nightly JIT VM, so artifact download and R2 upload do not claim or occupy the signing Mac.

## note-26

nightly-next-one, Ask main's nightly-next tick at notarization (and the job's actions: write):

The next run sets up while this one notarizes and publishes. Push runs 43634178843, 43642011551 and 43644053566 waited 19.6-26.8 min from landing to run created while the previous nightly-next-one held nightly-next-one-push, then 4.7 min more after it ended (21:38:45 to 21:43:25) for wake-nightly-next-tick, the tick, the promotion, runner-preflight, decide and resolve-nightly-cmux-tui-client. This step asks main's tick right before the notarize step. Main's rolling rule (nightly_next_rolling.FINISH_STEPS, finishing) counts a run from this step on as finishing while it is the only open loop run, and promotes ONE run: its set-up runs now, and its nightly-next-one waits pending on nightly-next-one-push until this job ends. Once that run is open the holder holds again, so no second promotion replaces the pending job (nothing is cancelled), and the feed watch's starvation guard still counts this run as building (run_holds_group is unchanged). wake-nightly-next-tick still asks at the end, for a landing that came later.

github.token, as wake-nightly-next-tick's (the release App holds no actions permission), so the job needs actions: write. The ask never waits through a rate limit (GH_BUDGET_WAIT_MAX_SECONDS 0, `timeout 60`) and continues on error: a missed ask costs at most the tick's 5-minute cron, never the notarization.

The post-feed uploads (variant artifacts, DMG digests, SSH daemon assets, source archive, dSYMs) and the cleanup (Rust target bound, helper stop, keychain, wipe) stay in this job: the next nightly-next-one reuses this kept workspace (final-dmg/, tested/, remote-daemon-assets/, build-universal's dSYMs), this Mac's build.keychain and its Rust target dirs, so a job after the slot would upload, delete or prune what the next build writes, and on the same whole-Mac claim it would only queue behind it. tests/test_nightly_next_push_slot_at_build.py.

## note-27

Retired (2026-11-23): dispatch-nightly-next-sign and the sign stage it dispatched were deleted once nightly-next-one built, signed and published every nightly-next push in one job (plans/nightly-one-job.md).

## note-28

sentry-dsyms-nightly:

nightly-next's dSYMs to Sentry, off the build's path (Sentry held it 10.8 and 19.7 min in runs 41471126151, 41466468306). Nothing needs it; it continues on error. It runs with the rest of the tail (run_tail: on nightly-next the dispatched tail run), outside the push group: in the loop run it held the push group until its hosted queue (39 min for the oldest job on 2026-11-08) and its upload were done, and in a pipelined push run (decide's pipeline) it held the group after dispatch-nightly-next-sign. It stays on GitHub-hosted Ubuntu (test_nightly_owned_minis_only.HOSTED_TAIL_JOBS): the Sentry token keeps it off the nightly mini's shared light runners, and on the trusted signing runner its 11-20 min upload would hold the whole Mac while the next run builds and signs there. The dSYMs come from the run that compiled the published binary, as keep-published-dsyms finds them.

## note-30

refresh-test-compilation-cache (the scheduled cold DerivedData seeder):

This seeder runs on our nightly-only minis, never Blacksmith (a fork on hosted macos-26). The schedule skips this seeder while owned pools serve pull requests (CI_PR_POOL_OWNED is 1): admission then runs on owned minis that keep their own DerivedData, and seed-derived-data.yml still seeds the Blacksmith admission pools on main pushes that change app-host build inputs. Those incremental chains then get no six-hourly cold reset; a seed_only dispatch still writes one on demand. Writes the cold DerivedData seed that ci-macos.yml compile admission adopts. It no longer restores, bounds or saves the Debug compilation cache: admission stopped restoring it (the app target missed on every file; see tests/test_ci_test_compilation_cache_seed.sh), so nothing read it. The build's CAS stays local to the run. Scheduled, not per push: a build per merge would take macOS slots from the pull request queue.


## note-29

runner-preflight:

Fails the run in minutes when a label its jobs would wait on has no online runner, instead of every job sitting queued for hours (2026-11-10: CI_NIGHTLY_MINI named cmux-lawrence-2-light, whose runners went offline at 00:45Z; the nightly sat queued for 3+ h). It takes decide's own route, so it never waits longer than decide would, and in one-mini mode it stays on vars.CI_NIGHTLY_MINI with the rest of the run (never split across Macs); there a dead mini holds it like every other job. It was on GitHub-hosted Ubuntu until 2026-11-18, when the org-wide hosted queue held it 1h25m+ (run 44207617943) and with it every nightly, while the nightly Macs were idle. It holds no secret and reads only vars.CI_RUNNER_STATE (scripts/ci/nightly_runner_preflight.py). It never cancels anything; an unreadable or stale census lets the run go on. A failure files the nightly's failure incident with the job's token (report-nightly-failure never runs then). hq docs/handbook/runner-var-points-at-dead-host.md.

## note-31

nightly-next-one builds the nearest deltas after the feed write (2026-11-21):

The build's Sparkle deltas used to be built before the feed was written (appcast-with-nearest-deltas.sh, hq#13299): in run 44904268153 (job 136847063748) that step ran 12:51:31-12:55:56 and the feed was written at 12:59:50Z, 56 s of it downloading three earlier DMGs from R2 and 203 s of it BinaryDelta, so landing-to-feed carried 4.3 min for bytes that only help a Mac one build behind. Now, with the one job on, "Generate Sparkle appcasts (nightly)" writes the item full-only (NIGHTLY_NEXT_DELTAS_AFTER_FEED) and the feed goes out; the steps at the end of nightly-next-one then build the deltas (`appcast-with-nearest-deltas.sh after-feed`), upload them to R2 and give the live item its deltas through republish-deltas-upload-next-appcasts.sh, the tail's own revise: nightly_next_delta_check.py merge adds the enclosures to the live item's bytes, prune drops any R2 does not serve, and `write-feed --same-build` is the compare-and-swap (written only while the live feed still serves this build, If-Match on the bytes read). Before any of it, `nightly_next_delta_check.py newest` stops at once when a newer build is already live. hq#13299 is still met: the deltas follow the feed within the same job, about 4 min later, not 60-100 min later in a dispatched tail that a newer build (every ~30 min) had replaced; the tail still adds only the ~1 and ~3 day bases (NIGHTLY_DELTAS_NEAREST_SHIPPED), and the detector after nightly-next-one still reads the feed back.

The keyless prebuild (#49063: `appcast-with-nearest-deltas.sh prebuild`, started by one-job.sh deltas-start beside the verify steps, the launch smoke and the size budget) stays, but no longer holds the feed. With the prebuild alone, run 44921450626 (job 136898714760) still waited 95 s for it ("Wait for the nearest deltas and the notes fetch", 16:18:05-16:19:40Z) and spent 26 s signing before the feed. Now that wait (one-job.sh deltas-join, given the same NIGHTLY_NEXT_DELTAS_AFTER_FEED) waits for the release notes' git fetch only, which the release notes step before the feed reads; a prebuild that has not finished by then is stopped, since no process of the job may live on into the secrets (refuse_stray_processes.py). The post-feed delta build signs the prebuild's bases and deltas when its `done` names this build and DMG, and otherwise fetches (from the kept DMGs below) and builds them itself. The prebuild reads its bases from the same kept DMGs, so it more often finishes in time.

Every failure after the feed only warns (continue-on-error on each step): a delta is never worth failing a published build, and a Mac whose build has none downloads the full DMG. The cost moves to the end of the job, so the push slot (note-19) is held about 4 min longer after the feed than before; what shrank is landing-to-feed. The Sparkle signing key meets these steps after the publication secrets, so a third stray-process check ("Refuse stray processes before secrets (deltas)") precedes them and the delta build only runs when it passed; nothing from the bundle runs in them (tests/test_nightly_next_one_job.py).

The base DMGs stay on the signer: the kept workspace built the earlier builds, so after each feed write the final DMG is copied to $HOME/.cmux-nightly-next-dmg-cache (the newest 4 builds; nightly_next_previous_dmgs.py --save) and the next build uses a cached copy instead of the R2 download when its size equals the Content-Length R2 serves for that build's DMG (one HEAD request); a copy that disagrees is deleted and downloaded. The size check, not a hash, is the verification: the copy is the exact file the same job uploaded, and R2 stores a build's DMG write-once.

## note-32

nightly-next-one, Upload nightly variant artifacts (2026-11-21):

The upload runs after the feed is written, but it still holds nightly-next-one-push and the whole signing Mac, so every second of it delays the next landing's build. In run 44904268153 (job 136847063748) it uploaded 571,388,812 bytes in 283 s (12:59:52 to 13:04:35Z) while run 44906071087 waited at the slot and then left it, publishing nothing. Two of the six files were the same DMG: the immutable `<prefix>-arm64-<build>.dmg` and the rolling `<prefix>-arm64.dmg`, a copy of it. No reader of this artifact uses the rolling copy. build-nightly-deltas and generate-nightly-deltas read the immutable name and the appcast. publish-nightly-next-github checks the immutable DMG against the tested digest and makes the rolling name itself (`cp`, github-names-publish-rolling-name.sh). republish-verified-nightly.py, the one reader that requires both names, takes the variant only from build-sign-notarize-nightly (its ARTIFACTS producers), never from this job. So this job leaves out the rolling copy, about 243 MB, about half the upload. The split jobs' upload (build-sign-notarize-nightly) is unchanged.

## note-33

Both cmux15 and ultra1 carry `glaeda-trusted-next-signing` on multiple runners. A single `nightly-next-one-push` group serialized both Macs; removing it without pinning the runner could send both builds to the same Mac and leave the other idle.

For a push or loop retry, `pick-nightly-next-signer` reads the runner census and active jobs. It chooses a free signer with no queued build, preferring cmux15 on a tie. If both are busy, it prefers a signer finishing its current work. `nightly-next-one` takes `nightly-next-one-push-<host>` with `cancel-in-progress: false`. Its runner pin requires both the literal signing label and that runner’s label. A failed or stale pick falls back to cmux15’s group and the signing label alone, not a guaranteed cmux15 pin. One-slot and explicit one-mini mode skip the pick and keep the legacy `nightly-next-one-push` group, so a finishing build and its queued successor cannot overlap. Non-loop dispatches keep their run-specific groups.

Main’s rolling rule defaults to one slot. Enable `NIGHTLY_NEXT_SLOTS=2` only after both changes land and existing legacy-group builds drain; likewise drain the per-host groups when switching back to one. The Macs share a publication lease: under that lease the publisher rechecks the live feed, and the conditional feed write compares build number and source ancestry before replacing it. Finishing late cannot roll the authoritative appcast back. The release mirror has its own lease and can lag the feed; the two are not an atomic write.

The pick accepts a census up to 50 min old (CENSUS_MAX_AGE_SECONDS), not the pool's 5 min: vars are read when the run starts and the pick runs after resolve (~13 min), so on 2026-11-22 runs 44990363506, 44992267457 and 44993740115 read censuses 30, 36 and 23 min old, every pick fell back to the label alone in nightly-next-one-push-cmux15, and the second build waited for the first (run 44992267457 waited 6 min at the slot, left it, and its retry fed 8ff8e496 56 min after landing). Who holds each host still comes from the live jobs listing.


A fresh manual NEXT publish uses the same source reservation as pushes and loop retries.
It reserves the resolved SHA after packaging the unsigned app, then holds it through
split signing and publication. A failed-job rerun reacquires for its current attempt
and checks the required public appcasts before signing. The `force` dispatch input
allows rebuilding a source the appcasts already carry. The `ManualSourceAdmission`
tests in `tests/test_nightly_trusted_routing.py` exercise the route and the rerun.

## note-34

Above `run-name: >-` in `.github/workflows/nightly.yml`.

A promotion request's title names its commit, so the promote guard can find
requests GitHub cancelled in its queue (REQUEST_TITLE in
scripts/ci/promote-nightly-next.mjs). An unsigned resume's title names the run
and attempt it resumes, so main's feed watch counts its resumes of each failed
run (scripts/ci/nightly_next_unsigned_resume.py on main dispatches nothing
until this title is here).
Every other run keeps the default title.
Unsigned-resume titles stay anchored.

## note-35

Above `NIGHTLY_NEXT_BROWSER_DATA_IMPORT: full` in `.github/workflows/nightly.yml`.

cx-f58x: Apple held the browser-data import (status 7000, 2026-10-09) and
accepted it again in run 42176643049 (notary_test_import_part=full,
2026-11-06), so `full` builds the import into every nightly-next build.
`compiled-out` is the switch back: every nightly-next build then compiles
the import out (CMUX_NO_PASSWORD_IMPORT, CMUX_NO_BROWSER_DATA_IMPORT, empty
browser-sources.json), proves it, and may notarize and publish even with
NIGHTLY_NEXT_NOTARY_PAUSED=1. With the import in, the pause still stops a
build before notarization, so a build with the import is never published
while the pause is set.

## note-36

Above `- &select-xcode-sdk` in `.github/workflows/nightly.yml`.

One macOS SDK for the whole job: the SDK of the Xcode "Select Xcode" chose. A tool that runs cc
or c++ with no SDK (a cargo build script, npm's node-gyp) otherwise takes xcrun's default SDK. On
a macOS 27 Mac with Command Line Tools 27 that is MacOSX27.0.sdk, which the Xcode 26.6 linker
cannot read ("unknown architecture arm64e.x1-macos", runs 42775849251 and 42804411758). The
script is here, not in a file: an unsigned resume runs this workflow on an older build tree. Zig:
scripts/build-ghostty-cli-helper.sh removes SDKROOT for its own zig build. The step runs
right after the Xcode selection, with its `if:`; tests/test_nightly_job_sdkroot.py runs it.

## note-37

Above `pick-nightly-build-runner:` in `.github/workflows/nightly.yml`.

The route for build-nightly-app on nightly-next, read right before it queues
(scripts/ci/nightly_build_runner.py): `owned`, the owned label while one of its
runners is idle now. The build takes `owned` when set by a pick made for its own
attempt (`attempt`): a push, a dispatch, or a re-run that ran this job again.
Anything else (a failed-jobs re-run that kept an earlier attempt's pick, a failed
pick) takes the plain nightly-only pool, never the label that refused it and never
Blacksmith (nightlies never use Blacksmith, Lawrence 2026-10-30). The picker's
`blacksmith` output is no longer read by any nightly job.

## note-38

Above `if: "!cancelled() && needs.decide.result == 'success' && needs.resolve-nightly-c` in `.github/workflows/nightly.yml`.

pick-nightly-build-runner is continue-on-error, and its pre-job hook can wait out its 13-minute
timeout while a signing job holds the mini it landed on. A timed-out job ends `cancelled`, and an `if`
with no status function (an implicit success() over every ancestor) then skipped this job and lost the
started build (runs 43129045111, 43138638076 on 2026-11-12). So this job and the jobs below it start
with !cancelled() and their own needs' success, and the pick's empty outputs fall back to the plain pool
(tests/test_nightly_delivery_concurrency.py::test_a_tolerated_need_never_skips_its_dependents).

## note-39

Above `check-nightly-webviews:` in `.github/workflows/nightly.yml`.

No nightly from a tree whose webview checks are red (2026-11-02: #32056's TS2448 in SessionInfo.tsx broke every
agent pane and was published). The pieces of webviews' `bun run check` that gate feat-cmux-next pushes
(scripts/ci/fast_gate_webviews_checks.py, the type check included; style guards stay warn-only there, Leo
2026-10-19) on the exact build commit, beside the app build: about 1-2 minutes against a build of tens, so off
the critical path. publish-nightly's final gate refuses a build without it green (nightly_publish_guard.py).

## note-40

Above `- &prove-the-browser-data-import` in `.github/workflows/nightly.yml`.

The cx-f58x browser-data scan (browser-data-proof-start.sh) normally runs in
build-nightly-app, beside the unsigned-app upload, on the same bundle this job
restores; it runs here only when that job did not prove this app (an unsigned
resume, or a build_sha without the step). It scans file contents, so the strip
before transfer does not hide anything from it, and it covers what
build-nightly-app adds after the compile (cmux-symbols.bin). The password-reader proof reads symbols with nm, which the
strip removes, so it stays right after the compile in build-nightly-app.

## note-42

Above `runs-on: ${{ github.repository_owner != 'manaflow-ai' && 'macos-26' || vars.CI_N` in `.github/workflows/nightly.yml`.

Secret-bearing signing and notarization stay on the trusted Blacksmith
macOS pool; credentials remain in this protected environment and never
move through an artifact or worker disk.
The signer's label is a literal in every signing route: a stale or drifted repository variable must not
choose where signing secrets go (test_nightly_signing_on_cmux15.test_no_signing_job_ever_resolves_to_a_shared_label).
The pick comes first on every event: it names only runners that carry exactly that label (signing_runner.py
signer_only), and the literal is the fallback when it picked none.

## note-43

Above `verify-recovered-nightly-next:` in `.github/workflows/nightly.yml`.

No environment and no secrets: verifies the DMG that
recover-nightly-next-notarization continued and stapled with static checks
deferred, and records the tested bytes; publish-nightly publishes a
recovered build only when this job passed, and only those bytes.
It takes the build pick's owned Mac (no signing key), never the recovery's signer pin (sign_owned): glaeda admits only the signing jobs
on a signing mini and refused this one ("untrusted: NEXT nightly needs its exact nightly.yml signing job"),
so every build whose notarization outlasted its 20 minutes was notarized and never published (run 43224144950).

## note-44

Above `republish-nightly-next:` in `.github/workflows/nightly.yml`.

nightly_next_republish_run: no secrets and no build. Fetches that completed nightly-next push run's
verified build (scripts/ci/republish-verified-nightly.py: its signing and both verify jobs passed in
the attempt, every artifact from its producer with GitHub's digest, every DMG one its verify job
tested) and hands it over in the recovered layout. publish-nightly publishes it as a recovered build
with this run's workflow and .publish-tooling, so a publication fix needs no rebuild (run 41815641855).

## note-45

Above `- *checkout-publication-tooling-a` in `.github/workflows/nightly.yml`.

The steps below pass this workflow's arguments, so the publication
tooling must come from the workflow's own commit, not from the
published build's checkout. A recovered build can be days older: run
38855116561 recovered 0664bd9847b5, whose nightly_version.py predates
--already-published-ok (#20986), and the recheck failed. Scripts that
read the build's own source tree still run from the publish ref:
verify_remote_daemon_release.py, fetch-release-notes-span.sh,
release-notes.py, check_ghostty_vt_notices.py, ghostty_source_archive.py.

## note-46

Above `- name: Take the recovered build's source archive` in `.github/workflows/nightly.yml`.

Gated by vars.CMUX_NEXT_PUBLISH_SOURCE_ARCHIVE (the coordinator sets it), through
publish-nightly's source_archive, which is also false for a republished build whose
source made no archive (republish-verified-nightly.py).
Tags the build commit cmux-next-src-<11 characters> and attaches
cmux-next-source-<build>.tar.gz to the nightly-next release. The prune
step removes it only together with the app assets of <build>, whose
source offer names it (prune_nightly_release_assets.py), never by age.
A recovered build carries its source archive in the recovered variant.

## note-47

Above `runs-on: ${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || githu` in `.github/workflows/nightly.yml`.

nightly-next: the trusted signing runner and the whole Mac (glaeda SIGNING_JOBS), right after
generate-nightly-deltas held it: at most 1.3 minutes more. Other tracks stay GitHub-hosted: their release
uploads may wait out the rate limit for up to 6 h, which must not hold the signing Mac.
The tail is a workflow_dispatch of nightly.yml on nightly-next; the signing runner's hook admits a SIGNING_JOBS
job on that exact dispatch as on a push (its ONE_MINI_NIGHTLY rule), so this job is not refused at its claim gate.

## note-48

Above `- name: Build nightly app (Release)` in `.github/workflows/nightly.yml`.

Bounded here, not on the anchor (build-nightly-app keeps its own job timeout for a cold compile):
this job's bound is 300 min for the notary and publish-lease waits, so a stalled compile held the push slot and
the next nightly for hours. Run 43673773157's build on ultra1 ran 80+ min against the 6-19 min one-job builds on
cmux15 and ultra1's 7.8 min p50 (hq build-fleet/mini-fleet.json _sizing). 60 min is two cold builds (the script
retries once on a cache failure); past it the step fails, the job ends red and the loop retry builds again.

## note-49

Above `dispatch-published-in:` in `.github/workflows/nightly.yml`.

A loop run's tail after the GitHub release runs in a dispatched run of this workflow
(nightly_next_post_publish), so the push group's next run starts as soon as the release's names, body and
tag are written. The dispatched run is run-scoped: nothing replaces it, and its published-build reads the
record only from this run's artifact, after checking this run through the API. A failed dispatch fails
this job, which report-nightly-failure lists. The record's push_clean counts the GitHub release too.

## note-50

Above `runs-on: ${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || 'cmux` in `.github/workflows/nightly.yml`.

The content-signing key remains scoped to this protected environment. A one-job JIT VM on purpose, in the tail
only (run_tail), so its queue never holds the push group (test_nightly_owned_minis_only.HOSTED_TAIL_JOBS):
the key keeps it off the nightly mini's shared light runners, its span fetch waits through API rate limits
(70 min), which on the trusted signing runner would hold the whole Mac while the next run signs, and
release-notes.py's `openssl pkeyutl -rawin` needs OpenSSL 3, which macOS's LibreSSL is not.

## note-51

Above `early-nightly-webviews:` in `.github/workflows/nightly.yml`.

In one-job mode the webview checks used to run only on the signing Mac, after the Release build, so a
webview red cost a whole signer slot (~12 min) and retry-nightly-next then rebuilt the same commit up to
twice more (cmuxterm-hq#19108: 13 of 23 reds over 24 h, 46 runs and 28.4 h of the week's red-after-red
on one commit). This job runs the same `fast_gate_webviews_checks.py` on decide's head_sha alongside
resolve (~4.5 min), so it adds no time to a green run. nightly-next-one skips only when resolve's
build_sha equals the red sha; the Mac's own check stays the publish guard's input. retry-nightly-next
skips a webview red (early on the built commit, or the Mac's `webview_red`), which is deterministic, and
waits for a new commit instead. Route: check-nightly-webviews' Linux pool, cmux-linux (a fork: ubuntu-24.04).
Both jobs run Bun, Node and Python and hold no secret, so neither needs a Mac: ci-web.yml runs the same script on
Linux for every webviews push. On the nightly-only Mac they held it 2-5 min per nightly run. Leo, 2026-11-26: "How
about freeing up the Mac's from doing things that don't need Mac's asap?"

## note-53

Leo, 2026-11-25 (ask-0275618397): "after one nightly is done, they got to go to the next nightly and the next
nightly ... Just keep the train going like 24/7, constantly." Measured on 11-25 (runs 45670426505, 45680718388,
45631022085): nightly-next-one held its signing Mac 27-43 min, of which notarization was 4.5-5.6 min and the work
after the feed was 8-14 min, mostly the nearest deltas (266-337 s) and the bundle size report (85-101 s). Only two
Macs sign (cmux15, ultra1), so that tail spaces the train. When nightly-next has already moved past the build's
commit, a newer push is waiting and replaces this item within one build, so after the feed is written
`newer-push-waiting.sh` sets NEWER_PUSH_WAITING and both skip: the live item stays full-only until the next one,
and the Mac goes to the next build 6-7 min sooner. The dSYMs, variant artifacts and cleanup still run (later jobs
and the next build's warm workspace need them). The live ref check follows the required uploads so it sees a
push that arrived while they were running. Git protocol v2 limits the advertisement to branches. A ref read that
fails keeps the tail. The order and Git query are covered by
`test_a_newer_push_takes_the_mac_after_the_feed` and `test_newer_push_waiting_reads_the_moved_ref`.

## note-52

Above `check-nightly-app-store-shelf:` in `.github/workflows/nightly.yml`.

No nightly whose App Store shelf is broken (Leo, 2026-11-16: "if i click install it means it works"). The
App Store shelf workflow (`app-store-shelf.yml`) ran only on pull requests and pushes that touch the shelf's
paths, and nothing read it before a publish: a tree whose shelf was red could still reach the feed
(feat-cmux-next's shelf runs failed 2026-11-23 19:39-20:02Z). This job runs the same
`scripts/ci/app-store-shelf-check.sh` on the exact build commit, beside the build in both modes: about
14-26 min on Linux against a build, sign and notarize of tens of minutes, so it adds no time to a green run.
A red shelf no longer holds a publish (Leo, 2026-11-25: "we need to make sure we can just have stuff be ok"): a
NIGHTLY blocks on four things (compiles, signed and notarized, launch smoke, update from the previous NIGHTLY).
`report-nightly-shelf-red` opens or updates "NIGHTLY App Store shelf is red". Webview checks: stale part unless
`NIGHTLY_COMPONENT_GATES=block`.

Route: the nightly's reserved Linux label `cmux-need-xl` on every attempt (no secret, no Mac; a fork takes
GitHub-hosted Ubuntu). It was `cmux-linux`, which the owned elastic hosts (ovh-N-el-wK, hetzner-N-el-wK) also serve,
each slot under a cgroup `memory.max` of 8 GiB. The shelf's cold build has one rustc bigger than that: measured with
a RUSTC_WRAPPER in cmux run 47004098296 (rustc 1.95, `CARGO_BUILD_JOBS=1`), the acpmux lib peaks at 12.9 GiB with
debug 0 and 14.0 GiB with line tables, and the same rebuild under `MemoryMax=8G` was killed in acpmux. So no job
count saves it there: the nightly-next shelf on ovh-2-el-w11 (job 143853692974, 2026-12-02) died with rustc
"signal: 9, SIGKILL" in cmux-tui-core and acpmux, while every green nightly shelf that day ran on a 25 GiB pool slot.
`cmux-need-xl` is served by the GCE pool (25 GiB slots), the one-job 16 vCPU `cmux-gha-runner-ng-` VMs,
gcp-agent-lane-1 and the 24 GiB ovh-2-N/hetzner-2-N runners, never an elastic slot. This departs from RFD 0021,
which keeps that label for the essential jobs' first attempts (the test_nightly_owned_minis_only.NIGHTLY_PINNED_JOBS
route), for this advisory job only and on every attempt, since a rerun on `cmux-linux` can land on an elastic slot and die
(test_nightly_owned_minis_only.RESERVED_MEMORY_JOBS). app-store-shelf.yml keeps `cmux-linux`. Undo it once elastic
slots get about 24 GiB, as every green shelf had: the pool's job-start hook gives a slot one cargo job per 3 GiB
(cmuxterm-hq linux-runner-pool pool.sh, `cmux-cargo-jobs:`), so a 16 GiB slot runs 5 rustcs at once, and in job
143853692974 acpmux (12.9 GiB) and cmux-tui-core (7.9 GiB) were compiling together. 16 GiB holds only with
`CARGO_BUILD_JOBS=1`.

## note-56

Seven comments of nightly.yml moved here word for word to keep the workflow under the 480,000-byte room line
of tests/test_ci_workflow_file_size.py (feat-cmux-next reached 479,968 bytes on 2026-12-16). Each line names the
job and the step or line the comment stood before:

- resolve-nightly-cmux-tui-client, before `attrs=()`: In a partial clone Git can prefetch unrelated blobs to read attributes. Only use checked-out attributes for the exact tree being archived.

- resolve-nightly-cmux-tui-client, before `orig="$(git rev-parse HEAD)"`: The license source facts read the build's pins and its ghostty-next gitlinks; the supersede check after this step runs this tree's scripts, so put the tree back on the way out.

- generate-nightly-deltas, before "Download published variant": Bounded, retried once: on rc/v2.0.0 run 49401538246 this download hung 33 min on the signer (universal, killed by hand) and the prebuilt deltas one took 29 min (x86_64), holding both signers the next nightly-next-one waited 12 min for. A healthy one takes 2-3 min.

- pick-nightly-next-signer, before `id: pick-live-runners-token`: LIVE_RUNNERS_FOR_A_PIN: the census in vars is as old as the run, so a pin is made only on a live runner read; without this token the pick is the signer label alone (never a runner gone offline).

- nightly-next-prebuild, before "Restore the published web bundles (cmux-next)": A composite prepares every nested action before testing its conditions. Run 49376107161 spent 330 s fetching Warp for an R2-only restore.

- sign-live-code-variant, before "Download the grafted variant": Bounded, retried once (as generate-nightly-deltas): run 49504025669 spent 581 s here on a signing Mac while nightly-next-one runs queued for one.

- report-nightly-failure, before "ci-routing-agent": The cmux-bot App key stays behind the routing environment, as this file's other routing jobs keep it (tests/test_supplychain_security.py).

## note-54

The comments of nightly.yml's "Checkout build ref (warm nightly-next builder)" step (`&x9`, run by
nightly-next-one and build-nightly-app), moved here word for word to keep the workflow under GitHub's
512,000-byte limit (over it, every run is a startup failure with no jobs; feat-cmux-next crossed it
2026-11-26 16:12Z at #56682). In step order:

- The release App's read-only token, minted for this checkout alone (nightly-next-one's "Mint the release App token for the warm checkout"): never the shared cmux-bot token, never the job's GITHUB_TOKEN, never anonymous. Run 45744507889 failed on GitHub's unauthenticated per-IP limit (raw.githubusercontent.com 429 four times, then git fetch 403). Where no step mints it (build-nightly-app, whose environment holds no release App key) the job's own token: never anonymous.

- Every read here goes out with the job's token. Anonymous, nightlies 45744507889 and 45756842046..45763487534 (2026-11-26) got 429s for git_fetch_retry.py and a 403 for the fetch from the fleet's shared address. The header lives in this step's environment only, never in the kept slot's git config.

- Run 45744507889 (11-26) failed here on a cold slot that had borrowed the mirror: its curl and git fetch to github.com got 429 four times, then 403. The mirror (glaeda-git-mirror: main, feat-cmux-next and nightly-next every 60 s) is the one GitHub reader on this host; read it first. Every github.com git transfer this step makes is counted from git's own trace2 events (one file per git process): the goal is 0 per nightly, the commit read from this host's mirror.

- The mirror is fetched from GitHub every minute by the host's one fetcher (glaeda-git-mirror's LaunchAgent, under a flock). A commit pushed seconds ago may not be in it yet: ask that fetcher for a pass now and wait for it, instead of fetching from GitHub here.

- The helper comes from local objects (the slot's, the borrowed mirror's, the mirror itself), never from raw.githubusercontent.com: that anonymous read is what answered 429.

- The mirror never got the commit: fetch only that commit from GitHub, authenticated with the release App's token (the job's own where none is minted), with a bounded backoff on a 429 or 403. Before each try the mirror is read again, so a pass of the host's fetcher that lands meanwhile wins.

- The job's token header is in the step's environment (GIT_CONFIG_*, above).

- nightly-next-one checks out .publish-tooling (the claim script) before this step; the clean keeps it.

- Run 45782377330 timed out here (600 s, 3 tries) reading the submodules from github.com. A mini keeps one bare mirror per submodule at submodules/NAME.git beside cmux.git (glaeda-git-mirror: each pin as refs/pins/<sha>, depth 1, glaeda.url naming its GitHub URL). Each submodule (nested too) whose commit one holds is read from it, through this step's environment only; the rest from github.com.

- A warm slot holds the submodule commits already: check them out with no network (https refused, so a missing one fails here instead of cloning anonymously), then fetch only with the App's token. Without the mirror rewrite: a clone from a mirror here skips its refs/pins and leaves no HEAD.

- A hybrid ref capture (cmux-next.yml, `hybrid_ref_capture`) fetches the same-tree cmux-tui of the PR head it is dispatched at; an unpublished tree fails it before any build. On 2026-11-26 22:3xZ feat-cmux-next took a merge about every 30 s while cmux-tui-artifacts built one tree per 60-min window, so none of the last 186 commits had a published tree (the newest was 328c5eab, 21:12Z). Dispatch a capture at a PR head whose `scripts/cmux-next/pin-cmux-tui.sh key` answers 200 on files.cmux.com, for example a docs-only branch off the newest published commit.

## note-55

Two comments of nightly.yml moved here word for word to keep the workflow under the room line of
tests/test_ci_workflow_file_size.py (480,000 bytes):

- pack-nightly-dmg-kit's "Restore pinned Node 22 from the CI cache bucket" (`&restore-pinned-node-22`): setup-node on a Mac with no copy in its tool cache reads GitHub's version manifest; when that request is dropped the action exits 0 with nothing on PATH (run 49626987645: "Attempting to download 22.23.4..." and nothing more, then the pack step's `command -v node` ended the job with a bare exit 1). The restore puts the pinned Node in the tool cache first, so setup-node reads nothing; the check after it installs Node itself (nodejs.org, sha256 checked) or fails the step by name.

- nightly-next-one's "Package unsigned app for signer shadow": The shadow signs what x64 signs: the app after the channel identity (x58) and the SSH manifest (x59), so its bundle id, helper names and server helper match the live app's. Inline (sync), so no process remains when the cert enters at x61.

## note-57

Comments moved out of `.github/workflows/nightly.yml` to keep it under its size budget
(tests/test_ci_workflow_file_size.py), each with the line it sat above:

- Only the no-checkout signer must admit this run's scripts before cleanup. (above `if: &admitted-keychain-cleanup always() && (github.job == 'nightly-next-one' || env.CMUX_SIGNER_INPUTS_ADMITTED == 'true')`)
- Requires a verified app; the standalone runner has no builder job. (above `- name: Stop when no prebuilt app arrived (the signer does not compile)`)
- Restore only, no save: docs/ci/nightly-workflow-notes.md#note-15 (above `- &one-zig-cache`)
- The verified app supplies the arm64 helper and license trees. (above `- name: Install Zig`)
- The standalone runner brings its own client; only the companion is needed here. (above `- name: Fetch the resolved cmux-tui tree companions`)
- Only a failed-job retry retains the first attempt's resolved build. (above `- name: Download the encrypted Nightly checkpoint`)
- A newer feed under the publish lease retires this push. Keep equal builds and recovery artifacts. (above `if: >-`)
- The builder has a Mac; a slow optional lookup yields to its local build. (above `- &inline-helper-reuse`)
- Prepare can read an exact tree or build it locally. Zero keeps one bounded probe per lookup. (above `CMUX_TUI_TREE_SELF_REQUEST_WAIT_SECONDS: &prepare-no-wait ${{ needs.decide.outputs.rc_prepare && '0' || '' }}`)
- No checkout cleans a reused workspace. Even a failed download must leave no old keychain script. (above `# A runner's _work can point to a mounted volume. Compare directory identities and stay in cwd.`)
- A runner's _work can point to a mounted volume. Compare directory identities and stay in cwd. (above `ws="${GITHUB_WORKSPACE:?}"`)
- The pinned overlay replaces both scripts in .publish-tooling while Bash is reading them. (above `stage=$(mktemp -d "$RUNNER_TEMP/warm-checkout.XXXXXXXX")`)
