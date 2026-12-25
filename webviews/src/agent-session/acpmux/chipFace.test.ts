import { expect, test } from "bun:test";
import { chipFace, harnessFace, modelFace } from "./chipFace";

test("models served through Antigravity show their own pure model brand icon in the composer pill", () => {
  // Gemini models (canonical and opaque wire ids)
  expect(modelFace("gemini-3.1-pro", "Gemini 3.1 Pro", "antigravity").mark).toBe("gemini");
  expect(modelFace("gemini-2.5-flash", "Gemini 2.5 Flash", "agy").mark).toBe("gemini");
  expect(modelFace("MODEL_PLACEHOLDER_M37", "Gemini 3.1 Pro (High)", "antigravity").mark).toBe("gemini");
  expect(chipFace("gemini-3.1-pro", "Gemini 3.1 Pro", "antigravity").mark).toBe("gemini");

  // Claude models (canonical, alias, and opaque wire ids)
  expect(modelFace("claude-sonnet-4-6", "Claude Sonnet 4.6 (Thinking)", "antigravity").mark).toBe("claude");
  expect(modelFace("claude-opus-4-6-thinking", "Opus 4.6", "agy").mark).toBe("claude");
  expect(modelFace("MODEL_PLACEHOLDER_M35", "Claude Sonnet 4.6 (Thinking)", "antigravity").mark).toBe("claude");
  expect(chipFace("claude-sonnet-5-5", "Sonnet 5.5", "antigravity").mark).toBe("claude");

  // OpenAI / GPT / Codex models (canonical and opaque wire ids)
  expect(modelFace("gpt-oss-120b-medium", "GPT-OSS 120B (Medium)", "antigravity").mark).toBe("openai");
  expect(modelFace("gpt-5", "GPT-5", "antigravity").mark).toBe("openai");
  expect(modelFace("codex-5.3", "Codex 5.3", "agy").mark).toBe("openai");
  expect(modelFace("MODEL_PLACEHOLDER_M40", "GPT-OSS 120B (Medium)", "antigravity").mark).toBe("openai");
  expect(chipFace("gpt-5", "GPT-5", "antigravity").mark).toBe("openai");

  // Other recognized providers served through Antigravity
  expect(modelFace("deepseek-r1", "DeepSeek R1", "antigravity").mark).toBe("deepseek");
  expect(modelFace("grok-4", "Grok 4", "antigravity").mark).toBe("grok");
});

test("Antigravity harness-only faces and unrecognized models keep the Antigravity icon", () => {
  expect(modelFace("default", "Default", "antigravity").mark).toBe("antigravity");
  expect(modelFace("MODEL_PLACEHOLDER_M99", "Custom Model", "antigravity").mark).toBe("antigravity");
  expect(harnessFace("antigravity", "Antigravity").mark).toBe("antigravity");
  expect(chipFace(undefined, "Antigravity", "antigravity").mark).toBe("antigravity");
});

test("other harnesses keep existing provider/harness icon rules", () => {
  expect(modelFace("gemini-2.5-pro", "Gemini 2.5 Pro", "gemini").mark).toBe("gemini");
  expect(modelFace("gemini-2.5-pro", "Gemini 2.5 Pro", "opencode").mark).toBe("opencode");
  expect(modelFace("claude-sonnet-5-5", "Sonnet 5.5", "opencode").mark).toBe("opencode");
  expect(modelFace("claude-opus-5-5", "Opus 5.5", "grok").mark).toBe("grok");
  expect(modelFace("gpt-5", "GPT-5", "codex").mark).toBe("openai");
  expect(modelFace("claude-opus-5-5", "Opus 5.5", "claude").mark).toBe("claude");
});
