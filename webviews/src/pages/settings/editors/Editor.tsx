import type { ReactNode } from "react";
import { AccentRowEditor } from "./AccentRowEditor";
import { ChoiceOrNumberEditor } from "./ChoiceOrNumberEditor";
import { ChoiceOrUrlEditor } from "./ChoiceOrUrlEditor";
import { ChoiceSetEditor } from "./ChoiceSetEditor";
import { ColorEditor } from "./ColorEditor";
import { DefaultImageEditor, DEFAULT_IMAGE_KEY } from "./DefaultImageEditor";
import { DefaultMachineSizeEditor, DEFAULT_MACHINE_SIZE_KEY } from "./DefaultMachineSizeEditor";
import { DomainListEditor } from "./DomainListEditor";
import { ChatRootsEditor } from "./ChatRootsEditor";
import { FolderListEditor } from "./FolderListEditor";
import { HostListEditor } from "./HostListEditor";
import { MenuEditor } from "./MenuEditor";
import { NumberEditor } from "./NumberEditor";
import { DiscreteNumberEditor } from "./DiscreteNumberEditor";
import { ZoomEditor } from "./ZoomEditor";
import { DurationEditor, isDuration } from "./DurationEditor";
import { NumberListEditor } from "./NumberListEditor";
import { JsonEditor } from "./JsonEditor";
import { OrderedChoicesEditor } from "./OrderedChoicesEditor";
import { RowLayoutEditor } from "./RowLayoutEditor";
import { isLayoutKey } from "../rowLayout";
import { SoundEditor } from "./SoundEditor";
import { StringMapEditor } from "./StringMapEditor";
import { TextEditor } from "./TextEditor";
import { ThemeRowEditor } from "./ThemeRowEditor";
import { TimeRangeEditor } from "./TimeRangeEditor";
import { ToggleEditor } from "./ToggleEditor";
import { SearchTemplateEditor } from "./SearchTemplateEditor";
import { UrlEditor } from "./UrlEditor";
import {
  CLOUD_GITHUB_AUTH_MODE_KEY,
  CLOUD_USE_MY_GITHUB_LOGIN_KEY,
  CloudGitHubAuthModeEditor,
  CloudGitHubLoginEditor,
} from "../components/CloudGitHubRows";
import { InterfaceThemeEditor, ThemeFileButtonEditor, TransparencyThumbsEditor } from "./Phase1Editors";
import type { EditorProps } from "./types";

const ACCENT_KEY = "appearance.accent";
const MODE_KEY = "appearance.mode";
const LIQUID_GLASS_KEY = "appearance.liquidGlass";
const THEME_FILE_KEY = "appearance.themeFile";

/**
 * The face a row's editor has before it is used (EditorFace.tsx), for the kinds Editor draws as the
 * plain switch or menu: "switch" for a toggle, "menu" for a choice; null for every other editor,
 * which draws itself.
 */
export function editorFace(row: EditorProps["row"]): "switch" | "menu" | null {
  if (row.kind === "toggle")
    return row.key === LIQUID_GLASS_KEY || row.key === CLOUD_USE_MY_GITHUB_LOGIN_KEY ? null : "switch";
  if (row.kind === "choice")
    return row.key === ACCENT_KEY ||
      row.key === MODE_KEY ||
      row.key === DEFAULT_MACHINE_SIZE_KEY ||
      row.key === CLOUD_GITHUB_AUTH_MODE_KEY
      ? null
      : "menu";
  return null;
}

/** The editor for a row's kind. Every kind in the schema has one (editors.test.tsx). */
export function Editor(props: EditorProps): ReactNode {
  const { row } = props;
  switch (row.kind) {
    case "toggle":
      if (row.key === LIQUID_GLASS_KEY) return <TransparencyThumbsEditor {...props} />;
      if (row.key === CLOUD_USE_MY_GITHUB_LOGIN_KEY) return <CloudGitHubLoginEditor {...props} />;
      return <ToggleEditor {...props} />;
    case "choice":
      // The accent is a swatch popup like the Theme section's, wherever it shows.
      if (row.key === ACCENT_KEY) return <AccentRowEditor {...props} />;
      if (row.key === MODE_KEY) return <InterfaceThemeEditor {...props} />;
      if (row.key === DEFAULT_MACHINE_SIZE_KEY) return <DefaultMachineSizeEditor {...props} />;
      if (row.key === CLOUD_GITHUB_AUTH_MODE_KEY) return <CloudGitHubAuthModeEditor {...props} />;
      // Every choice is a menu (Lucas 2026-11-12, after segments read as "containers inside
      // containers" in the cards): one control shape for every row, as Aside's settings draw it.
      return <MenuEditor {...props} />;
    case "choice_or_number":
      return <ChoiceOrNumberEditor {...props} />;
    case "choice_or_url":
      return <ChoiceOrUrlEditor {...props} />;
    case "number":
      if (row.key === "app.uiScale" || row.key === "agentPane.zoom") return <ZoomEditor {...props} />;
      if (row.key === "terminal.fontSize" || row.key === "editor.fontSize" || row.key === "editor.tabSize") {
        return <DiscreteNumberEditor {...props} />;
      }
      // A time row with a wide range is a menu of durations; a slider would park its value at the start.
      return isDuration(row) ? <DurationEditor {...props} /> : <NumberEditor {...props} />;
    case "color":
      return <ColorEditor {...props} />;
    case "theme":
      // The Theme section's picker, wherever a theme row shows (search results).
      return <ThemeRowEditor {...props} />;
    case "font_family":
      return <DomainListEditor {...props} />;
    case "sound":
      return <SoundEditor {...props} />;
    case "text":
      // Settings > Cloud > Default Image picks one of the account's environments, never free text.
      if (row.key === DEFAULT_IMAGE_KEY) return <DefaultImageEditor {...props} />;
      if (row.key === THEME_FILE_KEY) return <ThemeFileButtonEditor {...props} />;
      return <TextEditor {...props} />;
    case "url":
      return row.validation === "domain:search_template" ? (
        <SearchTemplateEditor {...props} />
      ) : (
        <UrlEditor {...props} />
      );
    case "host_list":
      return <HostListEditor {...props} />;
    case "folder_list":
      return row.key === "agents.chats.roots" ? <ChatRootsEditor {...props} /> : <FolderListEditor {...props} />;
    case "time_range":
      return <TimeRangeEditor {...props} />;
    case "string_list":
      // A list of fixed choices in an order the user picks (sidebar.workspaceRow.secondLineOrder),
      // any subset of fixed choices (browser.toolbarButtons), else free-text tokens
      // (browser.urlsToAlwaysOpenExternally).
      if (!row.choices) return <HostListEditor {...props} />;
      return row.ordered === false ? <ChoiceSetEditor {...props} /> : <OrderedChoicesEditor {...props} />;
    case "number_list":
      return <NumberListEditor {...props} />;
    case "string_map":
      // A site per line with its engine (browser.siteEngines); appearance.themeEdits never shows as a row.
      return <StringMapEditor {...props} />;
    case "json":
      // The sidebar row layouts (CMUX-383) share one editor, a tab per key; any other nested value
      // is JSON text the daemon checks.
      return isLayoutKey(row.key) ? <RowLayoutEditor {...props} /> : <JsonEditor {...props} />;
  }
}
