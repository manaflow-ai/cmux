// Settings > Chief > Phone Number: what the card draws for the mobile service's state
// (plans/cmux-next/chief-phone-call-DESIGN.md 5). Pure: no transport, no clock of its own.
import type { ChiefPhoneState } from "./ops";

/** What the card shows as a whole. */
export type ChiefPhoneStage =
  | "loading"
  | "signedOut"
  | "loadFailed"
  /** The server has no carrier set up: the card says so and nothing else works. */
  | "notConfigured"
  /** No number yet: Get a Number. */
  | "off"
  | "provisioning"
  /** A number taking calls. */
  | "active"
  /** A number whose calls hear the "not taking calls" line. */
  | "paused";

/** The owner's phone, the only caller the number connects. */
export type ChiefPhoneOwnerStage = "none" | "unverified" | "verifying" | "verified";

export type ChiefPhoneView = {
  stage: ChiefPhoneStage;
  owner: ChiefPhoneOwnerStage;
  /** Whether a call now reaches a Mac; null while there is no number. */
  mac: "online" | "offline" | null;
  /** Voicemails the service keeps until a Mac takes them. */
  voicemailWaiting: number;
  /** Refetch every 5 s: only while a code is live, so the card notices the owner's call. */
  polling: boolean;
};

/** The card's view of a read. `failed` with `signedOut` is no one signed in; `now` is the clock in ms. */
export function chiefPhoneView(
  state: ChiefPhoneState | null,
  read: { failed?: boolean; signedOut?: boolean },
  now: number,
): ChiefPhoneView {
  const empty = { owner: "none", mac: null, voicemailWaiting: 0, polling: false } as const;
  if (read.signedOut) return { stage: "signedOut", ...empty };
  if (!state) return { stage: read.failed ? "loadFailed" : "loading", ...empty };
  if (!state.configured) return { stage: "notConfigured", ...empty };
  if (state.state === "off" || state.state === "provisioning" || !state.number)
    return { stage: state.state === "provisioning" ? "provisioning" : "off", ...empty };
  const live = state.verify !== null && codeLive(state.verify.expires_at, now);
  const owner: ChiefPhoneOwnerStage = state.owner?.verified
    ? "verified"
    : live
      ? "verifying"
      : state.owner
        ? "unverified"
        : "none";
  return {
    stage: state.state,
    owner,
    mac: state.mac.online ? "online" : "offline",
    voicemailWaiting: Math.max(0, state.voicemail.waiting),
    polling: owner === "verifying",
  };
}

function codeLive(expiresAt: string, now: number): boolean {
  const at = Date.parse(expiresAt);
  return Number.isNaN(at) || at > now;
}

/** The owner's number as the service takes it (E.164), or null: digits with a leading `+` and its country code. */
export function ownerNumber(value: string): string | null {
  const phone = value.trim().replace(/[\s().-]/g, "");
  return /^\+[1-9]\d{7,14}$/.test(phone) ? phone : null;
}

/** An E.164 number as people write it: `+1 (415) 555-0100` for North America, else as it is. */
export function displayNumber(e164: string): string {
  const nanp = /^\+1(\d{3})(\d{3})(\d{4})$/.exec(e164);
  return nanp ? `+1 (${nanp[1]}) ${nanp[2]}-${nanp[3]}` : e164;
}

/** A call's length as `m:ss`. */
export function callLength(seconds: number): string {
  const whole = Math.max(0, Math.round(seconds));
  return `${Math.floor(whole / 60)}:${String(whole % 60).padStart(2, "0")}`;
}

/** The catalog key of a gesture's refusal (the service's code). */
export function chiefPhoneError(code: string | undefined): string {
  switch (code) {
    case "rate_limited":
      return "settingsPage.chiefPhone.error.rateLimited";
    case "cmux.protocol.invalid_params":
    case "bad_request":
      return "settingsPage.chiefPhone.error.invalidNumber";
    case "chief_phone.not_configured":
      return "settingsPage.chiefPhone.notConfigured";
    default:
      return "settingsPage.chiefPhone.error.failed";
  }
}

/** The refusal codes that mean no one is signed in (the app's and the mobile service's). */
export const CHIEF_PHONE_SIGNED_OUT = /signed_out|not_signed_in|unauthenticated/;
