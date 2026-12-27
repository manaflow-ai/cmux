// Verifies that heavy non-first-frame agent-pane modules (MarkdownField/Milkdown+ProseMirror,
// ModelPicker+QuickModelColumns+search/engine, LocationPickerCombobox+ui/Combobox, ThreadMinimap,
// ChatFindBar, SceneRenderer/panels, WorkflowSideTab, ArtifactPanel, AnnotationOverlay) stay out
// of pane.js's eager static import closure and keep loading cleanly via lazyChunk.
import { describe, expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import path from "node:path";
import {
  loadAnnotationOverlay,
  loadArtifactPanel,
  loadChatFindBar,
  loadLocationPickerCombobox,
  loadMarkdownField,
  loadModelPicker,
  loadNewTabAppSlot,
  loadScenePanels,
  loadThreadMinimap,
  loadWorkflowSideTab,
  loadedAnnotationOverlay,
  loadedArtifactPanel,
  loadedChatFindBar,
  loadedLocationPickerCombobox,
  loadedMarkdownField,
  loadedModelPicker,
  loadedNewTabAppSlot,
  loadedScenePanels,
  loadedThreadMinimap,
  loadedWorkflowSideTab,
} from "../src/agent-session/acpmux/lazyAgentPaneChunks";

const webviews = path.resolve(import.meta.dir, "..");
const entry = path.join(webviews, "src/agent-session/acpmux/main.tsx");

const classicJsx = { compilerOptions: { jsx: "react" as const } };
const transpilers = {
  ts: new Bun.Transpiler({ loader: "ts", tsconfig: classicJsx }),
  tsx: new Bun.Transpiler({ loader: "tsx", tsconfig: classicJsx }),
};

function staticClosure(start: string): Set<string> {
  const seen = new Set([start]);
  const queue = [start];
  while (queue.length) {
    const file = queue.shift()!;
    const ext = path.extname(file);
    if (ext !== ".ts" && ext !== ".tsx") continue;
    const imports = transpilers[ext === ".tsx" ? "tsx" : "ts"].scanImports(readFileSync(file, "utf8"));
    for (const item of imports) {
      if (item.kind !== "import-statement" || !item.path.startsWith(".")) continue;
      let resolved: string;
      try {
        resolved = Bun.resolveSync(item.path, path.dirname(file));
      } catch {
        continue;
      }
      if (seen.has(resolved) || resolved.includes("/node_modules/")) continue;
      seen.add(resolved);
      queue.push(resolved);
    }
  }
  return seen;
}

describe("agent-pane cold-open lazy splits", () => {
  test("heavy non-first-frame modules stay out of pane.js eager static closure", () => {
    const closure = staticClosure(entry);
    expect(closure.size).toBeGreaterThan(500);
    const mustBeLazy = [
      "src/agent-session/acpmux/MarkdownField.tsx",
      "src/agent-session/acpmux/ModelPicker.tsx",
      "src/agent-session/acpmux/QuickModelColumns.tsx",
      "src/agent-session/acpmux/QuickModelMenu.tsx",
      "src/agent-session/acpmux/modelSearch.ts",
      "src/search/engine.ts",
      "src/agent-session/acpmux/LocationPickerCombobox.tsx",
      "src/ui/Combobox.tsx",
      "src/agent-session/acpmux/threadMinimap/ThreadMinimap.tsx",
      "src/agent-session/acpmux/conversation/ChatFindBar.tsx",
      "src/apps/scene/panels.tsx",
      "src/apps/scene/SceneRenderer.tsx",
      "src/agent-session/acpmux/newtab/NewTabAppSlot.tsx",
      "src/agent-session/acpmux/summary/WorkflowSideTab.tsx",
      "src/agent-session/acpmux/conversation/ArtifactPanel.tsx",
      "src/annotations/AnnotationOverlay.tsx",
    ];
    for (const rel of mustBeLazy) {
      expect({ file: rel, eager: closure.has(path.join(webviews, rel)) }).toEqual({ file: rel, eager: false });
    }
  });

  test("all lazyChunk loaders resolve their modules and populate cached getters", async () => {
    const [
      markdownField,
      modelPicker,
      locationCombobox,
      threadMinimap,
      chatFindBar,
      workflowSideTab,
      artifactPanel,
      newTabAppSlot,
      scenePanels,
      annotationOverlay,
    ] = await Promise.all([
      loadMarkdownField(),
      loadModelPicker(),
      loadLocationPickerCombobox(),
      loadThreadMinimap(),
      loadChatFindBar(),
      loadWorkflowSideTab(),
      loadArtifactPanel(),
      loadNewTabAppSlot(),
      loadScenePanels(),
      loadAnnotationOverlay(),
    ]);

    expect(typeof markdownField.MarkdownField).toBe("object");
    expect(loadedMarkdownField()).toBe(markdownField);
    expect(typeof modelPicker.ModelPicker).toBe("function");
    expect(loadedModelPicker()).toBe(modelPicker);
    expect(typeof locationCombobox.LocationPickerCombobox).toBe("function");
    expect(loadedLocationPickerCombobox()).toBe(locationCombobox);
    expect(typeof threadMinimap.ThreadMinimap).toBe("function");
    expect(loadedThreadMinimap()).toBe(threadMinimap);
    expect(typeof chatFindBar.ChatFindBar).toBe("function");
    expect(loadedChatFindBar()).toBe(chatFindBar);
    expect(typeof workflowSideTab.WorkflowSideTab).toBe("function");
    expect(loadedWorkflowSideTab()).toBe(workflowSideTab);
    expect(typeof artifactPanel.ArtifactPanel).toBe("function");
    expect(loadedArtifactPanel()).toBe(artifactPanel);
    expect(typeof newTabAppSlot.NewTabAppSlot).toBe("function");
    expect(loadedNewTabAppSlot()).toBe(newTabAppSlot);
    expect(typeof scenePanels.SceneMount).toBe("function");
    expect(loadedScenePanels()).toBe(scenePanels);
    expect(typeof annotationOverlay.AnnotationOverlay).toBe("function");
    expect(loadedAnnotationOverlay()).toBe(annotationOverlay);
  });
});
