# nightly.yml: bounded-below-the-job-s-45-a-build-that

Moved from .github/workflows/nightly.yml to keep it under GitHub's workflow file size limit.

Bounded below the job's 45: a build that has not finished by then is a cold one on a loaded runner, and the
job held its runner slot for the whole 45 (2026-12-08). This check does not block publishing.
