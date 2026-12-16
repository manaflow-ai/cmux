// l10n-allow-file: fixture numbers and dates, never shown as product copy.
// Settings > Chief > Phone Number as the mobile service answers `GET /v1/me/chief-phone`
// (cmux-next-ios/backend src/chief-phone, the simulator carrier): the gallery's states, the mock host's
// default and its gestures.
import type { ChiefPhoneRun, ChiefPhoneState } from "./ops";

/** The fixtures' clock: a code made at NOW lasts 10 minutes. */
export const MOCK_CHIEF_PHONE_NOW = Date.UTC(2026, 11, 15, 18, 0, 0);
const NUMBER = "+14155550142";

const base: ChiefPhoneState = {
  configured: true,
  provider: "sim",
  state: "off",
  number: null,
  owner: null,
  verify: null,
  mac: { online: true, reason: null },
  voicemail: { waiting: 0 },
  recent: [],
};

const active: ChiefPhoneState = { ...base, state: "active", number: NUMBER };
const verified: ChiefPhoneState = { ...active, owner: { number_masked: "•••• 0123", verified: true } };
const minutesAgo = (minutes: number) => new Date(MOCK_CHIEF_PHONE_NOW - minutes * 60_000).toISOString();

export const mockChiefPhone = {
  notConfigured: { ...base, configured: false, provider: null },
  off: base,
  provisioning: { ...base, state: "provisioning" },
  activeUnverified: active,
  verifying: {
    ...active,
    owner: { number_masked: "•••• 0123", verified: false },
    verify: { code: "482915", expires_at: new Date(MOCK_CHIEF_PHONE_NOW + 10 * 60_000).toISOString() },
  },
  codeExpired: { ...active, owner: { number_masked: "•••• 0123", verified: false } },
  verified,
  paused: { ...verified, state: "paused" },
  macOffline: { ...verified, mac: { online: false, reason: "offline" } },
  voicemail: { ...verified, mac: { online: false, reason: "sleep" }, voicemail: { waiting: 2 } },
  recentCalls: {
    ...verified,
    recent: [
      { id: "c4", at: minutesAgo(12), kind: "answered", seconds: 184 },
      { id: "c3", at: minutesAgo(95), kind: "voicemail", seconds: 42 },
      { id: "c2", at: minutesAgo(60 * 26), kind: "refused", seconds: 0 },
      { id: "c1", at: minutesAgo(60 * 50), kind: "missed", seconds: 0 },
    ],
  },
} satisfies Record<string, ChiefPhoneState>;

export type MockChiefPhoneState = keyof typeof mockChiefPhone;

/** One gesture against the mock service: the state after it, or its refusal code. */
export function runMockChiefPhone(
  state: ChiefPhoneState,
  run: ChiefPhoneRun,
  now: number,
): { state: ChiefPhoneState; error?: string } {
  if (!state.configured) return { state, error: "chief_phone.not_configured" };
  switch (run.action) {
    case "provision":
      if (state.number) return { state, error: "chief_phone.has_number" };
      return { state: { ...state, state: "active", number: NUMBER } };
    case "release":
      return { state: { ...base, mac: state.mac } };
    case "pause":
    case "resume":
      if (!state.number) return { state, error: "chief_phone.no_number" };
      return { state: { ...state, state: run.action === "pause" ? "paused" : "active" } };
    case "verifyOwner":
      if (!state.number) return { state, error: "chief_phone.no_number" };
      return {
        state: {
          ...state,
          owner: { number_masked: `•••• ${run.number.slice(-4)}`, verified: false },
          verify: { code: "482915", expires_at: new Date(now + 10 * 60_000).toISOString() },
        },
      };
    case "removeOwner":
      return { state: { ...state, owner: null, verify: null } };
  }
}
