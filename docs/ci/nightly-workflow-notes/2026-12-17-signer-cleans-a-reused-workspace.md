# nightly.yml: the signer's cleanup of a reused workspace

Moved from .github/workflows/nightly.yml to keep it under GitHub's workflow file size limit.

No checkout cleans a reused workspace. Even a failed download must leave no old keychain script.
A runner's _work can point to a mounted volume. Compare directory identities and stay in cwd.
