// cmux's account row model in each state the host serves: signed out (and failed), signing in, switching
// (signing in while still signed in), signed in (and a failed switch).
import { expect, test } from "bun:test";
import "../testCatalog";
import type { AccountsCmux } from "../ops";
import { cmuxAccountView, cmuxButtonLook } from "./cmuxAccountView";

const base: AccountsCmux = {
  title: "cmux Account",
  name: null,
  detail: null,
  avatar: null,
  initials: null,
  status: "Signed out",
  statusKind: "quiet",
  busy: false,
  buttons: [],
  note: null,
  error: null,
};
const signedIn: AccountsCmux = {
  ...base,
  name: "Sam Okafor",
  detail: "sam@example.com",
  initials: "SO",
  statusKind: "success",
};
const busy = {
  busy: true,
  status: "Signing in…",
  statusKind: "neutral" as const,
  note: "Finish signing in in your browser. If no page opened, choose Open in Browser.",
};

test("signed out: Not signed in, the backend line, the failure", () => {
  expect(cmuxAccountView({ ...base, note: "Cloud backend: dev", error: "Sign-in did not finish. Try again." })).toEqual(
    {
      phase: "signedOut",
      mark: "placeholder",
      title: "Not signed in",
      lines: ["Cloud backend: dev"],
      error: "Sign-in did not finish. Try again.",
    },
  );
});

test("signing in: the spinner and one status line; the host's repeated hint is left out", () => {
  expect(cmuxAccountView({ ...base, ...busy })).toEqual({
    phase: "signingIn",
    mark: "progress",
    title: "Waiting for sign-in in your browser…",
    lines: [],
    error: null,
  });
});

test("switching: the old account only as the one that stays signed in", () => {
  const view = cmuxAccountView({ ...signedIn, ...busy });
  expect(view.phase).toBe("switching");
  expect(view.mark).toBe("progress");
  expect(view.title).toBe("Waiting for sign-in in your browser…");
  expect(view.lines).toEqual(["You stay signed in as Sam Okafor until you finish."]);
  expect(cmuxAccountView({ ...base, detail: "a@b.co", ...busy }).lines).toEqual([
    "You stay signed in as a@b.co until you finish.",
  ]);
});

test("signed in: name, then email; a failed switch keeps the account and adds the failure", () => {
  expect(cmuxAccountView({ ...signedIn, error: "Sign-in did not finish. Try again." })).toEqual({
    phase: "signedIn",
    mark: "account",
    title: "Sam Okafor",
    lines: ["sam@example.com"],
    error: "Sign-in did not finish. Try again.",
  });
  expect(cmuxAccountView({ ...signedIn, name: null }).title).toBe("sam@example.com");
  expect(cmuxAccountView({ ...signedIn, name: null }).lines).toEqual([]);
});

test("buttons: Sign In primary, Open in Browser a link, Cancel plain, Sign Out destructive", () => {
  const b = (id: string, destructive = false) => ({ id, title: id, disabled: false, help: null, destructive });
  expect(cmuxButtonLook(b("cmux.signIn"))).toEqual({ variant: "solid", danger: false, link: false });
  expect(cmuxButtonLook(b("cmux.continueInBrowser"))).toEqual({ variant: "ghost", danger: false, link: true });
  expect(cmuxButtonLook(b("cmux.cancelSignIn"))).toEqual({ variant: "subtle", danger: false, link: false });
  expect(cmuxButtonLook(b("cmux.signOut", true))).toEqual({ variant: "subtle", danger: true, link: false });
});
