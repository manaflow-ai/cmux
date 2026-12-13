# nightly.yml, job `nightly-next-one`: note moved out of the workflow

This note sat above `if: "always() && !cancelled() && needs.decide.result == 'success' && needs.decide.outputs.one_job == 'true' && needs.resolve-nightly-cmux-tui-client.result == 'success' && needs.resolve-nightly-cmux-tui-client.outputs.already_published != 'true' && needs.resolve-nightly-cmux-tui-client.outputs.superseded != 'true' && (needs.admit-nightly-next-source.result == 'skipped' || needs.admit-nightly-next-source.result == 'success' && needs.admit-nightly-next-source.outputs.published != 'true') && needs.nightly-next-build.result != 'cancelled' && needs.nightly-next-prebuild.result != 'cancelled'"` in `.github/workflows/nightly.yml` (moved 2026-12-13 to keep the file under the 480,000-byte guard, tests/test_ci_workflow_file_size.py).

The selected producer may be skipped or fail when the signer must compile its own fallback. `always()` and
non-cancelled result checks keep the signer runnable instead of GitHub's implicit success() skipping it.
