#!/usr/bin/env bash
# as-root.sh CMD...: runs CMD as root on this runner without asking for a password, in this directory with this
# environment, and exits with its status.
#
# The screen-share drop gate needs root twice: apt for the probe's tools, and the probe's network namespaces,
# veth and tc netem qdisc. The cmux-has-netem runner is a one-job VM whose `runner` user has passwordless sudo for
# tc alone, so `sudo apt-get` and `sudo -E python3 screen-share-netem.py` asked for a password and the job failed
# before any drop ran (run 47981345666). That runner is in the VM's docker group, which is root on the VM already:
# a privileged container that chroots into the VM's own root runs CMD there. In order:
#   1. already root: CMD as is;
#   2. passwordless sudo (GitHub-hosted runners): sudo -E CMD;
#   3. the VM's Docker: a privileged container on the host's network and PID namespaces, chrooted into /.
# Detector: cmux-tui/crates/cmux-rd-host/scripts/test_screen_share_netem.py (AsRoot).
set -euo pipefail

if [[ $# -eq 0 ]]; then
  echo "usage: as-root.sh CMD..." >&2
  exit 2
fi
via="${AS_ROOT_VIA:-}"  # docker: skip 1 and 2 (to test the Docker route on a runner that has sudo)
if [[ "$via" != docker && "$(id -u)" -eq 0 ]]; then
  exec "$@"
fi
if [[ "$via" != docker ]] && sudo -n true 2>/dev/null; then
  exec sudo -E "$@"
fi
if ! docker info >/dev/null 2>&1; then
  echo "as-root.sh: no root here: not root, sudo asks for a password and Docker does not answer" >&2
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
