# nightly.yml: matrix-due

Moved from .github/workflows/nightly.yml to keep it under GitHub's workflow file size limit.
Where: above job `macos-matrix-due`.

Leo, 2026-12-04: "we can just put those like in daily or so instead of e ery nightly run". The matrix runs on the
first nightly-next publish run of each UTC day; this light job decides, and never holds a publish.
