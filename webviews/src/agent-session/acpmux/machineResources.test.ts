import { afterEach, beforeEach, describe, expect, test } from "bun:test";
import { setAutoCloudLab } from "./autoCloudLab";
import { machineLoadWarning, peerResourcesFromStatus } from "./machineResources";
import { type Environment, environmentSections, orderEnvironments } from "./environments";
import { autoCloudCapLabels } from "./environmentPickerModel";

const health = (load: number, freeBytes = 12e9, over: string[] = [], loadLimit = 10) => ({
  load: [load, 2, 1],
  cpus: 16,
  ram: { freeBytes },
  pressure: { cores: 10, load_limit: loadLimit, ok: over.length === 0, over },
});
const read = (value: unknown) => peerResourcesFromStatus({ peers: [{ name: "worker", health: value }] }).worker;

describe("cached machine load warnings", () => {
  test("warns at the CPU budget, without clamping overloaded cores", () => {
    expect(machineLoadWarning(read(health(14)))).toEqual({ kind: "load", busy: 14, cores: 10 });
    expect(machineLoadWarning(read(health(10)))).toEqual({ kind: "load", busy: 10, cores: 10 });
    expect(machineLoadWarning(read(health(9.9)))).toBeUndefined();
  });
  test("uses the host budget overrides for CPU and RAM", () => {
    expect(machineLoadWarning(read(health(14, 12e9, [], 20)))).toBeUndefined();
    expect(machineLoadWarning(read(health(5, 1.2e9, ["available RAM 7% < 15%"])))).toEqual({
      kind: "memory",
      freeGB: 1.2,
    });
    // A host that disabled its RAM threshold stays quiet, even with very little free RAM.
    expect(machineLoadWarning(read(health(5, 1e6)))).toBeUndefined();
  });
  test("fine, missing, malformed and unsupported readings stay quiet", () => {
    expect(machineLoadWarning(read(health(3)))).toBeUndefined();
    for (const value of [
      undefined,
      {},
      { ...health(14), unsupported: true },
      health(NaN),
      health(Infinity),
      health(-1),
      health(14, -1),
    ]) {
      expect(machineLoadWarning(read(value))).toBeUndefined();
    }
    expect(peerResourcesFromStatus({})).toEqual({});
  });
  test("switching the setting off suppresses either warning", () => {
    expect(machineLoadWarning(read(health(14)), false)).toBeUndefined();
    expect(machineLoadWarning(read(health(3, 1.2e9, ["available RAM 7% < 10%"])), false)).toBeUndefined();
  });
  test("parses optional ram.totalBytes and disk free/total bytes when present", () => {
    const withDisk = read({
      ...health(1, 12e9),
      ram: { freeBytes: 12e9, totalBytes: 16e9 },
      disk: { freeBytes: 56e9, totalBytes: 64e9 },
    });
    expect(withDisk?.ramTotalGB).toBe(16);
    expect(withDisk?.diskFreeGB).toBe(56);
    expect(withDisk?.diskTotalGB).toBe(64);
    // Omitted when absent.
    const withoutDisk = read(health(1, 12e9));
    expect(withoutDisk?.ramTotalGB).toBeUndefined();
    expect(withoutDisk?.diskFreeGB).toBeUndefined();
    expect(withoutDisk?.diskTotalGB).toBeUndefined();
  });
});

/// Leo 2026-11-25: "would it make sense to enroll remote machines aka stuff like [one of our Macs] capable into
/// the autocloud". An enrolled peer's `health.autoCloud` (RFD 0172) puts it in the picker's AutoCloud Macs
/// section, with its capability badges.
describe("AutoCloud Macs", () => {
  // AutoCloud is behind its feature flag (`labs.autoCloud`, default off); these tests draw it on.
  beforeEach(() => setAutoCloudLab(true));
  afterEach(() => setAutoCloudLab(false));
  test("an enrolled peer carries its report; any other none", () => {
    const enrolled = read({
      ...health(1),
      autoCloud: { enrolled: true, accepting: true, caps: ["macos", "xcode", 3] },
    });
    expect(enrolled?.autoCloud).toEqual({ accepting: true, caps: ["macos", "xcode"] });
    expect(read({ ...health(1), autoCloud: { enrolled: false, accepting: true } })?.autoCloud).toBeUndefined();
    expect(read(health(1))?.autoCloud).toBeUndefined();
  });

  test("an enrolled SSH machine is listed right after This Mac, with its badges", () => {
    const autoCloud = { accepting: true, caps: ["macos", "ios-simulator", "xcode", "future-cap"] };
    const environments: Environment[] = [
      { id: "my-vm", label: "my-vm", kind: "ssh" },
      { id: "vm", label: "vm", kind: "cloud" },
      { id: "studio", label: "studio", kind: "ssh", autoCloud },
      { id: "local", label: "This Mac", kind: "local" },
    ];
    expect(environmentSections(environments).get("studio")).toBe("autocloud");
    expect(orderEnvironments(environments).map((environment) => environment.id)).toEqual([
      "local",
      "studio",
      "my-vm",
      "vm",
    ]);
    expect(autoCloudCapLabels(environments[2]!)).toEqual(["Xcode", "Simulator"]);
  });

  test("with AutoCloud's feature flag off, an enrolled machine sorts as any other of the person's", () => {
    setAutoCloudLab(false);
    const environments: Environment[] = [
      { id: "studio", label: "studio", kind: "ssh", autoCloud: { accepting: true, caps: ["macos"] } },
      { id: "local", label: "This Mac", kind: "local" },
    ];
    expect(environmentSections(environments).get("studio")).toBe("mine");
  });
});
