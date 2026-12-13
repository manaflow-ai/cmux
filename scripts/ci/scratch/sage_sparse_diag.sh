#!/usr/bin/env bash
# Diagnostic: reproduce the nightly helpers sparse blobless checkout and run Cargo's package walk.
set -uo pipefail
src="$PWD"; sha="$(git rev-parse HEAD)"
git version; command -v cargo || true; cargo --version || true
git -C "$src" config uploadpack.allowFilter true
git -C "$src" config uploadpack.allowAnySHA1InWant true
d="$(mktemp -d)"
git clone -q --no-checkout --filter=blob:none "file://$src" "$d/r"
cd "$d/r"
git config core.sparseCheckout true
printf '/.cargo/\n/.github/actions/setup-cmux-tui-rust/\n/Native/OptChat/\n/cmux-tui/\n/scripts/\n/.gitmodules\n' > .git/info/sparse-checkout
git checkout -q "$sha"
echo "== skip-worktree flags of .gitignore entries"; git ls-files -s -t | grep -E '(^|/)[.]gitignore$' | cut -c1 | sort | uniq -c
echo "== script"; bash .github/actions/setup-cmux-tui-rust/sparse-gitignore-blobs.sh .
echo "== presence of all .gitignore blobs"; git ls-files -s | grep -E '[.]gitignore$' | awk '{print $2}' | GIT_NO_LAZY_FETCH=1 git cat-file --batch-check | awk '{print $2}' | sort | uniq -c
echo "== symlink .gitignore entries"; git ls-files -s | grep -E '^120000 .*[.]gitignore$' || echo none
echo "== cargo walk optchat-chief"; (cd Native/OptChat/optchat-chief && mkdir -p target && cargo package --list --allow-dirty --no-verify 2>&1 | tail -12)
echo "== cargo walk cmux-rd-host"; (cd cmux-tui/crates/cmux-rd-host && mkdir -p target && cargo package --list --allow-dirty --no-verify 2>&1 | tail -12)
echo "== cargo check optchat-chief"; (cd Native/OptChat/optchat-chief && timeout 900 cargo check --locked --release --bin optchat-chief 2>&1 | grep -v -E '^\s+(Compiling|Checking|Downloaded|Downloading)' | tail -25)
