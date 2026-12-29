// l10n-allow-file: test fixtures and behavioral assertions, not shipped UI.
import { describe, expect, test } from "bun:test";
import { previewNonce, svgPreviewHeight } from "../src/agent-session/acpmux/conversation/previewDocument";

describe("previewDocument hot-path allocation cuts", () => {
  test("previewNonce produces 32 lowercase hex characters via precomputed byte table", () => {
    const a = previewNonce();
    const b = previewNonce();
    expect(a).toMatch(/^[0-9a-f]{32}$/);
    expect(b).toMatch(/^[0-9a-f]{32}$/);
    expect(a).not.toBe(b);
  });

  test("svgPreviewHeight parses viewBox with spaces/commas and falls back to width/height cleanly", () => {
    expect(svgPreviewHeight('<svg viewBox="0, 0, 200, 100" width="200" height="100"></svg>', 48, 480)).toBe(
      "clamp(48px, round(min(200px, 100cqw - 28px) * 0.5 + 24px, 1px), 480px)",
    );
    expect(svgPreviewHeight('<svg viewBox="0 0 100 200" width="100%"></svg>', 48, 480)).toBe(
      "clamp(48px, round((100cqw - 28px) * 2 + 24px, 1px), 480px)",
    );
    // Missing width defaults to full container width.
    expect(svgPreviewHeight('<svg viewBox="0 0 200 100"></svg>', 48, 480)).toBe(
      "clamp(48px, round((100cqw - 28px) * 0.5 + 24px, 1px), 480px)",
    );
    // Malformed viewBox falls back to numeric width/height attributes.
    expect(svgPreviewHeight('<svg viewBox="bad" width="200" height="100"></svg>', 48, 480)).toBe(
      "clamp(48px, round(min(200px, 100cqw - 28px) * 0.5 + 24px, 1px), 480px)",
    );
    // Zero viewBox dimension falls back to numeric width/height.
    expect(svgPreviewHeight('<svg viewBox="0 0 0 100" width="200" height="100"></svg>', 48, 480)).toBe(
      "clamp(48px, round(min(200px, 100cqw - 28px) * 0.5 + 24px, 1px), 480px)",
    );
    // Unsupported width unit returns undefined.
    expect(svgPreviewHeight('<svg width="10em" viewBox="0 0 200 100"></svg>', 48, 480)).toBeUndefined();
  });
});
