import { afterEach, describe, expect, test } from "bun:test";
import { renderToStaticMarkup } from "react-dom/server";
import { setExperimentSwitches } from "../../../experiments/switches";
import { FileKindIcon } from "./FileKindIcon";
import { FileKindIconArmContext, type LanguageIconArm } from "./fileKindIconModel";

afterEach(() => setExperimentSwitches({}));

describe("FileKindIcon", () => {
  test("preserves the generic typed default arm while experiments.fileLanguageIcons is off", () => {
    const html = renderToStaticMarkup(
      <FileKindIcon path="/repo/crates/agent/src/agent_guidance.rs" className="cv-chip__icon" />,
    );
    expect(html).toContain("cv-file-kind--code");
    expect(html).not.toContain("cv-file-lang");
  });

  test("switches to crisp 14px brand-colored language glyphs when experiments.fileLanguageIcons is enabled", () => {
    setExperimentSwitches({ fileLanguageIcons: true });
    const html = renderToStaticMarkup(
      <FileKindIcon path="/repo/crates/agent/src/agent_guidance.rs" className="cv-chip__icon" />,
    );
    expect(html).toContain("cv-file-kind--code");
    expect(html).toContain("cv-file-lang--rust");
    expect(html).toContain("cv-file-lang--lang-brand");
    expect(html).toContain('width="14"');
    expect(html).toContain('height="14"');
  });

  for (const arm of ["lang-brand", "lang-muted", "lang-mono"] as const satisfies readonly LanguageIconArm[]) {
    test(`renders crisp 14px language glyphs for the ${arm} arm`, () => {
      const rustHtml = renderToStaticMarkup(
        <FileKindIconArmContext.Provider value={arm}>
          <FileKindIcon path="/repo/crates/agent/src/code_mode.rs:204-301" className="cv-chip__icon" />
        </FileKindIconArmContext.Provider>,
      );
      expect(rustHtml).toContain("cv-file-kind--code");
      expect(rustHtml).toContain("cv-file-lang--rust");
      expect(rustHtml).toContain(`cv-file-lang--${arm}`);
      expect(rustHtml).toContain('width="14"');
      expect(rustHtml).toContain('height="14"');

      const swiftHtml = renderToStaticMarkup(
        <FileKindIconArmContext.Provider value={arm}>
          <FileKindIcon path="/repo/Sources/FilePageProvider.swift" className="cv-chip__icon" />
        </FileKindIconArmContext.Provider>,
      );
      expect(swiftHtml).toContain("cv-file-lang--swift");

      const fallbackHtml = renderToStaticMarkup(
        <FileKindIconArmContext.Provider value={arm}>
          <FileKindIcon path="/repo/Makefile" className="cv-chip__icon" />
        </FileKindIconArmContext.Provider>,
      );
      expect(fallbackHtml).toContain("cv-file-lang--doc");
      expect(fallbackHtml).toContain("cv-file-kind--doc");
    });
  }
});
