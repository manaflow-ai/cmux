# 2026-12-12-nightly-next-one

Above `if git -C "$ws" cat-file -e 'HEAD^{tree}' 2>/dev/null \` (job `nightly-next-one`) in `.github/workflows/nightly.yml`.

Self-heal before hard-failing: restore HEAD's tree+index if objects are readable, else clear the corrupt
workspace so warm-checkout.sh clones fresh from the host mirror. Only fail if recovery itself fails.
