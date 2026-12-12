# nightly.yml: SHA: ${{ needs.early-nightly-webviews.outputs.fixit_nofix == 'true' && needs.early-nightly-webviews.

early-nightly-webviews checks the tip (decide's head), which can be newer than the build commit.
