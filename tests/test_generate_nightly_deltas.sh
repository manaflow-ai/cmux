#!/usr/bin/env bash
# Behavioral test for scripts/ci/generate-nightly-deltas.sh, the
# generate-nightly-deltas job of nightly.yml.
#
# Sparkle downloads a delta only when the installed build is one of the delta
# bases in the newest appcast item; any other Mac downloads the full DMG (221 MB
# for nightly-next arm64 on 2026-10-21). nightly-next ships many builds a day,
# and the job used to diff from one base (the build just before), so a Mac that
# missed a single build paid the full download. Macs check hourly and builds
# land every 20-40 minutes, so a running Mac is usually 1-3 builds behind; a Mac
# that slept overnight or over a weekend is a day or more behind. The job must
# offer deltas from the three newest earlier builds of the same track plus the
# newest one at least 24 hours old and the newest one at least 72 hours old.
#
# The script runs with a fake gh serving a release listing, a fake swift, and
# fake Sparkle tools (SPARKLE_TOOLS_DIR). The fake generate_appcast writes one
# delta per base up to --maximum-deltas, the way the real tool does, so the
# test checks the job's own choices: which builds it fetches, how many deltas
# it asks for, the release asset names and the revised feed. Only this build's
# fixture DMG mounts (for the signing-key check), so prebuild_sparkle_deltas.sh
# and the key filter leave every decision to generate_appcast on macOS and
# Linux alike.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
SCRIPT="$ROOT_DIR/scripts/ci/generate-nightly-deltas.sh"
TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/cmux-nightly-deltas.XXXXXX")"
bg_pids=()
cleanup() {
  for p in "${bg_pids[@]:-}"; do [ -n "$p" ] && kill "$p" 2>/dev/null || true; done
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

PREFIX="cmux-nightly-next-macos"
NEW=108
mkdir -p "$TMP_DIR/bin" "$TMP_DIR/tools" "$TMP_DIR/tools-oversized" "$TMP_DIR/tools-skip" "$TMP_DIR/tools-skip-all" "$TMP_DIR/input"

# Build all three release listing fixtures in a single Python process instead of 18 sequential spawns.
python3 - "$TMP_DIR" "$PREFIX" "$NEW" <<'PY'
import datetime, hashlib, json, pathlib, sys
tmp, prefix, new = pathlib.Path(sys.argv[1]), sys.argv[2], sys.argv[3]
now = datetime.datetime.now(datetime.timezone.utc)
def make_asset(aid, name, hours):
    digest = "sha256:" + hashlib.sha256(f"fixture-{aid}".encode()).hexdigest()
    created = (now - datetime.timedelta(hours=float(hours))).strftime("%Y-%m-%dT%H:%M:%SZ")
    return {"id": aid, "name": name, "state": "uploaded",
            "apiUrl": f"https://api.example.invalid/assets/{aid}", "digest": digest, "createdAt": created}
main_rows = [
    (f"{prefix}-arm64-100.dmg", 120), (f"{prefix}-arm64-101.dmg", 80), (f"{prefix}-arm64-102.dmg", 50),
    (f"{prefix}-arm64-103.dmg", 26), (f"{prefix}-arm64-104.dmg", 5), (f"{prefix}-arm64-105.dmg", 1.5),
    (f"{prefix}-arm64-106.dmg", 0.8), (f"{prefix}-arm64-107.dmg", 0.3), (f"{prefix}-arm64-{new}.dmg", 0.1),
    (f"{prefix}-arm64-109.dmg", 0), (f"{prefix}-x86_64-107.dmg", 0.3), (f"{prefix}-nightlyid-arm64-107.dmg", 0.3),
    (f"{prefix}-arm64-107-106.delta", 0.3), (f"{prefix}-arm64.dmg", 0.1),
]
(tmp / "release.json").write_text(json.dumps({"assets": [make_asset(i, n, h) for i, (n, h) in enumerate(main_rows, 1)]}) + "\n")
(tmp / "first.json").write_text(json.dumps({"assets": [make_asset(1, f"{prefix}-arm64-{new}.dmg", 0)]}) + "\n")
(tmp / "oversized.json").write_text(json.dumps({"assets": [
    make_asset(1, f"{prefix}-arm64-106.dmg", 2),
    make_asset(2, f"{prefix}-arm64-107.dmg", 1),
    make_asset(3, f"{prefix}-arm64-{new}.dmg", 0),
]}) + "\n")
PY

cat > "$TMP_DIR/bin/gh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf 'gh %s\n' "$*" >> "$CMUX_TEST_CALL_LOG"
case "$1 $2" in
  "release view") cat "$CMUX_TEST_RELEASE_JSON" ;;
  "api "*) url="${*: -1}"; printf 'fixture-%s' "${url##*/}" ;;
  *) echo "unexpected gh call: $*" >&2; exit 2 ;;
esac
EOF
cat > "$TMP_DIR/bin/swift" <<'EOF'
#!/usr/bin/env bash
cat >/dev/null
echo "fixture-public-key"
EOF
# hdiutil: sparkle_generate_appcast.sh mounts this build's DMG to check the
# signing key against the app's SUPublicEDKey (the fake swift's key). Earlier
# builds still never mount, so prebuilding deltas and the key filter skip them.
cat > "$TMP_DIR/bin/hdiutil" <<EOF
#!/usr/bin/env bash
set -euo pipefail
[ "\$1" = attach ] || exit 0
case "\$2" in *-arm64-$NEW.dmg) ;; *) exit 1 ;; esac
while [ "\$1" != -mountpoint ]; do shift; done
mkdir -p "\$2/cmux NEXT.app/Contents"
python3 -c 'import plistlib, sys; plistlib.dump({"SUPublicEDKey": "fixture-public-key"}, open(sys.argv[1], "wb"))' "\$2/cmux NEXT.app/Contents/Info.plist"
EOF
# generate_appcast <options> <archives>: one item per archive; the newest item
# lists a delta from each of the --maximum-deltas newest older archives, named
# and linked as the real tool does ("<app name><new>-<old>.delta").
cat > "$TMP_DIR/tools/generate_appcast" <<'EOF'
#!/usr/bin/env python3
import email.utils, pathlib, re, sys, urllib.parse
args = sys.argv[1:]
archives = pathlib.Path(args[-1])
prefix = args[args.index("--download-url-prefix") + 1]
maximum = int(args[args.index("--maximum-deltas") + 1]) if "--maximum-deltas" in args else 0
builds = sorted((int(re.search(r"-(\d+)\.dmg$", p.name).group(1)), p.name) for p in archives.glob("*.dmg"))
new, new_name = builds[-1]
deltas = ""
for old, _ in sorted(builds[:-1], reverse=True)[:maximum]:
    name = f"cmux NEXT{new}-{old}.delta"
    (archives / name).write_bytes(b"delta")
    deltas += (f'<enclosure url="{prefix}{urllib.parse.quote(name)}" sparkle:deltaFrom="{old}" '
               f'length="5" type="application/octet-stream" sparkle:edSignature="sig-{old}"/>')
items = []
for build, name in reversed(builds):
    extra = f"<sparkle:deltas>{deltas}</sparkle:deltas>" if build == new and deltas else ""
    # Like the real tool, date each item by its archive's modification time.
    stamp = email.utils.formatdate((archives / name).stat().st_mtime)
    items.append(f"<item><title>{build}</title><pubDate>{stamp}</pubDate><sparkle:version>{build}</sparkle:version>"
                 f"<sparkle:minimumSystemVersion>14.0</sparkle:minimumSystemVersion>"
                 f'<enclosure url="{prefix}{name}" length="{(archives / name).stat().st_size}" type="application/octet-stream" sparkle:edSignature="sig-{build}"/>'
                 f"{extra}</item>")
(archives / "appcast.xml").write_text(
    '<?xml version="1.0" encoding="utf-8"?><rss version="2.0" '
    'xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle"><channel><title>cmux NEXT</title>'
    + "".join(items) + "</channel></rss>")
EOF
for tdir in "$TMP_DIR/tools" "$TMP_DIR/tools-oversized" "$TMP_DIR/tools-skip" "$TMP_DIR/tools-skip-all"; do
  for tool in sign_update BinaryDelta; do
    printf '#!/usr/bin/env bash\necho "fake %s must not run" >&2\nexit 1\n' "$tool" > "$tdir/$tool"
  done
done
cat > "$TMP_DIR/tools-oversized/generate_appcast" <<'EOF'
#!/usr/bin/env python3
import email.utils, os, pathlib, re, sys, urllib.parse
args = sys.argv[1:]
archives = pathlib.Path(args[-1])
prefix = args[args.index("--download-url-prefix") + 1]
maximum = int(args[args.index("--maximum-deltas") + 1]) if "--maximum-deltas" in args else 0
builds = sorted((int(re.search(r"-(\d+)\.dmg$", p.name).group(1)), p.name) for p in archives.glob("*.dmg"))
new, new_name = builds[-1]
deltas = ""
for old, _ in sorted(builds[:-1], reverse=True)[:maximum]:
    name = f"cmux NEXT{new}-{old}.delta"
    payload = b"ok!" if old == 107 else b"123456789"
    (archives / name).write_bytes(payload)
    deltas += (f'<enclosure url="{prefix}{urllib.parse.quote(name)}" sparkle:deltaFrom="{old}" '
               f'length="{len(payload)}" type="application/octet-stream" sparkle:edSignature="sig-{old}"/>')
items = []
for build, name in reversed(builds):
    extra = f"<sparkle:deltas>{deltas}</sparkle:deltas>" if build == new and deltas else ""
    stamp = email.utils.formatdate((archives / name).stat().st_mtime)
    items.append(f"<item><title>{build}</title><pubDate>{stamp}</pubDate><sparkle:version>{build}</sparkle:version>"
                 f"<sparkle:minimumSystemVersion>14.0</sparkle:minimumSystemVersion>"
                 f'<enclosure url="{prefix}{name}" length="{(archives / name).stat().st_size}" type="application/octet-stream" sparkle:edSignature="sig-{build}"/>'
                 f"{extra}</item>")
(archives / "appcast.xml").write_text(
    '<?xml version="1.0" encoding="utf-8"?><rss version="2.0" '
    'xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle"><channel><title>cmux NEXT</title>'
    + "".join(items) + "</channel></rss>")
with open(archives.parent / "comp.txt", "w", encoding="utf-8") as fh:
    fh.write(os.environ.get("SPARKLE_DELTA_COMPRESSION", ""))
EOF
cat > "$TMP_DIR/tools-skip/generate_appcast" <<'PY_EOF'
#!/usr/bin/env python3
import email.utils, pathlib, re, sys, urllib.parse
args = sys.argv[1:]
archives = pathlib.Path(args[-1])
prefix = args[args.index("--download-url-prefix") + 1]
builds = sorted((int(re.search(r"-(\d+)\.dmg$", p.name).group(1)), p.name) for p in archives.glob("*.dmg"))
if any(b == 106 for b, _ in builds):
    sys.exit("ERROR: oversized base 106 was passed to generate_appcast instead of being skipped")
new, _ = builds[-1]
deltas = ""
for old, _ in sorted(builds[:-1], reverse=True):
    name = f"cmux NEXT{new}-{old}.delta"
    delta_path = archives / name
    assert delta_path.is_file(), f"expected prebuilt delta {name}"
    deltas += (f'<enclosure url="{prefix}{urllib.parse.quote(name)}" sparkle:deltaFrom="{old}" '
               f'length="{delta_path.stat().st_size}" type="application/octet-stream" sparkle:edSignature="sig-{old}"/>')
items = []
for build, name in reversed(builds):
    extra = f"<sparkle:deltas>{deltas}</sparkle:deltas>" if build == new and deltas else ""
    stamp = email.utils.formatdate((archives / name).stat().st_mtime)
    items.append(f"<item><title>{build}</title><pubDate>{stamp}</pubDate><sparkle:version>{build}</sparkle:version>"
                 f"<sparkle:minimumSystemVersion>14.0</sparkle:minimumSystemVersion>"
                 f'<enclosure url="{prefix}{name}" length="{(archives / name).stat().st_size}" type="application/octet-stream" sparkle:edSignature="sig-{build}"/>'
                 f"{extra}</item>")
(archives / "appcast.xml").write_text(
    '<?xml version="1.0" encoding="utf-8"?><rss version="2.0" '
    'xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle"><channel><title>cmux NEXT</title>'
    + "".join(items) + "</channel></rss>")
PY_EOF
cat > "$TMP_DIR/tools-skip-all/generate_appcast" <<'SH_EOF'
#!/usr/bin/env bash
echo "ERROR: generate_appcast must not run when all bases were pruned in prebuild" >&2
exit 1
SH_EOF
chmod +x "$TMP_DIR/bin"/* "$TMP_DIR/tools"/* "$TMP_DIR/tools-oversized"/* "$TMP_DIR/tools-skip"/* "$TMP_DIR/tools-skip-all"/*

printf 'fixture-dmg' > "$TMP_DIR/input/$PREFIX-arm64-$NEW.dmg"
cat > "$TMP_DIR/input/appcast-arm64.xml" <<EOF
<?xml version="1.0" encoding="utf-8"?><rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle"><channel><title>cmux NEXT</title><item><sparkle:channel>cmux-next</sparkle:channel><pubDate>Mon, 26 Oct 2026 19:36:56 +0000</pubDate><sparkle:version>$NEW</sparkle:version><sparkle:minimumSystemVersion>14.0</sparkle:minimumSystemVersion><enclosure url="https://github.com/manaflow-ai/cmux/releases/download/nightly-next/$PREFIX-arm64-$NEW.dmg" length="11" type="application/octet-stream" sparkle:edSignature="sig"/><description>New: the fixture changelog</description></item></channel></rss>
EOF

run_script() { # out-dir
  local call_log="${CMUX_TEST_CALL_LOG:-$1.calls.log}"
  : > "$call_log"
  PATH="$TMP_DIR/bin:$PATH" \
  CMUX_TEST_CALL_LOG="$call_log" \
  SPARKLE_TOOLS_DIR="${SPARKLE_TOOLS_DIR:-$TMP_DIR/tools}" \
  SPARKLE_PRIVATE_KEY="" \
  GH_TOKEN=fixture-token \
  GITHUB_REPOSITORY=manaflow-ai/cmux \
  CHANNEL_RELEASE_TAG=nightly-next \
  CHANNEL_DMG_PREFIX="$PREFIX" \
  NIGHTLY_VARIANT=arm64 \
  NIGHTLY_BUILD="$NEW" \
  TRACK=nightly-next \
  NEXT_SPARKLE_PRIVATE_KEY=fixture-private-key \
  SPARKLE_CHANNEL=cmux-next \
    "$SCRIPT" "$TMP_DIR/input/$PREFIX-arm64-$NEW.dmg" "$TMP_DIR/input/appcast-arm64.xml" "$1" \
    > "$1.log" 2>&1 || { cat "$1.log" >&2; fail "the delta script failed"; }
}
export CMUX_TEST_RELEASE_JSON="$TMP_DIR/release.json"
expected_bases="107 106 105 103 101"

# Pre-create the prebuild-overlay script on the main shell before launching parallel groups.
mkdir -p "$TMP_DIR/prebuild-out"
cat > "$TMP_DIR/prebuild-sparkle.sh" <<'SH_EOF'
#!/usr/bin/env bash
set -euo pipefail
printf 'ok!' > "$SPARKLE_PREBUILD_ONLY_DIR/cmux NEXT108-107.delta"
printf '123456789' > "$SPARKLE_PREBUILD_ONLY_DIR/cmux NEXT108-106.delta"
SH_EOF
chmod +x "$TMP_DIR/prebuild-sparkle.sh"

# Group 1: main 5-base run + prebuilt/handed/refused checks.
(
  set -euo pipefail
  CMUX_TEST_CALL_LOG="$TMP_DIR/calls-main.log" run_script "$TMP_DIR/out"
  fetched="$(grep -c '^gh api' "$TMP_DIR/calls-main.log" || true)"
  [ "$fetched" -eq 5 ] || fail "expected five earlier builds to be fetched, got $fetched downloads"
  for old in $expected_bases; do
    [ -s "$TMP_DIR/out/$PREFIX-arm64-$NEW-$old.delta" ] || fail "no release asset for the delta from build $old"
  done
  actual="$(cd "$TMP_DIR/out" && ls ./*.delta | sed -E 's/.*-([0-9]+)\.delta$/\1/' | sort -rn | tr '\n' ' ' | sed 's/ $//')"
  [ "$actual" = "$expected_bases" ] || fail "delta bases are '$actual', expected '$expected_bases'"

  python3 - "$TMP_DIR/out/appcast-arm64.xml" "$NEW" "$PREFIX" "$expected_bases" "$TMP_DIR/release.json" <<'PY' || fail "the revised feed or pubDates check failed"
import datetime, email.utils, json, re, sys
import xml.etree.ElementTree as ET
path, new, prefix, bases_s, listing = sys.argv[1:6]
bases = bases_s.split()
S = "{http://www.andymatuschak.org/xml-namespaces/sparkle}"
root = ET.parse(path).getroot()
items = list(root.iter("item"))
newest = next(item for item in items if item.findtext(f"{S}version") == new)
offered = {}
for enclosure in newest.iter("enclosure"):
    base = enclosure.get(f"{S}deltaFrom")
    if base is None:
        continue
    url = enclosure.get("url")
    want = f"https://github.com/manaflow-ai/cmux/releases/download/nightly-next/{prefix}-arm64-{new}-{base}.delta"
    assert url == want, f"delta from {base} is linked as {url}, expected {want}"
    assert enclosure.get(f"{S}edSignature"), f"delta from {base} is unsigned"
    offered[base] = url
assert sorted(offered) == sorted(bases), f"newest item offers deltas from {sorted(offered)}, expected {sorted(bases)}"
assert newest.findtext("description") == "New: the fixture changelog", "the changelog was not carried"
for item in items:
    assert [c.text for c in item.findall(f"{S}channel")] == ["cmux-next"], "an item lacks the cmux-next channel"
uploaded = {}
for asset in json.load(open(listing))["assets"]:
    m = re.fullmatch(re.escape(prefix) + r"-arm64-(\d+)\.dmg", asset["name"])
    if m:
        moment = datetime.datetime.fromisoformat(asset["createdAt"].replace("Z", "+00:00"))
        uploaded[m.group(1)] = email.utils.format_datetime(moment)
dates = {item.findtext(f"{S}version"): item.findtext("pubDate") for item in items}
assert dates[new] == "Mon, 26 Oct 2026 19:36:56 +0000", f"this build is dated {dates[new]}, not its first publish"
earlier = {v: d for v, d in dates.items() if v != new}
assert earlier, "the revised feed lists no earlier build"
for version, date in earlier.items():
    assert date == uploaded[version], f"build {version} is dated {date}, expected its upload time {uploaded[version]}"
assert len(set(dates.values())) == len(dates), f"items share a pubDate: {dates}"
PY

  NIGHTLY_DELTAS_PREBUILD_ONLY=1 CMUX_TEST_CALL_LOG="$TMP_DIR/calls-pre.log" run_script "$TMP_DIR/prebuilt"
  handed="$(cd "$TMP_DIR/prebuilt/bases" && ls ./*.dmg | sed -E 's/.*-([0-9]+)\.dmg$/\1/' | sort -rn | tr '\n' ' ' | sed 's/ $//')"
  [ "$handed" = "$expected_bases" ] || fail "the prebuild handed bases '$handed', expected '$expected_bases'"
  [ -s "$TMP_DIR/prebuilt/bases/dates.json" ] || fail "the prebuild handed no upload dates"
  SPARKLE_PREBUILT_BASES_DIR="$TMP_DIR/prebuilt/bases" CMUX_TEST_CALL_LOG="$TMP_DIR/calls-hand.log" run_script "$TMP_DIR/handed"
  [ ! -s "$TMP_DIR/calls-hand.log" ] || fail "the signer's run called GitHub: $(cat "$TMP_DIR/calls-hand.log")"
  cmp -s "$TMP_DIR/out/appcast-arm64.xml" "$TMP_DIR/handed/appcast-arm64.xml" || fail "handed bases gave another feed"
  actual="$(cd "$TMP_DIR/handed" && ls ./*.delta | sed -E 's/.*-([0-9]+)\.delta$/\1/' | sort -rn | tr '\n' ' ' | sed 's/ $//')"
  [ "$actual" = "$expected_bases" ] || fail "handed delta bases are '$actual', expected '$expected_bases'"
  ln -s /etc/hosts "$TMP_DIR/prebuilt/bases/$PREFIX-arm64-99.dmg"
  for handed_dir in "$TMP_DIR/prebuilt/bases" "$TMP_DIR/missing"; do
    SPARKLE_PREBUILT_BASES_DIR="$handed_dir" CMUX_TEST_CALL_LOG="$TMP_DIR/calls-ref.log" run_script "$TMP_DIR/refused"
    [ ! -s "$TMP_DIR/calls-ref.log" ] || fail "the signer's run called GitHub with $handed_dir"
    cmp -s "$TMP_DIR/input/appcast-arm64.xml" "$TMP_DIR/refused/appcast-arm64.xml" || fail "$handed_dir changed the full feed"
    [ -z "$(cd "$TMP_DIR/refused" && ls ./*.delta 2>/dev/null)" ] || fail "$handed_dir produced deltas"
    rm -rf "$TMP_DIR/refused"
  done
) >"$TMP_DIR/g1.log" 2>&1 &
g1=$!; bg_pids+=("$g1")

# Group 2: first build + oversized delta pruning + all-oversized pruning.
(
  set -euo pipefail
  CMUX_TEST_RELEASE_JSON="$TMP_DIR/first.json" run_script "$TMP_DIR/first"
  cmp -s "$TMP_DIR/input/appcast-arm64.xml" "$TMP_DIR/first/appcast-arm64.xml" || fail "a first build changed the full feed"
  [ -z "$(cd "$TMP_DIR/first" && ls ./*.delta 2>/dev/null)" ] || fail "a first build produced deltas"

  SPARKLE_TOOLS_DIR="$TMP_DIR/tools-oversized" CMUX_TEST_RELEASE_JSON="$TMP_DIR/oversized.json" run_script "$TMP_DIR/pruned"
  [ -s "$TMP_DIR/pruned/$PREFIX-arm64-$NEW-107.delta" ] || fail "healthy 27% delta was unexpectedly pruned"
  [ ! -e "$TMP_DIR/pruned/$PREFIX-arm64-$NEW-106.delta" ] || fail "oversized 82% delta was not pruned"
  grep -q "discarding oversized delta $PREFIX-arm64-$NEW-106.delta" "$TMP_DIR/pruned.log" || fail "oversized delta discard was not logged"
  grep -q "107\.delta" "$TMP_DIR/pruned/appcast-arm64.xml" || fail "healthy delta missing from pruned appcast"
  ! grep -q "106\.delta" "$TMP_DIR/pruned/appcast-arm64.xml" || fail "oversized delta still referenced in appcast"

  SPARKLE_TOOLS_DIR="$TMP_DIR/tools-oversized" CMUX_TEST_RELEASE_JSON="$TMP_DIR/oversized.json" NIGHTLY_DELTA_MAX_RATIO_PERCENT=20 run_script "$TMP_DIR/pruned-all"
  [ -z "$(cd "$TMP_DIR/pruned-all" && ls ./*.delta 2>/dev/null)" ] || fail "expected all deltas pruned at 20% cap"
  ! grep -q "<sparkle:deltas>" "$TMP_DIR/pruned-all/appcast-arm64.xml" || fail "empty <sparkle:deltas> wrapper left in appcast"
) >"$TMP_DIR/g2.log" 2>&1 &
g2=$!; bg_pids+=("$g2")

# Group 3: prebuild oversized recording + skipping oversized bases on keyed run.
(
  set -euo pipefail
  ov="$TMP_DIR/prebuild-overlay"
  mkdir -p "$ov/scripts/ci"
  cp -a "$ROOT_DIR/scripts/ci/"* "$ov/scripts/ci/"
  cp "$TMP_DIR/prebuild-sparkle.sh" "$ov/scripts/sparkle_generate_appcast.sh"
  (
    export PATH="$TMP_DIR/bin:$PATH"
    export CMUX_TEST_RELEASE_JSON="$TMP_DIR/oversized.json"
    export CMUX_TEST_CALL_LOG="$TMP_DIR/prebuild-calls.log"
    export CHANNEL_RELEASE_TAG=nightly-next
    export CHANNEL_DMG_PREFIX="$PREFIX"
    export NIGHTLY_VARIANT=arm64
    export NIGHTLY_BUILD="$NEW"
    export NIGHTLY_DELTAS_PREBUILD_ONLY=1
    export GH_TOKEN=test-token
    "$ov/scripts/ci/generate-nightly-deltas.sh" \
      "$TMP_DIR/input/$PREFIX-arm64-$NEW.dmg" \
      "$TMP_DIR/input/appcast-arm64.xml" \
      "$TMP_DIR/prebuild-out" > "$TMP_DIR/prebuild.log" 2>&1
  )
  [ -s "$TMP_DIR/prebuild-out/cmux NEXT108-107.delta" ] || fail "prebuild did not keep healthy 107 delta"
  [ ! -e "$TMP_DIR/prebuild-out/cmux NEXT108-106.delta" ] || fail "prebuild did not prune oversized 106 delta"
  grep -qx "106" "$TMP_DIR/prebuild-out/oversized-bases.txt" || fail "prebuild did not record oversized base 106"

  SPARKLE_TOOLS_DIR="$TMP_DIR/tools-skip" CMUX_TEST_RELEASE_JSON="$TMP_DIR/oversized.json" SPARKLE_PREBUILT_DELTAS_DIR="$TMP_DIR/prebuild-out" run_script "$TMP_DIR/skip-oversized"
  grep -q "skipping previous base $PREFIX-arm64-106.dmg: prebuild already pruned oversized delta" "$TMP_DIR/skip-oversized.log" || fail "did not log skipping oversized base 106"
  [ -s "$TMP_DIR/skip-oversized/$PREFIX-arm64-$NEW-107.delta" ] || fail "healthy prebuilt delta 107 missing after skipping 106"
  [ ! -e "$TMP_DIR/skip-oversized/$PREFIX-arm64-$NEW-106.delta" ] || fail "oversized 106 delta should not exist"

  printf '106\n107\n' > "$TMP_DIR/prebuild-out/oversized-bases.txt"
  SPARKLE_TOOLS_DIR="$TMP_DIR/tools-skip-all" CMUX_TEST_RELEASE_JSON="$TMP_DIR/oversized.json" SPARKLE_PREBUILT_DELTAS_DIR="$TMP_DIR/prebuild-out" run_script "$TMP_DIR/skip-all-oversized"
  cmp -s "$TMP_DIR/input/appcast-arm64.xml" "$TMP_DIR/skip-all-oversized/appcast-arm64.xml" || fail "full-only appcast should be kept when all bases were pruned"
) >"$TMP_DIR/g3.log" 2>&1 &
g3=$!; bg_pids+=("$g3")

g_fail=0
for spec in "main:$g1:$TMP_DIR/g1.log" "pruned:$g2:$TMP_DIR/g2.log" "prebuild:$g3:$TMP_DIR/g3.log"; do
  IFS=: read -r label pid log_path <<<"$spec"
  if ! wait "$pid"; then
    g_fail=1
    echo "FAIL: concurrent group $label failed:" >&2
    cat "$log_path" >&2
  fi
done
[ "$g_fail" -eq 0 ] || exit 1

echo "PASS: nightly deltas come from the three newest earlier builds and a 24 h and a 72 h old one, signed, named per track, size-guarded, in the feed, each item keeping its first-publish date; the signer builds them from handed bases with no GitHub call"
