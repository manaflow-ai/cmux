#!/usr/bin/env bash
# Rewrites <app>/Contents/Resources/bin/cmux-tui.version after a release or
# nightly job replaced the arm64 client the Xcode "Bundle cmux-tui" phase
# bundled with a universal client from an attested commit manifest
# (scripts/install-cmux-tui-client.sh). Same keys as bundle-cmux-tui.sh.
# Release and nightly jobs pass the commit that published their tree and the
# tree key (mode=tree); without a key it records the commit as mode=pin.
# It also rewrites bin/daemon-capabilities.json from that client
# (write-daemon-capabilities.sh). Not required: a nightly ships the newest
# published tree, which can predate `capabilities`; then the bundle has none.
#
# CMUX_TUI_TREE_FROM ("<commit> <commits> <hours>", nightly.yml's tree_from): the app's own commit's tree
# was not published, so it bundles this older commit's tree (older-tree-for-tip.sh); recorded as tree_from=.
#
# Usage: write-cmux-tui-version.sh <app> <commit> [<tree-key>]
set -euo pipefail
app="${1:?usage: write-cmux-tui-version.sh <app> <commit>}"
commit="${2:?usage: write-cmux-tui-version.sh <app> <commit>}"
key="${3:-}"
bin="$app/Contents/Resources/bin/cmux-tui"
[[ -x "$bin" ]] || { echo "error: $bin is missing" >&2; exit 1; }
version_line="$("$bin" --version 2>/dev/null | head -n 1 || true)"
# A commit whose cmux-tui tree or binary slices were reused from an earlier commit's build
# (adopt_cmux_tui_commit.py adoptedFrom, RC universal/x86_64-only reuse, or per-binary CAS reuse)
# installs attested bytes whose embedded --version commit is the original compiler commit rather
# than $commit. Accept the binary when this commit's manifest (the attested copy already installed
# at bin/cmux-tui-ssh/manifest.json, or fetched from manifest.json / manifest-universal.json)
# either declares adoptedFrom for this tree matching --version, or lists the exact SHA-256 of
# every Mach-O architecture slice in $bin.
adopted_from=""
reused_from=""
if [[ "$version_line" != *"$commit"* ]]; then
  local_manifest="$app/Contents/Resources/bin/cmux-tui-ssh/manifest.json"
  manifest_base="${CMUX_TUI_MANIFEST_BASE:-https://files.cmux.com/cmux-tui}"
  verdict="$(python3 -I - "$bin" "$commit" "$key" "$version_line" "$local_manifest" "$manifest_base" <<'PY'
import hashlib, json, os, re, subprocess, sys, tempfile

bin_path, commit, key, version_line, local_manifest, manifest_base = sys.argv[1:7]
ARCH_TO_TARGET = {
    "arm64": "cmux-tui-aarch64-apple-darwin",
    "x86_64": "cmux-tui-x86_64-apple-darwin",
}

def load_json_file(path):
    try:
        with open(path, "r", encoding="utf-8") as f:
            d = json.load(f)
        return d if isinstance(d, dict) and d.get("commit") == commit else None
    except (OSError, ValueError):
        return None

def fetch_manifest(url):
    try:
        res = subprocess.run(
            ["curl", "-fsSL", "--retry", "3", "--connect-timeout", "20", "--max-time", "60", url],
            stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=90,
        )
        if res.returncode != 0:
            return None
        d = json.loads(res.stdout)
        return d if isinstance(d, dict) and d.get("commit") == commit else None
    except (OSError, ValueError, subprocess.TimeoutExpired):
        return None

def sha256_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()

def slices_match_manifest(manifest):
    bins = manifest.get("binaries")
    if not isinstance(bins, dict) or not bins:
        return None
    try:
        archs_out = subprocess.check_output(
            ["lipo", "-archs", bin_path], text=True, stderr=subprocess.DEVNULL
        ).strip()
    except (OSError, subprocess.CalledProcessError):
        return None
    archs = archs_out.split()
    if not archs or any(a not in ARCH_TO_TARGET for a in archs):
        return None
    for arch in archs:
        want = bins.get(ARCH_TO_TARGET[arch])
        if not isinstance(want, str) or not re.fullmatch(r"[0-9a-f]{64}", want):
            return None
        if len(archs) == 1:
            got = sha256_file(bin_path)
        else:
            with tempfile.NamedTemporaryFile(prefix="cmux-tui-slice-", delete=False) as tf:
                tmp_path = tf.name
            try:
                subprocess.check_call(
                    ["lipo", bin_path, "-thin", arch, "-output", tmp_path],
                    stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                )
                got = sha256_file(tmp_path)
            except (OSError, subprocess.CalledProcessError):
                return None
            finally:
                try:
                    os.unlink(tmp_path)
                except OSError:
                    pass
        if got != want:
            return None
    return " ".join(archs)

manifests = []
m_local = load_json_file(local_manifest)
if m_local is not None:
    manifests.append(m_local)
else:
    base = manifest_base.rstrip("/")
    for name in ("manifest.json", "manifest-universal.json"):
        m = fetch_manifest(f"{base}/{commit}/{name}")
        if m is not None:
            manifests.append(m)

adopted_hint = ""
for m in manifests:
    a = m.get("adoptedFrom")
    if isinstance(a, dict):
        ac = str(a.get("commit") or "")
        if re.fullmatch(r"[0-9a-f]{40}", ac):
            if key and a.get("treeKey") != key:
                continue
            adopted_hint = ac
            if ac in version_line:
                print(f"adopted|{ac}|")
                sys.exit(0)

for m in manifests:
    a = m.get("adoptedFrom")
    if isinstance(a, dict) and key and a.get("treeKey") and a.get("treeKey") != key:
        continue
    matched_archs = slices_match_manifest(m)
    if matched_archs:
        reported = re.search(r"\b([0-9a-f]{40})\b", version_line)
        rep = reported.group(1) if reported else ""
        print(f"reused|{rep}|{matched_archs}")
        sys.exit(0)

print(f"reject|{adopted_hint}|")
PY
)" || verdict="reject||"
  IFS='|' read -r verdict_kind verdict_sha verdict_archs <<< "$verdict"
  case "$verdict_kind" in
    adopted)
      adopted_from="$verdict_sha"
      echo "cmux-tui manifest of $commit adopts the build of $adopted_from${key:+ (tree $key)}; the binary reports it"
      ;;
    reused)
      reused_from="$verdict_sha"
      echo "cmux-tui manifest of $commit matches the installed ($verdict_archs) binary slices by sha256${reused_from:+ (binary reports $reused_from)}${key:+ (tree $key)}"
      ;;
    *)
      echo "error: $bin reports '$version_line', not commit $commit${verdict_sha:+ nor $verdict_sha, whose build its manifest adopts}" >&2
      exit 1
      ;;
  esac
fi
{
  if [[ -n "$key" ]]; then printf 'mode=tree\n'; else printf 'mode=pin\n'; fi
  printf 'key=%s\n' "$key"
  printf 'commit=%s\n' "$commit"
  printf 'source=release-manifest\n'
  printf 'sha256=%s\n' "$(shasum -a 256 "$bin" | awk '{print $1}')"
  printf 'run=\n'
  printf 'url=https://files.cmux.com/cmux-tui/%s/manifest.json\n' "$commit"
  printf 'version=%s\n' "$version_line"
  [[ -z "$adopted_from" ]] || printf 'adopted_from=%s\n' "$adopted_from"
  [[ -z "$reused_from" ]] || printf 'reused_from=%s\n' "$reused_from"
  [[ -z "${CMUX_TUI_TREE_FROM:-}" ]] || printf 'tree_from=%s\n' "$CMUX_TUI_TREE_FROM"
} > "$bin.version"
echo "cmux-tui.version: $commit${key:+ (tree $key)} ($(lipo -archs "$bin"))"
"$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/write-daemon-capabilities.sh" "$app/Contents/Resources/bin"
