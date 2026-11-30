import { expect, test } from "bun:test";
import { autoCloudOn, autoOfferedHere, autoPlaceForDigit } from "./autoCloud";

test("the cloud leg needs both the hidden key and an active plan", () => {
  expect(autoCloudOn({ key: true, plan: { state: "active" } })).toBe(true);
  expect(autoCloudOn({ key: false, plan: { state: "active" } })).toBe(false);
  expect(autoCloudOn({ key: true, plan: { state: "none" } })).toBe(false);
});

test("⌥⌘1–3 name Auto, Cloud only and Machine…; other digits name nothing", () => {
  expect([1, 2, 3].map(autoPlaceForDigit)).toEqual(["auto", "cloudOnly", "machine"]);
  expect(autoPlaceForDigit(4)).toBeUndefined();
  expect(autoPlaceForDigit(0)).toBeUndefined();
});

test("Auto shows on a Cloud chat's own page only with AutoCloud on (RFD 0168 piece 2b)", () => {
  const cloudPage = { cloudOfferable: false, newChat: true, cloudChatPage: true };
  expect(autoOfferedHere({ ...cloudPage, autoCloud: true })).toBe(true);
  expect(autoOfferedHere({ ...cloudPage, autoCloud: false })).toBe(false);
  // A chat already started there, or another machine's page that is no Cloud chat's: no Auto.
  expect(autoOfferedHere({ ...cloudPage, autoCloud: true, newChat: false })).toBe(false);
  expect(autoOfferedHere({ ...cloudPage, autoCloud: true, cloudChatPage: false })).toBe(false);
  // Where Cloud is, Auto is, either way.
  for (const autoCloud of [true, false])
    expect(autoOfferedHere({ autoCloud, cloudOfferable: true, newChat: true, cloudChatPage: false })).toBe(true);
});
