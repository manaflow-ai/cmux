import { SCROLLER_FADE_ATTRIBUTE } from "../../scrollers";
import { guardedStylesheet } from "../../surfaces/stylesheetGuard";
import { isPageHidden, onPageVisibilityChange } from "../../ui/visibleInterval";
import { applyAgentTheme } from "../shared/theme";
import { configureSubagentTrayPlacement } from "./subagents/subagentTrayPlacement";
import { configureSelectionReply } from "./conversation/selectionReplyModel";
import { configureToolRunLook } from "./toolRunLook";
import { configureSentLook } from "./conversation/sentMessageLineModel";
import { configureInboxNoticeLook } from "./conversation/inboxNoticeLook";
import { configureInboxThreadLook } from "./conversation/inboxThreadLook";
import { configureNoticeRowLook } from "./conversation/noticeRowLook";
import { configureReceivedLook } from "./conversation/receivedLook";
import { configureMessageLineLook } from "./conversation/messageLineLook";
import { configureNoticeBodyLook, configureNoticeLook } from "./conversation/noticeLook";
import { configureTurnActionsPlacement } from "./turnActionsPlacement";
import { configureAgentSignature } from "./conversation/agentSignatureModel";
import { configureRunElsewhere } from "./conversation/runElsewhereModel";

/** The same host theme before mount and on subsequent bridge pushes. */
export function applyPaneTheme(theme: Record<string, unknown>): void {
  applyAgentTheme(theme as never);
  // The agent chat's scrollbars fade at rest and widen near the pointer (scrollers.ts).
  if (!document.documentElement.hasAttribute(SCROLLER_FADE_ATTRIBUTE)) {
    document.documentElement.setAttribute(SCROLLER_FADE_ATTRIBUTE, "");
  }
  configureToolRunLook(theme.toolRunLook);
  configureSentLook(theme.sentLook);
  configureInboxNoticeLook(theme.inboxNoticeLook);
  configureInboxThreadLook(theme.inboxThreadLook);
  configureNoticeRowLook(theme.noticeRowLook);
  configureReceivedLook(theme.receivedLook);
  configureMessageLineLook(theme.messageLineLook);
  configureNoticeLook(theme.noticeLook);
  configureNoticeBodyLook(theme.noticeBodyLook);
  configureTurnActionsPlacement(theme.turnActionsPlacement);
  configureSubagentTrayPlacement(theme.subagentTrayPlacement);
  configureSelectionReply(theme.selectionReply);
  configureAgentSignature(theme.agentSignature);
  configureRunElsewhere(theme.runElsewhere);
}

const USER_THEME_ID = "acpmux-user-theme";

type UserThemeWatcher = {
  disconnect: () => void;
};

const userThemeWatchers = new WeakMap<Document, UserThemeWatcher>();

function keepUserThemeLast(doc: Document): void {
  const sheet = doc.getElementById(USER_THEME_ID);
  if (sheet && sheet.parentNode === doc.head && doc.head.lastElementChild !== sheet) {
    doc.head.append(sheet);
  }
}

function ensureUserThemeWatcher(doc: Document): void {
  if (userThemeWatchers.has(doc) || typeof MutationObserver === "undefined" || !doc.head) return;
  let observer: MutationObserver | undefined;
  const attach = () => {
    if (observer || !doc.head) return;
    // Fires only when the head's children change (a stylesheet added): moving the sheet back is one
    // more mutation, after which it is last and nothing moves.
    observer = new MutationObserver(() => keepUserThemeLast(doc));
    observer.observe(doc.head, { childList: true });
  };
  const detach = () => {
    if (!observer) return;
    observer.disconnect();
    observer = undefined;
  };
  const stopVisibility = onPageVisibilityChange((hidden) => {
    if (hidden) {
      detach();
    } else {
      keepUserThemeLast(doc);
      attach();
    }
  }, doc);
  if (!isPageHidden(doc)) attach();
  userThemeWatchers.set(doc, {
    disconnect() {
      detach();
      stopVisibility();
    },
  });
}

/**
 * Install the person's `agent-pane/theme.css` before the first render when already known: any CSS,
 * after the pane's own styles. It stays the head's last element, so a person's `:root { --token: ...
 * }` (cmux.agentPane.style/1, schemas/agent-pane/style-tokens.json) wins over the pane's own `:root`
 * at equal specificity even when a stylesheet loads after it (a lazily loaded chunk's CSS): before,
 * such a sheet silently took the token back. A sheet that would load something by address
 * (cmux.stylesheetGuard/1: an `@import`, a `url()` other than `data:`) is refused whole and the last
 * good one stays; the style element's `data-refused` says why.
 */
export function applyPaneThemeCSS(themeCSS: string): void {
  const doc = document;
  let style = doc.getElementById(USER_THEME_ID) as HTMLStyleElement | null;
  if (!style) {
    style = doc.createElement("style");
    style.id = USER_THEME_ID;
  }
  const sheet = style;
  delete sheet.dataset.refused;
  const current = sheet.textContent ?? "";
  const nextText = guardedStylesheet(themeCSS, current, (why) => {
    sheet.dataset.refused = why;
    console.warn(`agent-pane/theme.css not applied: ${why}; it loads nothing by address (inline images as data: URLs)`);
  });
  if (nextText !== current) sheet.textContent = nextText;
  if (doc.head.lastElementChild !== style) doc.head.append(style);
  ensureUserThemeWatcher(doc);
}
