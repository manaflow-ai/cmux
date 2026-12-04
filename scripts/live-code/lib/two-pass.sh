# shellcheck shell=bash
# The live code build's two passes around any app build (scripts/live-code/build.sh; the NIGHTLY
# live code variant): build and link, list what may be repointed, link again with the list, check.
# Source it, then:
#   live_code_list BIN OUT    OUT/interposable.txt: the CmuxNext Swift symbols BIN exports
#   live_code_check BIN OUT   after the relink: OUT/fixups-2.txt, binds-2.txt, exports-2.txt,
#                             missing-2.txt and cost.json. Returns 1 when BIN binds a CmuxNext
#                             symbol it does not export (dyld would stop the launch), or when no
#                             bind line was read; prints the fixups of the names that are only a
#                             rebase's target, which needs no export
#
# The list comes from the export trie dyld binds from, not the symbol table: nm -g also lists a
# file's private symbols (a private type's deinit, say), and a bind to one of those fails at launch.
# It holds the Swift symbols that name a CmuxNext module: their functions, and their extensions of
# other modules' types.

# The CmuxNext modules and the shared ones the live code build compiles for patching
# (live_code_module_pattern in xcodebuild-args.sh), so a nightly variant that sources only this file lists them too.
# LIVE_CODE_MODULE_PREFIX names the app's own modules (default CmuxNext, the macOS app; CmuxMobile
# for the iPhone app, scripts/live-code/ios-sim.sh).
# shellcheck source=scripts/live-code/lib/xcodebuild-args.sh
declare -F live_code_module_pattern >/dev/null || source "$(dirname "${BASH_SOURCE[0]}")/xcodebuild-args.sh"
live_code_ours() { grep -oE '_\$s[^ ]*' | grep -E "$(live_code_module_pattern)" | sort -u; }

# A live code build links CmuxNextApp into the executable, the one image a patch repoints:
# Package.swift's appLinksStatically, read from CMUX_LIVE_CODE_BUILD through Context.environment.
# From 2026-11-27 (Xcode 26.6 -> 27.2, kept DerivedData) the NIGHTLY live code variant's build
# exported 0 CmuxNext symbols: its manifest evaluation did not take the variable. A build that owns
# its checkout (swap-binary.sh's clone, the nightly's job workspace) writes the switch into the
# manifest instead; the changed manifest is also evaluated again past any cached evaluation.
# Older commits (no switch) are left as they are.
live_code_pin_static_link() { # PACKAGE_SWIFT
  local manifest="$1" line='let appLinksStatically = Context.environment["CMUX_LIVE_CODE_BUILD"] == "1"'
  [[ -f "$manifest" ]] && grep -qxF "$line" "$manifest" || return 0
  python3 -I -c 'import sys; p, l = sys.argv[1], sys.argv[2]; s = open(p).read(); open(p, "w").write(s.replace(l, "let appLinksStatically = true // a live code build (live_code_pin_static_link)", 1))' "$manifest" "$line"
  echo "live-code build: $manifest links CmuxNextApp statically (written, not read from the environment)" >&2
}

live_code_list() { # BIN OUT
  local bin="$1" out="$2"
  xcrun dyld_info -exports "$bin" | live_code_ours > "$out/interposable.txt" || true
  echo "live-code build: $(wc -l < "$out/interposable.txt" | tr -d ' ') ${LIVE_CODE_MODULE_PREFIX:-CmuxNext} Swift symbols in the export trie" >&2
  [[ -s "$out/interposable.txt" ]] && return 0
  echo "live-code build: the app exports no ${LIVE_CODE_MODULE_PREFIX:-CmuxNext} symbol (LD_EXPORT_SYMBOLS?)" >&2
  # Why, in the log itself: an app module linked as its own image (Package.swift's appLinksStatically
  # not taken), or a dyld_info whose export lines live_code_ours does not read.
  local dylibs
  dylibs="$(otool -L "$bin" 2>/dev/null | grep -E "${LIVE_CODE_MODULE_PREFIX:-CmuxNext}" || true)"
  [[ -z "$dylibs" ]] || echo "live-code build: the executable loads its modules from another image (a dynamic product, not linked in):"$'\n'"$dylibs" >&2
  echo "live-code build: dyld_info -exports, its first lines:" >&2
  xcrun dyld_info -exports "$bin" 2>&1 | sed -n 1,6p >&2 || true
  live_code_why_unexported "$bin" "$out" >&2 || true
  return 1
}

# Which of the reasons an empty list has: the module's symbols not in the binary at all (another image,
# or stripped), in it but private external (hidden: an export list or a visibility flag at link or
# compile time), or exported under names live_code_ours does not read. And the flags the link took.
live_code_why_unexported() { # BIN OUT
  local bin="$1" out="$2" pat
  pat="$(live_code_module_pattern)"
  echo "live-code build: export trie: $(xcrun dyld_info -exports "$bin" 2>/dev/null | grep -c '0x') entries, not weak-def: $(xcrun dyld_info -exports "$bin" 2>/dev/null | grep '0x' | grep -vc 'weak-def')"
  xcrun dyld_info -exports "$bin" 2>/dev/null | grep '0x' | grep -v 'weak-def' | sed -n 1,5p
  local nmout="$out/nm-m.txt"
  nm -m "$bin" 2>/dev/null | grep -E '_\$s' | grep -E "$pat" > "$nmout" || true
  echo "live-code build: symbol table: $(wc -l < "$nmout" | tr -d ' ') module Swift symbols; external $(grep -c ') external ' "$nmout"), private external $(grep -c 'private external' "$nmout")"
  sed -n 1,3p "$nmout"
  # The whole symbol table, not just the module's: stripped (no locals), or no Swift at all, or Swift
  # under module names the pattern misses.
  { nm -a "$bin" 2>/dev/null || true; } | python3 -I "$(dirname "${BASH_SOURCE[0]}")/why_unexported.py" symbols
  printf 'live-code build: symbol table load commands:'
  otool -l "$bin" 2>/dev/null | grep -A5 -E 'cmd LC_(SYMTAB|DYSYMTAB)$' | grep -E 'nsyms|nlocalsym|nextdefsym|nundefsym' | tr -s ' ' | tr '\n' ' '
  echo
  local log="$out/xcodebuild.log"
  [[ -f "$log" ]] || return 0
  echo "live-code build: the executable's link (its flags, paths cut):"
  grep -E '(clang|swiftc|ld)[^ ]* .*-o [^ ]*/cmux-next-exe( |$)' "$log" | tail -1 | tr ' ' '\n' \
    | grep -E '^-' | grep -vE '^-(L|F|I|iframework|isystem)' | sort | uniq -c | sort -rn | sed -n 1,60p | tr '\n' ' '
  echo
  grep -E '(clang|swiftc|ld)[^ ]* .*-o [^ ]*/cmux-next-exe( |$)' "$log" | tail -1 | grep -oE -- '-(exported_symbol|exported_symbols_list|unexported_symbol|no_exported_symbols|dead_strip|x|S|static|fvisibility)[^ ]*( [^ -][^ ]*)?' | sort | uniq -c
  # Every step that made or changed the executable or the app module (not the first ten Ld lines):
  # a Strip or a copy over it after the link explains a binary with no symbols at all.
  grep -E '^(Ld|Strip|CreateUniversalBinary|Libtool|Copy|Ditto|PrelinkedObject|GenerateDSYMFile) ' "$log" \
    | grep -E 'cmux-next-exe|CmuxNextApp[./ ]|CmuxNextApp$' | sed -n 1,40p
  echo "live-code build: Strip steps in the build: $(grep -cE '^Strip ' "$log" || true)"
  # The link's output against the binary read here: a link that wrote elsewhere leaves $bin a stale copy.
  local linked
  linked="$(grep -E '(clang|swiftc|ld)[^ ]* .*-o [^ ]*/cmux-next-exe( |$)' "$log" | tail -1 | grep -oE -- ' -o [^ ]+' | tail -1 | sed 's/^ -o //')"
  echo "live-code build: the link wrote ${linked:-(no -o)}; read here: $bin (written by this build: $([[ ! -f "$out/list.err" ]] && echo unknown || { [[ "$bin" -nt "$out/list.err" ]] && echo yes || echo "no, a stale copy"; }))"
  # Bitcode inputs make the link an LTO link, which internalizes a main executable's globals unless
  # -export_dynamic is on it (live_code_xcodebuild_args passes it). The file list comes as
  # `-filelist PATH[,DIR]` or inside an `@RESPONSE` file.
  grep -E '(clang|swiftc|ld)[^ ]* .*-o [^ ]*/cmux-next-exe( |$)' "$log" | tail -1 \
    | python3 -I "$(dirname "${BASH_SOURCE[0]}")/why_unexported.py" link-inputs
}

# dyld_info -fixups prints a bind's target as "<this-image>/NAME" in 4096 bytes, so a name longer
# than 4082 characters (a Swift initializer with many labeled arguments, say) is cut there, and the
# cut name matches no export. A missing name of that length that starts an exported name is that
# export, unless the symbol table (nm, which prints whole names) has a symbol of exactly that name: a
# name of 4082 characters fits uncut. OUT/missing-2.txt keeps the others, OUT/truncated-2.txt has these.
live_code_untruncate() { # BIN OUT
  python3 - "$1" "$2" <<'PY'
import os, subprocess, sys
bin, out = sys.argv[1], sys.argv[2]
cut = 4096 - len("<this-image>/") - 1
# Symbol tables can hold bytes that are not UTF-8; surrogateescape keeps them, so names compare exactly.
lines = lambda name: [line.rstrip("\n") for line in open(os.path.join(out, name), errors="surrogateescape")]
missing = lines("missing-2.txt")
long_exports = [name for name in lines("exports-2.txt") if len(name) > cut]
truncated = [name for name in missing if len(name) == cut and any(e.startswith(name) for e in long_exports)]
if truncated:
    whole = set(subprocess.run(["nm", "-j", bin], capture_output=True, text=True, errors="surrogateescape", check=True).stdout.split("\n"))
    truncated = [name for name in truncated if name not in whole]
with open(os.path.join(out, "missing-2.txt"), "w", errors="surrogateescape") as f:
    f.writelines(name + "\n" for name in missing if name not in truncated)
with open(os.path.join(out, "truncated-2.txt"), "w", errors="surrogateescape") as f:
    f.writelines(name + "\n" for name in truncated)
if truncated:
    print(f"live-code build: {len(truncated)} bind names cut at {cut} characters by dyld_info start an exported name; counted as exported", file=sys.stderr)
PY
}

live_code_check() { # BIN OUT
  local bin="$1" out="$2" failed=0
  xcrun dyld_info -exports "$bin" | live_code_ours > "$out/exports-2.txt" || true
  xcrun dyld_info -fixups "$bin" > "$out/fixups-2.txt" || true
  # Only bind lines need an export; dyld_info -fixups also names the target of a rebase.
  grep -E '[[:space:]]((weak|lazy)-)?bind[[:space:]]' "$out/fixups-2.txt" | live_code_ours > "$out/binds-2.txt" || true
  live_code_ours < "$out/fixups-2.txt" > "$out/named-2.txt" || true
  echo "live-code build: relinked: $(wc -l < "$out/binds-2.txt" | tr -d ' ') ${LIVE_CODE_MODULE_PREFIX:-CmuxNext} binds, $(wc -l < "$out/named-2.txt" | tr -d ' ') named by any fixup, $(wc -l < "$out/exports-2.txt" | tr -d ' ') exported" >&2
  comm -23 "$out/named-2.txt" "$out/exports-2.txt" | comm -23 - "$out/binds-2.txt" > "$out/unexported-rebases-2.txt"
  if [[ -s "$out/unexported-rebases-2.txt" ]]; then
    echo "live-code build: $(wc -l < "$out/unexported-rebases-2.txt" | tr -d ' ') unexported ${LIVE_CODE_MODULE_PREFIX:-CmuxNext} symbols are rebase targets only (no export needed); their fixups:" >&2
    grep -F -f <(sed -n 1,5p "$out/unexported-rebases-2.txt") "$out/fixups-2.txt" | head -n 10 >&2 || true
  fi
  comm -23 "$out/binds-2.txt" "$out/exports-2.txt" > "$out/missing-2.txt"
  live_code_untruncate "$bin" "$out"
  if [[ ! -s "$out/binds-2.txt" ]]; then
    # The interposable list makes the modules' calls bind through the app; none read means the bind
    # lines were not recognized, and the check would pass blind.
    echo "live-code build: no ${LIVE_CODE_MODULE_PREFIX:-CmuxNext} bind found in dyld_info -fixups (its format?); first lines:" >&2
    sed -n 1,5p "$out/fixups-2.txt" >&2
    failed=1
  elif [[ -s "$out/missing-2.txt" ]]; then
    echo "live-code build: the relinked app binds $(wc -l < "$out/missing-2.txt" | tr -d ' ') ${LIVE_CODE_MODULE_PREFIX:-CmuxNext} symbols it does not export; their fixups:" >&2
    grep -F -f <(sed -n 1,5p "$out/missing-2.txt") "$out/fixups-2.txt" | head -n 10 >&2 || true
    # Why: whether the first link listed it, and how the relinked symbol table has it.
    while read -r symbol; do
      address="$(nm -m "$bin" | grep -F -- " ${symbol}" | awk 'NR == 1 { print $1 }')"
      echo "live-code build: $symbol: in the first link's list: $(grep -cxF -- "$symbol" "$out/interposable.txt" || true); nm -m: $(nm -m "$bin" | grep -F -- " ${symbol}" | head -n 2 | tr -s ' ' | tr '\n' ';')" >&2
      # Other symbols at the same address: a fold (ld's deduplication) shows here.
      [[ -n "$address" ]] && echo "live-code build:   also at $address: $(nm -m "$bin" | awk -v a="$address" '$1 == a' | grep -vF -- " ${symbol}" | head -n 3 | tr -s ' ' | tr '\n' ';')" >&2
    done < <(sed -n 1,5p "$out/missing-2.txt")
    failed=1
  fi
  python3 - "$bin" "$out" <<'PY'
import json, os, sys
bin, out = sys.argv[1], sys.argv[2]
count = lambda name: sum(1 for _ in open(os.path.join(out, name)))
cost = {"binary_bytes": os.path.getsize(bin), "interposable_symbols": count("interposable.txt"),
        "fixup_symbols": count("binds-2.txt"), "unexported_fixup_symbols": count("missing-2.txt")}
json.dump(cost, open(os.path.join(out, "cost.json"), "w"), indent=2)
print("live-code build: cost " + json.dumps(cost), file=sys.stderr)
PY
  return "$failed"
}
