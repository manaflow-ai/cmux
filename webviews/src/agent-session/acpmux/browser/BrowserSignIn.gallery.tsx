import { componentEntry } from "../../../gallery/format";
import type { BrowserSignIn } from "./BrowserSignIn";

type Props = Parameters<typeof BrowserSignIn>[0];
const noop = () => {};
const base: Props = {
  reason: "device.required",
  step: "email",
  email: "",
  code: "",
  busy: false,
  onEmail: noop,
  onCode: noop,
  onSubmit: noop,
  onBack: noop,
};

export default componentEntry<Props>({
  id: "agent-pane.browser-sign-in",
  title: "Browser tab sign-in: email code before the pane reads chats",
  area: "Agent pane",
  pane: true,
  covers: ["agent-session/acpmux/browser/BrowserSignIn.tsx#BrowserSignIn"],
  styles: () => import("../styles.css"),
  load: () => import("./BrowserSignIn").then((module) => module.BrowserSignIn),
  widths: { narrow: 420, normal: 900 },
  height: 420,
  variants: {
    email: {
      note: "An /app/ tab with no device: asks for the cmux account email (was a device.required refusal).",
      props: { ...base, email: "person@example.com" },
    },
    code: {
      note: "After Send Code: the emailed code, with a way back to a different email.",
      props: { ...base, step: "code", code: "123456" },
    },
    "signed-out": {
      note: "The hub revoked or refused this browser's device: same flow, says it was signed out.",
      props: { ...base, reason: "device.revoked" },
    },
    refused: {
      note: "The daemon consumed the refused code: the same email is ready to request a new one.",
      props: { ...base, email: "person@example.com", error: "browser.sign_in.refused" },
    },
    unconfigured: {
      note: "The machine isn't joined to a cmux account (signin.unconfigured).",
      props: { ...base, error: "signin.unconfigured", email: "person@example.com" },
    },
  },
});
