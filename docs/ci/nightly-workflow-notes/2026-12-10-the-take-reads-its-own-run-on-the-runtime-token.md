# nightly.yml: the take reads its own run on the runtime token

"Take the prebuilt app" runs from actions/github-script so `nightly_prebuild.py take` gets the job's
ACTIONS_RUNTIME_TOKEN and ACTIONS_RESULTS_URL. A run step has neither. With them, take checks for the hand-off and
downloads it from the artifact service that download-artifact uses, and makes no REST read on the repository's one
installation hour. github-script passes its environment to the child process only, never to $GITHUB_ENV.

Run 48530621169 (2026-12-10) failed here after 1503 s of "API rate limit exceeded for installation", although its
prebuild had uploaded the archive at 11:22Z. Handbook: cmuxterm-hq
docs/handbook/own-run-state-read-over-the-shared-rest-bucket.md. Script side: cmux-infra#4434.
