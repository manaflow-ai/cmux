import { describe, expect, test } from "bun:test";
import { deriveAppTheme, contrastReport, resolvedPalette } from "../src/theme/appTheme";
import { promptText, withoutAttachedFileNotes, pasteIsOnlyFileNames } from "../src/agent-session/acpmux/attachments";
import { commandAction } from "../src/agent-session/acpmux/conversation/commandActions";

describe("wave 188 120Hz perf parity", () => {
  test("appTheme deriveAppTheme meets all contract pairs and resolves palette", () => {
    const colors = {
      background: "#1e1e2e",
      foreground: "#cdd6f4",
      palette: ["#45475a", "#f38ba8", "#a6e3a1", "#f9e2af", "#89b4fa", "#f5c2e7", "#94e2d5", "#bac2de"],
    };
    const palette = resolvedPalette(colors);
    expect(palette.length).toBe(16);
    const theme = deriveAppTheme(colors, "neutral");
    const report = contrastReport(theme);
    expect(report.length).toBeGreaterThan(0);
    expect(report.every((r) => r.pass)).toBe(true);
  });

  test("attachments promptText, withoutAttachedFileNotes, and pasteIsOnlyFileNames", () => {
    const out = promptText("hello", [
      { id: "t1", kind: "text", name: "a.ts", text: "const x = 1;", size: 12 },
      { id: "l1", kind: "link", name: "doc.pdf", path: "/tmp/doc.pdf", mimeType: "application/pdf", size: 42 },
    ] as unknown as Parameters<typeof promptText>[1]);
    expect(out).toContain("hello");
    expect(out).toContain("a.ts\n```ts\nconst x = 1;\n```");
    expect(out).toContain("Attached file: doc.pdf (application/pdf, 42 bytes). Read the linked file with your tools.");

    const plain = "hello world\nno notes here";
    expect(withoutAttachedFileNotes(plain)).toBe(plain);
    expect(withoutAttachedFileNotes(out)).not.toContain("Attached file: doc.pdf");

    const dt = {
      files: [{ name: "photo.png" }],
      types: ["text/plain"],
      getData: (type: string) => (type === "text/plain" ? "photo.png" : ""),
    } as unknown as DataTransfer;
    expect(pasteIsOnlyFileNames(dt)).toBe(true);
  });

  test("commandActions parses sed, grep, cat heredoc, and lane-gh rules", () => {
    expect(commandAction("grep -e foo file.ts")?.key).toBe("command.searched");
    expect(commandAction("grep -e foo -e bar file.ts")).toBeUndefined();
    expect(commandAction("lane-gh push manaflow-ai/cmux lane/test")?.key).toBe("command.git.pushBranch");
    expect(commandAction("lane-gh push manaflow-ai/cmux lane/test --force")).toBeUndefined();
    expect(commandAction("lane-gh search manaflow-ai/cmux perf wave")?.key).toBe("command.searchedGithub");
  });
});
