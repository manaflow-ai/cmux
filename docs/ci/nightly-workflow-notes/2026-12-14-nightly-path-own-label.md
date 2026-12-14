# nightly.yml: the NIGHTLY's critical-path control jobs take cmux-linux-nightly

Jobs: `resolve-nightly-cmux-tui-client` (nightly-next, one job), `early-nightly-webviews` (anchor
`&nightly-path-runner`) and `admit-nightly-next-source`.

Leo, 2026-12-13: "continue improving our ci... make it faster and faster!!!! <15 minute nightlies!!!"

GitHub hands a one-job runner to the oldest queued job whose labels the runner has. These three jobs asked for
cmux-need-secret-nightly and cmux-need-xl, which cmux-tui artifacts' tree jobs on feat-cmux-next also ask for. The
owned scaler starts the NIGHTLY's jobs first, but a runner it started for resolve ran whichever older tree job fit:
on 2026-12-14 it started ten runners for one resolve job in seven minutes, and tree jobs (select binary targets, the
commit manifest writer and checker) took each one. Across that day's published nightlies these jobs waited a mean of
two to three minutes, up to ten, for about one minute of work, on the path before the compile.

cmux-linux-nightly is the NIGHTLY's own Linux label: every owned Linux host serves it first, and outside nightly.yml
only nightly-pr-build.yml's tip push jobs name it. `macos-matrix-dmg` (a wait of up to 250 minutes) keeps the old
labels, so it never holds a runner the path needs. Detector: tests/test_nightly_path_own_label.py.
