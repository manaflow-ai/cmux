import type { Translate } from "../i18n";
import type { QuickAction, QuickActionId, QuickActionMode } from "./quickActions";
import { HEADER_ACTIONS } from "./headerActions";

export interface HeaderQuickTool {
  id: QuickActionId;
  icon: string;
  label: string;
  title?: string;
  pressed?: boolean;
  run?: () => void;
}

export interface HeaderQuickToolsInput {
  actions: readonly QuickAction[];
  tabTools: boolean;
  sideTabs: boolean;
  lit: readonly string[];
  hasChanges: boolean;
  previewUrl?: string;
  onTerminal(mode: QuickActionMode): void;
  onBrowser(mode: QuickActionMode): void;
  onSplitDown?: (mode: QuickActionMode) => void;
  onChanges?: (mode: QuickActionMode) => void;
  onFiles?: (mode: QuickActionMode) => void;
  onPreview?: (url: string | undefined, mode: QuickActionMode) => void;
  onSideTabs?: () => void;
  t: Translate;
}

const FAST_PREVIEW_ADDR_RE =
  /^(https?):\/\/((?:localhost|127\.0\.0\.1|(?!xn--)[a-z0-9-]+(?:\.(?!xn--)[a-z0-9-]+)*\.(?!xn--)[a-z][a-z0-9-]*)(?::([1-9]\d{0,4}))?)(\/[A-Za-z0-9\-._~!$&'()*+,;=:@/]*)?(\?[A-Za-z0-9\-._~!$&()*+,;=:@/?]*)?(?:#.*)?$/i;

function formatPreviewAddress(previewUrl: string): string {
  const fast = FAST_PREVIEW_ADDR_RE.exec(previewUrl);
  if (fast) {
    const scheme = fast[1]!.toLowerCase();
    const portStr = fast[3];
    const port = portStr ? Number(portStr) : 0;
    const rawPath = fast[4] ?? "";
    const defaultPort = (scheme === "http" && port === 80) || (scheme === "https" && port === 443);
    if (port <= 65_535 && !defaultPort && !rawPath.includes("/.")) {
      const path = rawPath === "" || rawPath === "/" ? "" : rawPath;
      const search = fast[5] && fast[5].length > 1 ? fast[5] : "";
      return `${fast[2]!.toLowerCase()}${path}${search}`;
    }
  }
  try {
    const url = new URL(previewUrl);
    return `${url.host}${url.pathname === "/" ? "" : url.pathname}${url.search}`;
  } catch {
    return previewUrl;
  }
}

/// One list of visible quick actions and handlers, shared by the web and native buttons.
export function headerQuickTools(input: HeaderQuickToolsInput): HeaderQuickTool[] {
  const {
    actions,
    tabTools,
    sideTabs,
    lit,
    hasChanges,
    previewUrl,
    onTerminal,
    onBrowser,
    onSplitDown,
    onChanges,
    onFiles,
    onPreview,
    onSideTabs,
    t,
  } = input;
  if (!tabTools) return [];
  const on = (action: string, mode: QuickActionMode) => (mode === "toggle" ? lit.includes(action) : undefined);
  const out: HeaderQuickTool[] = [];
  for (let i = 0; i < actions.length; i += 1) {
    const { id, mode } = actions[i]!;
    switch (id) {
      case "newTab":
        out.push({
          id,
          icon: sideTabs ? "tunable.sidebar" : "action.add",
          label: t(sideTabs ? "header.hideTabs" : "header.newTab"),
          pressed: sideTabs,
          run: onSideTabs,
        });
        break;
      case "changes":
        if (onChanges && (hasChanges || lit.includes(HEADER_ACTIONS.changes))) {
          out.push({
            id,
            icon: "diff.file",
            label: t("header.changes"),
            pressed: on(HEADER_ACTIONS.changes, mode),
            run: () => onChanges(mode),
          });
        }
        break;
      case "files":
        if (onFiles) {
          out.push({
            id,
            icon: "folder",
            label: t("header.files"),
            pressed: on(HEADER_ACTIONS.files, mode),
            run: () => onFiles(mode),
          });
        }
        break;
      case "preview":
        if (onPreview && (previewUrl || on(HEADER_ACTIONS.preview, mode))) {
          out.push({
            id,
            icon: "media.play",
            label: t("header.preview"),
            title: previewUrl ? t("header.previewAddress", { address: formatPreviewAddress(previewUrl) }) : undefined,
            pressed: on(HEADER_ACTIONS.preview, mode),
            run: () => onPreview(previewUrl, mode),
          });
        }
        break;
      case "splitDown":
        if (onSplitDown) {
          out.push({
            id,
            icon: "pane.split.down",
            label: t("header.splitDown"),
            pressed: on(HEADER_ACTIONS.splitDown, mode),
            run: () => onSplitDown(mode),
          });
        }
        break;
      case "terminal":
        out.push({
          id,
          icon: "terminal",
          label: t("header.terminal"),
          pressed: on(HEADER_ACTIONS.terminal, mode),
          run: () => onTerminal(mode),
        });
        break;
      case "browser":
        // Always a new, blank browser, never the chat's local page (https://github.com/manaflow-ai/cmux/issues/49623).
        // That page was often an address the agent only mentioned (a dev build's Tag Opener link),
        // and opening it again relaunched the build. The page stays one click away as Preview, a
        // button or a "..." row.
        out.push({
          id,
          icon: "browser",
          label: t("header.browser"),
          pressed: on(HEADER_ACTIONS.browser, mode),
          run: () => onBrowser(mode),
        });
        break;
    }
  }
  return out;
}
