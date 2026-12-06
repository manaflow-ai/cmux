// A new Cloud chat's default machine size per team (https://github.com/manaflow-ai/cmux/issues/76080): the app's
// Default Machine Size from the list reply, a team's own saved default over it while its plan includes it, and the
// send naming the team's own default when the chat picked no size.
import { afterEach, beforeEach, expect, test } from "bun:test";
import type { CloudPlanView } from "../cloudPlans";
import { cloudOptionsForSend } from "./cloudOptionsModel";
import {
  cloudDefaultSizeFromReply,
  publishHostDefaultSize,
  resetCloudDefaultSizesForTest,
  saveTeamDefaultSize,
  savedTeamDefaultSize,
  teamDefaultSize,
} from "./defaultSize";

const max: CloudPlanView = { state: "active", id: "next_max", maxSize: "2xl" };
const plus: CloudPlanView = { state: "active", id: "next_plus", maxSize: "md" };
const teams = [
  { id: "personal", name: "Personal", personal: true, active: true },
  { id: "acme", name: "Acme", personal: false, active: false },
];

const store = new Map<string, string>();
const scope = globalThis as Record<string, unknown>;
const savedStorage = scope.localStorage;

beforeEach(() => {
  store.clear();
  scope.localStorage = {
    getItem: (key: string) => store.get(key) ?? null,
    setItem: (key: string, value: string) => void store.set(key, value),
  };
  resetCloudDefaultSizesForTest();
});

afterEach(() => {
  resetCloudDefaultSizesForTest();
  if (savedStorage === undefined) delete scope.localStorage;
  else scope.localStorage = savedStorage;
});

test("the list reply's defaultSize: Auto is the warm spare's 2 CPU, a ladder size is itself, anything else none", () => {
  expect(cloudDefaultSizeFromReply({ defaultSize: "auto" })).toBe("sm");
  expect(cloudDefaultSizeFromReply({ defaultSize: "lg" })).toBe("lg");
  expect(cloudDefaultSizeFromReply({ defaultSize: "huge" })).toBeUndefined();
  expect(cloudDefaultSizeFromReply({})).toBeUndefined();
  expect(cloudDefaultSizeFromReply(null)).toBeUndefined();
});

test("with nothing saved the default is the app's, and an older app that says none is Auto's", () => {
  expect(teamDefaultSize("acme", max)).toEqual({ size: "sm", own: false });
  publishHostDefaultSize("lg");
  expect(teamDefaultSize("acme", max)).toEqual({ size: "lg", own: false });
  publishHostDefaultSize(undefined);
  expect(teamDefaultSize("acme", max)).toEqual({ size: "sm", own: false });
});

test("a team's own default is kept per team and stored, and wins over the app's", () => {
  publishHostDefaultSize("md");
  saveTeamDefaultSize("acme", "xl");
  expect(teamDefaultSize("acme", max)).toEqual({ size: "xl", own: true });
  expect(teamDefaultSize("personal", max)).toEqual({ size: "md", own: false });
  expect(JSON.parse(store.get("cmux.acpmux.cloudDefaultSizes")!)).toEqual({ acme: "xl" });
  // A new page reads it back from storage.
  resetCloudDefaultSizesForTest();
  expect(savedTeamDefaultSize("acme")).toBe("xl");
});

test("a team default the plan no longer includes falls back to the app's, and is kept for when it does again", () => {
  saveTeamDefaultSize("acme", "xl");
  expect(teamDefaultSize("acme", plus)).toEqual({ size: "sm", own: false });
  expect(teamDefaultSize("acme", { state: "none", id: null, maxSize: null }).own).toBe(false);
  expect(savedTeamDefaultSize("acme")).toBe("xl");
  expect(teamDefaultSize("acme", max)).toEqual({ size: "xl", own: true });
});

test("saving the app's own default forgets the team's, so the app's setting applies again", () => {
  publishHostDefaultSize("md");
  saveTeamDefaultSize("acme", "lg");
  saveTeamDefaultSize("acme", "md");
  expect(savedTeamDefaultSize("acme")).toBeUndefined();
  expect(teamDefaultSize("acme", max)).toEqual({ size: "md", own: false });
});

test("unreadable storage saves nothing for good and reads as no team default", () => {
  store.set("cmux.acpmux.cloudDefaultSizes", "{not json");
  resetCloudDefaultSizesForTest();
  expect(savedTeamDefaultSize("acme")).toBeUndefined();
  store.set("cmux.acpmux.cloudDefaultSizes", JSON.stringify({ acme: "huge", other: "lg" }));
  resetCloudDefaultSizesForTest();
  expect(savedTeamDefaultSize("acme")).toBeUndefined();
  expect(savedTeamDefaultSize("other")).toBe("lg");
});

test("a send with no size picked names the team's own default; a pick still wins, and the plan still gates", () => {
  expect(cloudOptionsForSend({}, max, teams, "xl").size).toBe("xl");
  expect(cloudOptionsForSend({ size: "md" }, max, teams, "xl").size).toBe("md");
  expect(cloudOptionsForSend({}, max, teams).size).toBeUndefined();
  expect(cloudOptionsForSend({}, plus, teams, "xl").size).toBeUndefined();
});
