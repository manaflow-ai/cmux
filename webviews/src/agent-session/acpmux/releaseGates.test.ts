import { afterEach, expect, test } from "bun:test";
import { setExperimentSwitches } from "../../experiments/switches";
import { gatedPlaceModes } from "./autoCloudLab";
import { cloudInferenceOf, cloudInference } from "./cloudV2Inference";
import { cloudLimitPayActions, type CloudLimit } from "./cloudLimit";
import { cloudMachinesFromReply } from "./cloudMachines";
import { offloadsOf } from "./machine/sessionMachineMoves";
import { CONNECT_ACTIONS } from "./environments";
import { cloudReleaseAllowsMove, moveTargetsForCloudRelease } from "./header/headerState";

afterEach(() => setExperimentSwitches({}));

const machines = { signedIn: true, loaded: true, machines: [{ id: "m1", name: "lane-1", stage: "running" }] };
const inference = { "cmux.cloud": { inference: { state: "available", offer: [] } } };

test("cmux Cloud off by release flag: no Cloud machines, places or transfer directions", () => {
  expect(cloudMachinesFromReply(machines)).toHaveLength(1);
  expect(gatedPlaceModes(["local", "cloud"], true)).toEqual(["local", "cloud"]);
  setExperimentSwitches({ cloudRelease: false });
  expect(cloudMachinesFromReply(machines)).toEqual([]);
  expect(gatedPlaceModes(["local", "cloud"], true)).toEqual([]);
  expect(offloadsOf([CONNECT_ACTIONS.move, CONNECT_ACTIONS.bringBack])).toEqual([]);
});

test("Cloud release off keeps SSH targets and filters only the Cloud/local direction", () => {
  const targets = [
    { id: "local", label: "This Mac", kind: "local" as const },
    { id: "studio", label: "Studio", kind: "ssh" as const },
    { id: "cloud-1", label: "Cloud 1", kind: "cloud" as const },
  ];
  expect(moveTargetsForCloudRelease(targets, "local", false).map((target) => target.id)).toEqual(["local", "studio"]);
  expect(moveTargetsForCloudRelease(targets, "cloud", false).map((target) => target.id)).toEqual(["studio", "cloud-1"]);
  expect(moveTargetsForCloudRelease(targets, "ssh", false).map((target) => target.id)).toEqual(["local", "studio"]);
  expect(moveTargetsForCloudRelease(targets, "local", true)).toEqual(targets);
});

test("Cloud release direction policy leaves SSH moves available", () => {
  expect(cloudReleaseAllowsMove("local", "cloud", false)).toBe(false);
  expect(cloudReleaseAllowsMove("cloud", "local", false)).toBe(false);
  expect(cloudReleaseAllowsMove("local", "ssh", false)).toBe(true);
  expect(cloudReleaseAllowsMove("cloud", "ssh", false)).toBe(true);
  expect(cloudReleaseAllowsMove("ssh", "local", false)).toBe(true);
  expect(cloudReleaseAllowsMove("local", "cloud", true)).toBe(true);
});

test("included inference off by release flag: the page hears no offer and asks no consent", async () => {
  expect(cloudInferenceOf(inference)).toBeDefined();
  setExperimentSwitches({ particleInferenceRelease: false });
  expect(cloudInferenceOf(inference)).toBeUndefined();
  expect(cloudInference.get()).toBeUndefined();
  expect(await cloudInference.askConsent()).toBe("unavailable");
});

test("pricing off by release flag: a limit offers nothing to buy", () => {
  const limit = { kind: "spend_cap", upgradeTo: "next_plus" } as unknown as CloudLimit;
  expect(cloudLimitPayActions(limit).length).toBeGreaterThan(0);
  setExperimentSwitches({ pricingRelease: false });
  expect(cloudLimitPayActions(limit)).toEqual([]);
});
