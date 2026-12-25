"""One-off: are the names added to the CoreServices stub real? Link, dlsym, and header availability."""
import ctypes, pathlib, platform, re, subprocess, tempfile
here = pathlib.Path(__file__).parent
sdk = subprocess.run(["xcrun", "--show-sdk-path"], capture_output=True, text=True, check=True).stdout.strip()
print("RUNS ON macOS", platform.mac_ver()[0], "SDK", pathlib.Path(sdk).name, subprocess.run(["xcrun", "--show-sdk-version"], capture_output=True, text=True).stdout.strip())
tmp = pathlib.Path(tempfile.mkdtemp())
def undefined(names, target):
    (tmp / "r.s").write_text(".data\n.p2align 3\n" + "".join(f".quad {n}\n" for n in names) + ".text\n.globl _main\n_main:\n ret\n")
    p = subprocess.run(["xcrun", "clang", "-target", target, "-isysroot", sdk, str(tmp / "r.s"), "-framework", "CoreServices", "-o", str(tmp / "r")], capture_output=True, text=True)
    return p.returncode, set(re.findall(r'"(_[A-Za-z0-9_$]+)", referenced from', p.stderr)), p.stderr
lib = ctypes.CDLL("/System/Library/Frameworks/CoreServices.framework/CoreServices")
def absent(names):
    out = []
    for n in names:
        try: ctypes.c_char.in_dll(lib, n[1:])
        except ValueError: out.append(n)
    return out
for label in ("added", "old"):
    names = (here / f"{label}.txt").read_text().split()
    for target in ("arm64-apple-macos14.0", "x86_64-apple-macos14.0"):
        code, gone, err = undefined(names, target)
        rest = [n for n in names if n not in gone]
        again, still, err2 = undefined(rest, target)
        print(f"LINK {label} {target}: {len(names)} names, not exported {len(gone)}, the rest links: {again == 0} {err2[-300:] if again else ''}")
        print("  MISSING", " ".join(sorted(gone)))
    a = absent(names)
    print(f"DLSYM {label}: not in the running system {len(a)}: {' '.join(a)}")
    head = "#include <CoreServices/CoreServices.h>\n"
    src = head + "void use(const void *);\nvoid all(void) {\n" + "".join(f"use((const void *)&{n[1:]});\n" for n in names) + "}\n"
    (tmp / "a.c").write_text(src)
    for minimum in ("14.0", "11.0"):
        p = subprocess.run(["xcrun", "clang", "-fsyntax-only", "-target", f"arm64-apple-macos{minimum}", "-isysroot", sdk, "-ferror-limit=0", "-Wunguarded-availability", "-Wno-deprecated-declarations", str(tmp / "a.c")], capture_output=True, text=True)
        late = sorted(set(re.findall(r"'(\w+)' is only available on macOS ([\d.]+)", p.stderr)))
        unknown = sorted(set(re.findall(r"use of undeclared identifier '(\w+)'", p.stderr)))
        unavailable = sorted(set(re.findall(r"'(\w+)' is unavailable", p.stderr)))
        print(f"HEADERS {label} macOS {minimum}: newer than it {late}; not in the headers {unknown}; unavailable {unavailable}")
