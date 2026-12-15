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
trap 'rm -rf "$TMP_DIR"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

PREFIX="cmux-nightly-next-macos"
NEW=108
mkdir -p "$TMP_DIR/bin" "$TMP_DIR/tools" "$TMP_DIR/input"

digest() { printf 'sha256:%s' "$(printf 'fixture-%s' "$1" | shasum -a 256 | cut -d' ' -f1)"; }
asset() { # id name hours-ago
  printf '{"id":%s,"name":"%s","state":"uploaded","apiUrl":"https://api.example.invalid/assets/%s","digest":"%s","createdAt":"%s"}' \
    "$1" "$2" "$1" "$(digest "$1")" \
    "$(python3 -c 'import datetime, sys; print((datetime.datetime.now(datetime.timezone.utc) - datetime.timedelta(hours=float(sys.argv[1]))).strftime("%Y-%m-%dT%H:%M:%SZ"))' "$3")"
}
# Eight earlier arm64 builds (100-107, uploaded 120 hours to 20 minutes ago),
# this build, a newer one, another architecture, the legacy-identity DMG and an
# existing delta.
{
  printf '{"assets":['
  sep=""
  id=0
  while read -r name hours; do
    id=$((id + 1))
    printf '%s%s' "$sep" "$(asset "$id" "$name" "$hours")"
    sep=","
  done <<LIST
$PREFIX-arm64-100.dmg 120
$PREFIX-arm64-101.dmg 80
$PREFIX-arm64-102.dmg 50
$PREFIX-arm64-103.dmg 26
$PREFIX-arm64-104.dmg 5
$PREFIX-arm64-105.dmg 1.5
$PREFIX-arm64-106.dmg 0.8
$PREFIX-arm64-107.dmg 0.3
$PREFIX-arm64-$NEW.dmg 0.1
$PREFIX-arm64-109.dmg 0
$PREFIX-x86_64-107.dmg 0.3
$PREFIX-nightlyid-arm64-107.dmg 0.3
$PREFIX-arm64-107-106.delta 0.3
$PREFIX-arm64.dmg 0.1
LIST
  printf ']}\n'
} > "$TMP_DIR/release.json"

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
for tool in sign_update BinaryDelta; do
  printf '#!/usr/bin/env bash\necho "fake %s must not run" >&2\nexit 1\n' "$tool" > "$TMP_DIR/tools/$tool"
done
chmod +x "$TMP_DIR/bin"/* "$TMP_DIR/tools"/*

printf 'fixture-dmg' > "$TMP_DIR/input/$PREFIX-arm64-$NEW.dmg"
cat > "$TMP_DIR/input/appcast-arm64.xml" <<EOF
<?xml version="1.0" encoding="utf-8"?><rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle"><channel><title>cmux NEXT</title><item><sparkle:channel>cmux-next</sparkle:channel><pubDate>Mon, 26 Oct 2026 19:36:56 +0000</pubDate><sparkle:version>$NEW</sparkle:version><sparkle:minimumSystemVersion>14.0</sparkle:minimumSystemVersion><enclosure url="https://github.com/manaflow-ai/cmux/releases/download/nightly-next/$PREFIX-arm64-$NEW.dmg" length="11" type="application/octet-stream" sparkle:edSignature="sig"/><description>New: the fixture changelog</description></item></channel></rss>
EOF

run_script() { # out-dir
  : > "$CMUX_TEST_CALL_LOG"
  PATH="$TMP_DIR/bin:$PATH" \
  SPARKLE_TOOLS_DIR="$TMP_DIR/tools" \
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
export CMUX_TEST_CALL_LOG="$TMP_DIR/calls.log"
export CMUX_TEST_RELEASE_JSON="$TMP_DIR/release.json"

run_script "$TMP_DIR/out"
expected_bases="107 106 105 103 101"
fetched="$(grep -c '^gh api' "$CMUX_TEST_CALL_LOG" || true)"
[ "$fetched" -eq 5 ] || fail "expected five earlier builds to be fetched, got $fetched downloads"
for old in $expected_bases; do
  [ -s "$TMP_DIR/out/$PREFIX-arm64-$NEW-$old.delta" ] || fail "no release asset for the delta from build $old"
done
actual="$(cd "$TMP_DIR/out" && ls ./*.delta | sed -E 's/.*-([0-9]+)\.delta$/\1/' | sort -rn | tr '\n' ' ' | sed 's/ $//')"
[ "$actual" = "$expected_bases" ] || fail "delta bases are '$actual', expected '$expected_bases'"

python3 - "$TMP_DIR/out/appcast-arm64.xml" "$NEW" "$PREFIX" "$expected_bases" <<'PY' || fail "the revised feed does not offer the deltas"
import sys
import xml.etree.ElementTree as ET
path, new, prefix, bases = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4].split()
S = "{http://www.andymatuschak.org/xml-namespaces/sparkle}"
items = ET.parse(path).getroot().iter("item")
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
for item in ET.parse(path).getroot().iter("item"):
    assert [c.text for c in item.findall(f"{S}channel")] == ["cmux-next"], "an item lacks the cmux-next channel"
PY

# Each item keeps the pubDate of its own first publish (2026-10-26: every item of the live feed
# was dated the minute of the latest delta run): this build's from the full feed it was published
# with, each earlier build's from its release asset upload time.
python3 - "$TMP_DIR/out/appcast-arm64.xml" "$NEW" "$CMUX_TEST_RELEASE_JSON" "$PREFIX" <<'PY' || fail "the revised feed redated its items"
import datetime, email.utils, json, re, sys
import xml.etree.ElementTree as ET
path, new, listing, prefix = sys.argv[1:]
S = "{http://www.andymatuschak.org/xml-namespaces/sparkle}"
uploaded = {}
for asset in json.load(open(listing))["assets"]:
    m = re.fullmatch(re.escape(prefix) + r"-arm64-(\d+)\.dmg", asset["name"])
    if m:
        moment = datetime.datetime.fromisoformat(asset["createdAt"].replace("Z", "+00:00"))
        uploaded[m.group(1)] = email.utils.format_datetime(moment)
dates = {item.findtext(f"{S}version"): item.findtext("pubDate") for item in ET.parse(path).getroot().iter("item")}
assert dates[new] == "Mon, 26 Oct 2026 19:36:56 +0000", f"this build is dated {dates[new]}, not its first publish"
earlier = {v: d for v, d in dates.items() if v != new}
assert earlier, "the revised feed lists no earlier build"
for version, date in earlier.items():
    assert date == uploaded[version], f"build {version} is dated {date}, expected its upload time {uploaded[version]}"
assert len(set(dates.values())) == len(dates), f"items share a pubDate: {dates}"
PY

# RFD 0217, the signer only signs: the keyless prebuild (build-nightly-deltas, on a pool Mac) fetches the
# bases and hands them over in <out-dir>/bases with their upload dates; the keyed run on the signer
# (generate-nightly-deltas, SPARKLE_PREBUILT_BASES_DIR) builds the same feed from them with no GitHub call.
NIGHTLY_DELTAS_PREBUILD_ONLY=1 run_script "$TMP_DIR/prebuilt"
handed="$(cd "$TMP_DIR/prebuilt/bases" && ls ./*.dmg | sed -E 's/.*-([0-9]+)\.dmg$/\1/' | sort -rn | tr '\n' ' ' | sed 's/ $//')"
[ "$handed" = "$expected_bases" ] || fail "the prebuild handed bases '$handed', expected '$expected_bases'"
[ -s "$TMP_DIR/prebuilt/bases/dates.json" ] || fail "the prebuild handed no upload dates"
SPARKLE_PREBUILT_BASES_DIR="$TMP_DIR/prebuilt/bases" run_script "$TMP_DIR/handed"
[ ! -s "$CMUX_TEST_CALL_LOG" ] || fail "the signer's run called GitHub: $(cat "$CMUX_TEST_CALL_LOG")"
cmp -s "$TMP_DIR/out/appcast-arm64.xml" "$TMP_DIR/handed/appcast-arm64.xml" || fail "handed bases gave another feed"
actual="$(cd "$TMP_DIR/handed" && ls ./*.delta | sed -E 's/.*-([0-9]+)\.delta$/\1/' | sort -rn | tr '\n' ' ' | sed 's/ $//')"
[ "$actual" = "$expected_bases" ] || fail "handed delta bases are '$actual', expected '$expected_bases'"
# A symlink among the handed bases, or none handed at all: the full-only feed, still no GitHub call.
ln -s /etc/hosts "$TMP_DIR/prebuilt/bases/$PREFIX-arm64-99.dmg"
for handed_dir in "$TMP_DIR/prebuilt/bases" "$TMP_DIR/missing"; do
  SPARKLE_PREBUILT_BASES_DIR="$handed_dir" run_script "$TMP_DIR/refused"
  [ ! -s "$CMUX_TEST_CALL_LOG" ] || fail "the signer's run called GitHub with $handed_dir"
  cmp -s "$TMP_DIR/input/appcast-arm64.xml" "$TMP_DIR/refused/appcast-arm64.xml" || fail "$handed_dir changed the full feed"
  [ -z "$(cd "$TMP_DIR/refused" && ls ./*.delta 2>/dev/null)" ] || fail "$handed_dir produced deltas"
  rm -rf "$TMP_DIR/refused"
done

# A track's first build has nothing to diff from: the full feed stays as is.
printf '{"assets":[%s]}\n' "$(asset 1 "$PREFIX-arm64-$NEW.dmg" 0)" > "$TMP_DIR/release.json"
run_script "$TMP_DIR/first"
cmp -s "$TMP_DIR/input/appcast-arm64.xml" "$TMP_DIR/first/appcast-arm64.xml" || fail "a first build changed the full feed"
[ -z "$(cd "$TMP_DIR/first" && ls ./*.delta 2>/dev/null)" ] || fail "a first build produced deltas"

# Oversized deltas (>=70% of full DMG size) are discarded in both keyed and
# prebuild-only runs, and stripped from the revised appcast XML.
printf '{"assets":[%s,%s,%s]}\n' \
  "$(asset 1 "$PREFIX-arm64-106.dmg" 2)" \
  "$(asset 2 "$PREFIX-arm64-107.dmg" 1)" \
  "$(asset 3 "$PREFIX-arm64-$NEW.dmg" 0)" > "$TMP_DIR/oversized.json"
cat > "$TMP_DIR/tools/generate_appcast" <<'EOF'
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
    # 107 -> small (3 bytes = 27% of 11-byte DMG); 106 -> oversized (9 bytes = 82% >= 70%).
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
chmod +x "$TMP_DIR/tools/generate_appcast"
CMUX_TEST_RELEASE_JSON="$TMP_DIR/oversized.json" run_script "$TMP_DIR/pruned"
[ -s "$TMP_DIR/pruned/$PREFIX-arm64-$NEW-107.delta" ] || fail "healthy 27% delta was unexpectedly pruned"
[ ! -e "$TMP_DIR/pruned/$PREFIX-arm64-$NEW-106.delta" ] || fail "oversized 82% delta was not pruned"
grep -q "discarding oversized delta $PREFIX-arm64-$NEW-106.delta" "$TMP_DIR/pruned.log" || fail "oversized delta discard was not logged"
grep -q "107\.delta" "$TMP_DIR/pruned/appcast-arm64.xml" || fail "healthy delta missing from pruned appcast"
! grep -q "106\.delta" "$TMP_DIR/pruned/appcast-arm64.xml" || fail "oversized delta still referenced in appcast"

# When every delta is oversized, the empty <sparkle:deltas> wrapper is removed too.
CMUX_TEST_RELEASE_JSON="$TMP_DIR/oversized.json" NIGHTLY_DELTA_MAX_RATIO_PERCENT=20 run_script "$TMP_DIR/pruned-all"
[ -z "$(cd "$TMP_DIR/pruned-all" && ls ./*.delta 2>/dev/null)" ] || fail "expected all deltas pruned at 20% cap"
! grep -q "<sparkle:deltas>" "$TMP_DIR/pruned-all/appcast-arm64.xml" || fail "empty <sparkle:deltas> wrapper left in appcast"

# Prebuild-only records pruned oversized bases in oversized-bases.txt so the
# keyed signing run drops those previous DMGs before invoking generate_appcast
# and never recomputes already-pruned oversized deltas on the signing Mac.
mkdir -p "$TMP_DIR/prebuild-out"
cat > "$TMP_DIR/prebuild-sparkle.sh" <<'SH_EOF'
#!/usr/bin/env bash
set -euo pipefail
printf 'ok!' > "$SPARKLE_PREBUILD_ONLY_DIR/cmux NEXT108-107.delta"
printf '123456789' > "$SPARKLE_PREBUILD_ONLY_DIR/cmux NEXT108-106.delta"
SH_EOF
chmod +x "$TMP_DIR/prebuild-sparkle.sh"
(
  ov="$TMP_DIR/prebuild-overlay"
  mkdir -p "$ov/scripts/ci"
  cp -a "$ROOT_DIR/scripts/ci/"* "$ov/scripts/ci/"
  cp "$TMP_DIR/prebuild-sparkle.sh" "$ov/scripts/sparkle_generate_appcast.sh"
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

# Keyed signing run with SPARKLE_PREBUILT_DELTAS_DIR skips base 106 completely.
cat > "$TMP_DIR/tools/generate_appcast" <<'PY_EOF'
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
chmod +x "$TMP_DIR/tools/generate_appcast"
CMUX_TEST_RELEASE_JSON="$TMP_DIR/oversized.json" SPARKLE_PREBUILT_DELTAS_DIR="$TMP_DIR/prebuild-out" run_script "$TMP_DIR/skip-oversized"
grep -q "skipping previous base $PREFIX-arm64-106.dmg: prebuild already pruned oversized delta" "$TMP_DIR/skip-oversized.log" || fail "did not log skipping oversized base 106"
[ -s "$TMP_DIR/skip-oversized/$PREFIX-arm64-$NEW-107.delta" ] || fail "healthy prebuilt delta 107 missing after skipping 106"
[ ! -e "$TMP_DIR/skip-oversized/$PREFIX-arm64-$NEW-106.delta" ] || fail "oversized 106 delta should not exist"

# If ALL candidate bases were pruned in prebuild, keep the full-only appcast without running generate_appcast.
printf '106\n107\n' > "$TMP_DIR/prebuild-out/oversized-bases.txt"
cat > "$TMP_DIR/tools/generate_appcast" <<'SH_EOF'
#!/usr/bin/env bash
echo "ERROR: generate_appcast must not run when all bases were pruned in prebuild" >&2
exit 1
SH_EOF
chmod +x "$TMP_DIR/tools/generate_appcast"
CMUX_TEST_RELEASE_JSON="$TMP_DIR/oversized.json" SPARKLE_PREBUILT_DELTAS_DIR="$TMP_DIR/prebuild-out" run_script "$TMP_DIR/skip-all-oversized"
cmp -s "$TMP_DIR/input/appcast-arm64.xml" "$TMP_DIR/skip-all-oversized/appcast-arm64.xml" || fail "full-only appcast should be kept when all bases were pruned"

echo "PASS: nightly deltas come from the three newest earlier builds and a 24 h and a 72 h old one, signed, named per track, size-guarded, in the feed, each item keeping its first-publish date; the signer builds them from handed bases with no GitHub call"
