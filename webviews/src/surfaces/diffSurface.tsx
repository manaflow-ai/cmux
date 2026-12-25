import { RouterProvider } from "@tanstack/react-router";
import { createRoot } from "react-dom/client";
import { App } from "../App";
import {
  applyDiffViewerAppearance,
  followHostTerminalTheme,
  resolveDiffViewerAppearance,
  setDiffChangeColors,
} from "../appearance";
import { installSolidBackdrop } from "../backdrop";
import { diffPageFontZoom } from "../diff-viewer/fontZoom";
import { createDiffViewerLabelResolver, loadDiffViewerLabels, shouldAssertMissingLabels } from "../labels";
import { installDiffLanguageHostAPI } from "../diff-languages/host";
import { diffPageClient } from "../diff/page";
import { bootPageDiff } from "../diff/pageBoot";
import { createWebviewsRouter } from "../router";
import { appPopupHost } from "../pages/shared/pagePopupHost";
import { UiProvider } from "../ui/UiProvider";
import { applyDiffViewerStatusToDocument, initialDiffViewerStatus } from "../status";
import diffViewerStyles from "../styles.css?inline";
import gitStyles from "../agent-session/acpmux/changes/git.css?inline";
import type { DiffViewerConfig } from "../types";
import { sanitizeViewerPrefs } from "../viewer-prefs";
import { installWebviewStyles } from "./installWebviewStyles";
import { markDiffOpen } from "../diff-viewer/openTiming";

/** The empty state's theme listener, stopped when the viewer renders. */
let stopFollowingEmpty: (() => void) | undefined;

/** The config the classic host (and the dev server) embeds in the page, or null. */
export function readEmbeddedConfig(doc: Document = document): DiffViewerConfig | null {
  const element = doc.getElementById("cmux-diff-viewer-config");
  if (!element?.textContent) {
    return null;
  }
  try {
    const parsed: unknown = JSON.parse(element.textContent);
    if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) {
      return null;
    }
    return parsed as DiffViewerConfig;
  } catch {
    return null;
  }
}

/**
 * Boots the diff viewer surface: reads its config, applies appearance/labels/
 * status, then renders the diff `App` through the shared router. Loaded as its
 * own chunk so the agent session surface never ships `@pierre/diffs`.
 *
 * The classic host and the dev server embed the config, and the viewer renders at once. On the
 * shared page host (no embedded config) the viewer asks `cmux.diff.config` and renders when it
 * answers; the returned promise settles then.
 */
export function mountDiffSurface(rootElement: HTMLElement, onFirstScreen?: () => void): Promise<void> {
  markDiffOpen("boot");
  // The chrome follows the app density (pages/shared/pageDensity.css, diff-viewer/density.ts).
  document.documentElement.dataset.pageDensity = "";
  const embedded = readEmbeddedConfig();
  if (embedded) {
    return renderDiffSurface(rootElement, embedded, embedded.payload?.languages).finally(() => onFirstScreen?.());
  }
  const page = diffPageClient();
  if (!page) {
    throw new Error("Missing cmux diff viewer config");
  }
  return bootPageDiff(
    page,
    (config, languages) => renderDiffSurface(rootElement, config, languages),
    undefined,
    undefined,
    async (config) => {
      // The empty state paints with the viewer's look until the user opens a repository. It loads
      // on demand (with the ui wrapper and Base UI), so an open repository never evaluates it.
      installWebviewStyles("diff", diffViewerStyles);
      const empty = await import("../viewer-empty/emptySurface");
      installWebviewStyles("viewer-empty", empty.viewerEmptyStyles);
      installWebviewStyles("ui", empty.uiStyles);
      stopFollowingEmpty?.();
      stopFollowingEmpty = followHostTerminalTheme(() =>
        applyDiffViewerAppearance(resolveDiffViewerAppearance(config.payload?.appearance)),
      );
      installSolidBackdrop();
      const picked = empty.pickDiffConfig(rootElement, page, {
        labels: config.payload?.labels,
        lost: empty.parseDiffLost(config),
      });
      onFirstScreen?.();
      return picked;
    },
    undefined,
    onFirstScreen,
  ).then(() => undefined);
}

/** Applies the config's appearance, labels and status, then renders the viewer. */
export async function renderDiffSurface(
  rootElement: HTMLElement,
  config: DiffViewerConfig,
  languages: unknown,
): Promise<void> {
  markDiffOpen("config");
  await loadDiffViewerLabels();
  installWebviewStyles("diff", diffViewerStyles);
  installWebviewStyles("git", gitStyles);
  installDiffLanguageHostAPI(languages);
  // Code and diff colors follow the terminal theme in place (appearance.ts); the empty state's
  // listener stops first.
  stopFollowingEmpty?.();
  stopFollowingEmpty = undefined;
  // Diff Colors seeds with the other display prefs; the stored prefs re-sync it after boot.
  setDiffChangeColors(sanitizeViewerPrefs(config.payload?.viewerOptions).colors);
  followHostTerminalTheme(() => applyDiffViewerAppearance(resolveDiffViewerAppearance(config.payload?.appearance)));
  // The code's size: the host's appearance size when it sends one, else the chat's (diff-viewer/fontZoom.ts).
  diffPageFontZoom().setHostSize(config.payload?.appearance?.fontSize);
  installSolidBackdrop();
  if (typeof config.payload?.title === "string" && config.payload.title.trim() !== "") {
    document.title = config.payload.title;
  }
  const label = createDiffViewerLabelResolver(config.payload?.labels, {
    assertMissing: shouldAssertMissingLabels(),
  });
  const initialStatus = initialDiffViewerStatus(config, label);
  document.body.dataset.filesHidden = "false";
  applyDiffViewerStatusToDocument(initialStatus);
  const router = createWebviewsRouter(() => <App config={config} initialStatus={initialStatus} />);
  markDiffOpen("render");
  createRoot(rootElement).render(
    <UiProvider container={rootElement} popupHost={appPopupHost(diffPageClient())}>
      <RouterProvider router={router} />
    </UiProvider>,
  );
}
