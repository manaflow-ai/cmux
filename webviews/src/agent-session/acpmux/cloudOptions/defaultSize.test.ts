// A new Cloud chat's default machine size (https://github.com/manaflow-ai/cmux/issues/76080): Settings' Default
// Machine Size as the list reply names it, which the size menu tags Default; a send names no size for it.
import { afterEach, expect, test } from "bun:test";
import type { CloudPlanView } from "../cloudPlans";
import { cloudOptionsForSend } from "./cloudOptionsModel";
import {
  cloudDefaultSizeFromReply,
  defaultCloudSize,
  publishHostDefaultSize,
  resetCloudDefaultSizeForTest,
} from "./defaultSize";

const max: CloudPlanView = { state: "active", id: "next_max", maxSize: "2xl" };
const teams = [{ id: "personal", name: "Personal", personal: true, active: true }];

afterEach(resetCloudDefaultSizeForTest);

test("the list reply's defaultSize: Auto is the warm spare's 2 CPU, a ladder size is itself, anything else none", () => {
  expect(cloudDefaultSizeFromReply({ defaultSize: "auto" })).toBe("sm");
  expect(cloudDefaultSizeFromReply({ defaultSize: "lg" })).toBe("lg");
  expect(cloudDefaultSizeFromReply({ defaultSize: "huge" })).toBeUndefined();
  expect(cloudDefaultSizeFromReply({})).toBeUndefined();
  expect(cloudDefaultSizeFromReply(null)).toBeUndefined();
});

test("the default is the app's, and an older app that says none is Auto's", () => {
  expect(defaultCloudSize()).toBe("sm");
  publishHostDefaultSize("lg");
  expect(defaultCloudSize()).toBe("lg");
  publishHostDefaultSize(undefined);
  expect(defaultCloudSize()).toBe("sm");
});

test("a send with no size picked names none, so the app applies its default; a pick goes as itself", () => {
  publishHostDefaultSize("lg");
  expect(cloudOptionsForSend({}, max, teams).size).toBeUndefined();
  expect(cloudOptionsForSend({ size: "md" }, max, teams).size).toBe("md");
});
