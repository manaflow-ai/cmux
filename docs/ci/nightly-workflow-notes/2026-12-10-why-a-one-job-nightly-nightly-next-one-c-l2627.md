# nightly.yml: why-a-one-job-nightly-nightly-next-one-c

Moved from .github/workflows/nightly.yml to keep it under GitHub's workflow file size limit.

Why: a one-job nightly (nightly-next-one) checks out build_sha itself; only the non-gating shelf check
would read this pack, and it checks out on a miss. Skipping it takes 18-52 s off the path to the compile.
