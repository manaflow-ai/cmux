// People's settings readers (teamSettingsModel.ts): the customization page and the handoff answer
// narrow to their shapes, a refused write names why (server/team_settings.rs), and a write starts
// from the stored choice of its scope.
import { expect, test } from "bun:test";
import {
  editableScopes,
  readCustomization,
  readHandoff,
  settingsReason,
  togglePin,
  withLabel,
  type CustomizationPage,
} from "./teamSettingsModel";

const page = (over: Partial<CustomizationPage> = {}): CustomizationPage => {
  const read = readCustomization({
    teamId: "core",
    effective: { spacesFirst: ["s-team"], sections: [], notify: "inbox", composeMode: "ask", agentLabels: {} },
    team: { spacesFirst: ["s-team"] },
    person: {},
    spaces: [],
    agents: [],
    canEditPerson: true,
    canEditTeam: false,
    truncated: false,
  });
  if (!read) throw new Error("page did not read");
  return { ...read, ...over };
};

test("a refused write names its reason; read reasons stay People's", () => {
  expect(settingsReason({ code: -32602, message: "x", data: { reason: "customization_not_admin" } })).toBe("notAdmin");
  expect(settingsReason({ code: -32602, message: "x", data: { reason: "customization_person_only" } })).toBe(
    "personOnly",
  );
  expect(settingsReason({ code: -32602, message: "x", data: { reason: "customization_too_large" } })).toBe("refused");
  expect(settingsReason({ code: -32602, message: "x", data: { reason: "team_messaging_disabled" } })).toBe("off");
  expect(settingsReason({ code: -32601, message: "Method not found" })).toBe("older");
});

test("the page reads; a shape without effective does not", () => {
  expect(page().person).toEqual({});
  expect(readCustomization({ teamId: "core" })).toBeUndefined();
  expect(editableScopes(page())).toEqual(["person"]);
  expect(editableScopes(page({ canEditTeam: true }))).toEqual(["person", "team"]);
  expect(editableScopes(page({ canEditPerson: false }))).toEqual([]);
});

test("the handoff's four answers read, loop stop included", () => {
  const ref = { kind: "thread", source: "cmux", id: "t-1" };
  const slack = { kind: "slackThread", source: "slack", id: "T/C/1" };
  expect(readHandoff({ handoff: "open", slack, thread: ref, readable: false })).toEqual({
    handoff: "open",
    slack,
    thread: ref,
    readable: false,
  });
  expect(readHandoff({ handoff: "unbound", slack })?.handoff).toBe("unbound");
  expect(readHandoff({ handoff: "echo", generation: 3 })).toEqual({ handoff: "echo" });
  expect(readHandoff({ handoff: "invalid" })).toEqual({ handoff: "invalid" });
  expect(readHandoff({ handoff: "open" })).toBeUndefined();
});

test("a person's first pin starts from the pins in force; the team's from its own", () => {
  expect(togglePin(page(), "person", "s-mine").spacesFirst).toEqual(["s-team", "s-mine"]);
  expect(togglePin(page(), "person", "s-team").spacesFirst).toEqual([]);
  expect(togglePin(page({ team: {} }), "team", "s-x").spacesFirst).toEqual(["s-x"]);
  expect(togglePin(page({ person: { spacesFirst: ["a"], notify: "digest" } }), "person", "b")).toEqual({
    spacesFirst: ["a", "b"],
    notify: "digest",
  });
});

test("a blank label clears it", () => {
  const p = page({ person: { agentLabels: { "a-1": "Reviewer" } } });
  expect(withLabel(p, "person", "a-1", "  ").agentLabels).toEqual({});
  expect(withLabel(p, "person", "a-2", " CI ").agentLabels).toEqual({ "a-1": "Reviewer", "a-2": "CI" });
});
