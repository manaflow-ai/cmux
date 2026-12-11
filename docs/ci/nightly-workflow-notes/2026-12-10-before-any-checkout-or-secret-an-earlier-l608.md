# nightly.yml: before-any-checkout-or-secret-an-earlier

Moved from .github/workflows/nightly.yml to keep it under GitHub's workflow file size limit.

Before any checkout or secret: an earlier job's files (a DMG, a feed, notes) never reach this one.
The runner empties its temp dir itself; the workspace stays between jobs on an owned Mac.
