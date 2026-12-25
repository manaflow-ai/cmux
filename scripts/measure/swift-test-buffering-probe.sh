#!/usr/bin/env bash
# Throwaway: when does a test's "started" line leave `swift test` with its output on a pipe?
set -uo pipefail
[ -d "${CMUX_CI_XCODE_APP:-}" ] && export DEVELOPER_DIR="$CMUX_CI_XCODE_APP/Contents/Developer"
w=$(mktemp -d); mkdir -p "$w/Sources/P" "$w/Tests/PTests"; cd "$w"
printf '// swift-tools-version:6.0\nimport PackageDescription\nlet package = Package(name: "P", targets: [.target(name: "P"), .testTarget(name: "PTests", dependencies: ["P"])])\n' > Package.swift
echo 'public let p = 1' > Sources/P/P.swift
printf 'import Testing\n@Suite(.serialized) struct T {\n  @Test func quick() {}\n  @Test func slow() async throws { try await Task.sleep(for: .seconds(6)) }\n}\n' > Tests/PTests/T.swift
swift build --build-tests 2>&1 | tail -2
stamp() { python3 -uc 'import sys,time
t=time.time()
while True:
    b=sys.stdin.buffer.raw.read(65536)
    if not b: break
    s=b.decode("utf-8","replace")
    print(f"{time.time()-t:5.1f}s {len(b):5d} bytes; slow() started in it: {chr(34)+chr(34) if False else ("Test slow() started" in s)}")'; }
echo "== plain"; swift test --skip-build 2>&1 | stamp
echo "== NSUnbufferedIO=YES"; NSUnbufferedIO=YES swift test --skip-build 2>&1 | stamp
echo "== pty (script)"; script -q /dev/null swift test --skip-build 2>&1 < /dev/null | stamp
rm -rf "$w"
