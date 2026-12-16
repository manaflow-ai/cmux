// Settings > Chief > Phone Number: the state mapping (chiefPhone.ts) for every state of the design
// (plans/cmux-next/chief-phone-call-DESIGN.md 5), and the card against the mock host: it reads
// `cmux.settings.chiefPhone.state`, runs each gesture through `.run`, and polls only while a code is live.
import { afterAll, expect, test } from "bun:test";
import { act } from "react";
import { MOCK_CHIEF_PHONE_NOW, mockChiefPhone } from "./mockChiefPhone";
import { callLength, chiefPhoneError, chiefPhoneView, displayNumber, ownerNumber } from "./chiefPhone";
import { installDom } from "./testDom";

const restore = installDom();
afterAll(() => restore());
const { renderCard } = await import("./testing");
const { ChiefPhoneCard } = await import("./components/ChiefPhoneCard");

const NOW = MOCK_CHIEF_PHONE_NOW;
const settle = () => act(async () => await new Promise((resolve) => setTimeout(resolve, 0)));

test.each([
  ["notConfigured", "notConfigured", "none", null],
  ["off", "off", "none", null],
  ["provisioning", "provisioning", "none", null],
  ["activeUnverified", "active", "none", "online"],
  ["verifying", "active", "verifying", "online"],
  ["codeExpired", "active", "unverified", "online"],
  ["verified", "active", "verified", "online"],
  ["paused", "paused", "verified", "online"],
  ["macOffline", "active", "verified", "offline"],
] as const)("%s maps to stage %s, owner %s, Mac %s", (fixture, stage, owner, mac) => {
  const view = chiefPhoneView(mockChiefPhone[fixture], {}, NOW);
  expect(view.stage).toBe(stage);
  expect(view.owner).toBe(owner);
  expect(view.mac).toBe(mac);
  expect(view.polling).toBe(owner === "verifying");
});

test("reads that failed, are signed out or are in flight", () => {
  expect(chiefPhoneView(null, {}, NOW).stage).toBe("loading");
  expect(chiefPhoneView(null, { failed: true }, NOW).stage).toBe("loadFailed");
  expect(chiefPhoneView(null, { failed: true, signedOut: true }, NOW).stage).toBe("signedOut");
  // A signed-out read never shows a stale number.
  expect(chiefPhoneView(mockChiefPhone.verified, { signedOut: true }, NOW).stage).toBe("signedOut");
});

test("a code past its expiry stops the polling and asks for the number again", () => {
  const later = NOW + 11 * 60_000;
  const view = chiefPhoneView(mockChiefPhone.verifying, {}, later);
  expect(view.owner).toBe("unverified");
  expect(view.polling).toBe(false);
});

test("voicemail waiting counts, never below zero", () => {
  expect(chiefPhoneView(mockChiefPhone.voicemail, {}, NOW).voicemailWaiting).toBe(2);
  const odd = { ...mockChiefPhone.verified, voicemail: { waiting: -1 } };
  expect(chiefPhoneView(odd, {}, NOW).voicemailWaiting).toBe(0);
});

test("numbers, lengths and refusals", () => {
  expect(ownerNumber("+1 (415) 555-0123")).toBe("+14155550123");
  expect(ownerNumber("415 555 0123")).toBeNull();
  expect(ownerNumber("+0123")).toBeNull();
  expect(displayNumber("+14155550142")).toBe("+1 (415) 555-0142");
  expect(displayNumber("+447700900123")).toBe("+447700900123");
  expect(callLength(184)).toBe("3:04");
  expect(callLength(0)).toBe("0:00");
  expect(chiefPhoneError("rate_limited")).toBe("settingsPage.chiefPhone.error.rateLimited");
  expect(chiefPhoneError("cmux.protocol.invalid_params")).toBe("settingsPage.chiefPhone.error.invalidNumber");
  expect(chiefPhoneError("chief_phone.carrier_failed")).toBe("settingsPage.chiefPhone.error.failed");
});

test("the card: Get a Number, then the owner's code, then pause; each a run, never a write without a click", async () => {
  const page = await renderCard(<ChiefPhoneCard />, {
    setup: (provider) => void (provider.chiefPhone = structuredClone(mockChiefPhone.off)),
  });
  const card = () => page.container.querySelector<HTMLElement>('[data-card="chiefPhone"]')!;
  expect(card().dataset.chiefPhoneStage).toBe("off");
  expect(page.provider.chiefPhoneRuns).toEqual([]);
  await act(async () => card().querySelector<HTMLElement>('[data-chief-phone-action="provision"]')!.click());
  await settle();
  expect(page.provider.chiefPhoneRuns).toEqual([{ action: "provision" }]);
  expect(card().dataset.chiefPhoneStage).toBe("active");
  expect(card().querySelector("[data-chief-phone-number]")!.textContent).toBe("+1 (415) 555-0142");
  expect(card().textContent).toContain("This Mac answers calls");
  expect(card().textContent).toContain("Calls reach only this Mac.");

  const input = card().querySelector<HTMLInputElement>("[data-chief-phone-owner-input]")!;
  const { changeValue } = await import("./testing");
  await changeValue(input, "+1 (415) 555-0123");
  await act(async () =>
    card()
      .querySelector("form")!
      .dispatchEvent(new window.Event("submit", { bubbles: true, cancelable: true })),
  );
  await settle();
  expect(page.provider.chiefPhoneRuns.at(-1)).toEqual({ action: "verifyOwner", number: "+14155550123" });
  expect(card().querySelector("[data-chief-phone-code]")!.textContent).toBe("482915");
  expect(card().textContent).toContain("Call +1 (415) 555-0142 from your phone and type this code");

  await act(async () => card().querySelector<HTMLElement>('[data-chief-phone-action="pause"]')!.click());
  await settle();
  expect(page.provider.chiefPhoneRuns.at(-1)).toEqual({ action: "pause" });
  expect(card().dataset.chiefPhoneStage).toBe("paused");
  page.unmount();
});

test("Release Number asks first and Cancel keeps the number", async () => {
  const page = await renderCard(<ChiefPhoneCard />, {
    setup: (provider) => void (provider.chiefPhone = structuredClone(mockChiefPhone.recentCalls)),
  });
  const card = () => page.container.querySelector<HTMLElement>('[data-card="chiefPhone"]')!;
  expect(card().querySelectorAll("[data-chief-phone-call]").length).toBe(4);
  await act(async () => card().querySelector<HTMLElement>('[data-chief-phone-action="release"]')!.click());
  expect(card().querySelector('[data-chief-phone="release-confirm"]')).not.toBeNull();
  await act(async () => card().querySelector<HTMLElement>('[data-chief-phone-action="release-cancel"]')!.click());
  expect(page.provider.chiefPhoneRuns).toEqual([]);
  await act(async () => card().querySelector<HTMLElement>('[data-chief-phone-action="release"]')!.click());
  await act(async () => card().querySelector<HTMLElement>('[data-chief-phone-action="release-confirm"]')!.click());
  await settle();
  expect(page.provider.chiefPhoneRuns).toEqual([{ action: "release" }]);
  expect(card().dataset.chiefPhoneStage).toBe("off");
  page.unmount();
});

test("signed out: one line, no buttons, no privacy line", async () => {
  const page = await renderCard(<ChiefPhoneCard />, {
    setup: (provider) => void (provider.chiefPhone = null),
  });
  const card = page.container.querySelector<HTMLElement>('[data-card="chiefPhone"]')!;
  expect(card.dataset.chiefPhoneStage).toBe("signedOut");
  expect(card.querySelectorAll("button").length).toBe(0);
  expect(card.querySelector("[data-chief-phone-privacy]")).toBeNull();
  page.unmount();
});
