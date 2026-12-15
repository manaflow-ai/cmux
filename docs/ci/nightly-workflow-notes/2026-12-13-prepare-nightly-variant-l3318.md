# nightly.yml, job `prepare-nightly-variant`: note moved out of the workflow

This note sat above `if: always() && (needs.prepare-nightly-variant-primary.result == 'failure' || (needs.prepare-nightly-variant-primary.result == 'success' && (needs.decide.outputs.track != 'rc' || needs.decide.outputs.optional_variants != ''))) && needs.decide.outputs.should_build == 'true' && (github.event_name != 'schedule' || github.event.schedule == '47 8 * * *') && needs.decide.outputs.build_only != 'true' && needs.resolve-nightly-cmux-tui-client.outputs.already_published != 'true' && needs.resolve-nightly-cmux-tui-client.outputs.superseded != 'true' && needs.decide.outputs.continue_only != 'true'` in `.github/workflows/nightly.yml` (moved 2026-12-13 to keep the file under the 480,000-byte guard, tests/test_ci_workflow_file_size.py).

All RC variants are required. Successful primary preparation already uploaded every signing input.
