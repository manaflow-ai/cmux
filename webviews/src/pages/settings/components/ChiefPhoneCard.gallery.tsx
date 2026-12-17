// Settings > Chief > Phone Number: the card in every state of plans/cmux-next/chief-phone-call-DESIGN.md 5,
// drawn from mockChiefPhone.ts, the shapes the mobile service's `GET /v1/me/chief-phone` answers.
import { componentEntry } from "../../../gallery/format";
import type { MockChiefPhoneState } from "../mockChiefPhone";

type Props = {
  state: MockChiefPhoneState | "loadFailed" | "signedOut" | "loading" | "releaseConfirm" | "actionFailed";
};

async function load() {
  const { installCatalog } = await import("../strings");
  installCatalog((await import("../generated/strings.json")).default);
  const [{ ChiefPhoneCardView }, { mockChiefPhone, MOCK_CHIEF_PHONE_NOW }] = await Promise.all([
    import("./ChiefPhoneCard"),
    import("../mockChiefPhone"),
  ]);
  return function ChiefPhoneCardGallery({ state }: Props) {
    const noop = () => {};
    const read = state === "loadFailed" || state === "signedOut" || state === "loading";
    const fixture =
      state === "releaseConfirm" || state === "actionFailed"
        ? mockChiefPhone.verified
        : read
          ? null
          : mockChiefPhone[state];
    return (
      <section className="settings-page" style={{ padding: 16 }}>
        <ChiefPhoneCardView
          state={fixture}
          failed={state === "loadFailed" || state === "signedOut"}
          signedOut={state === "signedOut"}
          loading={state === "loading"}
          error={state === "actionFailed" ? "settingsPage.chiefPhone.error.rateLimited" : null}
          now={MOCK_CHIEF_PHONE_NOW}
          confirmRelease={state === "releaseConfirm"}
          onConfirmRelease={noop}
          onRetry={noop}
          onRun={noop}
          onCopy={noop}
        />
      </section>
    );
  };
}

export default componentEntry<Props>({
  id: "settings.chief-phone",
  title: "Chief Phone Number",
  area: "Settings",
  height: 720,
  widths: { narrow: 520, normal: 760 },
  covers: [
    "pages/settings/components/ChiefPhoneCard.tsx",
    "pages/settings/chiefPhone.ts",
    "pages/settings/mockChiefPhone.ts",
  ],
  keywords: ["chief", "phone", "call", "number", "voicemail", "verify"],
  load,
  styles: () => Promise.all([import("../page.css"), import("../tailwind.css"), import("../chiefPhone.css")]),
  variants: {
    "not-configured": {
      note: "The server has no carrier set up: one line, nothing to press.",
      props: { state: "notConfigured" },
    },
    off: { note: "No number yet: the intro and Get a Number.", props: { state: "off" } },
    provisioning: { note: "Getting a number: the button waits.", props: { state: "provisioning" } },
    "active-unverified": {
      note: "A number, no owner yet: the owner's number field and Verify.",
      props: { state: "activeUnverified" },
    },
    verifying: {
      note: "A live code: the big six digits and Call <number> from your phone and type this code.",
      props: { state: "verifying" },
    },
    "code-expired": {
      note: "The code expired before the call: enter the number again.",
      props: { state: "codeExpired" },
    },
    verified: { note: "The owner's phone verified, shown masked, with Remove.", props: { state: "verified" } },
    paused: { note: "Taking calls off: callers hear the not-taking-calls line.", props: { state: "paused" } },
    "mac-offline": { note: "No Mac answers: calls go to voicemail.", props: { state: "macOffline" } },
    voicemail: { note: "Voicemail waiting for the Mac.", props: { state: "voicemail" } },
    "recent-calls": { note: "Recent calls: answered, voicemail, refused, missed.", props: { state: "recentCalls" } },
    "release-confirm": { note: "Release Number asks first.", props: { state: "releaseConfirm" } },
    "action-failed": { note: "A gesture the service refused, in its words.", props: { state: "actionFailed" } },
    "load-failed": { note: "The read failed: one line with Try Again.", props: { state: "loadFailed" } },
    "signed-out": { note: "No one is signed in: one plain line.", props: { state: "signedOut" } },
    loading: { note: "The first read in flight.", props: { state: "loading" } },
  },
});
