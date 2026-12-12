# nightly.yml: 2026-12-11-the-language-packs-are-content-addressed

Moved from .github/workflows/nightly.yml to keep it under its size budget (tests/test_ci_workflow_file_size.py).

The language packs are content addressed and need nothing from the download publish: they upload beside it,
and the step before the feed write joins them (the app's pin never names an unpublished pack).
