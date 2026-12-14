#!/usr/bin/env bash
# Flip the cmux-next iPhone app's developer switches from the Mac (DEBUG and Demo builds only).
#
# A switch is a String the app stores under `devswitch.<name>`; feature code reads it live. The catalog
# (names, values, defaults) is CmuxMobileModel's DevSwitches/ folder (one DevSwitch+<Name>.swift per switch,
# listed in order in DevSwitchCatalog.swift), which this script reads, so a new entry there shows up here
# with no change. The app applies a change through the same link a person can
# open, `cmux-dev://switch?name=NAME&value=VALUE` (`reset=1` for the default), with no relaunch and no
# navigation; Settings > Developer > Switches shows the same values.
#
# Usage:
#   switch.sh [TARGET] list               every catalog switch, its default and the app's value
#   switch.sh [TARGET] get NAME           the app's value of one switch (the default when unset)
#   switch.sh [TARGET] set NAME VALUE     set it (a catalog switch takes only its listed values)
#   switch.sh [TARGET] reset [NAME]       one switch back to its default, or every switch
#   switch.sh catalog                     the catalog alone; needs no simulator or phone
#
# TARGET (default: every connected iPhone of this Mac's person, the hand-off's rule):
#   --tag TAG        the tagged build's bundle, dev.cmux.mobile.TAG (default: dev.cmux.mobile, untagged Debug)
#   --bundle ID      another bundle id (cmux Dev is dev.cmux.mobile.dev)
#   --sim UDID       a simulator (`booted` for the booted one): `simctl openurl` sets, the app's
#                    preferences file in its data container is read back
#   --device UDID    one iPhone: `devicectl device process launch --payload-url` sets (the running app
#                    gets the link; a stopped app launches with it), `devicectl device copy from` reads
#                    the app's preferences file
#
# Several cmux builds on one simulator all claim `cmux-dev`, so `simctl openurl` may reach another one;
# `set` reads the value back and says so when it did not land. A phone link names its bundle, so it
# always reaches the right app.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo="$(cd "$here/../.." && pwd)"
catalog_dir="$here/../CmuxMobileKit/Sources/CmuxMobileModel/DevSwitches"
config_dir="${CMUX_CONFIG_DIR:-$HOME/.config/cmux}"
state_dir="${XDG_STATE_HOME:-$HOME/.local/state}/cmux/devswitch"

die() { echo "switch.sh: $*" >&2; exit 2; }
usage() { sed -n '2,29p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; }

# devicectl and simctl need full Xcode; xcode-select may point at the Command Line Tools.
if [[ -z "${DEVELOPER_DIR:-}" && -d /Applications/Xcode.app/Contents/Developer ]]; then
  export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi

# The helper: reads the catalog from the DevSwitches/ folder and a preferences plist, and prints.
py() {
  python3 -I - "$catalog_dir" "$@" <<'PY'
import glob, json, os, plistlib, re, sys

def catalog(folder):
    # Each switch: `public static let ID = DevSwitch("name", title: "...", default: "...", [ "value": "label", ... ])`
    # in its own file; DevSwitchCatalog.swift lists the IDs (`.ID,`) in picker order.
    declared = {}
    for path in sorted(glob.glob(os.path.join(folder, "*.swift"))):
        text = open(path, encoding="utf-8").read()
        for m in re.finditer(r'static let (\w+)\s*=\s*DevSwitch\(\s*"([^"]+)",\s*title:\s*"([^"]*)",\s*default:\s*"([^"]*)",\s*\[(.*?)\]\s*\)', text, re.S):
            options = re.findall(r'"([^"]+)"\s*:\s*"([^"]*)"', m.group(5))
            declared[m.group(1)] = {"name": m.group(2), "title": m.group(3), "default": m.group(4), "options": options}
    listing = open(os.path.join(folder, "DevSwitchCatalog.swift"), encoding="utf-8").read()
    start = listing.index("static let catalog: [DevSwitch] = [") + len("static let catalog: [DevSwitch] = [")
    body = listing[start:listing.index("]", start)]
    entries = []
    for ident in re.findall(r'^\s*\.(\w+),', body, re.M):
        if ident in declared:
            entries.append(declared[ident])
        else:
            print(f"switch.sh: catalog entry .{ident} is not a literal DevSwitch in {folder}; skipped", file=sys.stderr)
    if not entries:
        sys.exit(f"switch.sh: no switches found in {folder}")
    return entries

def stored(plist):
    if not plist or not os.path.exists(plist):
        return None
    with open(plist, "rb") as f:
        data = plistlib.load(f)
    return {k[len("devswitch."):]: v for k, v in data.items() if k.startswith("devswitch.") and isinstance(v, str)}

entries = catalog(sys.argv[1])
cmd = sys.argv[2]
if cmd == "names":
    for e in entries: print(e["name"])
elif cmd == "check":  # check NAME VALUE: exit 3 for a value a catalog switch does not list
    name, value = sys.argv[3], sys.argv[4]
    for e in entries:
        if e["name"] == name and value not in [o for o, _ in e["options"]]:
            sys.exit(f"switch.sh: {name} takes {', '.join(o for o, _ in e['options'])}; not {value!r}")
elif cmd == "catalog":
    for e in entries:
        print(f'{e["name"]}  ({e["title"]}; default {e["default"]})')
        for value, label in e["options"]:
            print(f'    {value:<12} {label}{"  (default)" if value == e["default"] else ""}')
elif cmd in ("list", "get"):  # list PLIST LAST [NAME]
    plist, last = sys.argv[3], sys.argv[4]
    values = stored(plist)
    remembered = json.load(open(last)) if last and os.path.exists(last) else {}
    want = sys.argv[5] if len(sys.argv) > 5 else None
    names = [e["name"] for e in entries]
    extra = sorted(set((values or {}).keys()) - set(names))
    rows = []
    for e in entries + [{"name": n, "title": "(not in the catalog)", "default": "", "options": []} for n in extra]:
        if want and e["name"] != want:
            continue
        allowed = [o for o, _ in e["options"]]
        if values is None:
            note = f"unread; last set here: {remembered[e['name']]}" if e["name"] in remembered else "unread"
            rows.append((e["name"], "?", note))
            continue
        raw = values.get(e["name"])
        if raw is None:
            rows.append((e["name"], e["default"], "default"))
        elif allowed and raw not in allowed:
            rows.append((e["name"], e["default"], f"default (stored {raw!r} is not a value it lists)"))
        else:
            rows.append((e["name"], raw, e["title"] if not allowed else "set"))
    if want and not rows:
        rows.append((want, "", "not in the catalog and not set"))
    if cmd == "get" and len(rows) == 1 and rows[0][1] != "?":
        print(rows[0][1])
    else:
        for name, value, note in rows:
            print(f"{name:<24} {value:<12} {note}")
    if values is None:
        sys.exit(4)
elif cmd == "stored":  # stored PLIST: name=value per stored switch (none when the file is missing)
    for name, value in sorted((stored(sys.argv[3]) or {}).items()):
        print(f"{name}={value}")
elif cmd == "remember":  # remember LAST NAME VALUE|-
    last, name, value = sys.argv[3], sys.argv[4], sys.argv[5]
    data = json.load(open(last)) if os.path.exists(last) else {}
    if name == "*": data = {}
    elif value == "-": data.pop(name, None)
    else: data[name] = value
    os.makedirs(os.path.dirname(last), exist_ok=True)
    json.dump(data, open(last, "w"), indent=1, sort_keys=True)
PY
}

valid_token() { [[ "$1" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$ ]]; }
valid_value() { [[ "$1" =~ ^[A-Za-z0-9._-]{1,64}$ ]]; }

bundle="dev.cmux.mobile"
sim="" device=""
args=()
while (($#)); do
  case "$1" in
    --tag) [[ $# -ge 2 ]] || die "--tag needs a value"; valid_token "$2" || die "bad tag: $2"; bundle="dev.cmux.mobile.$2"; shift 2 ;;
    --bundle) [[ $# -ge 2 ]] || die "--bundle needs a value"; bundle="$2"; shift 2 ;;
    --sim) [[ $# -ge 2 ]] || die "--sim needs a UDID"; sim="$2"; shift 2 ;;
    --device) [[ $# -ge 2 ]] || die "--device needs a UDID"; device="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) args+=("$1"); shift ;;
  esac
done
set -- ${args[@]+"${args[@]}"}
[[ $# -ge 1 ]] || { usage >&2; exit 2; }
cmd="$1"; shift
[[ -z "$sim" || -z "$device" ]] || die "pick --sim or --device, not both"

case "$cmd" in
  catalog) py catalog; exit 0 ;;
  list) [[ $# -eq 0 ]] || die "list takes no arguments" ;;
  get) [[ $# -eq 1 ]] || die "get NAME"; valid_token "$1" || die "bad switch name: $1" ;;
  set)
    [[ $# -eq 2 ]] || die "set NAME VALUE"
    valid_token "$1" || die "bad switch name: $1"
    valid_value "$2" || die "bad value: $2 (letters, digits, . _ -)"
    py check "$1" "$2" || exit 2 ;;
  reset) [[ $# -le 1 ]] || die "reset [NAME]"; [[ $# -eq 0 ]] || valid_token "$1" || die "bad switch name: $1" ;;
  *) usage >&2; exit 2 ;;
esac

# The link for set/reset.
link=""
case "$cmd" in
  set) link="cmux-dev://switch?name=$1&value=$2" ;;
  reset) if [[ $# -eq 1 ]]; then link="cmux-dev://switch?name=$1&reset=1"; else link="cmux-dev://switch?reset=1"; fi ;;
esac

tmp="$(mktemp -d "${TMPDIR:-/tmp}/cmux-switch.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT

# --- Simulator -------------------------------------------------------------------------------------
sim_plist() {
  local container
  container="$(xcrun simctl get_app_container "$sim" "$bundle" data 2>/dev/null)" || return 1
  echo "$container/Library/Preferences/$bundle.plist"
}

if [[ -n "$sim" ]]; then
  plist="$(sim_plist)" || die "$bundle is not installed on simulator $sim"
  last="$state_dir/$bundle-sim-$sim.json"
  # No preferences file yet: nothing is stored, every switch is at its default.
  read_plist="$plist"
  [[ -f "$plist" ]] || { read_plist="$tmp/empty.plist"; printf '%s' '<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict/></plist>' >"$read_plist"; }
  case "$cmd" in
    list) py list "$read_plist" "$last" ;;
    get) py get "$read_plist" "$last" "$1" ;;
    set|reset)
      # Whether the stored values already are what the command asks for.
      reached() {
        local now
        now="$(py stored "$read_plist" 2>/dev/null || true)"
        case "$cmd" in
          set) grep -qxF "$1=$2" <<<"$now" ;;
          reset) if [[ $# -eq 1 ]]; then ! grep -q "^$1=" <<<"$now"; else [[ -z "$now" ]]; fi ;;
        esac
      }
      already=0
      reached "$@" && already=1
      xcrun simctl openurl "$sim" "$link"
      if ((already)); then
        if [[ "$cmd" == set ]]; then py remember "$last" "$1" "$2"; else py remember "$last" "${1:-*}" -; fi
        echo "$bundle on simulator $sim: ${link#cmux-dev://switch?} (unchanged: it already was; delivery not checked)"
        exit 0
      fi
      # The app stores it on the main thread; its preferences file follows within a moment.
      landed=0
      for _ in $(seq 1 20); do
        [[ -f "$plist" ]] && read_plist="$plist"
        if reached "$@"; then landed=1; break; fi
        sleep 0.5
      done
      if ((!landed)); then
        echo "switch.sh: sent $link, but $bundle's stored value did not change; another cmux build on this simulator may have taken the link (all claim cmux-dev), or $bundle is a build without the Developer page" >&2
        exit 1
      fi
      if [[ "$cmd" == set ]]; then py remember "$last" "$1" "$2"; else py remember "$last" "${1:-*}" -; fi
      echo "$bundle on simulator $sim: ${link#cmux-dev://switch?}"
      ;;
  esac
  exit 0
fi

# --- iPhones ---------------------------------------------------------------------------------------
devices=()
if [[ -n "$device" ]]; then
  devices+=("$device")
else
  # Every connected iPhone of this Mac's person (the hand-off's rule; scripts/lib/iphone-review-targets.sh).
  # shellcheck source=../../scripts/lib/iphone-review-targets.sh
  source "$repo/scripts/lib/iphone-review-targets.sh"
  REVIEW_PHONES_FILE="$config_dir/iphone-device-ids" REVIEW_TARGETS=() REVIEW_FAILED=0 REVIEW_PHONE_STATUS=""
  REQUESTED_DEVICE_ID="" REVIEW_CALLER="switch.sh" REVIEW_TAILNET_NOTE=0
  DEFAULT_DEVICE_ID="$(head -n 1 "$config_dir/iphone-device-id" 2>/dev/null | tr -d '[:space:]' || true)"
  review_resolve_phones >&2 || die "no connected iPhone; pass --sim UDID for a simulator or --device UDID"
  for line in "${REVIEW_TARGETS[@]}"; do devices+=("${line%%$'\t'*}"); done
fi

status=0
for udid in "${devices[@]}"; do
  last="$state_dir/$bundle-device-$udid.json"
  case "$cmd" in
    set|reset)
      if xcrun devicectl device process launch --device "$udid" --payload-url "$link" "$bundle" >"$tmp/launch.log" 2>&1; then
        if [[ "$cmd" == set ]]; then py remember "$last" "$1" "$2"; else py remember "$last" "${1:-*}" -; fi
        echo "$bundle on $udid: ${link#cmux-dev://switch?}"
      else
        echo "$bundle on $udid: FAILED: $(tail -n 3 "$tmp/launch.log" | tr '\n' ' ')" >&2
        status=1
      fi
      ;;
    list|get)
      plist=""
      if xcrun devicectl device copy from --device "$udid" --domain-type appDataContainer --domain-identifier "$bundle" \
          --source "Library/Preferences/$bundle.plist" --destination "$tmp/$udid.plist" >"$tmp/copy.log" 2>&1; then
        plist="$tmp/$udid.plist"
      else
        echo "$bundle on $udid: could not read its preferences ($(tail -n 1 "$tmp/copy.log")); showing what this Mac last set" >&2
      fi
      [[ ${#devices[@]} -eq 1 ]] || echo "== $udid"
      if [[ "$cmd" == list ]]; then py list "$plist" "$last" || status=1; else py get "$plist" "$last" "$1" || status=1; fi
      ;;
  esac
done
exit "$status"
