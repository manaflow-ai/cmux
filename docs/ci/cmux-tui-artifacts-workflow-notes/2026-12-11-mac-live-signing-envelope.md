cmuxterm-hq docs/design/nightly-live-updates.md step 1: cmux-tui/<sha>/mac-live.json (written once; `cmux app
try SHA` takes it live) and cmux-tui/channels/mac-live.json (forward only), the same envelope and key with
purpose cmux-mac-live-update. It names the commit's darwin daemon binaries from the manifest (the Cloud
machine channel's trust: the darwin build is not this job's) and live_from, the app commits that can take
them live. Failure fails this delivery job so it can be retried and alerted; builds do not wait on it.
It also names the NIGHTLY's signed Screen Sharing helper of the commit's helper source key under the
top-level key screen_sharing_helper (never in targets, which every older `cmux app try` refuses to grow),
when cmux-tui-team-signed.yml signed one within 20 minutes (scripts/ci/mac-live-screen-sharing-helper.sh):
the app runs screen sharing only from its helper, so a cmux-rd host change goes live only with it. A helper
that could not be copied is a warning: the file still goes out, carrying none.
