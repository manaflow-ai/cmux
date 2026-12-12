// The seed a new chat's adopt event carries (newtab/seedAdoption.ts `seedAdoption`), read by the
// names the handshake has (AgentPaneHandshake.swift): what a prewarmed page takes after its handshake.
import { expect, test } from "bun:test";
import { seedAdoption } from "../src/agent-session/acpmux/newtab/seedAdoption";

test("the seed's fields are read as the handshake's", () => {
  expect(
    seedAdoption({
      protocolVersion: 2,
      transport: "acpmux-bridge",
      newSession: true,
      cwd: "/tmp/project",
      draft: "look at this",
      prompt: "fix the test",
      promptAttachments: [{ id: "a1" }],
      promptTicket: { promptId: "p1", ticket: "t1" },
      harness: "codex",
      model: "gpt",
      effort: "high",
      chooseFolder: true,
      githubRepository: "manaflow-ai/cmux",
      tab: "tab_1",
    }),
  ).toEqual({
    cwd: "/tmp/project",
    draft: "look at this",
    prompt: "fix the test",
    promptAttachments: [{ id: "a1" }],
    promptTicket: { promptId: "p1", ticket: "t1" },
    harness: "codex",
    model: "gpt",
    effort: "high",
    chooseFolder: true,
    githubRepository: "manaflow-ai/cmux",
  } as never);
});

test("a seed with no field is a new chat with no folder and an empty composer", () => {
  expect(seedAdoption({ protocolVersion: 2, transport: "acpmux-bridge", newSession: true })).toEqual({
    chooseFolder: false,
  });
});

test("a ticket without its prompt is dropped, and blank text is no draft", () => {
  expect(seedAdoption({ draft: "   ", promptTicket: { promptId: "p1", ticket: "t1" } })).toEqual({
    chooseFolder: false,
  });
  expect(seedAdoption({ prompt: "go", promptTicket: { promptId: "p1" } })).toEqual({
    prompt: "go",
    chooseFolder: false,
  });
});

test("a detail that is no object hands nothing", () => {
  expect(seedAdoption(undefined)).toBeUndefined();
  expect(seedAdoption(null)).toBeUndefined();
  expect(seedAdoption("seed")).toBeUndefined();
  expect(seedAdoption([{ cwd: "/tmp" }])).toBeUndefined();
});
