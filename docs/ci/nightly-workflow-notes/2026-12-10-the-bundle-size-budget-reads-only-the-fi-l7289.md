# nightly.yml: the-bundle-size-budget-reads-only-the-fi

Moved from .github/workflows/nightly.yml to keep it under GitHub's workflow file size limit.

The bundle size budget reads only the final DMG, so it runs beside the smoke and the delta wait; its
verdict is reported after the feed (the "Bundle size budget" step below).
