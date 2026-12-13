#!/usr/bin/env bash
# as-root.sh CMD...: runs CMD as root on this runner without asking for a password, in this directory with this
# environment, and exits with its status.
#
# The screen-share drop gate needs root twice: apt for the probe's tools, and the probe's network namespaces,
# veth and tc netem qdisc. The cmux-has-netem runner is a one-job VM whose `runner` user has passwordless sudo for
# tc alone, so `sudo apt-get` and `sudo -E python3 screen-share-netem.py` asked for a password and the job failed
# before any drop ran (run 47981345666). In order:
#   1. already root: CMD as is;
#   2. passwordless sudo (GitHub-hosted runners): sudo -E CMD;
#   3. --net (CMD needs root over its own network only, as the probe does): an unprivileged user namespace, mapped
#      root with its own network and mount namespaces, a private /run for `ip netns` and a private
#      /tmp/.X11-unix for Xvfb (the cmux-has-netem hosts allow these: run 48038024929 had neither sudo nor Docker);
#   4. Docker, where the runner has it: a privileged container on the host's namespaces, chrooted into /.
# AS_ROOT_VIA=userns or docker skips straight to that route (tests).
# Detector: cmux-tui/crates/cmux-rd-host/scripts/test_screen_share_netem.py (AsRoot).
set -euo pipefail

net_only=0
if [[ "${1:-}" == --net ]]; then
  net_only=1
  shift
fi
if [[ $# -eq 0 ]]; then
  echo "usage: as-root.sh [--net] CMD..." >&2
  exit 2
fi
via="${AS_ROOT_VIA:-}"
if [[ -z "$via" && "$(id -u)" -eq 0 ]]; then
  exec "$@"
fi
if [[ -z "$via" ]] && sudo -n true 2>/dev/null; then
  exec sudo -E "$@"
fi
if [[ "$net_only" -eq 1 && "$via" != docker ]] && unshare --user --map-root-user --net --mount true 2>/dev/null; then
  # shellcheck disable=SC2016
  exec unshare --user --map-root-user --net --mount -- sh -c '
    set -e
    mount -t tmpfs tmpfs /run
    [ -d /tmp/.X11-unix ] || mkdir -m 1777 /tmp/.X11-unix
    mount -t tmpfs -o mode=1777 tmpfs /tmp/.X11-unix
    exec "$@"' as-root "$@"
fi
if ! docker info >/dev/null 2>&1; then
  echo "as-root.sh: no root here: not root, sudo asks for a password, no user namespace (or not --net), and Docker does not answer" >&2
  exit 3
fi

image="${AS_ROOT_IMAGE:-public.ecr.aws/docker/library/ubuntu:24.04}"
dir="$(mktemp -d)"
trap 'rm -rf "$dir"' EXIT
# The environment goes over NUL-separated, so a value with a newline arrives whole; a name a shell cannot export
# (BASH_FUNC_x%%) and BASH_ENV (it would source the job's env.sh as root) stay behind.
env -0 > "$dir/env"
printf '%s\0' "$@" > "$dir/argv"
inner='set -e
while IFS= read -r -d "" kv; do
  name="${kv%%=*}"
  [[ "$name" =~ ^[A-Za-z_][A-Za-z0-9_]*$ && "$name" != BASH_ENV ]] && export "$kv"
done < "$1/env"
argv=()
while IFS= read -r -d "" a; do argv+=("$a"); done < "$1/argv"
cd "$2"
exec "${argv[@]}"'
status=0
docker run --rm --privileged --net=host --pid=host --ipc=host -v /:/host "$image" \
  chroot /host /bin/bash -c "$inner" as-root "$dir" "$PWD" || status=$?
exit "$status"
