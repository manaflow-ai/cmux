#!/usr/bin/env bash
# Read-back of the host's sshd host key fingerprints, from inside a job the fleet placed there: a channel the host
# already authenticated (its worker's enrollment), not the network path an ssh-keyscan trusts. A rebuilt host gets new
# host keys; compare these lines with a keyscan of its address before its known_hosts entry changes.
#   cmux-ci run --class light --os linux --target-worker WORKER --script scripts/measure/host-ssh-fingerprints.sh --ref <sha>
# Prints one `host-key: BITS SHA256:... (TYPE)` line per public host key and the host's name. Public keys only: no
# private key is read.
set -uo pipefail
echo "host: $(hostname)"
found=0
for pub in /etc/ssh/ssh_host_*_key.pub; do
  [[ -r "$pub" ]] || continue
  line="$(ssh-keygen -lf "$pub" 2>/dev/null)" || continue
  # BITS SHA256:FP COMMENT (TYPE): drop the comment, which may name a user or host.
  bits="${line%% *}"
  rest="${line#* }"
  fp="${rest%% *}"
  echo "host-key: $bits $fp ${line##* }"
  found=$((found + 1))
done
if (( found == 0 )); then
  echo "no readable /etc/ssh/ssh_host_*_key.pub" >&2
  exit 1
fi
