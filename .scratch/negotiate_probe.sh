#!/usr/bin/env bash
# Probe: does `git -c push.negotiate=true push` from a depth-1 checkout send an empty pack when the server has the sha?
set -u
git --version
T="$(mktemp -d)"; cd "$T"
git init -q -b main src && cd src
git config user.email a@b; git config user.name a
mkdir d; for i in $(seq 1 400); do head -c 4000 /dev/urandom | base64 > d/f$i; done
git add -A; git commit -qm base
for c in 1 2 3; do echo $c >> d/f$c; git commit -qam "c$c"; done
OLD="$(git rev-parse HEAD~2)"; NEW="$(git rev-parse HEAD~1)"
echo x >> d/f9; git commit -qam tip   # the branch moved past NEW, like feat-cmux-next does
cd "$T"; git clone -q --bare src server.git
git -C server.git update-ref refs/golden/compile "$OLD"
git -C server.git config uploadpack.allowAnySHA1InWant true
probe() { # name, extra args
  rm -rf co; git init -q co; cd co
  git fetch -q --no-tags --depth=1 "file://$T/server.git" "$NEW"; git checkout -q --detach "$NEW"
  echo "== $1: shallow=$(test -f .git/shallow && echo yes) local objects=$(git count-objects -v | awk '/^in-pack|^count/{s+=$2}END{print s}')"
  shift
  git -C "$T/server.git" update-ref refs/golden/compile "$OLD"
  local t0=$SECONDS
  GIT_TRACE2_EVENT="$T/trace.$RANDOM" git "$@" push --no-verify --progress --force-with-lease="refs/golden/compile:$OLD" "file://$T/server.git" "$NEW:refs/golden/compile" 2>&1 | grep -E "Writing objects|Total|->|rejected|fatal|error" | tr '\r' '\n' | grep -v '^$' | tail -3
  echo "exit=${PIPESTATUS[0]} ref=$(git -C "$T/server.git" rev-parse refs/golden/compile | cut -c1-12) want=${NEW:0:12} secs=$((SECONDS-t0))"
  ls .git/*.lock 2>/dev/null
  cd "$T"
}
probe "plain push" 
probe "push.negotiate" -c push.negotiate=true
# lease mismatch must still refuse
cd "$T"; rm -rf co; git init -q co; cd co; git fetch -q --depth=1 "file://$T/server.git" "$NEW"
git -C "$T/server.git" update-ref refs/golden/compile "$(git -C "$T/server.git" rev-parse main)"
git -c push.negotiate=true push --no-verify --force-with-lease="refs/golden/compile:$OLD" "file://$T/server.git" "$NEW:refs/golden/compile" 2>&1 | tail -2
echo "lease-mismatch exit=${PIPESTATUS[0]}"
