# nightly.yml: a manual nightly-next dispatch takes the one-Mac path

Leo, 2026-12-10: "it's all just too slow. you should just keep building and verifying on [the build Mac]. stop uploading/downloading from github all the time".

decide.cjs (the CI scripts copy) sets `one_job` for a plain workflow_dispatch of nightly-next. The decide job now outputs `push_like`: true for a push, the loop's retry, or any run decide put on the one-job path. The nine gates that read `(github.event_name == 'push' || inputs.nightly_next_loop_retry != '')` read `needs.decide.outputs.push_like == 'true'` instead, so a manual dispatch builds, signs, notarizes, verifies and publishes in one job on one Mac. Before, it took the multi-Mac path, which passes the source (369 MB), signed app (406 MB), remote daemon and DMG (790 MB) between Macs through GitHub artifacts.

One output line replaces nine inline copies of the expression: nightly.yml shrinks by about 100 bytes instead of growing by 487.
