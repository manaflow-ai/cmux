"""What one debug_link build re-ran, by module: the cascade a one-line edit sets off.

  cascade.py tasks XCODEBUILD_LOG        task counts per kind and target, from xcodebuild's own log lines
                                         ("SwiftCompile normal arm64 ... (in target 'X' from project 'Y')")
  cascade.py times XCACTIVITYLOG [TOP]   seconds per module of SwiftCompile and SwiftEmitModule tasks, from the
                                         build's activity log (Xcode's SLF format: each task's start and stop)

Both print lines that start "debug_link " so dev-loop-ceiling.sh copies them into the step log. Leo, 2026-12-15:
"there's also fundies we can do wrt speed itself!".
"""
import collections
import gzip
import re
import struct
import sys

TASK = re.compile(r"^(SwiftCompile|SwiftEmitModule|SwiftDriver|CompileC|Ld|SwiftMergeGeneratedHeaders|"
                  r"CompileAssetCatalog|ProcessInfoPlistFile|CodeSign|PhaseScriptExecution)\b.*"
                  r"\(in target '([^']+)' from project '([^']+)'\)", re.M)


def tasks(xlog):
    text = open(xlog, errors="replace").read()
    per = collections.Counter()
    for kind, target, _project in TASK.findall(text):
        per[(kind, target)] += 1
    kinds = collections.Counter()
    targets = collections.defaultdict(set)
    for (kind, target), c in per.items():
        kinds[kind] += c
        targets[kind].add(target)
    summary = ", ".join("%s %d tasks in %d targets" % (k, kinds[k], len(targets[k])) for k in sorted(kinds))
    print("debug_link   cascade: " + (summary or "no tasks found"))
    swift = sorted(targets.get("SwiftCompile", set()) | targets.get("SwiftEmitModule", set()))
    if swift:
        print("debug_link   swift targets rebuilt (%d): %s" % (len(swift), " ".join(swift)))
    return 0


HEXCHARS = b"0123456789abcdef"


def slf(data):
    """Tokens of an SLF0 stream: (kind, value). Strings are bytes."""
    if data[:4] != b"SLF0":
        raise ValueError("not SLF0")
    i, n = 4, len(data)
    while i < n:
        j = i
        while j < n and data[j] in HEXCHARS:
            j += 1
        if j >= n:
            return
        c, num = data[j], data[i:j]
        if c == ord("#"):
            yield "int", int(num or b"0"); i = j + 1
        elif c == ord("^"):
            raw = bytes.fromhex(num.decode())
            yield "dbl", struct.unpack("<d", raw.ljust(8, b"\0")[:8])[0]; i = j + 1
        elif c == ord("-"):
            yield "null", None; i = j + 1
        elif c == ord("%"):
            ln = int(num); yield "class", data[j + 1:j + 1 + ln].decode(errors="replace"); i = j + 1 + ln
        elif c == ord("@"):
            yield "inst", int(num); i = j + 1
        elif c == ord("("):
            yield "arr", int(num); i = j + 1
        elif c == ord('"'):
            ln = int(num)
            end = j + 1 + ln
            if end < n and data[end] not in HEXCHARS and data[end] != ord("-"):
                # Length counted in characters, not bytes: walk UTF-8 lead bytes.
                k, seen = j + 1, 0
                while k < n and seen < ln:
                    b = data[k]
                    k += 1 if b < 0x80 else 2 if b >> 5 == 6 else 3 if b >> 4 == 14 else 4
                    seen += 1
                end = k
            yield "str", data[j + 1:end]; i = end
        else:
            raise ValueError("bad SLF token %r at %d" % (chr(c), j))


MODULE = re.compile(rb"/Sources/([^/ ]+)/")


def times(path, top=10):
    data = gzip.open(path).read()
    classes = []
    toks = slf(data)
    per = collections.defaultdict(float)
    count = collections.Counter()
    sections = 0
    pending = None
    window = []
    for kind, val in toks:
        if kind == "class":
            classes.append(val)
            name = val
        elif kind == "inst":
            name = classes[val - 1] if 0 < val <= len(classes) else ""
        else:
            if pending is not None:
                window.append((kind, val))
                if len(window) == 6:
                    kinds = [k for k, _ in window]
                    if kinds == ["int", "str", "str", "str", "dbl", "dbl"]:
                        sig, t0, t1 = window[3][1], window[4][1], window[5][1]
                        sections += 1
                        word = sig.split(b" ", 1)[0]
                        if word in (b"SwiftCompile", b"SwiftEmitModule", b"SwiftDriver"):
                            m = MODULE.search(sig)
                            mod = m.group(1).decode() if m else "?"
                            per[(word.decode(), mod)] += max(0.0, t1 - t0)
                            count[(word.decode(), mod)] += 1
                    pending, window = None, []
            continue
        if "ActivityLogSection" in name:
            pending, window = name, []
    by_mod = collections.defaultdict(float)
    for (word, mod), s in per.items():
        if word in ("SwiftCompile", "SwiftEmitModule"):
            by_mod[mod] += s
    total = sum(by_mod.values())
    print("debug_link   activity: %d sections; swift task seconds (summed, parallel) %.1f in %d modules" %
          (sections, total, len(by_mod)))
    for mod, s in sorted(by_mod.items(), key=lambda kv: -kv[1])[:top]:
        print("debug_link     %-40s %7.1f s  compile %d tasks %.1f s, emit-module %.1f s" % (
            mod, s, count[("SwiftCompile", mod)], per[("SwiftCompile", mod)], per[("SwiftEmitModule", mod)]))
    return 0


def main():
    if len(sys.argv) >= 3 and sys.argv[1] == "tasks":
        return tasks(sys.argv[2])
    if len(sys.argv) >= 3 and sys.argv[1] == "times":
        return times(sys.argv[2], int(sys.argv[3]) if len(sys.argv) > 3 else 10)
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == "__main__":
    try:
        sys.exit(main())
    except Exception as e:  # a measurement aid: never fail the build round over it
        print("debug_link   cascade: %s failed: %s" % (" ".join(sys.argv[1:2]), e))
        sys.exit(0)
