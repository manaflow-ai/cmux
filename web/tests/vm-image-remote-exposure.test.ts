import { describe, expect, test } from "bun:test";
import { CLOUD_SESSION_BOOTSTRAP_ENV, hostBuildCheckCommand, hostConfig } from "../scripts/cmux-vm-image/host-agent";
import { REMOTE_EXPOSURE_PROBE, remoteExposureProblems } from "../scripts/cmux-vm-image/remote-exposure";

// `REMOTE_EXPOSURE_PROBE` as root on a live cmux Cloud machine baked before this check
// (Cloud Machine 3, 2026-11-29): trusted-carrier entry, acpmux's Noise listener beside it.
const TRUSTED_MACHINE = `--- listen
LISTEN 0      4096      127.0.0.54:53    0.0.0.0:* users:(("systemd-resolve",pid=1370,fd=16))
LISTEN 0      4096   127.0.0.53%lo:53    0.0.0.0:* users:(("systemd-resolve",pid=1370,fd=14))
LISTEN 0      128        127.0.0.1:47380 0.0.0.0:* users:(("cmux",pid=36591,fd=9))
LISTEN 0      128        127.0.0.1:49368 0.0.0.0:* users:(("acpmux",pid=36535,fd=29))
LISTEN 0      128        127.0.0.1:22    0.0.0.0:* users:(("sshd",pid=23447,fd=4))
LISTEN 0      128        127.0.0.1:47811 0.0.0.0:* users:(("acpmux",pid=36535,fd=44),("acpmux",pid=36535,fd=20))
LISTEN 0      256                *:34171       *:* users:(("acpmux",pid=36535,fd=36))
LISTEN 0      128                *:1337        *:* users:(("cmux-tui",pid=36596,fd=76))
LISTEN 0      128            [::1]:22       [::]:* users:(("sshd",pid=23447,fd=3))
--- host.json
{
  "remoteWs": {
    "bind": "[::]:1337",
    "carrier": "freestyle-edge"
  }
}
--- session-hosts
36596 trusted-flag=1 trusted-env=0
--- end
`;

const ENROLLED_MACHINE = TRUSTED_MACHINE
  .replace('"carrier": "freestyle-edge"', '"carrier": "freestyle-edge-grant"')
  .replace("trusted-flag=1", "trusted-flag=0");

describe("cmux Cloud machine remote exposure", () => {
  test("the image bakes the enrolled edge entry whatever the rollout variable says", () => {
    const previous = process.env.CMUX_CLOUD_REQUIRE_CLIENT_GRANT;
    try {
      for (const value of [undefined, "0", "1", "false"]) {
        if (value === undefined) delete process.env.CMUX_CLOUD_REQUIRE_CLIENT_GRANT;
        else process.env.CMUX_CLOUD_REQUIRE_CLIENT_GRANT = value;
        expect(JSON.parse(hostConfig())).toEqual({ remoteWs: { bind: "[::]:1337", carrier: "freestyle-edge-grant" } });
      }
    } finally {
      if (previous === undefined) delete process.env.CMUX_CLOUD_REQUIRE_CLIENT_GRANT;
      else process.env.CMUX_CLOUD_REQUIRE_CLIENT_GRANT = previous;
    }
  });

  test("a machine whose 1337 trusts the network fails, naming the file and the flag", () => {
    expect(remoteExposureProblems(TRUSTED_MACHINE)).toEqual([
      '/etc/cmux/host.json carrier is "freestyle-edge", want "freestyle-edge-grant" (trusted carrier grants any private peer full authority)',
      "session host 36596 runs with --remote-ws-trusted-carrier",
    ]);
  });

  test("the enrolled entry and acpmux's Noise listener pass", () => {
    expect(remoteExposureProblems(ENROLLED_MACHINE)).toEqual([]);
  });

  test("any other listener off loopback fails, wildcard or private address", () => {
    const vnc = ENROLLED_MACHINE.replace("--- host.json", 'LISTEN 0 100 [::]:6901 [::]:* users:(("websockify",pid=9,fd=3))\nLISTEN 0 5 10.248.192.56:8080 0.0.0.0:* users:(("python3",pid=10,fd=3))\n--- host.json');
    expect(remoteExposureProblems(vnc)).toEqual([
      "port 6901 listens off loopback on [::]:6901 (websockify)",
      "port 8080 listens off loopback on 10.248.192.56:8080 (python3)",
    ]);
    const sshd = ENROLLED_MACHINE.replace("127.0.0.1:22 ", "0.0.0.0:22 ");
    expect(remoteExposureProblems(sshd)).toEqual(["port 22 listens off loopback on 0.0.0.0:22 (sshd)"]);
    // 1337 held by anything but the session host is not the enrolled entry.
    const squatter = ENROLLED_MACHINE.replace('*:1337        *:* users:(("cmux-tui"', '*:1337        *:* users:(("nc"');
    expect(remoteExposureProblems(squatter)).toContain("port 1337 listens off loopback on *:1337 (nc)");
  });

  test("acpmux passes on one off-loopback port only: a second is another, unchecked listener", () => {
    const second = ENROLLED_MACHINE.replace("--- host.json", 'LISTEN 0 128 0.0.0.0:8765 0.0.0.0:* users:(("acpmux",pid=36535,fd=50))\n--- host.json');
    expect(remoteExposureProblems(second)).toEqual(["port 8765 listens off loopback on 0.0.0.0:8765 (acpmux)"]);
    // The same port on both address families is still one listener.
    const dual = ENROLLED_MACHINE.replace("--- host.json", 'LISTEN 0 256 0.0.0.0:34171 0.0.0.0:* users:(("acpmux",pid=36535,fd=37))\n--- host.json');
    expect(remoteExposureProblems(dual)).toEqual([]);
  });

  test("the bake refuses a pinned build that cannot bootstrap the Cloud session without the trusted flag", () => {
    const check = hostBuildCheckCommand();
    for (const bin of ["/opt/cmux/current/bin/cmux)", "/opt/cmux/current/bin/cmux-tui)"]) {
      expect(check).toContain(`grep -qF ${CLOUD_SESSION_BOOTSTRAP_ENV} "$(readlink -f ${bin}"`);
    }
    expect(check).toContain("exit 1");
  });

  test("the trusted carrier from a systemd drop-in fails too", () => {
    expect(remoteExposureProblems(ENROLLED_MACHINE.replace("trusted-env=0", "trusted-env=1"))).toEqual([
      "session host 36596 has CMUX_TUI_REMOTE_WS_TRUSTED_CARRIER set",
    ]);
  });

  test("an unchecked 1337 or a cut-off probe fails closed", () => {
    expect(remoteExposureProblems(ENROLLED_MACHINE.replace("36596 trusted-flag=0 trusted-env=0\n", ""))).toEqual([
      "port 1337 listens off loopback but no remote session host was found to check its auth",
    ]);
    expect(remoteExposureProblems(ENROLLED_MACHINE.replace("--- end\n", ""))).toEqual(["the exposure probe did not finish"]);
    expect(remoteExposureProblems(ENROLLED_MACHINE.replace(/--- host\.json[\s\S]*?--- session-hosts/, "--- host.json\n--- session-hosts"))).toEqual([
      "/etc/cmux/host.json is missing or not JSON",
    ]);
  });

  test("the probe reads every listener with its process, and each session host's flag and environment", () => {
    expect(REMOTE_EXPOSURE_PROBE).toContain("ss -Hltnp");
    expect(REMOTE_EXPOSURE_PROBE).toContain("cat /etc/cmux/host.json");
    expect(REMOTE_EXPOSURE_PROBE).toContain("/proc/$p/environ");
    expect(REMOTE_EXPOSURE_PROBE).toContain("--remote-ws-trusted-carrier");
    // The environment match is cmux-tui's: trimmed, case-sensitive.
    expect(REMOTE_EXPOSURE_PROBE).toContain("grep -qE '^CMUX_TUI_REMOTE_WS_TRUSTED_CARRIER=[[:space:]]*(1|true|yes)[[:space:]]*$'");
  });
});
