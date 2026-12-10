# nightly.yml: a manual nightly-next dispatch takes the one-Mac path

Leo, 2026-12-10: "it's all just too slow. you should just keep building and verifying on [the build Mac]. stop uploading/downloading from github all the time".

The nine gates that read `(github.event_name == 'push' || inputs.nightly_next_loop_retry != '')` also pass when decide set `one_job`. `ONE_JOB_DISPATCH: 1` on decide's step tells decide.cjs (cmux-infra's CI copy) that this workflow has those gates, so it may set `one_job` for a plain workflow_dispatch of nightly-next. Such a run then builds, signs, notarizes, verifies and publishes in one job on one Mac. Before, it took the multi-Mac path, which passes the source (369 MB), signed app (406 MB), remote daemon and DMG (790 MB) between Macs through GitHub artifacts.

Until decide.cjs reads `ONE_JOB_DISPATCH`, nothing changes: `one_job` stays false for a dispatch.
