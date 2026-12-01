// cmux#68789: an Antigravity chat on Gemini 4 Neon never started. `agy acp` signed in with a Google
// account does not offer Neon and answers `session/set_model` with "Unknown model ID: gemini-4-neon";
// acpmux fails the start with it. The pane's card read only "Antigravity couldn't start.", and the
// picker named the model "4 Neon" (the catalog's short name drops "Gemini ").
import { describe, expect, test } from "bun:test";
import { failureKind, failureRecovery } from "./failureCopy";
import { readableShortName, shortModelName } from "./composerPickerModel";
import { startFailureView } from "./startFailure";
import type { Translate } from "./i18n";

const t: Translate = ((key: string, params?: Record<string, string>) =>
  `${key}${params ? JSON.stringify(params) : ""}`) as Translate;

const REFUSAL =
  'model "gemini-4-neon" for antigravity: Unknown model ID: gemini-4-neon; models: gemini-4-hydrogen, gemini-3.8-flash';

describe("a harness that does not offer the chat's model", () => {
  test("reads as a model that is no longer offered, with Switch model", () => {
    expect(failureKind(REFUSAL)).toBe("model-not-found");
    expect(failureKind("Unknown model ID: gemini-4-neon")).toBe("model-not-found");
    expect(failureKind("unrecognized_model")).toBe("model-not-found");
    expect(failureRecovery("model-not-found")).toBe("switch-model");
  });
  test("the start card says so, not \"couldn't start\", and keeps agy's words under Details", () => {
    const view = startFailureView(t, { harness: "antigravity", name: "Antigravity", error: REFUSAL });
    expect(view.sentence).toContain("turn.failure.modelNotFound");
    expect(view.sentence).not.toContain("spawnFailed");
    expect(view.detail).toContain("Unknown model ID: gemini-4-neon");
  });
  test("other start failures are not model refusals", () => {
    expect(failureKind("spawn agy ENOENT")).not.toBe("model-not-found");
    expect(failureKind("the model is thinking")).not.toBe("model-not-found");
  });
});

describe("picker names", () => {
  test("a short name that starts with a digit keeps the full name", () => {
    expect(readableShortName("4 Neon")).toBeUndefined();
    expect(shortModelName("Gemini 4 Neon", "4 Neon", "Antigravity")).not.toBe("4 Neon");
  });
  test("a short name that reads as a name still shortens", () => {
    expect(readableShortName("Opus 5.5")).toBe("Opus 5.5");
    expect(shortModelName("Claude Opus 5.5", "Opus 5.5", "Claude Code")).toBe("Opus 5.5");
  });
});
