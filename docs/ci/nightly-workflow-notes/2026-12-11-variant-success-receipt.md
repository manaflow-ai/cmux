# nightly.yml: variant-success-receipt

Moved from .github/workflows/nightly.yml to keep it under its size budget (tests/test_ci_workflow_file_size.py).

Per-variant proof that every step above passed. Optional variants can
fail without failing the matrix job, so publication reads this receipt.
