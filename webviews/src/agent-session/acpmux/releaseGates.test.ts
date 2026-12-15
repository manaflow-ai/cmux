import { afterEach, expect, test } from "bun:test";
import { setExperimentSwitches } from "../../experiments/switches";
import { gatedPlaceModes } from "./autoCloudLab";
import { cloudInferenceOf, cloudInference } from "./cloudV2Inference";
import { cloudLimitPayActions, type CloudLimit } from "./cloudLimit";
import { cloudMachinesFromReply } from "./cloudMachines";
import { offloadsOf } from "./machine/sessionMachineMoves";
import { CONNECT_ACTIONS } from "./environments";

afterEach(() => setExperimentSwitches({}));

const machines = { signedIn: true, loaded: true, machines: [{ id: "m1", name: "lane-1", stage: "running" }] };
const inference = { "cmux.cloud": { inference: { state: "available", offer: [] } } };

test("cmux Cloud off by release flag: no Cloud machines, places or Move to Cloud", () => {
  expect(cloudMachinesFromReply(machines)).toHaveLength(1);
  expect(gatedPlaceModes(["local", "cloud"], true)).toEqual(["local", "cloud"]);
  expect(gatedPlaceModes(["local", "auto", "cloud"], false)).toEqual(["local", "auto", "cloud"]);
  setExperimentSwitches({ cloudRelease: false });
  expect(cloudMachinesFromReply(machines)).toEqual([]);
  expect(gatedPlaceModes(["local", "cloud"], true)).toEqual([]);
  expect(offloadsOf([CONNECT_ACTIONS.move, CONNECT_ACTIONS.bringBack])).toEqual(["bringBack"]);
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
