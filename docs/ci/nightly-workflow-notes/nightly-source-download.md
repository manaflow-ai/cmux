# nightly.yml: - &nightly-source-download

Leo, 2026-12-10: asked why it gives up, and that a retry must not restart from the beginning (paraphrased). A download that timed out or
failed is tried again here, in this job, with a longer bound (run 48480828322: one 5 min timeout on
ultra1-glaeda-1), instead of falling to a full checkout or a rerun.
