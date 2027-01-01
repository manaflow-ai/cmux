#!/usr/bin/env bash
# autofix-clippy.sh when cargo clippy --fix breaks a crate's tests. rustc's unused_imports fix judges each
# target alone: a re-export only the tests use is unused in the lib build, so --fix deleted it and the lib
# test stopped building (run 46206767346, job 141181012771: E0425 x10 in cmux-tui-core, and the run's
# other clippy fixes were thrown away with it). The fixes are undone and applied again without that lint.
set -euo pipefail
# shellcheck source=scripts/cmux-next/tests/lib/git-fixture.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/git-fixture.sh"  # turns off git's background maintenance in temp repos
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
script="$here/../autofix-clippy.sh"
tmp="$(mktemp -d)"
git_fixture_trap_exit 'rm -rf "$tmp"'
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
fail() { echo "FAIL: $*" >&2; exit 1; }

lib=cmux-tui/crates/x/src/lib.rs
mkdir -p "$tmp/bin"
# A fake cargo: metadata names the crate x. clippy --fix rewrites lib.rs; without `-A unused_imports` it also
# deletes the test-only re-export and the lib test fails to build. FAKE_BROKEN=1: x does not build at all.
cat > "$tmp/bin/cargo" <<'CARGO'
#!/usr/bin/env bash
set -euo pipefail
echo "cargo $*" >> "$FAKE_CALLS"
case "$1" in
  metadata)
    root="$(cd .. && pwd)"
    printf '{"workspace_root":"%s/cmux-tui","workspace_members":["x 0.1.0"],"packages":[{"id":"x 0.1.0","name":"x","manifest_path":"%s/cmux-tui/crates/x/Cargo.toml","dependencies":[],"targets":[{"kind":["lib"],"name":"x","src_path":"%s/cmux-tui/crates/x/src/lib.rs"}]}]}\n' "$root" "$root" "$root"
    ;;
  clippy)
    if [[ " $* " != *" --fix "* ]]; then  # the --affected pre-pass: FAKE_SUGGEST=1 reports a machine-applicable fix in x
      if [[ "${FAKE_SUGGEST:-}" == 1 ]]; then
        echo '{"reason":"compiler-message","package_id":"x 0.1.0","message":{"spans":[],"children":[{"spans":[{"suggestion_applicability":"MachineApplicable"}],"children":[]}]}}'
      fi
      echo '{"reason":"build-finished","success":true}'
      exit 0
    fi
    if [[ "${FAKE_SLOW:-}" == 1 ]]; then sed -i 's/let  x/let x/' crates/x/src/lib.rs; sleep 30; fi
    if [[ "${FAKE_BROKEN:-}" == 1 ]]; then echo "error[E0308]: mismatched types"; exit 101; fi
    sed -i 's/let  x/let x/' crates/x/src/lib.rs
    if [[ " $* " != *" -A unused_imports "* ]]; then
      sed -i '/pub(crate) use inner::helper;/d' crates/x/src/lib.rs
      echo "error[E0425]: cannot find function \`helper\` in this scope"
      echo "error: could not compile \`x\` (lib test) due to 1 previous error"
      exit 101
    fi
    ;;
  fmt) ;;
esac
CARGO
chmod +x "$tmp/bin/cargo"

setup() {
  rm -rf "$tmp/repo"
  git_fixture_init -b feat "$tmp/repo"
  mkdir -p "$tmp/repo/$(dirname "$lib")"
  printf 'mod inner;\npub(crate) use inner::helper;\nfn f() { let  x = 1; }\n' > "$tmp/repo/$lib"
  (cd "$tmp/repo" && git add -A && git commit -q -m base)
  : > "$tmp/calls"
}
run() { echo "$lib" | env PATH="$tmp/bin:$PATH" FAKE_CALLS="$tmp/calls" "$@" bash "$script" "$tmp/repo" 2>"$tmp/err"; }

# 1. The fixes broke the lib test: they are applied again without unused_imports, and kept.
setup
out="$(run)" || fail "autofix-clippy failed: $out $(cat "$tmp/err")"
[[ "$out" != *"left:"* ]] || fail "a fix that broke only by unused_imports was left: $out $(cat "$tmp/err")"
grep -qF 'pub(crate) use inner::helper;' "$tmp/repo/$lib" || fail "the test-only re-export was deleted: $(cat "$tmp/repo/$lib")"
grep -qF 'let x = 1' "$tmp/repo/$lib" || fail "the other clippy fix was not kept: $(cat "$tmp/repo/$lib")"
[[ "$out" == *"fixed: cargo clippy --fix $lib"* ]] || fail "the kept fix is not reported: $out"
[[ "$(grep -c 'clippy --fix' "$tmp/calls")" == 2 ]] || fail "clippy did not run exactly twice: $(cat "$tmp/calls")"

# 2. A crate that does not build before any fix is still left, once, with nothing changed.
setup
out="$(run FAKE_BROKEN=1)" || fail "autofix-clippy failed on a broken crate: $out"
[[ "$out" == *"left: cargo clippy --fix could not build x"* ]] || fail "a broken crate was not left: $out"
[[ "$(grep -c 'clippy --fix' "$tmp/calls")" == 1 ]] || fail "a crate broken before any fix was retried: $(cat "$tmp/calls")"
[[ -z "$(git -C "$tmp/repo" status --porcelain)" ]] || fail "a broken crate's tree was changed"

# 3. A clippy build past CMUX_AUTOFIX_CLIPPY_BUDGET_S (a cold whole-workspace build, run 46278765736) is
# stopped, left once with its edits undone, and not retried, so the other repairs still land.
setup
start=$(date +%s)
out="$(run FAKE_SLOW=1 CMUX_AUTOFIX_CLIPPY_BUDGET_S=2)" || fail "autofix-clippy failed past its budget: $out $(cat "$tmp/err")"
(($(date +%s) - start < 20)) || fail "the budget did not stop clippy"
[[ "$out" == *"left: cargo clippy --fix ran past its 2s budget on x"* ]] || fail "an over-budget clippy was not left: $out"
[[ "$(grep -c 'clippy --fix' "$tmp/calls")" == 1 ]] || fail "an over-budget clippy was retried: $(cat "$tmp/calls")"
[[ -z "$(git -C "$tmp/repo" status --porcelain)" ]] || fail "an over-budget clippy's edits were kept"

# 4. --affected (the base autofix): a plain clippy pass picks the packages with a machine-applicable suggestion, and
# --fix runs only on them, with the seed's flags (run 46641470880: --fix on --workspace rechecked every crate over a
# warm seed). No suggestion: no --fix at all.
setup
setup
echo "$lib" | env PATH="$tmp/bin:$PATH" FAKE_CALLS="$tmp/calls" bash "$script" --affected "$tmp/repo" >"$tmp/out" 2>"$tmp/err" \
  || fail "autofix-clippy --affected failed: $(cat "$tmp/out" "$tmp/err")"
grep -q 'clippy --locked --all-targets .*--message-format=json -- .*--cap-lints warn' "$tmp/calls" \
  || fail "--affected ran no plain pass with the seed's flags: $(cat "$tmp/calls")"
! grep -q 'clippy --fix' "$tmp/calls" || fail "--fix ran with no machine-applicable suggestion: $(cat "$tmp/calls")"
setup
echo "$lib" | env PATH="$tmp/bin:$PATH" FAKE_CALLS="$tmp/calls" FAKE_SUGGEST=1 bash "$script" --affected "$tmp/repo" >"$tmp/out" 2>"$tmp/err" \
  || fail "autofix-clippy --affected failed: $(cat "$tmp/out" "$tmp/err")"
grep -q 'clippy --fix .* -p x -- .*--cap-lints warn' "$tmp/calls" || fail "--fix did not run on x with the seed's flags: $(cat "$tmp/calls")"
grep -qF 'let x = 1' "$tmp/repo/$lib" || fail "the --affected fix was not kept: $(cat "$tmp/repo/$lib")"

echo "PASS autofix-clippy"
