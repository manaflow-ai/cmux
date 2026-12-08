#!/usr/bin/env bash
# nightly.yml nightly-next-sign-app / nightly-next-one: the hand-off between the signer visit and the publishing
# job on the trusted build pool (docs/ci/nightly-workflow-notes/2026-12-08-nightly-next-sign-notary-off-signer.md).
#   split-handoff.sh snapshot  first step of nightly-next-sign-app: the environment before any step ran
#   split-handoff.sh pack      after codesign: the signed app (tar.gz + sha256), the SSH daemon assets, the language
#                              and Chromium runtime packs, and every variable the steps set (GITHUB_ENV), into
#                              nightly-handoff/ for one artifact. Prints app_sha256 to GITHUB_OUTPUT.
#   split-handoff.sh restore   in nightly-next-one, after its warm checkout: puts them back where the steps read
#                              them, the signed app at CHANNEL_APP_PATH, and the variables into GITHUB_ENV.
# No secret goes into the hand-off: the snapshot diff drops every name that reads like a credential, and step-level
# env (where every secret lives) is never in a later step's environment.
set -euo pipefail
snap="${RUNNER_TEMP:?}/_split-env-start"
out=nightly-handoff
dump_env() { python3 -I -c 'import json, os, sys; json.dump(dict(os.environ), open(sys.argv[1], "w"))' "$1"; }
case "${1:-}" in
  snapshot)
    dump_env "$snap"
    ;;
  pack)
    : "${CHANNEL_APP_PATH:?}"
    rm -rf "$out"; mkdir -p "$out/rt"
    app_dir="$(dirname "$CHANNEL_APP_PATH")"; app_name="$(basename "$CHANNEL_APP_PATH")"
    tar -C "$app_dir" -cf - "$app_name" | gzip -1 > "$out/signed-app.tar.gz"
    sha="$(shasum -a 256 "$out/signed-app.tar.gz" | cut -d' ' -f1)"
    echo "$sha" > "$out/signed-app.tar.gz.sha256"
    echo "app_sha256=$sha" >> "$GITHUB_OUTPUT"
    [ ! -d remote-daemon-assets ] || cp -R remote-daemon-assets "$out/"
    for d in language-packs cef-runtime; do
      [ ! -d "$RUNNER_TEMP/$d" ] || { rm -rf "$RUNNER_TEMP/$d/stage"; cp -R "$RUNNER_TEMP/$d" "$out/rt/"; }
    done
    echo "dmg_release=${NIGHTLY_DMG_RELEASE:-}" >> "$GITHUB_OUTPUT"
    # Files under RUNNER_TEMP the publishing steps read (HANDOFF_FILES, one per line): the shadow manifest, the
    # webview lint report.
    mkdir -p "$out/tmp"
    while IFS= read -r f; do
      [ -n "$f" ] && [ -e "$f" ] || continue
      case "$f" in "$RUNNER_TEMP"/*) ;; *) echo "skipping $f: not under RUNNER_TEMP" >&2; continue ;; esac
      rel="${f#"$RUNNER_TEMP"/}"; mkdir -p "$out/tmp/$(dirname "$rel")"; cp -R "$f" "$out/tmp/$rel"
    done <<< "${HANDOFF_FILES:-}"
    dump_env "$RUNNER_TEMP/_split-env-end"
    python3 -I - "$snap" "$RUNNER_TEMP/_split-env-end" "$out/env" "$RUNNER_TEMP" "$GITHUB_WORKSPACE" <<'PY'
import json, re, sys
start, end, dest, temp, ws = sys.argv[1:]
a, b = json.load(open(start)), json.load(open(end))
skip_prefix = ("GITHUB_", "RUNNER_", "ACTIONS_", "INPUT_", "STATE_", "JAVA_", "ImageOS", "npm_")
skip = {"PATH", "HOME", "PWD", "OLDPWD", "SHLVL", "_", "TMPDIR", "BASH_ENV", "LEFT_SLOT", "DEVELOPER_DIR"}
secretish = re.compile(r"KEY|TOKEN|SECRET|PASSWORD|CERT|P8|CREDENTIAL", re.I)
public = re.compile(r"PUBLIC_KEY$")
lines = []
for name, value in sorted(b.items()):
    if a.get(name) == value or name in skip or name.startswith(skip_prefix) or (secretish.search(name) and not public.search(name)):
        continue
    if "\n" in value:
        continue
    lines.append(f"{name}={value.replace(temp, '@RUNNER_TEMP@').replace(ws, '@WORKSPACE@')}")
open(dest, "w").write("\n".join(lines) + ("\n" if lines else ""))
print("handed off:", " ".join(l.split("=", 1)[0] for l in lines))
PY
    ;;
  restore)
    : "${APP_SHA256:?}" "${APP_NAME:?}"
    (cd "$out" && echo "$APP_SHA256  signed-app.tar.gz" | shasum -a 256 -c -)
    sed -e "s#@RUNNER_TEMP@#$RUNNER_TEMP#g" -e "s#@WORKSPACE@#$GITHUB_WORKSPACE#g" "$out/env" >> "$GITHUB_ENV"
    app_path="$(sed -n 's/^CHANNEL_APP_PATH=//p' "$out/env" | sed "s#@WORKSPACE@#$GITHUB_WORKSPACE#")"
    app_path="${app_path:-build-universal/Build/Products/Release/$APP_NAME.app}"
    rm -rf "$app_path"; mkdir -p "$(dirname "$app_path")"
    tar -C "$(dirname "$app_path")" -xzf "$out/signed-app.tar.gz"
    /usr/bin/codesign --verify --deep --strict "$app_path"
    if [ -d "$out/remote-daemon-assets" ]; then rm -rf remote-daemon-assets; cp -R "$out/remote-daemon-assets" .; fi
    [ ! -d "$out/tmp" ] || cp -R "$out/tmp/." "$RUNNER_TEMP/"
    for d in language-packs cef-runtime; do
      if [ -d "$out/rt/$d" ]; then rm -rf "${RUNNER_TEMP:?}/$d"; cp -R "$out/rt/$d" "$RUNNER_TEMP/"; fi
    done
    ;;
  *) echo "usage: split-handoff.sh snapshot|pack|restore" >&2; exit 2 ;;
esac
