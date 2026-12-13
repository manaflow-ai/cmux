# nightly.yml, job `nightly-next-one`: note moved out of the workflow

This note sat above `- name: Finish the webview checks before any signing secret` in `.github/workflows/nightly.yml` (moved 2026-12-13 to keep the file under the 480,000-byte guard, tests/test_ci_workflow_file_size.py).

No GitHub artifact copy of the unsigned app: the shadow reads the fleet store copy the step above puts
(sign-shadow-submit.sh artifact-put), and nothing downloaded cmux-nightly-prepared-app-shadow-*. That upload
held every NIGHTLY 4-5 min (run 49023447807, 2026-12-12: 21:08:41-21:13:06Z) before signing.
