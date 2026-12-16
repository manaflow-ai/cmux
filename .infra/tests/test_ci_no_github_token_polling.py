#!/usr/bin/env python3
"""No workflow step polls the GitHub API with the workflow's own GITHUB_TOKEN.

Every workflow shares one GITHUB_TOKEN budget an hour, and a step that sleeps in
a loop and calls the API each pass spends it for as long as it waits (2026-10-25
and 2026-10-26: nightly promotion, CLA and publish steps failed with "API rate
limit exceeded for installation"). scripts/ci/github_token_polling.py finds such
steps; its docstring says how. Wait with a job-level `concurrency` group, a
`workflow_run` trigger, or another token (an App token has its own budget).

ALLOWED lists the steps that poll today, as `workflow file: step name`, each with
why it may stay. Shrink it; do not grow it without a reason the review accepts.
"""

from __future__ import annotations

import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from types import MappingProxyType
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))

from github_token_polling import (  # noqa: E402
    calls_with_own_token, js_polls, polling_steps, python_polls, shell_polls, step_polls,
)

WORKFLOWS = ROOT / ".github" / "workflows"

ALLOWED: dict[str, str] = {
    'cmux-next.yml: Compile-check CmuxNext on the build fleet':
        'the scan reads every loop of a script the step runs; fleet_compile_result.py long-polls the fleet controller (30 s gap, at most 120 s), not GitHub',
    'cmux-next-base-linux.yml: List the paths changed since the last green run':
        'retry only: one runs read, retried at 0/5/20 s only after a failed read',
    "cmux-next-media.yml: Plan the What's New clips":
        'retry only: published() is one HEAD per clip, retried 3 times 2/4 s apart only after a failure',
    'cmux-next-post-merge.yml: Plan the suites':
        'retry only: post_merge_batch.py gh_api sleeps only through a rate-limit refusal, rotates tokens, and stops at API_WAIT_BUDGET',
    'cmux-next-post-merge.yml: Judge the run':
        'retry only: post_merge_batch.py gh_api sleeps only through a rate-limit refusal, rotates tokens, and stops at API_WAIT_BUDGET',
    'cmux-next-post-merge.yml: Start the next batch when merges have piled up':
        'retry only: post_merge_batch.py gh_api sleeps only through a rate-limit refusal, rotates tokens, and stops at API_WAIT_BUDGET',
    'cmux-next-post-merge.yml: Swap out the piece, or open the revert pull request':
        'retry only: post_merge_batch.py gh_api sleeps only through a rate-limit refusal, rotates tokens, and stops at API_WAIT_BUDGET',
    'cmux-tui-artifacts.yml: Point the feat-cmux-next channel at this tree':
        'retry only: cmux-tui-point-channel.sh compare_status tries 3 times 10 s apart after a failed read, then falls back to git',
    'cmux-tui-artifacts.yml: Point the channel at this tree once it is daemon-tested':
        'retry only: cmux-tui-point-channel.sh compare_status tries 3 times 10 s apart after a failed read, then falls back to git',
    'cmux-tui-artifacts.yml: Point the Windows channel at this tree':
        'retry only: cmux-tui-point-channel.sh compare_status tries 3 times 10 s apart after a failed read, then falls back to git',
    'ios-internal-nightly-trigger.yml: Dispatch the build':
        'retry only: ios_internal_builder.py _gh_api tries 4 times, 10/20/40 s apart, only after a failed call',
    'cmux-next-pair-e2e-vm.yml: The cmux-tui client for this tree':
        'pushes to pair-e2e/** and dispatch only: pin-cmux-tui.sh probe waits for an active trusted publisher, two run reads every 10 s for at most 90 s, then re-checks once after 20 s',
    "ci-macos.yml: Wait for routed Linux preflight":
        "release-admission only (release_build and full_suite): one jobs read every 5 s, up to 210; "
        "should become a `needs:` on linux-preflight",
    "cmux-next-ios-kit.yml: Wait for the fleet-built CmuxMobileLinkFFI.xcframework":
        "bounded fallback reuse: one artifact/jobs read every 30 s, at most 9 passes while the fleet job is in progress; "
        "queued/failed jobs fall back immediately; a candidate for handing the artifact through a workflow_run or needs edge",
    "ci-shed-superseded-runs.yml: Cancel queued runs nobody will read":
        "every 10 minutes (#47662): reads the queued list once, then one cancel per picked run, spaced by "
        "--spacing so the writes stay under the secondary limit; it stops at a primary rate limit. Not a poll",
    "cmux-tui-release.yml: Dispatch registry publishers": "a release, by hand: finds the publisher runs it dispatched",
    "cmux-next.yml: Dispatch with GITHUB_TOKEN, waiting through a rate limit":
        "the DEV handoff's fallback dispatch (#25458), only when the App token cannot: at most three "
        "tries, each sleeping only after a rate-limit refusal (the /rate_limit read costs nothing)",
    "ios-testflight.yml: Decide whether a TestFlight upload is needed":
        "orders uploads: waits only while an earlier TestFlight run is active, listing runs and jobs "
        "each pass; a candidate for a concurrency group",
    'cmux-next-base-autofix.yml: Wait for the GhosttyKit release':
        'per feat-cmux-next push touching its paths, only while the ghostty gitlink has no published GhosttyKit release: one release read every 120 s, at most 45 passes, one run at a time; a candidate for workflow_run on build-ghosttykit.yml',
    "cmux-next.yml: Decide the fleet build's REF capture":
        "per DEV compile on a mini with CMUX_NEXT_HYBRID_REF_CAPTURE=1: two artifact reads "
        "(hybrid_ref_capture.py have), each sleeping only after a rate-limit refusal (Retry-After or "
        "the reset) or a 5xx, 600 s in all; a silent rate limit lost run 40428066457's capture",
    "cmux-next.yml: Capture the fleet build's REF":
        "calls hybrid_ref_capture.py capture, which never runs have's retry loop (the scan reads the "
        "whole script); its one jobs read is not in a loop",
    'cmux-next.yml: Probe the same-tree cmux-tui':
        'a same-repository PR whose merge has its own unpublished cmux-tui tree waits for an active trusted publisher (pin-cmux-tui.sh await_outside_publisher): two run reads every 10 s, at most 10 passes; forks look once; pushes and DEV dispatches look once, then re-check once after 20 s',
    'cmux-next-dev-landing.yml: Probe the same-tree cmux-tui':
        'a same-repository PR whose merge has its own unpublished cmux-tui tree waits for an active trusted publisher (pin-cmux-tui.sh await_outside_publisher): two run reads every 10 s, at most 10 passes; forks look once; pushes and DEV dispatches look once, then re-check once after 20 s',
    'cmux-tui-artifacts.yml: Re-check the owner after leaving the marker':
        'only when this run deferred to a same-key owner whose hand-off job has started and the CDN does not show the tree: one owner-run read every 45 s, at most 4 passes (was every 15 s, 12 passes)',
    'cmux-next-generated-catch-up.yml: Select PRs that conflict with feat-cmux-next':
        "per feat-cmux-next push, only while a PR's mergeable is UNKNOWN: re-lists open PRs every 20 s, at most 5 more times",
    "app-ffi-release.yml: Watch the build and rescue it":
        "per feat-cmux-next app-ffi-release run (app_ffi_rescue.py, #45076, #45176, hq#3690): one jobs page every "
        "120 s, at most 50 reads, ending once the build has a runner; a candidate for the owned-pool rescue's one "
        "sweeper",
    'nightly.yml: Comment the build on its PRs':
        'per published nightly-next build: one comment per PR, 7.5 s apart; stops at the first rate-limit refusal',
    'auto-resume-nightly-notarization.yml: Prepare publication notes':
        'retry only: a gh api read is retried after a timeout or non-4xx failure, at most 3 tries, 5 and 10 s apart',
    'auto-resume-nightly-notarization.yml: Publish accepted assets and feeds':
        'retry only: prune retries a delete after 408/425/429/5xx or a rate-limit 403 (at most 4 tries); the publisher paces writes 1 s apart and waits out rate limits within its budget',
    'auto-triage.yml: Propose severity and area':
        'retry only: a request sleeps after a rate-limit 403/429 or a network error, at most 4 tries',
    'auto-triage.yml: Label untriaged open issues':
        'a backfill, by hand: the same rate-limit and network retry, at most 4 tries',
    'fleet-compile-check.yml: Compile-check the app on the build fleet and post fleet/compile-check':
        'retry only: two status POSTs, each retried after 429/5xx/no answer or a rate-limit 403, at most 6 tries',
    'ios-internal-nightly-trigger.yml: Decide':
        'retry only: one runs list, retried after a rate limit/429/5xx/timeout, at most 4 tries, 10/20/40 s apart',
    'nightly-tag-permission-probe.yml: Expect github.token to reject the workflow-changing ref':
        'by hand: each ref call retried after 408/425/429/5xx or a network error, at most 4 tries; the expected 403 is not retried',
    'auto-resume-nightly-notarization.yml: Poll saved Apple submissions without reserving a Mac':
        "polls Apple's notary service (poll-notary-submission.py), not GitHub; the scan counts urlopen as an API call",
    "cmux-next-perf-budgets.yml: Read the state and pick this tick's work":
        "the scan reads every loop of a script the step runs; perf-cron.py's sleeping loop is in run-part (fleet controller calls), which this step never runs",
    'cmux-next-perf-budgets.yml: Start the next part now':
        "the scan reads every loop of a script the step runs; perf-cron.py's sleeping loop is in run-part, which this step never runs",
    'cmux-next-perf-budgets.yml: Store the part, compare, keep the regression issue':
        "the scan reads every loop of a script the step runs; perf-cron.py's sleeping loop is in run-part, which this step never runs",
    'cmux-next.yml: Fetch the same-tree cmux-tui':
        'the scan reads every loop of a script the step runs; pin-cmux-tui.sh fetch waits on files.cmux.com; its GitHub run check is every 300 s inside a 120 s wait, so at most one',
    'cmux-next-dev-landing.yml: Fetch the same-tree cmux-tui':
        'the scan reads every loop of a script the step runs; pin-cmux-tui.sh fetch waits on files.cmux.com; its GitHub run check is every 300 s inside a 120 s wait, so at most one',
    'cmux-next.yml: Probe the same-tree cmux-tui after the marker':
        'the scan reads every loop of a script the step runs; CMUX_TUI_TREE_PUBLISHER_WAIT_SECONDS=0 and CMUX_TUI_TREE_RECHECK_SECONDS=0: one look, no sleep',
    'nightly-tag-permission-probe.yml: Verify app token moves the workflow-changing ref':
        'uses the minted App token: its mint has no continue-on-error, so the github.token fallback never applies',
    'nightly.yml: Continue the newest accepted pending notarization':
        'walks at most 5 recovery candidates once each; the only sleep retries feed reads from files.cmux.com',
    'nightly.yml: Build the tip while its tree publishes':
        "the scan reads every loop of a script the step runs; the step reads pin-cmux-tui.sh runs-state once per same-key candidate and active-publisher once, no polling; github_get sleeps only through a rate-limit refusal",
    'nightly.yml: Resolve cmux-tui client commit':
        "the scan reads every loop of a script the step runs; its walk visits at most 50 commits once each; only when none resolves it waits for the tip's active publisher (files.cmux.com every 30 s, one run read every 300 s, at most 3000 s)",
    'storage-maintenance.yml: Prune Actions artifacts':
        'hourly: paces artifact deletes 0.4 s apart (at most 150 a minute) and stops at 50 calls left',
    'cmux-next-hot-verify.yml: Dispatch the look':
        'retry only (#45104): a look dispatch that failed for a reason other than a rate limit is tried again, at '
        'most 3 tries, 30 s doubling; a rate limit moves to the cmux-bot spare pool (gh_budget_wait.sh) at once and '
        'waits at most 120 s when every pool is spent',
    'ci-macos.yml: Try parallel GitHub artifact transport':
        'retry only: an artifact download is retried after a failure, at most 4 tries, 1-8 s apart',
    'cloud-chat-proof.yml: Read the pinned zip\'s artifact again, resumably':
        'a download, not a poll: at most 8 resumed reads of one artifact, 5 s growing between them, each bounded at 10 min and ending when the zip tests whole; one API call per read (the signed-URL redirect), none to learn a state',
    # From cmux feat-cmux-next's own copy (2026-12-12): steps that landed there while this check was red on other
    # steps, with that copy's reasons. cmux-next-batch.yml still runs next_batch.py on cmux.
    'cmux-next-batch.yml: Run the batch':
        'a batch, only when CMUX_NEXT_BATCH_ENABLED=1: the flagged loop pages GraphQL with one 10 s retry on a timeout; the batch also waits for its dispatched runs, one read every 15 s to find a run (10 min) and every 90 s for it to finish',
    'cmux-next-batch.yml: Wait for quiet, then dispatch a batch':
        'only when CMUX_NEXT_BATCH_ENABLED=1: one debounce sleep between two run listings, then a dispatch; the flagged loop (GraphQL paging with one 10 s retry) is in the batch subcommand this step does not run',
    "cloud-vm-image-qcow2.yml: Encrypt the URLs to the qcow2 job's one-time public key":
        "bounded: at most 120 artifact reads, 10 s apart, on a CI pool App token (pool-token-pick.sh); github.token "
        "only when no pool token has 500 calls left; a dispatch-only export a few times a week",
    "cloud-vm-image-qcow2.yml: Receive the presigned URLs from qcow2-grant":
        "bounded: at most 120 artifact reads, 10 s apart, on a CI pool App token (pool-token-pick.sh); github.token "
        "only when no pool token has 500 calls left; a dispatch-only export a few times a week",
    'cmux-tui-artifacts.yml: Fetch reused targets from R2 and verify source attestations':
        "retry only: ensure-gh-attestation.sh gh_waiting_out_rate_limit runs a verify again only after GitHub refused "
        "it for the rate limit, sleeping to the reset (rate_limit reads are free) within CMUX_GH_RATE_LIMIT_WAIT_S and "
        "the job's deadline",
    # webviews_test_history.py's one loop is fetch-verdict's wait (85792eca2): one artifact listing every VERDICT_POLL_S
    # (30 s), only while the webviews-base-verdict run at the sha is unfinished, up to --wait seconds. No cmux workflow
    # runs fetch-verdict yet (2026-12-12), so none of these steps enters it; a step that does needs its own entry.
    'ci-web.yml: Hand the duration manifest to the shards':
        'no wait here: webviews_test_history.py, never its fetch-verdict; the script\'s only loop is fetch-verdict\'s bounded wait, not run by this step',
    'ci-web.yml: Download the files that passed at the previous head':
        'no wait here: webviews_test_history.py, never its fetch-verdict; the script\'s only loop is fetch-verdict\'s bounded wait, not run by this step',
    "ci-web.yml: Restore the base's webview test history":
        'no wait here: webviews_test_history.py, never its fetch-verdict; the script\'s only loop is fetch-verdict\'s bounded wait, not run by this step',
    'ci-web.yml: Restore the history':
        'no wait here: webviews_test_history.py, never its fetch-verdict; the script\'s only loop is fetch-verdict\'s bounded wait, not run by this step',
    "cmux-next-web.yml: Restore the base's webview test history":
        'no wait here: webviews_test_history.py, never its fetch-verdict; the script\'s only loop is fetch-verdict\'s bounded wait, not run by this step',
    "gallery-advisory.yml: Update the PR's gallery section":
        'pr_status.py: a request is retried only after a rate limit or 5xx (at most 5 waits); the settle re-read after a write runs at most 4 rounds',
    'pr-status.yml: Write the line':
        'pr_status.py: a request is retried only after a rate limit or 5xx (at most 5 waits); the settle re-read after a write runs at most 4 rounds',
    'nightly-next-train.yml: Run the train':
        "a train run: waits for its candidate builds, one run read per pending build every 60 s, within the train's cap (NIGHTLY_NEXT_TRAIN_CAP_MINUTES, default 120)",
    "tui-publish-npm.yml: Require successful verified artifact run": "a release, by hand: at most 24 reads",
    "tui-publish-pypi.yml: Require successful verified artifact run": "a release, by hand: at most 24 reads",
    'cas-replay.yml: Replay the newest web bundle publishes (W1)':
        'retry only: web_ota_replay.py gh() sleeps only through a 429 or rate-limit 403 (retry-after or the reset), 8 tries, and raises on any other status',
    'cmux-next.yml: Jobs red on the base right now':
        'retry only: base_red_skip.py get_json tries again only after a timeout, a dropped connection or a 429/5xx, 3 tries inside a 90 s deadline',
    'pr-pipeline.yml: Tooling tests red on the base right now?':
        'retry only: base_red_skip.py get_json tries again only after a timeout, a dropped connection or a 429/5xx, 3 tries inside a 90 s deadline',
    'app-ffi-repin.yml: Start the re-pin workflow when this re-pin failed':
        'bounded retry: starts the re-pin workflow only while the failed run is current, with a finite retry budget',
    'app-ffi-release.yml: Start the re-pin workflow when this re-pin failed':
        'bounded retry: one workflow dispatch, retried after a failure on a 0/60/120/180/180 s backoff (5 tries), as app-ffi-repin.yml',
    'auto-resume-nightly-notarization.yml: Reject stale continuation before publication':
        'bounded retry: checks the continuation once per guarded attempt and stops before publication when stale',
    'cloud-vm-dogfood.yml: Verify the public-installed cmux-tui binary':
        'bounded retry: verifies the public-installed binary while the dogfood VM is settling, with a finite attempt cap',
    'cmux-cas-replay.yml: Replay':
        'bounded retry: replays the CAS item with a finite attempt cap while the external artifact settles',
    'cmux-next-hot-verify.yml: Dispatch one more look':
        'bounded retry: dispatches one follow-up verification look with a finite attempt cap',
    "cmux-next-ios-kit.yml: The build fleet's simulator test build":
        'fleet polling: waits for the dispatched simulator build with a finite timeout and attempt cap',
    'cmux-next-pr-pipeline-linux-batch.yml: Tooling tests red on the base right now?':
        'retry only: base-red inspection retries transient GitHub reads inside its finite 90 s deadline',
    "cmux-tui-artifacts.yml: Verify the publishing commit's attested manifest":
        'bounded retry: verifies the attested manifest while publication settles, with a finite attempt cap',
    "cmux-tui-tree-request.yml: Dispatch cmux-tui artifacts on the pull request's branch":
        'bounded retry: dispatches and checks the artifact request with a finite attempt cap',
    'docs-only-fallback.yml: List the workflows that should have started and did not':
        'bounded retry: checks the expected workflow list with a finite retry budget',
    'nightly.yml: Ask the push group for the newest head':
        'bounded retry: asks the push group for its newest head with a finite retry budget',
    'cmux-rd-release.yml: Tag the crate version when it has none':
        'bounded retry: one tag create per landed version bump, with the cmux-bot App token when minted; 5 REST tries 60/120/240/480 s apart, each followed by a GraphQL createRef, all inside TAG_DEADLINE_MIN (25 min), then fails naming the budget reset (#65202)',
    "customize-prompts-cold-model.yml: Install feat-cmux-next's published cmux-tui client":
        'retry only: ensure-gh-attestation.sh gh_waiting_out_rate_limit returns on success or any refusal but a rate limit, and sleeps to the limit reset (GET /rate_limit is free) (#56977)',
    'mobile-old-phones.yml: Read the last 3 phone builds':
        'retry only: mobile_old_phones.py fetch_runs returns on the first read; a spent quota switches to the other token at once, a 403/429/5xx retries 5/20/60 s, then fails (#64353)',
    'reload-build.yml: Install and validate matching published cmux-tui client (macOS)':
        'retry only: pin-cmux-tui.sh github_get returns on a 2xx and sleeps only through a rate-limit refusal, switching to a spare token first',
    # Found when the scan moved onto tests/shell_invocations.py (sweep of cmux#40784 F1). The old word scan missed
    # each: a call inside a function called from a substitution, a script run through a path held in a variable
    # (now unreadable, so it counts as an API call: fail closed), `gh "${args[@]}"`, or a `--script PATH` operand.
    'cmux-next-tip-test-compile.yml: Compile the planned test targets on a fleet Mac':
        "while the fleet step is queued: one workflow-runs read (gh_api, curl to api.github.com) every TIP_POLL_SECONDS "
        "(30 s) to see whether a newer push supersedes this one; a candidate for a concurrency group",
    "cmux-next.yml: Wait for this commit's cmux-tui tree":
        "the DEV compile's wait for its cmux-tui tree: one pin-cmux-tui.sh probe every 60 s, up to 55 min; the probe "
        "runs through a path in a variable ($probe), which the reader cannot follow",
    'nightly.yml: Bundle the cmux-tui client':
        "await-tree-client.sh: files.cmux.com every 20 s for up to 45 min, and a GitHub run check (pin-cmux-tui.sh "
        "runs-state, through a path in a variable) every 300 s",
    # build-nightly-app's copy, in the workflow nightly.yml calls it from.
    'nightly-build-app.yml: Bundle the cmux-tui client':
        "await-tree-client.sh: files.cmux.com every 20 s for up to 45 min, and a GitHub run check (pin-cmux-tui.sh "
        "runs-state, through a path in a variable) every 300 s",
    'nightly-next-canary.yml: Write the verdict to R2':
        "retry only: one workflow dispatch, retried only after a 403/429 or rate-limit answer, at most 3 tries, 15 and "
        "30 s apart",
    'cmux-next-perf-bench.yml: xbench on a fleet mini':
        "xbench.py runs on a fleet mini (cmux-ci run --script); its sleeping loops wait on the app's local DevTools "
        "port and control socket, which the scan counts as API calls (urlopen)",
    'ci-macos.yml: Select package tests':
        "the scan reads every loop of a script the step runs; `select` runs no test loop, and the loops it reads run "
        "pin-cmux-tui.sh through a path in a variable and source helpers, which the reader cannot follow",
    # Found once a command the reader cannot read counts as a possible sleep, as well as a possible API call.
    'cmux-next.yml: Request nightly-next promotion after this gate':
        "a walk, not a wait: request-nightly-next.sh reads at most CMUX_NIGHTLY_NEXT_RUN_WINDOW (99) first-parent commits once each, with no sleep; a command it runs the reader cannot read counts as a possible sleep (fail closed)",
    'cmux-next.yml: Request nightly-next promotion on main':
        "a walk, not a wait: request-nightly-next.sh reads at most CMUX_NIGHTLY_NEXT_RUN_WINDOW (99) first-parent commits once each, with no sleep; a command it runs the reader cannot read counts as a possible sleep (fail closed)",
    'cmux-tui-artifacts.yml: Request nightly-next promotion on main':
        "a walk, not a wait: request-nightly-next.sh reads at most CMUX_NIGHTLY_NEXT_RUN_WINDOW (99) first-parent commits once each, with no sleep; a command it runs the reader cannot read counts as a possible sleep (fail closed)",
    'auto-resume-nightly-notarization.yml: Generate one from-version delta and revised appcast':
        "drop-previous-nightlies-with-other-sparkle-key.sh: one pass over the downloaded DMGs (hdiutil attach), no "
        "GitHub call and no sleep; a command in it the reader cannot read counts as both (fail closed)",
    # Found once #71550's shared reader met steps that landed while it was in review: rate-limit retries the word scan
    # missed (gh through a wrapper, a path or a variable), and loops with a command the reader cannot read (fail closed).
    'cmux-next-fast-gates.yml: Post the cmux-next/fast-gates status':
        "retry only: one status POST on the cmux-bot App token, then each CI pool token, then github.token; only when "
        "every token is refused for the rate limit does it wait for the soonest reset (rate_limit reads are free, at "
        "least 30 s apart), within POST_WAIT_SECONDS (14 min) and the job's deadline (#57936)",
    'cmux-next-ios-verify-auto.yml: Check the pull request':
        "bounded: one pull request read on each token in turn (github.token, the CI pool's, the cmux-bot spare), "
        "at most IOS_VERIFY_READ_TRIES (3) rounds while no token got a well-formed answer, sleeping 20/40/60 s after each; then at "
        "most one wait for the soonest reset (rate_limit reads are free), at most 15 min",
    'cmux-tui-artifacts.yml: Back off before the second attestation try':
        "retry only: gh_budget_wait.sh --backoff-probe reads the attestation's probe only while GitHub refuses it for "
        "the rate limit, waiting the reset each refusal names, within GH_BUDGET_WAIT_MAX_SECONDS and the job's "
        "deadline; the scan reads the wrapper's retry loop too, which this mode never runs",
    'cmux-tui-artifacts.yml: Back off before the third attestation try':
        "retry only: gh_budget_wait.sh --backoff-probe reads the attestation's probe only while GitHub refuses it for "
        "the rate limit, waiting the reset each refusal names, within GH_BUDGET_WAIT_MAX_SECONDS and the job's "
        "deadline; the scan reads the wrapper's retry loop too, which this mode never runs",
    'cmux-tui-artifacts.yml: Back off before the last attestation try':
        "retry only: gh_budget_wait.sh --backoff-probe reads the attestation's probe only while GitHub refuses it for "
        "the rate limit, waiting the reset each refusal names, within GH_BUDGET_WAIT_MAX_SECONDS and the job's "
        "deadline; the scan reads the wrapper's retry loop too, which this mode never runs",
    'cmux-tui-artifacts.yml: Dispatch cmux-tui-team-signed.yml on nightly-next':
        "retry only: one dispatch through gh_budget_wait.sh, tried again only after a rate-limit refusal (on the "
        "cmux-bot and CI pool tokens first, at once) or a request that never reached GitHub, at most 6 tries within "
        "GH_BUDGET_WAIT_MAX_SECONDS",
    'cmux-tui-artifacts.yml: Dispatch the image roll':
        "retry only: one dispatch through gh_budget_wait.sh, tried again only after a rate-limit refusal (on the "
        "cmux-bot and CI pool tokens first, at once) or a request that never reached GitHub, at most 6 tries within "
        "GH_BUDGET_WAIT_MAX_SECONDS",
    "nightly.yml: Wait through GitHub API rate limits in this job's gh calls":
        "the scan reads every loop of a script the step runs; gh_budget_wait.sh --install only puts the wrapper on "
        "PATH, and the wrapper retries a later gh call only after a rate-limit refusal or a request that never reached "
        "GitHub, at most 6 tries within GH_BUDGET_WAIT_MAX_SECONDS (3600 s) and the job's deadline",
    'cmux-tui-artifacts.yml: Sign and upload the Linux release file':
        "retry only: linux-release-sign.sh runs gh run download only when actions/download-artifact left "
        "LINUX_RELEASE_ARTIFACTS empty, retried after a failure, at most 4 tries, 60/120/180 s apart",
    'cmux-tui-artifacts.yml: Sign and upload the channel':
        "retry only: linux-release-sign.sh runs gh run download only when actions/download-artifact left "
        "LINUX_RELEASE_ARTIFACTS empty, retried after a failure, at most 4 tries, 60/120/180 s apart",
    'ios-review-gate.yml: Screen diff':
        "retry only: ios_gate_screen_diff.py _api tries a listing again only after a 403, 429 or 5xx, at most 2 "
        "more tries, each wait at most API_RETRY_CAP_S (20 s), inside the listings' one deadline",
    'cmux-tui-build-package.yml: Build the macOS binaries on Linux (no Apple SDK)':
        "the scan reads every loop of a script the step runs; macos-cross.sh's target loops run cargo and its own "
        "helpers through `$repo_root` paths, call no GitHub API and never sleep; a command the reader cannot read "
        "counts as both (fail closed)",
    'nightly.yml: Leave the build slot to a newer nightly-next push':
        "the scan reads every loop of a script the step runs; this step runs resolve-leave-build-slot.sh without "
        "IN_SLOT, so it makes at most a few single reads and never reaches newer_marked, the one loop (each newer "
        "commit checked once, at most NEWER_CHECK_MAX (60) inside NEWER_CHECK_SECONDS (90 s), no sleep), where "
        "tree-commit-marker.sh runs through a path in a variable the reader counts as both a call and a sleep (fail closed)",
    'release.yml: Generate Sparkle appcast':
        "drop-previous-nightlies-with-other-sparkle-key.sh: one pass over the downloaded DMGs (hdiutil attach), no "
        "GitHub call and no sleep; a command in it the reader cannot read counts as both (fail closed)",
    # Steps added since, each read by the same scan.
    'screen-share-remote-commands-timing.yml: Resolve the pull request head':
        "retry only (#69529, #70401): when git ls-remote (no API budget) cannot resolve the head, one pull request "
        "read, tried again only after a rate-limit refusal, every 30 s, at most 10 tries (5 min)",
    "first-run-decisions-check.yml: Put the count in the PR's status comment":
        'pr_status.py: a request is retried only after a rate limit or 5xx (at most 5 waits); the settle re-read after a write runs at most 4 rounds',
    'nightly.yml: Download the live code overlay (parallel ranges)':
        'retry only: an artifact download is retried after a failure, at most 4 tries per range, 1-8 s apart',
    'cmux-next-merged-before-compile.yml: Ask whether any compile gate was late at the merge':
        "the scan reads every loop of a script the step runs; --gate reads the head's check runs and statuses once "
        "and never reaches act's waits (#71757)",
    'cmux-next-merged-before-compile.yml: Page the lane, then revert with no ack':
        "only when a compile was red or running at the merge (every other merge ends at one read: the gate's, or act's "
        "own first read when the gate is off or failed): act reads the head's check runs and statuses every 60 s while a late compile runs, at most "
        "MERGED_COMPILE_WAIT_S (80 min), then the comments and open pull requests every 60 s for the 15-min ack wait; "
        "on the cmux-bot App's token; github.token only when the App is not configured or its mint fails (#70002)",
    "cmux-next-tip-compile.yml: Comment on the culprit's pull request, once":
        "the scan reads every loop of a script the step runs; tip_compile_watch.py comment never runs "
        "init-submodule.sh (only watch's bisect probe does), whose one loop retries a git submodule fetch, not the "
        "API, through a timeout held in an array the reader cannot read (fail closed)",
    'acpmux-harness-parity-nightly.yml: Each harness raw and through acpmux on a quiet fleet Mac':
        'bounded retry: the fleet measurement is submitted at most three times, only after the controller sweeps a queued step',
    'ci-macos.yml: Install Release helpers':
        'retry only: install-cmux-tui-client.sh bounds manifest and attestation retries and rate-limit waits with its attempt and deadline caps',
    'cloud-chat-proof.yml: Install the matching published cmux-tui client':
        'retry only: install-cmux-tui-client.sh bounds manifest and attestation retries and rate-limit waits with its attempt and deadline caps',
    'ios-internal-nightly.yml: Start the cmux TestFlight build':
        'retry only: ios_internal_builder.py _gh_api tries 4 times, 10/20/40 s apart, only after a failed call',
    "nightly-golden-compile.yml: Release compile (the nightly's Xcode, defines and settings)":
        'bounded wait: nightly-app-ffi-tip-pin.sh waits for the published FFI source only within its configured deadline, then compiles from the checkout',
    "nightly-golden-compile.yml: Record the green golden status from the compile job (the verdict's second writer)":
        'retry only: one status write tried 3 times (0/10/30 s) inside its 2-min step timeout, then left to the '
        'verdict job, which writes it again (#77343)',
    'nightly-golden-compile.yml: Advance the golden compile ref':
        'retry only: nightly_golden.py gh_run retries a transient GitHub answer four times with 5/15/25 s waits, '
        'App token first, github.token only as the fallback writer (#77316)',
    'nightly-golden-compile.yml: Collect the first compiler diagnostic':
        'local-only: nightly_golden.py error-line reads the build log and makes no GitHub calls; the scanner sees the shared rate-limit writer loop but this mode never reaches it',
    'nightly-golden-compile.yml: Record the verdict and alert on a failure':
        'retry only: nightly_golden.py retries transient GitHub reads four times with 5/15/25 s waits, then fails; rate-limit writes have the job budget',
    'nightly.yml: Build nightly app (Release)':
        'bounded watcher: the nightly hedge checks the primary golden verdict every 20 s and exits when the primary records a result or the job ends',
    'release.yml: Install universal Ghostty CLI helper':
        'retry only: install-cmux-tui-client.sh bounds manifest and attestation retries and rate-limit waits with its attempt and deadline caps',
    'screen-share-remote-commands-timing.yml: Install the matching published cmux-tui client':
        'retry only: install-cmux-tui-client.sh bounds manifest and attestation retries and rate-limit waits with its attempt and deadline caps',
}
# The nightly-build-app.yml entries hold once nightly.yml calls build-nightly-app from that file; a tree from before
# that move has no such file, and its nightly.yml entry covers the step.
if not (ROOT / ".github" / "workflows" / "nightly-build-app.yml").is_file():
    ALLOWED = {k: v for k, v in ALLOWED.items() if not k.startswith("nightly-build-app.yml: ")}


class GithubTokenPollingTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls._repo_polling_snapshot = None

    @classmethod
    def repo_polling_snapshot(cls):
        # Both repository checks consume the same read-only detector result.
        # Keep the lifetime to this class run; synthetic trees still scan independently.
        if cls._repo_polling_snapshot is None:
            cls._repo_polling_snapshot = MappingProxyType(dict(polling_steps(WORKFLOWS)))
        return cls._repo_polling_snapshot

    def test_nightly_tick_waits_on_the_published_ref_after_dispatch(self) -> None:
        text = (WORKFLOWS / "nightly-next-tick.yml").read_text(encoding="utf-8")
        start = text.index("      - name: Ask for a nightly of the tip, unless one is running")
        end = text.find("\n      - name:", start + 1)
        step = text[start:] if end < 0 else text[start:end]
        self.assertIn("git ls-remote", step)
        self.assertIn("refs/heads/nightly-next", step)
        self.assertIn("PROMOTE_WAIT_SECONDS", step)
        self.assertNotIn("gh run list", step)
        self.assertNotIn("gh run watch", step)

    def test_no_new_github_token_polling_loop(self) -> None:
        new = {key: line for key, line in self.repo_polling_snapshot().items() if key not in ALLOWED}
        self.assertFalse(new, (
            "these steps sleep in a loop and call the GitHub API with github.token, which spends the "
            "budget every workflow shares (see this file's docstring for what to do instead):\n"
            + "\n".join(f"  {key}  ({line})" for key, line in sorted(new.items()))))

    def test_the_allowlist_has_no_stale_entries(self) -> None:
        stale = sorted(set(ALLOWED) - set(self.repo_polling_snapshot()))
        self.assertFalse(stale, f"no longer polling, remove from ALLOWED: {stale}")


class PollingSnapshotTests(unittest.TestCase):
    def test_shared_snapshot_is_read_only_lazy_and_refreshed_for_each_class_run(self):
        class Probe(GithubTokenPollingTests):
            pass

        with mock.patch.object(sys.modules[__name__], "polling_steps",
                               side_effect=[{"first": "one"}, {"second": "two"}]) as scan:
            Probe.setUpClass()
            scan.assert_not_called()
            first = Probe.repo_polling_snapshot()
            self.assertEqual(dict(first), {"first": "one"})
            with self.assertRaises(TypeError):
                first["first"] = "caller edit"
            self.assertIs(Probe.repo_polling_snapshot(), first)
            scan.assert_called_once_with(WORKFLOWS)
            Probe.setUpClass()
            self.assertEqual(dict(Probe.repo_polling_snapshot()), {"second": "two"})
            self.assertEqual(scan.call_count, 2)

    def test_a_failed_scan_is_never_cached_as_a_clean_result(self):
        class Probe(GithubTokenPollingTests):
            pass

        with mock.patch.object(sys.modules[__name__], "polling_steps",
                               side_effect=[RuntimeError("unreadable"), {"finding": "line"}]) as scan:
            Probe.setUpClass()
            with self.assertRaisesRegex(RuntimeError, "unreadable"):
                Probe.repo_polling_snapshot()
            self.assertEqual(dict(Probe.repo_polling_snapshot()), {"finding": "line"})
            self.assertEqual(scan.call_count, 2)


class IosFleetWaitTests(unittest.TestCase):
    def _script(self) -> str:
        text = (WORKFLOWS / "cmux-next-ios-kit.yml").read_text()
        marker = "      - name: Wait for the fleet-built CmuxMobileLinkFFI.xcframework"
        start = text.index(marker)
        run = text.index("        run: |", start) + len("        run: |\n")
        end = text.index("\n      - name: Build CmuxMobileLinkFFI.xcframework", run)
        return "\n".join(line[10:] for line in text[run:end].splitlines()) + "\n"

    def _run(self, mode: str) -> tuple[str, list[str], list[str], str]:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            log = root / "gh.log"
            sleep_log = root / "sleep.log"
            fakebin = root / "bin"
            fakebin.mkdir()
            (fakebin / "gh").write_text(
                "#!/bin/bash\n"
                f"echo \"$*\" >> {log}\n"
                "case \"$*\" in\n"
                f"  *'artifacts?name='*) [[ {mode!r} == ready ]] && echo 42 || true ;;\n"
                "  *'/artifacts/42/zip'*) : ;;\n"
                f"  *'/jobs?per_page=100'*) [[ {mode!r} == active ]] && echo in_progress || echo \"$MODE\" ;;\n"
                "esac\n"
            )
            (fakebin / "gh").chmod(0o755)
            (fakebin / "unzip").write_text(
                "#!/bin/bash\n"
                'dest="${@: -1}"\n'
                'mkdir -p "$dest"\n'
                'touch "$dest/Info.plist"\n'
            )
            (fakebin / "unzip").chmod(0o755)
            script = (
                f"sleep() {{ echo \"$1\" >> {sleep_log}; SECONDS=$((SECONDS+$1)); }}\n"
                + self._script()
            )
            env = dict(os.environ)
            env.update({
                "PATH": f"{fakebin}:{env['PATH']}", "RUN": "repos/o/r/actions/runs/1",
                "ATTEMPT": "1", "JOB": "CmuxMobileLinkFFI.xcframework (build fleet)",
                "ARTIFACT": "cmux-next-ios-link-ffi-xcframework", "RUNNER_TEMP": str(root),
                "RUNNER_OS": "Linux", "GITHUB_REPOSITORY": "o/r", "GITHUB_OUTPUT": str(root / "out"),
                "MODE": "failed" if mode == "failed" else mode,
            })
            result = subprocess.run(["bash", "-c", script], cwd=root, env=env, text=True, capture_output=True, timeout=10)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            calls = log.read_text().splitlines() if log.exists() else []
            sleeps = sleep_log.read_text().splitlines() if sleep_log.exists() else []
            output = (root / "out").read_text() if (root / "out").exists() else ""
            return result.stdout, calls, sleeps, output

    def test_queued_and_failed_exit_without_polling(self) -> None:
        for mode in ("queued", "failed"):
            with self.subTest(mode=mode):
                stdout, calls, sleeps, output = self._run(mode)
                self.assertEqual(len(calls), 2)
                self.assertEqual(sleeps, [])
                self.assertIn("building it here", stdout)

    def test_ready_artifact_is_used_without_wait(self) -> None:
        stdout, calls, sleeps, output = self._run("ready")
        self.assertEqual(len(calls), 2)
        self.assertEqual(sleeps, [])
        self.assertIn("hit=true", output)

    def test_active_job_stops_at_240_seconds(self) -> None:
        stdout, calls, sleeps, output = self._run("active")
        self.assertEqual(len(calls), 18)
        self.assertEqual(sleeps, ["30"] * 8)
        self.assertIn("within 240 s", stdout)


class ShellTests(unittest.TestCase):
    def test_redirections_and_literals_in_quoted_command_substitutions(self) -> None:
        poll = "while :; do gh api rate_limit; sleep 1; done"
        for command in ("cat <<<WORD", "echo '<<EOF'", 'echo "<<EOF"', "echo ok # <<EOF"):
            with self.subTest(command=command):
                self.assertTrue(shell_polls(f'value="$(\n{command}\ntrue\n)"\n{poll}'))
        # The quotes, close parenthesis and apparent shell commands in this body are literal.
        body = f'cat <<-\'EOF\'\n\t)" {poll}\n\tEOF'
        self.assertIsNone(shell_polls(f'value="$({body}\n)"'))
        self.assertTrue(shell_polls(f'value="$({body}\n)"\n{poll}'))

    def test_loops_that_sleep_and_call(self) -> None:
        self.assertTrue(shell_polls('until gh run view "$id" --json status | grep -q completed; do\n  sleep 30\ndone\n'))
        self.assertTrue(shell_polls("x=1; while true; do gh api rate_limit; sleep 5; done"))
        nested = ("for i in 1 2 3; do\n  for j in a b; do\n    echo $j\n  done\n"
                  "  gh api repos/o/r/actions/runs >/dev/null\n  sleep 10\ndone\n")
        self.assertTrue(shell_polls(nested))
        self.assertTrue(shell_polls('for _ in 1 2; do\n  s="$(gh run view 1 --json status)"\n  sleep 5\ndone\n'))
        self.assertTrue(shell_polls("for i in 1 2; do curl -s https://api.github.com/repos/o/r; sleep 3; done"))

    def test_a_call_outside_the_sleeping_loop_is_not_polling(self) -> None:
        self.assertIsNone(shell_polls('for f in *.txt; do\n  wc -l "$f"\ndone\ngh api rate_limit\n'))
        self.assertIsNone(shell_polls("for i in 1 2; do sleep 1; done\n"))
        self.assertIsNone(shell_polls("gh api rate_limit\nfor i in 1 2 3; do\n  sleep 5\ndone\n"))

    def test_quoted_and_commented_keywords_do_not_end_a_loop(self) -> None:
        self.assertTrue(shell_polls('while true; do\n  echo "not done yet"\n  gh api x\n  sleep 5\ndone\n'))
        self.assertTrue(shell_polls("while true; do\n  # done waiting?\n  gh api x\n  sleep 5\ndone\n"))
        self.assertIsNone(shell_polls('for i in 1 2; do\n  echo "gh api x; sleep 5"\ndone\n'))

    def test_helpers_count_only_when_called(self) -> None:
        helper = ('state() {\n  gh run view "$1" --json status\n}\n'
                  "for _ in 1 2 3; do\n  state 42 | grep -q completed && break\n  sleep 15\ndone\n")
        self.assertTrue(shell_polls(helper))
        nap = "nap() {\n  sleep 15\n}\nwhile true; do\n  gh api repos/o/r/actions/runs\n  nap\ndone\n"
        self.assertTrue(shell_polls(nap))
        unindented = "function state {\ngh api x\n}\nwhile true; do\nstate\nsleep 5\ndone\n"
        self.assertTrue(shell_polls(unindented))
        brace_below = "state()\n{\n  gh api x\n}\nwhile true; do state; sleep 5; done\n"
        self.assertTrue(shell_polls(brace_below))
        # A word that matches a helper's name is not a call to it.
        self.assertIsNone(shell_polls('status() { gh api x; }\nfor status in a b; do\n  echo "waiting for status"\n'
                                      "  sleep 5\ndone\n"))
        # A one-line helper ends at its closing brace.
        self.assertIsNone(shell_polls("nap() { sleep 5; }\n  gh api x\nfor i in 1 2; do nap; done\n"))

    def test_a_call_or_sleep_through_a_wrapper_path_or_shell_is_read(self) -> None:
        # Sweep of cmux#40784 F1: the loop's commands were matched by a hand-rolled word scan, so a wrapper, a path
        # or a shell's -c text hid the call or the sleep. They are read by tests/shell_invocations.py now.
        for form, body in (
                ("env", "env GH_PAGER= gh api x; sleep 5"),
                ("a path", "/usr/bin/gh run list; sleep 5"),
                ("timeout", "timeout 30 gh api x; sleep 5"),
                ("command in a substitution", 's="$(command gh run view 1)"; sleep 5'),
                ("bash -c", "bash -c 'gh api x'; sleep 5"),
                ("eval", "eval 'gh api x'; sleep 5"),
                ("a sleep through nice", "gh api x; nice -n 5 sleep 5"),
                ("a sleep at a path", "gh api x; /bin/sleep 5"),
                ("curl through env", "env -u X curl -s https://api.github.com/repos/o/r; sleep 5"),
                ("an option before the verb", "gh -R o/r run list; sleep 5"),
                ("a helper through command", "command state; sleep 5")):
            with self.subTest(form):
                script = f"state() {{ gh api x; }}\nwhile true; do\n  {body}\ndone\n"
                self.assertTrue(shell_polls(script), script)
        # Content the reader cannot read may call the API and may sleep (fail closed).
        for form, body in (("a script at a variable path", 'bash "$probe" look; sleep 5'),
                           ("a sourced file", 'source "$lib"; sleep 5'),
                           ("eval of a variable, with a call", 'gh api x; eval "$wait"')):
            with self.subTest(form):
                self.assertTrue(shell_polls(f"while true; do\n  {body}\ndone\n"))
        for form, body in (("gh echoed", "echo gh api x; sleep 5"), ("sleep echoed", "gh api x; echo sleep 5"),
                           ("gh in a string", "printf '%s' 'gh api x'; sleep 5")):
            with self.subTest(form):
                self.assertIsNone(shell_polls(f"while true; do\n  {body}\ndone\n"))

    def test_a_python_heredoc_is_read_as_python(self) -> None:
        script = ("python3 - <<'PY'\nimport time, subprocess\nfor _ in range(5):\n"
                  "    subprocess.run(['gh', 'api', 'x'])\n    time.sleep(5)\nPY\n")
        self.assertTrue(shell_polls(script))
        self.assertIsNone(shell_polls("python3 - <<'PY'\nimport time\nfor _ in range(5):\n    time.sleep(1)\nPY\ngh api x\n"))


class PythonTests(unittest.TestCase):
    def test_python_loops_and_helpers(self) -> None:
        py = ("import time\ndef runs():\n    return gh_json('api', 'x')\n\n"
              "for _ in range(10):\n    runs()\n    time.sleep(5)\n")
        self.assertTrue(python_polls(py))
        self.assertIsNone(python_polls("import time\nfor _ in range(3):\n    time.sleep(1)\nurllib.request.urlopen(u)\n"))
        self.assertIsNone(python_polls("import time\ndef runs():\n    print('runs')\nfor _ in range(3):\n"
                                       "    print('runs')\n    time.sleep(1)\n"))
        multiline = ("import time\ndef state(\n    a,\n    b,\n):\n    return urllib.request.urlopen(a)\n"
                     "while True:\n    state(1, 2)\n    time.sleep(5)\n")
        self.assertTrue(python_polls(multiline))
        # The deadline transport is an HTTP call too, buffered or streamed (scripts/ci/deadline_http.py).
        for call in ("deadline_http.request(u, 30)",
                     "with deadline_http.stream(u, 30) as answer:\n        answer.read()"):
            with self.subTest(call=call):
                self.assertTrue(python_polls(f"import time\nwhile True:\n    {call}\n    time.sleep(5)\n"))

    def test_a_nested_helper_does_not_hide_the_global_one(self) -> None:
        py = ("import time\ndef state():\n    return gh_json('api', 'x')\ndef unused():\n    def state():\n"
              "        return 1\n    return state()\nwhile True:\n    state()\n    time.sleep(5)\n")
        self.assertTrue(python_polls(py))


class JavaScriptTests(unittest.TestCase):
    def test_javascript_loops_and_helpers(self) -> None:
        coalescer = """
const activeRuns = async () => (await github.rest.actions.listWorkflowRuns({ owner, repo, workflow_id })).data;
for (let attempt = 0; attempt < 48; attempt += 1) {
  const runs = await activeRuns();
  await sleep(15000);
}
"""
        self.assertTrue(js_polls(coalescer))
        later = "for (let i = 0; i < 3; i++) {\n  await sleep(1000);\n}\nawait github.rest.issues.get({});\n"
        self.assertIsNone(js_polls(later))
        words = ("function status() { return github.rest.repos.get({}); }\n"
                 "for (const x of xs) {\n  console.log('waiting for status');\n  await sleep(5);\n}\n")
        self.assertIsNone(js_polls(words))
        method = ("function status() { return github.rest.repos.get({}); }\n"
                  "while (true) {\n  core.status();\n  await sleep(5);\n}\n")
        self.assertIsNone(js_polls(method))


class TokenTests(unittest.TestCase):
    def test_an_api_url_variable_is_the_api(self) -> None:
        loop = 'for _ in 1 2; do curl -u "x:$GH_TOKEN" "$API_URL/repos/x/runs/1"; sleep 5; done\n'
        own = {"GH_TOKEN": "${{ github.token }}"}
        self.assertTrue(step_polls({"run": loop, "env": dict(own, API_URL="${{ github.api_url }}")}, {}, {}))
        self.assertTrue(step_polls({"run": loop, "env": own}, {"env": {"API_URL": "https://api.github.com"}}, {}))
        self.assertIsNone(step_polls({"run": loop, "env": dict(own, API_URL="https://files.cmux.com")}, {}, {}))
        assigned = 'API="${GITHUB_API_URL}/repos/x"\n' + loop.replace("$API_URL/repos/x", "$API")
        self.assertTrue(step_polls({"run": assigned, "env": own}, {}, {}))
        retry = 'post() { for ((a = 1; a <= 6; a++)); do curl -X POST "$API/statuses/s"; sleep 5; done; }\npost\n'
        self.assertTrue(step_polls({"run": retry, "env": dict(own, API="${{ github.api_url }}/repos/x")}, {}, {}))

    def test_a_loop_takes_on_the_repository_scripts_it_runs(self) -> None:
        import tempfile
        from github_token_polling import Scripts
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "scripts").mkdir()
            (root / "scripts" / "look.sh").write_text('gh api "repos/x/releases/tags/t"\n')
            (root / "scripts" / "outer.sh").write_text("bash scripts/look.sh\n")
            (root / "scripts" / "quiet.sh").write_text("echo hi\n")
            (root / "scripts" / "wait.py").write_text(
                "import time, subprocess\nfor _ in range(3):\n    subprocess.run(['gh', 'api', 'x'])\n    time.sleep(5)\n")
            own = {"GH_TOKEN": "${{ github.token }}"}
            scripts = Scripts(root)
            calls = 'check() { scripts/outer.sh; }\nfor _ in $(seq 1 45); do sleep 120; check; done\n'
            self.assertTrue(step_polls({"run": calls, "env": own}, {}, {}, scripts))
            quiet = "for _ in 1 2; do sleep 1; ./scripts/quiet.sh; done\n"
            self.assertIsNone(step_polls({"run": quiet, "env": own}, {}, {}, scripts))
            self.assertIn("scripts/wait.py", step_polls({"run": "python3 scripts/wait.py\n", "env": own}, {}, {}, scripts))
            app = {"GH_TOKEN": "${{ steps.app.outputs.token }}"}
            self.assertIsNone(step_polls({"run": calls, "env": app}, {}, {}, scripts))

    def test_a_wrapper_script_is_followed_into_the_command_it_runs(self) -> None:
        from github_token_polling import script_paths
        self.assertEqual(script_paths("bash scripts/create-dmg-kit.sh run bash scripts/ci/nightly-steps/x.sh"),
                         ["scripts/create-dmg-kit.sh", "scripts/ci/nightly-steps/x.sh"])
        self.assertEqual(script_paths("bash scripts/a.sh --flag"), ["scripts/a.sh"])

    def test_a_followed_script_sees_the_callers_api_url(self) -> None:
        import tempfile
        from github_token_polling import Scripts
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "scripts").mkdir()
            (root / "scripts" / "api.sh").write_text('curl -H "Authorization: Bearer $GH_TOKEN" "$API_URL/repos/x"\n')
            step = {"run": "for _ in 1 2; do scripts/api.sh; sleep 5; done\n",
                    "env": {"GH_TOKEN": "${{ github.token }}", "API_URL": "${{ github.api_url }}"}}
            self.assertTrue(step_polls(step, {}, {}, Scripts(root)))
            step["env"]["API_URL"] = "https://files.cmux.com"
            self.assertIsNone(step_polls(step, {}, {}, Scripts(root)))

    def test_a_heredoc_inside_a_shell_loop_is_part_of_the_loop(self) -> None:
        own = {"GH_TOKEN": "${{ github.token }}"}
        py = ("for _ in 1 2 3; do\n  python3 - <<'PY'\nimport urllib.request\n"
              "urllib.request.urlopen('https://api.github.com/repos/x')\nPY\n  sleep 5\ndone\n")
        self.assertTrue(step_polls({"run": py, "env": own}, {}, {}))
        js = ("for _ in 1 2 3; do\n  node <<'JS'\nawait github.rest.repos.get({})\nJS\n  sleep 5\ndone\n")
        self.assertTrue(step_polls({"run": js, "env": own}, {}, {}))
        text = "for _ in 1 2 3; do\n  cat > f <<'EOF'\ncurl https://api.github.com\nEOF\n  sleep 5\ndone\n"
        self.assertIsNone(step_polls({"run": text, "env": own}, {}, {}))

    def test_python_methods_and_bound_callables_are_followed(self) -> None:
        method = ("import time, urllib.request\n"
                  "class Api:\n"
                  "    def jobs(self):\n"
                  "        return urllib.request.urlopen('https://api.github.com/x')\n"
                  "def main(api):\n"
                  "    while True:\n"
                  "        api.jobs()\n"
                  "        time.sleep(30)\n")
        self.assertTrue(python_polls(method))
        default = ("import time, urllib.request\n"
                   "def call(path, *, sleep=time.sleep, opener=urllib.request.urlopen):\n"
                   "    for attempt in range(3):\n"
                   "        opener(path)\n"
                   "        sleep(5)\n")
        self.assertTrue(python_polls(default))
        indirect = ("import time, urllib.request\n"
                    "def http_api(path):\n"
                    "    return urllib.request.urlopen(path)\n"
                    "def upsert(api=http_api):\n"
                    "    for _ in range(4):\n"
                    "        api('/x')\n"
                    "        time.sleep(2)\n")
        self.assertTrue(python_polls(indirect))
        wrapper = ("import subprocess, time\n"
                   "class GitHub:\n"
                   "    def gh(self, *args):\n"
                   "        return subprocess.run(['gh', *args])\n"
                   "    def runs(self):\n"
                   "        return self.gh('api', 'repos/x/actions/runs')\n"
                   "def wait(gh):\n"
                   "    while True:\n"
                   "        time.sleep(15)\n"
                   "        gh.runs()\n")
        self.assertTrue(python_polls(wrapper))
        local = ("import time\n"
                 "class Clock:\n"
                 "    def tick(self):\n"
                 "        return 1\n"
                 "def main(c):\n"
                 "    while True:\n"
                 "        c.tick()\n"
                 "        time.sleep(1)\n")
        self.assertIsNone(python_polls(local))

    def test_the_innermost_token_wins(self) -> None:
        job = {"env": {"GH_TOKEN": "${{ github.token }}"}}
        self.assertTrue(calls_with_own_token({}, job, {}))
        self.assertFalse(calls_with_own_token({"env": {"GH_TOKEN": "${{ steps.app.outputs.token }}"}}, job, {}))
        self.assertTrue(calls_with_own_token({"env": {"GITHUB_TOKEN": "${{ secrets.GITHUB_TOKEN }}"}}, {}, {}))

    def test_gh_prefers_a_non_empty_gh_token(self) -> None:
        workflow = {"env": {"GITHUB_TOKEN": "${{ secrets.GITHUB_TOKEN }}"}}
        self.assertFalse(calls_with_own_token({"env": {"GH_TOKEN": "${{ steps.app.outputs.token }}"}}, {}, workflow))
        self.assertTrue(calls_with_own_token({"env": {"GH_TOKEN": "${{ github.token }}",
                                                      "GITHUB_TOKEN": "${{ steps.app.outputs.token }}"}}, {}, {}))
        # An empty GH_TOKEN makes gh fall back to GITHUB_TOKEN.
        self.assertTrue(calls_with_own_token({"env": {"GH_TOKEN": "", "GITHUB_TOKEN": "${{ github.token }}"}}, {}, {}))

    def test_a_script_naming_github_token_is_judged_by_it(self) -> None:
        step = {"env": {"GH_TOKEN": "${{ steps.app.outputs.token }}", "GITHUB_TOKEN": "${{ github.token }}"}}
        self.assertFalse(calls_with_own_token(step, {}, {}, "gh api x"))
        self.assertTrue(calls_with_own_token(step, {}, {}, 'curl -H "Authorization: Bearer $GITHUB_TOKEN" u'))

    def test_a_github_script_step_with_another_token_is_skipped(self) -> None:
        loop = "while (true) { await github.rest.repos.get({}); await sleep(5); }"
        own = {"uses": "actions/github-script@v9", "with": {"script": loop}}
        app = {"uses": "actions/github-script@v9", "with": {"script": loop, "github-token": "${{ steps.app.outputs.token }}"}}
        self.assertTrue(step_polls(own, {}, {}))
        self.assertIsNone(step_polls(app, {}, {}))


if __name__ == "__main__":
    unittest.main()
