# nightly.yml: Take the prebuilt app starts from actions/github-script

"Take the prebuilt app" ran as a `run:` step, so it had no runtime token (ACTIONS_RUNTIME_TOKEN, ACTIONS_RESULTS_URL).
nightly_prebuild.py then read the hand-off over REST on the repository's shared hour instead of the artifact service
download-artifact uses (OwnRun, fetch_run_artifact.py), and warned "no runtime token (start take from an
actions/github-script step)".

Run 48757528629 (2026-12-11), nightly-next-one: the first REST read took a 403 (rate-limited until 11:03Z) at
10:51Z, the R2 hand-off was absent (the build job ran an older CI script copy that does not publish it), and the
REST archive download (download-run-artifact.py) got connection resets: 0 of
723 MB in 1018 s, then 418 MB in the 407 s left. The step failed at 11:27Z after 36 min, and "Finish the signed-app
checks" failed because the checks never started.

Started from github-script, the step has the job's runtime token: the archive comes from the artifact service with no
call on the shared hour. The script is unchanged; prebuild-take.sh still writes hit= to GITHUB_OUTPUT.
