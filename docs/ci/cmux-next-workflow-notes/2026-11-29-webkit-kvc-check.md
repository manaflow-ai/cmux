# webkit kvc check

Moved from .github/workflows/cmux-next.yml (the workflow size guard, tests/test_ci_workflow_file_size.py).

Why: manaflow-ai/cmux#65913: a raw KVC write of a private WebKit key raised NSUnknownKeyException and
crashed Nightly; the crash ratchet above only runs in full CI, so this runs on every PR.
