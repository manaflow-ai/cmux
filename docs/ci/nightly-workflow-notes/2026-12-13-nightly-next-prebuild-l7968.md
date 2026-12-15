# nightly.yml, job `nightly-next-prebuild`: note moved out of the workflow

This note sat above `- name: Seed the direct LAN handoff` in `.github/workflows/nightly.yml` (moved 2026-12-13 to keep the file under the 480,000-byte guard, tests/test_ci_workflow_file_size.py).

Seed after upload so the LAN key uses the same artifact identity the signer receives. If both uploads fail,
both sides fall back to the archive digest and the placeholder artifact id.
