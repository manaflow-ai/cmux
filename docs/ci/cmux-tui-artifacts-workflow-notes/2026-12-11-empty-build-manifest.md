A push that builds nothing still gets its commit manifest. A run whose key
another run owns defers to it (tree-owner-wait), and a run whose tree is
published skips its build (tree-preflight); neither ran publish, so 14 of
the 17 first-parent feat-cmux-next commits from ed8510c8 to f8a39fdd had no
cmux-tui/<sha>/manifest.json (2026-11-13). This job writes it from the
published tree's bytes, with no build (scripts/ci/adopt_cmux_tui_commit.py),
and attests it as this commit's, as publish does: installers check the
attestation against the commit they expect, so only a run of this commit
can write it. It writes nothing unless every object it names answers 200
now. A deferring run whose owner has not published yet leaves it pending:
the owner re-runs it once the tree is published (rerun-deferred-commits),
and that attempt writes it. One look, no waiting.
