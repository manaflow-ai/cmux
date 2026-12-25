import { describe, expect, test } from "bun:test";
import { fileKind, fileLang, isLanguageIconArm, type FileLang } from "./fileKindIconModel";

describe("fileKind", () => {
  test("classifies code, log, and doc extensions while ignoring line and range suffixes", () => {
    expect(fileKind("crates/agent/src/agent_guidance.rs")).toBe("code");
    expect(fileKind("crates/agent/src/code_mode.rs:204-301")).toBe("code");
    expect(fileKind("webviews/src/RenderCard.tsx:42:8")).toBe("code");
    expect(fileKind("logs/server.log")).toBe("log");
    expect(fileKind("docs/motion_previews_gifs.md")).toBe("doc");
    expect(fileKind("assets/preview.png?raw=1")).toBe("doc");
  });
});

describe("fileLang", () => {
  test("maps core developer file extensions and ignores line ranges and queries", () => {
    const cases: readonly [string, FileLang][] = [
      ["/repo/crates/agent/src/agent_guidance.rs", "rust"],
      ["/repo/crates/agent/src/code_mode.rs:204-301", "rust"],
      ["/repo/Sources/FilePageProvider.swift", "swift"],
      ["/repo/webviews/src/RenderCard.tsx", "typescript"],
      ["/repo/webviews/src/model.ts:18", "typescript"],
      ["/repo/webviews/src/runtime.mjs", "javascript"],
      ["/repo/webviews/src/legacy.jsx", "javascript"],
      ["/repo/tools/sync_worker.py", "python"],
      ["/repo/cmd/router.go", "go"],
      ["/repo/docs/motion_previews_gifs.md", "markdown"],
      ["/repo/outputs/side-by-side-dark.html", "html"],
      ["/repo/webviews/src/chips.css", "css"],
      ["/repo/package.json", "data"],
      ["/repo/Cargo.toml", "data"],
      ["/repo/config/settings.yaml", "data"],
      ["/repo/scripts/deploy.sh", "shell"],
      ["/repo/scripts/env.zsh", "shell"],
      ["/repo/db/schema.sql", "sql"],
      ["/repo/assets/preview.png", "image"],
      ["/repo/assets/icon.svg", "image"],
      ["/repo/assets/demo.mov", "video"],
      ["/repo/logs/server.log", "log"],
      ["/repo/docs/notes.txt", "text"],
      ["/repo/native/parser.cpp", "code"],
      ["/repo/Makefile", "doc"],
    ];
    for (const [input, expected] of cases) {
      expect(fileLang(input)).toBe(expected);
    }
  });

  test("identifies the three language icon experiment arms", () => {
    expect(isLanguageIconArm("lang-brand")).toBe(true);
    expect(isLanguageIconArm("lang-muted")).toBe(true);
    expect(isLanguageIconArm("lang-mono")).toBe(true);
    expect(isLanguageIconArm("typed")).toBe(false);
    expect(isLanguageIconArm("page")).toBe(false);
  });
});
