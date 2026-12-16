import { expect, test } from "bun:test";
import { type PickerLoginCatalogEntry, resolveEntryLogin } from "./modelPickerState";
import { signedInAccountFamilies } from "./signIn";

test("signedInAccountFamilies names families with an enabled signed-in route or CLI login", () => {
  const families = signedInAccountFamilies({
    routes: [
      { id: "agy-work", enabled: true, signedIn: true, families: ["antigravity"] },
      { id: "codex-off", enabled: false, signedIn: true, families: ["codex"] },
      { id: "grok-out", enabled: true, signedIn: false, families: ["grok"] },
    ],
    builtins: {
      claude: { enabled: true, signedIn: true, email: "a@example.com" },
      gemini: { enabled: false, signedIn: true },
      copilot: { signedIn: false },
    },
  });
  expect([...families].sort()).toEqual(["antigravity", "claude"]);
  expect(signedInAccountFamilies(undefined).size).toBe(0);
  expect(signedInAccountFamilies({ routes: "nope", builtins: null }).size).toBe(0);
});

const agy = {
  id: "antigravity",
  ids: ["antigravity"],
  family: "antigravity",
  models: [],
  login: "agy login",
} as const;
const noModels = () => true;

test("resolveEntryLogin offers no Log In to a family with a signed-in account (cmux#85664)", () => {
  const catalog: PickerLoginCatalogEntry[] = [];
  const signedInFamilies = new Set(["antigravity"]);
  // The built-in CLI home found signed out.
  expect(
    resolveEntryLogin({ ...agy }, { catalog, signedOut: { antigravity: "agy login" }, signedInFamilies }, noModels),
  ).toBeUndefined();
  // A probe's sign-in refusal.
  expect(resolveEntryLogin({ ...agy, signInRefusal: true }, { catalog, signedInFamilies }, noModels)).toBeUndefined();
  // Unknown health and no models yet.
  expect(
    resolveEntryLogin({ ...agy }, { catalog, harnessAuth: { antigravity: "unknown" }, signedInFamilies }, noModels),
  ).toBeUndefined();
  // Without one, each still asks.
  expect(resolveEntryLogin({ ...agy }, { catalog, signedOut: { antigravity: "agy login" } }, noModels)).toBe(
    "agy login",
  );
  expect(resolveEntryLogin({ ...agy, signInRefusal: true }, { catalog }, noModels)).toBe("agy login");
});

test("resolveEntryLogin: a bound family route covers a built-in signed out or a probe's refusal", () => {
  const catalog: PickerLoginCatalogEntry[] = [];
  const activeFamilyRoutes = new Set(["antigravity"]);
  expect(
    resolveEntryLogin({ ...agy }, { catalog, signedOut: { antigravity: "agy login" }, activeFamilyRoutes }, noModels),
  ).toBeUndefined();
  expect(resolveEntryLogin({ ...agy, signInRefusal: true }, { catalog, activeFamilyRoutes }, noModels)).toBeUndefined();
});
