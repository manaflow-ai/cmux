import { expect, test } from "bun:test";
import path from "node:path";
import { buildGalleryCard, DEFAULT_MAX_HTML_BYTES, parseRenderCardArgs } from "../scripts/gallery/render-card";
import { requireBrowserLane } from "./support/requireBrowserLane";

await requireBrowserLane("gallery pane snapshots", () => {
  test("a setup yields only a scriptless, full-height pane image within the render budget", async () => {
    const setup = path.resolve(import.meta.dir, "../../examples/looks/basalt");
    const result = await buildGalleryCard(
      parseRenderCardArgs([
        "agent-pane.streaming-thought/gemini",
        "--snapshot",
        "--setup",
        setup,
        "--scheme",
        "light",
        "--width",
        "normal",
      ]),
    );
    expect(result.bytes).toBeLessThanOrEqual(DEFAULT_MAX_HTML_BYTES);
    expect(result.html).not.toMatch(/<script|agentPane\.|cmux-setup|basalt/i);
    expect(result.html).toContain('width="760" height="380"');
    const image = Buffer.from(/data:image\/png;base64,([^"]+)/.exec(result.html)![1]!, "base64");
    expect(image.readUInt32BE(16)).toBe(1520);
    expect(image.readUInt32BE(20)).toBe(760);
  }, 90_000);
});
