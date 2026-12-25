import { createHash } from "node:crypto";
import { describe, expect } from "bun:test";
import { concurrentTest as test } from "./helpers/concurrent-test";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import { runChild } from "./helpers/run-child";

const script = readFileSync(path.join(import.meta.dirname, "../scripts/cloud-vm/cmux-tui-upgrade.sh"), "utf8");
const entry = script.indexOf("\nif id -u cmux");
if (entry < 0) throw new Error("upgrade script entry point was not found");
const functions = script.slice(0, entry);

describe("Cloud daemon upgrade recovery", () => {
  test.each(["install", "pin", "health", "hosts", "helper-syntax", "helper-install", "helper-ensure"])("%s failure restores both binary and helper", async (failure) => {
    const root = mkdtempSync(path.join(tmpdir(), "cmux-upgrade-"));
    try {
      const run = path.join(root, "run");
      mkdirSync(run);
      const binary = path.join(run, "cmux-tui");
      const helper = path.join(run, "state-mount");
      writeFileSync(binary, "previous binary\n");
      writeFileSync(helper, "previous helper\n");
      writeFileSync(path.join(run, "cmux-tui-state-mount.prev"), "previous helper\n");
      if (failure.startsWith("helper-")) {
        writeFileSync(path.join(run, "state-mount.sh"), failure === "helper-syntax" ? "if\n" : `#!/bin/sh\nexit ${failure === "helper-ensure" ? 1 : 0}\n`);
      }
      writeFileSync(path.join(run, "install.cmd"), `printf 'target binary\\n' > "$FIXTURE_BIN"\nprintf 'target helper\\n' > "$FIXTURE_HELPER"\n${failure === "install" ? 'printf "bad binary\\n" > "$FIXTURE_BIN"\nexit 1' : failure === "pin" ? 'printf "bad binary\\n" > "$FIXTURE_BIN"' : ":"}\n`);
      const fixture = `flock() { return 0; }
${functions}
BIN="$RUN/cmux-tui"
H="$RUN"
STATE_MOUNT="$RUN/state-mount"
STATE_MOUNT_UPDATED=${failure.startsWith("helper-") ? 0 : 1}
sha256sum() { shasum -a 256 "$1"; }
install() { ${failure === "helper-install" ? '[ "$3" = "$RUN/state-mount.sh" ] && return 1;' : ""} cp "$3" "$4" && chmod 755 "$4"; }
daemon_pid() { echo 77; }
stop_child() { :; }
host_pids() { ${failure === "hosts" ? "echo 88" : ":"}; }
kill() { return 1; }
wait_serving() { [ "$1" = "$OLD_SHA" ] && echo 99; ${failure === "hosts" ? '[ "$1" = "$TARGET_SHA" ] && echo 77;' : ""} [ "$1" = "$OLD_SHA" ]${failure === "hosts" ? ' || [ "$1" = "$TARGET_SHA" ]' : ""}; }
canary_crash_loop
`;
      const result = await runChild("/bin/sh", ["-c", fixture, "fixture", createHash("sha256").update("target binary\n").digest("hex"), "target-commit", run], {
        timeout: 15000,
        env: { ...process.env, FIXTURE_BIN: binary, FIXTURE_HELPER: helper },
      });
      expect(result.status).toBe(0);
      expect(readFileSync(binary, "utf8")).toBe("previous binary\n");
      expect(readFileSync(helper, "utf8")).toBe("previous helper\n");
      expect(readFileSync(path.join(run, "result"), "utf8")).toContain("ROLLBACK");
    } finally {
      rmSync(root, { recursive: true, force: true });
    }
  }, 20000);

  test.each(["absent", "unsupported", "trusted", "client-grant"])("cloud auth gate handles a %s supervisor", async (mode) => {
    const root = mkdtempSync(path.join(tmpdir(), "cmux-upgrade-gate-"));
    const run = path.join(root, "run");
    mkdirSync(run);
    try {
      const gateStart = script.indexOf("# A crash-looping daemon is between restarts");
      const gateEnd = script.indexOf('if [ "$(exe_sha "$D")"', gateStart);
      expect(gateStart).toBeGreaterThanOrEqual(0);
      expect(gateEnd).toBeGreaterThan(gateStart);
      const fixture = `flock() { return 0; }
${functions}
      daemon_pid() { ${mode === "absent" ? ":" : "echo 77"}; }
      sleep() { :; }
      pgrep() { ${mode === "absent" ? "return 1" : "return 0"}; }
      daemon_has_supported_cloud_entry() { ${mode === "trusted" || mode === "client-grant" ? ":" : "return 1"}; }
      canary_crash_loop() { finish "OK fixture-canary"; }
${script.slice(gateStart, gateEnd)}
[ "${mode}" = trusted ] || [ "${mode}" = client-grant ] && canary_crash_loop
`;
      const result = await runChild("/bin/sh", ["-c", fixture, "fixture", "target-sha", "target-commit", run], { timeout: 5000 });
      expect(result.status).toBe(0);
      expect(readFileSync(path.join(run, "result"), "utf8").trim()).toBe(
        mode === "absent" ? "SKIP no-daemon" : mode === "unsupported" ? "SKIP unsupported-cloud-auth" : "OK fixture-canary",
      );
    } finally {
      rmSync(root, { recursive: true, force: true });
    }
  }, 20000);

});

// A pid the kernel reuses after a terminal host or the daemon exits must never pass for it: the
// host check compares start times, and stop_child signals only a process that is still the daemon.
// Real processes under /proc and pidfd: Linux only.
const describeOnLinux = process.platform === "linux" ? describe : describe.skip;
describeOnLinux("Cloud daemon upgrade and reused pids", () => {
  const sleeper = (args: string) => `python3 -c 'import time; time.sleep(30)' ${args} & `;
  async function runFixture(body: string): Promise<string> {
    const root = mkdtempSync(path.join(tmpdir(), "cmux-upgrade-pids-"));
    const run = path.join(root, "run");
    mkdirSync(run);
    try {
      const fixture = `flock() { return 0; }\n${functions}\n${body}`;
      const result = await runChild("/bin/sh", ["-c", fixture, "fixture", "target-sha", "target-commit", run], { timeout: 15000 });
      expect(result.status).toBe(0);
      return result.stdout;
    } finally {
      rmSync(root, { recursive: true, force: true });
    }
  }

  test("a host whose pid now belongs to another process is not counted as surviving", async () => {
    const out = await runFixture(`${sleeper("")}host=$!
s=$(proc_start "$host")
host_alive "$host:$s" && echo same-process-alive
host_alive "$host:$((s + 1))" || echo reused-pid-lost
LOST=""; for p in "$host:$((s + 1))"; do host_alive "$p" || LOST="$LOST \${p%%:*}"; done; echo "lost=[\${LOST# }]"
kill "$host"
`);
    expect(out).toContain("same-process-alive");
    expect(out).toContain("reused-pid-lost");
    expect(out).toMatch(/lost=\[\d+\]/);
  }, 20000);

  test("stop_child signals only the daemon, never a process that took its pid", async () => {
    const out = await runFixture(`${sleeper("")}other=$!
${sleeper("server start --session cloud")}daemon=$!
stop_child "$other"; kill -0 "$other" 2>/dev/null && echo other-untouched
stop_child "$daemon"; wait "$daemon" 2>/dev/null; kill -0 "$daemon" 2>/dev/null || echo daemon-stopped
kill "$other" 2>/dev/null || true
`);
    expect(out).toContain("other-untouched");
    expect(out).toContain("daemon-stopped");
  }, 20000);
});

describe("Cloud daemon upgrade from the app", () => {
  // The app's automatic update writes the commit it judged older to <run-dir>/expect-build; a
  // binary updated since (maybe to a newer build), or one that names no commit, is left alone
  // under the lock before anything changes, and the run holds the in-place updater's lock
  // (apply.rs) too. Without the file (the fleet runner) neither applies.
  test.each(["absent", "same", "changed", "no-commit", "in-place-busy"])("expect-build %s", async (mode) => {
    const root = mkdtempSync(path.join(tmpdir(), "cmux-upgrade-expect-"));
    const run = path.join(root, "run");
    mkdirSync(run);
    try {
      const seen = "1".repeat(40);
      const now = mode === "changed" ? "2".repeat(40) : seen;
      writeFileSync(
        path.join(run, "cmux-tui"),
        mode === "no-commit" ? "#!/bin/sh\necho 'cmux 1.0.0'\n" : `#!/bin/sh\necho 'cmux 1.0.0 (${now}; ghostty ${"9".repeat(40)})'\n`,
        { mode: 0o755 },
      );
      if (mode !== "absent") writeFileSync(path.join(run, "expect-build"), `${seen}\n`);
      const guards = script.split("\n").filter((line) => line.startsWith("hold_inplace_lock ||") || line.startsWith("still_expected ||"));
      expect(guards.length).toBe(2);
      const fixture = `flock() { ${mode === "in-place-busy" ? '[ "$2" = 8 ] && return 1; return 0' : "return 0"}; }
${functions}
sudo() { while [ "$1" != env ]; do shift; done; "$@"; }
chown() { :; }
H="$RUN"
BIN="$RUN/cmux-tui"
${guards.join("\n")}
finish "OK passed"
`;
      const result = await runChild("/bin/sh", ["-c", fixture, "fixture", "target-sha", "target-commit", run], { timeout: 5000 });
      expect(result.status).toBe(0);
      const expected = {
        absent: "OK passed",
        same: "OK passed",
        changed: `SKIP changed binary=${"2".repeat(40)} expected=${seen}`,
        "no-commit": `SKIP changed binary= expected=${seen}`,
        "in-place-busy": "SKIP busy an in-place update of this machine is running",
      }[mode];
      expect(readFileSync(path.join(run, "result"), "utf8").trim()).toBe(expected);
      // The in-place updater's lock file exists only for an app run that expects a build.
      expect(existsSync(path.join(run, ".cmux-tui.update.lock"))).toBe(mode !== "absent");
    } finally {
      rmSync(root, { recursive: true, force: true });
    }
  }, 20000);

  test("the app's copy of the guest script is this script", () => {
    const appCopy = readFileSync(
      path.join(import.meta.dirname, "../../Packages/macOS/CmuxNext/Sources/CmuxNextApp/Resources/cmux-tui-upgrade.sh"),
      "utf8",
    );
    expect(appCopy).toBe(script);
  });
});

describe("Cloud daemon upgrade on a machine already running the target", () => {
  // A binary-only update (the app's machine update) leaves the image's guest
  // adapter; the fleet run still installs this build's integration, which its
  // install.cmd carries, even though the binary already matches.
  test("runs the install so the guest integration lands", async () => {
    const root = mkdtempSync(path.join(tmpdir(), "cmux-upgrade-current-"));
    const run = path.join(root, "run");
    mkdirSync(run);
    try {
      const start = script.indexOf('if [ "$(exe_sha "$D")" = "$TARGET_SHA" ]; then');
      const end = script.indexOf("FREE=$(df", start);
      expect(start).toBeGreaterThanOrEqual(0);
      expect(end).toBeGreaterThan(start);
      writeFileSync(path.join(run, "install.cmd"), `printf 'integration\\n' > '${path.join(run, "installed")}'\n`);
      const fixture = `flock() { return 0; }
${functions}
D=77
exe_sha() { echo "$TARGET_SHA"; }
bin_sha() { echo "$TARGET_SHA"; }
install_state_mount() { :; }
${script.slice(start, end)}
`;
      const result = await runChild("/bin/sh", ["-c", fixture, "fixture", "target-sha", "target-commit", run], { timeout: 5000 });
      expect(result.status).toBe(0);
      expect(readFileSync(path.join(run, "result"), "utf8").trim()).toBe("OK already-current daemon=77");
      expect(existsSync(path.join(run, "installed"))).toBe(true);
    } finally {
      rmSync(root, { recursive: true, force: true });
    }
  });
});
