# 2026-11-29-private-kvc-check

Above `- name: Private KVC is checked` in job `checks` in `.github/workflows/cmux-next.yml`.

manaflow-ai/cmux#65913: a raw KVC write of a private WebKit key raised NSUnknownKeyException and crashed Nightly; the crash ratchet above only runs in full CI, so this runs on every PR.
