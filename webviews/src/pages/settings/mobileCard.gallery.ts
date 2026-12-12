// l10n-allow-file: gallery fixtures, not shipped UI.
// Settings > Mobile (MobileCard): the iPhone host's card under the Allow iPhone Connections switch,
// from the host lists' `iphone`. How to Connect says where the iPhone app comes from (TestFlight),
// so a person with no cmux on their phone yet learns it here.
import { settingsPageEntry, type PageFixtureStep, type SettingsPageVariant } from "../../gallery/format";
import type { IPhoneHostState } from "./ops";

const base: IPhoneHostState = {
  title: "Connection",
  allowed: true,
  status_title: "Status",
  status: "Online",
  sign_in: null,
  phase: "online",
  account_title: "Account",
  account: "Registered as me@example.com",
  space_title: "Space",
  space: "Personal",
  how_title: "How to Connect",
  how: "Install cmux on your iPhone and sign in with this Mac's account; this Mac appears under Workspaces. It's in beta on TestFlight.",
  phones_title: "Phones",
  phones_empty: "No phone has connected with this account yet.",
  phones: [],
  phones_error: null,
  remove_title: "Remove",
  remove_help:
    "Removes this phone from your account's devices and ends its connection. A phone still signed in adds itself again when it reconnects.",
  allow_again_title: "Allow Again",
  pending_title: "Connection Requests",
  pending: [],
  pair_allow_title: "Allow",
  pair_deny_title: "Don't Allow",
  blocked: null,
  blocked_help: "",
};
const shown: PageFixtureStep = { selector: '[data-card="mobile"]', action: "wait" };
const variant = (iphone: IPhoneHostState, note: string, height?: number): SettingsPageVariant => ({
  section: "mobile",
  host: { iphone },
  steps: [shown],
  note,
  ...(height === undefined ? {} : { height }),
});
/** The standby and sleep lines sit at the bottom of the Connection card, below the entry's 960 px stage. */
const STANDBY_STAGE_HEIGHT = 1400;

export default settingsPageEntry({
  id: "pages.settings-mobile",
  title: "Settings Mobile",
  area: "Settings",
  height: 960,
  covers: ["pages/settings/components/MobileCard.tsx"],
  anchors: [{ selector: '[data-card="mobile"]' }],
  variants: {
    "signed-out": variant(
      {
        ...base,
        status: "Sign in to cmux to allow iPhone connections.",
        sign_in: "Sign In",
        phase: "off",
        account: null,
        space: null,
      },
      "A new person, not signed in: Sign In beside the status, and How to Connect says where the iPhone app comes from.",
    ),
    "no-phone-yet": variant(
      base,
      "Signed in, no phone has connected yet: How to Connect names TestFlight for a person with no cmux on their iPhone.",
    ),
    "phone-connected": variant(
      {
        ...base,
        status: "Online · Phones connected: 1",
        phones: [
          {
            id: "p1",
            title: "Aziz's iPhone",
            subtitle: "Video over WebRTC (direct)",
            connected: true,
            removable: true,
            transport: "webrtc",
            path: "direct",
          },
        ],
      },
      "A phone already connected: the same How to Connect line stays for a second phone.",
    ),
    "start-from-phone-on": variant(
      {
        ...base,
        status: "Online · Phones connected: 0",
        standby: {
          title: "Starting cmux From Your Phone",
          line:
            "On. When cmux isn't open, your paired phones can start it in the background. Last started from “Aziz's iPhone”.",
          state: "on",
          sleep_title: "When This Mac Sleeps",
          sleep:
            "While this Mac is asleep, your phone can't wake it or start cmux on it. Wake for network access is on, which helps only devices on the same network.",
        },
      },
      "Let Your Phone Start cmux on (mobile.startFromPhone): the login item runs, and the last phone that started cmux is named. The sleep line says plainly that a phone cannot wake a sleeping Mac.",
      STANDBY_STAGE_HEIGHT,
    ),
    "start-from-phone-needs-approval": variant(
      {
        ...base,
        standby: {
          title: "Starting cmux From Your Phone",
          line: "Waiting for you to allow cmux in System Settings > General > Login Items.",
          state: "needs_approval",
          sleep_title: "When This Mac Sleeps",
          sleep: "While this Mac is asleep, your phone can't wake it or start cmux on it. Wake for network access is off.",
        },
      },
      "The setting is on but macOS has cmux's login item turned off: the line says where to allow it.",
      STANDBY_STAGE_HEIGHT,
    ),
    "start-from-phone-not-working-yet": variant(
      {
        ...base,
        standby: {
          title: "Starting cmux From Your Phone",
          line: "Not working yet. cmux keeps trying while this setting is on.",
          state: "failed",
          sleep_title: "When This Mac Sleeps",
          sleep: "While this Mac is asleep, your phone can't wake it or start cmux on it. Wake for network access is off.",
        },
      },
      "Setting up failed for now (the service did not take the key, or macOS refused the login item): the app and hostd retry every 30 s on their own, so the line asks nothing of the person.",
      STANDBY_STAGE_HEIGHT,
    ),
    "start-from-phone-refused": variant(
      {
        ...base,
        standby: {
          title: "Starting cmux From Your Phone",
          line:
            "On. When cmux isn't open, your paired phones can start it in the background. The last request, from “Old iPhone”, was refused.",
          state: "on",
          sleep_title: "When This Mac Sleeps",
          sleep: "While this Mac is asleep, your phone can't wake it or start cmux on it.",
        },
      },
      "A refused wake (an unpaired or stale request) is named, so the person sees who asked.",
      STANDBY_STAGE_HEIGHT,
    ),
  },
});
