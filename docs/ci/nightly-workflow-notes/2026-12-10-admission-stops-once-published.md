# Admission stops waiting once its commit is in the appcasts

Where: nightly.yml, the admission step that sets ADMIT_PUBLISHED_EVERY_S.

RFD 0021 (What a NEXT nightly waits on, Option 4: bounded queues). The reservation is per source, so the run it waits on is building this same commit, and once that run publishes, waiting has no purpose. Run 48146752548 (2026-12-08) waited 72 min (19:54 to 21:06Z) on such a reservation, under the 6 h bound, and only then found its commit already published and skipped. So this checks the appcasts first, and again every ADMIT_PUBLISHED_EVERY_S while it waits, and stops the wait as soon as they carry this commit. The 6 h bound stays for an owner that fails, so that a retry still takes the source over. Detector: tests/test_nightly_admission_stops_when_published.py.
