# nightly.yml: the-name-is-the-one-the-upload-used-pass

Moved from .github/workflows/nightly.yml to keep it under GitHub's workflow file size limit.

The name is the one the upload used, passed as source_artifact: empty when no pack was uploaded
(already published, one-job nightly, a failed pack), so no job asks for one that is not there.
