#!/usr/bin/env python3
"""One-file UI edit rebuild timing (scripts/measure/ui-edit-rebuild.sh), per UI area of cmux NEXT.

Leo, 2026-12-08: "what even causes us to need to rebuild the whole app JUST for swift/its ui anyways. shouldn't
there be ways to just... not?" This measures what one Swift edit in each UI area costs an incremental Debug build
of the app's Swift (the CmuxNextAppExecutable wrapper of scripts/measure/nightly-cas-identity.sh: App/main.swift
over the CmuxNextApp product; no web bundles, Rust or signing), so a module split can show what it saves.

  1. A warm-up build in one kept DerivedData (cold unless the step kept .build/ui-edit-rebuild), then a no-op build.
  2. Per area, three edits to the area's file, each followed by a build, each kept for the next (so every build
     times only its own edit):
       comment : a comment line appended (the file recompiles, its interface does not change: a body edit's cost)
       private : a new private top-level func (the file's own declarations change: other files of the module
                 that could see the name are rechecked)
       public  : a new public top-level func (the module's interface changes: dependent modules are rechecked)
  Each row has the wall seconds, xcodebuild's timing summary (task CPU time per kind), and the Swift files compiled
  per target (from the build log's SwiftCompile lines).

The edits are taken back with git checkout when the run ends; a run refuses to start on a file with local changes.
The log prints UI-EDIT-REBUILD-ROW {json} per build and UI-EDIT-REBUILD {json} at the end; report.json in --out.
"""
import argparse, json, os, re, shutil, signal, subprocess, sys, time
sys.path.append(os.path.join(os.path.dirname(os.path.abspath(__file__)), '../cmux-next'))
try:
    from safe_log import safe_print  # noqa: E402  (a line in a cleanup path never skips the kill)
except ImportError:  # a copy of this script outside scripts/: the same helper (scripts/cmux-next/safe_log.py)
    def safe_print(*args, **kwargs):
        try:
            print(*args, **kwargs)
        except (BrokenPipeError, OSError, ValueError):
            pass

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "../.."))
PKG = "Packages/macOS/CmuxNext/Sources"
# area -> one view-side file the area's edits go to (the same file before and after a split: a move keeps the
# area's name here and changes the path).
AREAS = {
    "app-home": f"{PKG}/CmuxNextApp/Home/HomeHostView.swift",
    "new-tab": f"{PKG}/CmuxNextApp/NewTab/NewTabSubmit.swift",
    "toolbar-app": f"{PKG}/CmuxNextApp/PaneToolbar.swift",
    "toolbar-tabs": f"{PKG}/CmuxNextTabs/PaneToolbarView.swift",
    "sidebar": f"{PKG}/CmuxNextSidebar/Views/DisclosureChevronView.swift",
    "chat": f"{PKG}/CmuxNextAgentPane/AgentPaneActAsMeCard.swift",
    "composer": f"{PKG}/CmuxNextAgentPane/AgentComposerControl.swift",
    "settings-window": f"{PKG}/CmuxNextSettingsWindow/DebugSettings/DebugSettingsRootView.swift",
    "settings-model": f"{PKG}/CmuxNextSettings/ToolbarButtonStyleSetting.swift",
    "design": f"{PKG}/CmuxNextDesign/ToolbarButtonStyle.swift",
}
KINDS = ("comment", "private", "public")
TIMING = re.compile(r"^(?P<kind>[A-Za-z][\w ]*?) \((?P<tasks>\d+) tasks?\) \| (?P<seconds>[\d.]+) seconds?$", re.M)
TARGET = re.compile(r"\(in target '([^']+)'")
SWIFT_PATH = re.compile(r"(/[^\s]+?\.swift)\b")
STOP = False


def on_signal(signum, _frame):
    raise SystemExit(f"ui-edit-rebuild: ended by signal {signum}")


def git(*args, check=True):
    return subprocess.run(["git", *args], cwd=ROOT, capture_output=True, text=True, check=check).stdout


def wrapper(work):
    """The CmuxNextAppExecutable package over this checkout (nightly-cas-identity.sh at())."""
    exe = os.path.join(work, "app-exe")
    os.makedirs(os.path.join(exe, "Sources/cmux-next-exe"), exist_ok=True)
    shutil.copy(os.path.join(ROOT, "App/main.swift"), os.path.join(exe, "Sources/cmux-next-exe/main.swift"))
    extra = ""
    if '"-objc_stubs_small",' in open(os.path.join(ROOT, "cmux.xcodeproj/project.pbxproj")).read():
        extra = ' "-Xlinker", "-objc_stubs_small",'
    open(os.path.join(exe, "Package.swift"), "w").write(f"""// swift-tools-version: 6.2
import PackageDescription
let package = Package(
    name: "CmuxNextAppExecutable",
    platforms: [.macOS("14.0")],
    products: [.executable(name: "cmux-next-exe", targets: ["cmux-next-exe"])],
    dependencies: [.package(path: "{ROOT}/Packages/macOS/CmuxNext")],
    targets: [
        .executableTarget(
            name: "cmux-next-exe",
            dependencies: [.product(name: "CmuxNextApp", package: "CmuxNext")],
            path: "Sources/cmux-next-exe",
            linkerSettings: [.unsafeFlags([
                "-lc++", "-framework", "Metal", "-framework", "QuartzCore", "-framework", "IOSurface",
                "-framework", "UniformTypeIdentifiers", "-framework", "Carbon",{extra}
            ])]
        ),
    ]
)
""")
    pkg = json.load(open(os.path.join(ROOT, "Packages/macOS/CmuxNext/Package.resolved")))
    proj_path = os.path.join(ROOT, "cmux.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved")
    merged = {p["identity"]: p for p in pkg["pins"]}
    if os.path.exists(proj_path):
        merged.update({p["identity"]: p for p in json.load(open(proj_path))["pins"]})
    pkg["pins"] = sorted(merged.values(), key=lambda p: p["identity"])
    pkg.pop("originHash", None)
    with open(os.path.join(exe, "Package.resolved"), "w") as f:
        json.dump(pkg, f, indent=2, sort_keys=True)
        f.write("\n")
    return exe


def scheme_of(exe, work):
    out = subprocess.run(["xcodebuild", "-list", "-json", "-clonedSourcePackagesDirPath", os.path.join(work, "spm")],
                         cwd=exe, capture_output=True, text=True)
    schemes = (json.loads(out.stdout or "{}").get("workspace") or {}).get("schemes") or []
    for name in ("cmux-next-exe", "CmuxNextAppExecutable-Package", "CmuxNextAppExecutable"):
        if name in schemes:
            return name
    raise SystemExit(f"ui-edit-rebuild: no scheme in {schemes}: {out.stderr[-2000:]}")


def build(exe, work, scheme, label):
    log_path = os.path.join(work, "logs", f"{label}.log")
    cmd = ["xcodebuild", "-scheme", scheme, "-configuration", "Debug", "-destination", "generic/platform=macOS",
           "-derivedDataPath", os.path.join(work, "dd"), "-clonedSourcePackagesDirPath", os.path.join(work, "spm"),
           "-skipPackagePluginValidation", "-skipMacroValidation", "-showBuildTimingSummary",
           "ARCHS=arm64", "ONLY_ACTIVE_ARCH=YES", "COMPILER_INDEX_STORE_ENABLE=NO", "CODE_SIGNING_ALLOWED=NO",
           "OTHER_SWIFT_FLAGS=$(inherited) -DCMUX_NO_PASSWORD_IMPORT -DCMUX_NO_BROWSER_DATA_IMPORT", "build"]
    start = time.monotonic()
    with open(log_path, "w") as log:
        proc = subprocess.Popen(cmd, cwd=exe, stdout=log, stderr=subprocess.STDOUT, start_new_session=True)
        try:
            rc = proc.wait()
        except BaseException:
            os.killpg(proc.pid, signal.SIGTERM)
            proc.wait()
            raise
    seconds = round(time.monotonic() - start, 1)
    text = open(log_path, errors="replace").read()
    if rc != 0:
        safe_print("\n".join(l for l in text.splitlines() if "error:" in l)[:4000], file=sys.stderr)
        raise SystemExit(f"ui-edit-rebuild: build {label} failed (exit {rc}) after {seconds} s; log {log_path}")
    timing = {}
    summary = text.rsplit("Build Timing Summary", 1)[-1] if "Build Timing Summary" in text else ""
    for m in TIMING.finditer(summary):
        timing[m["kind"]] = {"tasks": int(m["tasks"]), "seconds": float(m["seconds"])}
    files, planned = {}, set()
    for line in text.splitlines():
        t = TARGET.search(line)
        if not t:
            continue
        if line.startswith("SwiftCompile normal"):
            files.setdefault(t[1], set()).update(SWIFT_PATH.findall(line.split(" (in target")[0]))
        elif line.startswith("SwiftDriver ") and "Compilation requirements" not in line:
            planned.add(t[1])
    compiled = {k: len(v) for k, v in sorted(files.items(), key=lambda kv: -len(kv[1]))}
    return {"wall_s": seconds, "swift_files_compiled": sum(compiled.values()), "per_target": compiled,
            "driver_targets": len(planned), "timing": timing}


def edit(path, area, kind):
    name = re.sub(r"\W", "_", area)
    line = {"comment": f"// ui-edit-rebuild {area} comment",
            "private": f"private func uiEditProbe_{name}_private() -> Int {{ 1 }}",
            "public": f"public func uiEditProbe_{name}_public() -> Int {{ 2 }}"}[kind]
    with open(os.path.join(ROOT, path), "a") as f:
        f.write("\n" + line + "\n")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", required=True)
    ap.add_argument("--areas", default=",".join(AREAS), help="comma-separated, of: " + ", ".join(AREAS))
    ap.add_argument("--file", action="append", default=[], help="AREA=PATH: this area's file (after a move)")
    ap.add_argument("--kinds", default=",".join(KINDS))
    opts = ap.parse_args()
    for sig in (signal.SIGTERM, signal.SIGHUP):
        signal.signal(sig, on_signal)
    areas = dict(AREAS)
    for spec in opts.file:
        a, _, p = spec.partition("=")
        areas[a] = p
    chosen = [a for a in opts.areas.split(",") if a]
    kinds = [k for k in opts.kinds.split(",") if k]
    missing = [f"{a}: {areas.get(a)}" for a in chosen if not areas.get(a) or not os.path.exists(os.path.join(ROOT, areas[a]))]
    if missing:
        raise SystemExit("ui-edit-rebuild: no such area file: " + "; ".join(missing))
    paths = sorted({areas[a] for a in chosen})
    dirty = git("status", "--porcelain", "--", *paths).strip()
    if dirty:
        raise SystemExit(f"ui-edit-rebuild: local changes in the files it edits ({dirty}); the run takes its edits back with git checkout")
    work = os.path.join(ROOT, ".build/ui-edit-rebuild")
    os.makedirs(os.path.join(work, "logs"), exist_ok=True)
    os.makedirs(opts.out, exist_ok=True)
    exe = wrapper(work)
    scheme = scheme_of(exe, work)
    rows = []

    def record(row):
        rows.append(row)
        print("UI-EDIT-REBUILD-ROW " + json.dumps(row), flush=True)

    try:
        record({"area": None, "kind": "warmup", **build(exe, work, scheme, "warmup")})
        record({"area": None, "kind": "noop", **build(exe, work, scheme, "noop")})
        for area in chosen:
            for kind in kinds:
                edit(areas[area], area, kind)
                record({"area": area, "file": areas[area], "kind": kind,
                        **build(exe, work, scheme, f"{area}-{kind}")})
    finally:
        git("checkout", "--", *paths, check=False)
    table = {f"{r['area']}/{r['kind']}" if r["area"] else r["kind"]: [r["wall_s"], r["swift_files_compiled"]] for r in rows}
    report = {"sha": git("rev-parse", "HEAD").strip(), "host": os.uname().nodename,
              "cores": os.cpu_count(), "load": os.getloadavg(), "rows": rows, "wall_s_and_files": table}
    json.dump(report, open(os.path.join(opts.out, "report.json"), "w"), indent=2)
    print("UI-EDIT-REBUILD " + json.dumps({"sha": report["sha"], "host": report["host"], "wall_s_and_files": table}),
          flush=True)


if __name__ == "__main__":
    main()
