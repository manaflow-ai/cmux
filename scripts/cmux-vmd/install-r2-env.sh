#!/usr/bin/env bash
# Give cmux-vmd hosts the cold snapshot tier's R2 credential (cmux#67467: --r2-env, default /etc/cmux-vmd/r2.env).
# Run on the fleet controller, with `gh` signed in to manaflow-ai and ssh (with sudo) to each host.
#
# 1. Makes an RSA-4096 sealing key in ~/.config/cmux-vmd/ (kept: re-running reuses it).
# 2. Unless ~/.config/cmux-vmd/r2.env exists (or --mint is given), dispatches vmd-snapshot-store.yml on feat-cmux-next
#    with its public half and waits for the run. The run creates the R2 bucket cmux-vmd-snapshots if missing, keeps
#    it private, sets its 30-day expiry rule on vmd/ and mints one bucket-scoped Object Read and Write token.
# 3. Downloads the sealed env body and unseals it here, to ~/.config/cmux-vmd/r2.env (0600).
# 4. Writes it to each HOST's /etc/cmux-vmd/r2.env as root, 0600, through ssh's stdin (never argv).
# --check HOST... reads only: whether each host has the file, root-owned, 0600, with every key cmux-vmd needs.
# Nothing secret is printed. Usage: install-r2-env.sh [--mint] HOST... | install-r2-env.sh --check HOST...
set -euo pipefail

conf=${XDG_CONFIG_HOME:-$HOME/.config}
keydir=$conf/cmux-vmd
local_env=$keydir/r2.env
repo=manaflow-ai/cmux
workflow=vmd-snapshot-store.yml
remote=/etc/cmux-vmd/r2.env
mode=install mint=0
case "${1:-}" in
  --check) mode=check; shift ;;
  --mint) mint=1; shift ;;
esac
[ $# -gt 0 ] || { echo "usage: install-r2-env.sh [--mint] HOST... | install-r2-env.sh --check HOST..." >&2; exit 2; }

check_host() {  # prints only names and modes, never a value
  ssh -o BatchMode=yes "$1" "sudo sh -c 'f=$remote; [ -f \$f ] || { echo absent; exit 1; }
    st=\$(stat -c %U:%a \$f); [ \$st = root:600 ] || { echo \"owner/mode \$st\"; exit 1; }
    for k in R2_ACCOUNT_ID R2_BUCKET R2_ACCESS_KEY_ID R2_SECRET_ACCESS_KEY; do
      grep -q \"^\$k=.\" \$f || { echo \"missing \$k\"; exit 1; }; done; echo ok'"
}

if [ "$mode" = check ]; then
  rc=0
  for host in "$@"; do
    printf '%s: ' "$host"; check_host "$host" || rc=1
  done
  exit "$rc"
fi

umask 077
mkdir -p "$keydir"
if [ "$mint" = 1 ] || ! [ -s "$local_env" ]; then
  if ! [ -s "$keydir/seal.pem" ]; then
    openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:4096 -out "$keydir/seal.pem" 2>/dev/null
  fi
  pub=$(openssl pkey -in "$keydir/seal.pem" -pubout -outform DER | base64 -w0)
  before=$(gh run list -R "$repo" -w "$workflow" -e workflow_dispatch -L 1 --json databaseId --jq '.[0].databaseId // 0')
  gh workflow run "$workflow" -R "$repo" --ref feat-cmux-next -f seal_pubkey="$pub"
  run=
  for _ in $(seq 1 30); do
    run=$(gh run list -R "$repo" -w "$workflow" -e workflow_dispatch -L 1 --json databaseId --jq '.[0].databaseId // 0')
    [ "$run" != "$before" ] && [ "$run" != 0 ] && break
    sleep 4
  done
  [ -n "$run" ] && [ "$run" != "$before" ] || { echo "install-r2-env: the dispatched run never appeared" >&2; exit 1; }
  echo "install-r2-env: run $run"
  gh run watch "$run" -R "$repo" --exit-status >/dev/null
  work=$(mktemp -d)
  trap 'rm -rf -- "$work"' EXIT
  gh run download "$run" -R "$repo" -n vmd-r2-env.sealed -D "$work"
  openssl pkeyutl -decrypt -inkey "$keydir/seal.pem" -pkeyopt rsa_padding_mode:oaep \
    -pkeyopt rsa_oaep_md:sha256 -pkeyopt rsa_mgf1_md:sha256 -in "$work/vmd-r2-env.sealed" > "$local_env.new"
  grep -q '^R2_SECRET_ACCESS_KEY=.' "$local_env.new" || { echo "install-r2-env: unsealed body lacks its keys" >&2; exit 1; }
  mv -f "$local_env.new" "$local_env"
  echo "install-r2-env: wrote $local_env (0600)"
fi

rc=0
for host in "$@"; do
  # The body travels on ssh's stdin; the remote side writes it to a 0600 temp file and renames it into place.
  if ssh -o BatchMode=yes "$host" "sudo sh -c 'umask 077; mkdir -p /etc/cmux-vmd; cat > $remote.new && chown root:root $remote.new && chmod 600 $remote.new && mv -f $remote.new $remote'" < "$local_env"; then
    printf '%s: installed; ' "$host"; check_host "$host" || rc=1
  else
    echo "$host: install failed" >&2; rc=1
  fi
done
[ "$rc" = 0 ] && echo "install-r2-env: restart cmux-vmd on each host (it reads --r2-env at start) to turn the cold tier on"
exit "$rc"
