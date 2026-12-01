#!/usr/bin/env bash
# fixture.sh SHAPE ID: makes one cell's folder in the mac sandbox and prints the chat's cwd. An
# owner/name origin is a bare repository behind the rig's own `git daemon` (no network).
set -euo pipefail
shape=$1; id=$2
G=git://127.0.0.1:${MM_GIT_PORT:?MM_GIT_PORT}
B=$HOME/Projects/mm/$id
rm -rf "$B"; mkdir -p "$B"; cd "$B"
exec 3>&1 1>&2
base_files() { mkdir -p src docs; echo "probe-$id" > .probe; echo "hello $id" > README.md; printf 'fn main(){}\n' > src/main.rs
  printf '#!/bin/sh\necho run\n' > run.sh; chmod +x run.sh; echo doc > docs/a.md; }
server_repo() { # NAME: a bare repo on the stand-in server with one commit on main
  local bare=/srv/git/$1; rm -rf "$bare"; mkdir -p "$(dirname "$bare")"; git init -q --bare -b main "$bare"
  local t; t=$(mktemp -d); git init -q -b main "$t"; (cd "$t"; echo "seed $1" > SEED.md; git add -A; git commit -qm seed; git push -q "$bare" main); rm -rf "$t"; }
clone_branch() { # SLUG DIR: clone and make a branch with the base files committed
  server_repo "$1.git"; git clone -q "$G/$1.git" "$2"; cd "$2"; git checkout -q -b "feat/$id"; base_files; git add -A; git commit -qm "work $id"; }
case "$shape" in
  gh_clean) clone_branch "mmorg/$id" repo; pwd >&3 ;;
  gh_main)  server_repo "mmorg/$id.git"; git clone -q "$G/mmorg/$id.git" repo; cd repo; base_files; git add -A; git commit -qm "local on main"; pwd >&3 ;;
  gh_dirty) clone_branch "mmorg/$id" repo
    printf 'build/\n*.log\n.env\n' > .gitignore; git add .gitignore; git commit -qm ignore
    echo stashed >> README.md; git stash -q; echo "edit" >> src/main.rs; echo staged > staged.txt; git add staged.txt
    echo untracked > untracked.txt; mkdir -p build; echo out > build/out.bin; echo log > debug.log; echo SECRET=1 > .env; git rm -q --cached docs/a.md 2>/dev/null || true; rm -f docs/a.md
    pwd >&3 ;;
  nonslug) server_repo "grp/sub/$id.git"; git clone -q "$G/grp/sub/$id.git" repo; cd repo; git checkout -q -b "feat/$id"; base_files; git add -A; git commit -qm work; git tag v1; pwd >&3 ;;
  no_origin) mkdir repo; cd repo; git init -q -b trunk; base_files; git add -A; git commit -qm one; git checkout -q -b side; echo s > side.txt; git add -A; git commit -qm side; git checkout -q trunk; pwd >&3 ;;
  plain) mkdir dir; cd dir; base_files; mkdir -p empty deep/a/b; echo x > deep/a/b/c.txt; pwd >&3 ;;
  over_bound_plain) mkdir dir; cd dir; base_files; head -c 73400320 /dev/urandom > big.bin; pwd >&3 ;;
  big_plain) mkdir dir; cd dir; base_files; head -c 2147483648 /dev/urandom > big.bin; pwd >&3 ;;
  nodemod_plain) mkdir dir; cd dir; base_files; mkdir -p node_modules; (cd node_modules; for i in $(seq 1 200); do mkdir -p "p$i/lib"; for j in $(seq 1 100); do echo "module.exports=$j" > "p$i/lib/f$j.js"; done; done); pwd >&3 ;;
  small_many_plain) mkdir dir; cd dir; base_files; mkdir -p data; (cd data; for i in $(seq 1 200); do mkdir -p "d$i"; for j in $(seq 1 100); do echo "$i $j" > "d$i/f$j.txt"; done; done); pwd >&3 ;;
  big_git) clone_branch "mmorg/$id" repo; head -c 1073741824 /dev/urandom > big.bin; git add big.bin; git commit -qm big
    printf 'node_modules/\n' > .gitignore; git add .gitignore; git commit -qm ign; mkdir -p node_modules; (cd node_modules; for i in $(seq 1 100); do mkdir -p "p$i"; for j in $(seq 1 100); do echo $j > "p$i/f$j.js"; done; done); pwd >&3 ;;
  worktree) clone_branch "mmorg/$id" main; cd ..; git -C main worktree add -q -b "lane/$id" "$B/lane"; cd lane; echo lane > lane.txt; git add -A; git commit -qm lane; pwd >&3 ;;
  nested) server_repo "mmorg/$id-sub.git"; clone_branch "mmorg/$id" repo
    git -c protocol.file.allow=always submodule add -q "$G/mmorg/$id-sub.git" vendor/sub; git commit -qm submodule
    mkdir -p tools/inner; (cd tools/inner; git init -q -b main; echo inner > inner.txt; git add -A; git commit -qm inner); pwd >&3 ;;
  mono_sub) clone_branch "mmorg/$id" repo; mkdir -p packages/app packages/lib; echo app > packages/app/app.ts; echo "probe-$id" > packages/app/.probe; echo lib > packages/lib/lib.ts; git add -A; git commit -qm mono
    echo wip >> packages/lib/lib.ts; echo new > packages/app/new.ts; cd packages/app; pwd >&3 ;;
  symlink_plain) mkdir -p "$HOME/outside-$id"; echo outside > "$HOME/outside-$id/data.txt"; mkdir dir; cd dir; base_files
    ln -s "$HOME/outside-$id/data.txt" out-abs.txt; ln -s "$HOME/outside-$id" out-dir; ln -s README.md in-rel.md; ln -s ../../../../etc/hostname out-rel; pwd >&3 ;;
  symlink_git) mkdir -p "$HOME/outside-$id"; echo outside > "$HOME/outside-$id/data.txt"; clone_branch "mmorg/$id" repo
    ln -s "$HOME/outside-$id/data.txt" out-abs.txt; ln -s README.md in-rel.md; git add -A; git commit -qm links; ln -s "$HOME/outside-$id" out-dir-untracked; pwd >&3 ;;
  lfs) server_repo "mmorg/$id.git"; rm -rf "/srv/git/lfs/$id.git"; mkdir -p /srv/git/lfs; git init -q --bare "/srv/git/lfs/$id.git"
    git clone -q "$G/mmorg/$id.git" repo; cd repo; git checkout -q -b "feat/$id"; base_files; git lfs install --local >/dev/null
    printf '[lfs]\n\turl = file:///srv/git/lfs/%s.git\n' "$id" > .lfsconfig; git lfs track '*.bin' >/dev/null; head -c 3000000 /dev/urandom > model.bin
    git add -A; git commit -qm lfs; pwd >&3 ;;
  *) echo "unknown shape $shape"; exit 2 ;;
esac
