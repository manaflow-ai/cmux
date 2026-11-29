# 2026-11-29-actions-read-base-coalesce

In `.github/workflows/cmux-next.yml`, above the line `permissions:`.

actions: read: base-coalesce lists this workflow's runs to re-run a window whose run failed (#55503 missed this caller).
