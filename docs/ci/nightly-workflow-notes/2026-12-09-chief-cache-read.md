# nightly.yml: chief-cache-read

Moved from .github/workflows/nightly.yml to keep it under GitHub's workflow file size limit.
Where: job `nightly-next-prebuild`, before `- *x37`.

No "Save the OptChat Chief cache" here: nightly-next-one saves it when it compiles; the guest only reads it.
