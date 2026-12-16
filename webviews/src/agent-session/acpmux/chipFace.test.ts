import { expect, test } from "bun:test";
import { chipFace, harnessFace, modelFace } from "./chipFace";

test("Gemini models served through Antigravity show the Gemini icon in the composer pill", () => {
  expect(modelFace("gemini-3.1-pro", "Gemini 3.1 Pro", "antigravity").mark).toBe("gemini");
  expect(modelFace("gemini-2.5-flash", "Gemini 2.5 Flash", "agy").mark).toBe("gemini");
  // Opaque wire model ids whose display name is Gemini also resolve to the Gemini sparkle icon.
  expect(modelFace("MODEL_PLACEHOLDER_M37", "Gemini 3.1 Pro (High)", "antigravity").mark).toBe("gemini");
  expect(chipFace("gemini-3.1-pro", "Gemini 3.1 Pro", "antigravity").mark).toBe("gemini");
});

test("non-Gemini models on Antigravity and harness-only faces keep the Antigravity icon", () => {
  expect(modelFace("claude-sonnet-5-5", "Sonnet 5.5", "antigravity").mark).toBe("antigravity");
  expect(harnessFace("antigravity", "Antigravity").mark).toBe("antigravity");
  expect(chipFace(undefined, "Antigravity", "antigravity").mark).toBe("antigravity");
});

test("other harnesses keep existing provider/harness icon rules", () => {
  expect(modelFace("gemini-2.5-pro", "Gemini 2.5 Pro", "gemini").mark).toBe("gemini");
  expect(modelFace("gemini-2.5-pro", "Gemini 2.5 Pro", "opencode").mark).toBe("opencode");
  expect(modelFace("gpt-5", "GPT-5", "codex").mark).toBe("openai");
  expect(modelFace("claude-opus-5-5", "Opus 5.5", "claude").mark).toBe("claude");
});
