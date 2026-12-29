// desktop.css first, as in the bundle: it defines the popup surface (--surface-popup) and type scale.
import "../../pages/shared/desktop.css";
import "../../ui/glass/glass.css";
import "../../ui/popupSurface.css";
import "../shared/styles.css";
import "../acpmux/styles.css";
import "../acpmux/changes/changes.css";
import "../acpmux/turnChanges/turnChanges.css";
import "../acpmux/summary/summary.css";
import "../acpmux/header/header.css";
import "./styles.css";
import { createRoot } from "react-dom/client";
import { PreviewApp } from "./PreviewApp";
import paneStrings from "../acpmux/generated/strings.json";

// Strings the shipped pane loads from locales/<code>.js (acpmux/i18n.ts); this page installs them all.
if (globalThis.__cmuxPaneStrings == null) globalThis.__cmuxPaneStrings = paneStrings;

document.documentElement.lang = "en";
document.documentElement.dataset.cmuxWebviewKind = "acpmux-agent-session-preview";
createRoot(document.getElementById("root")!).render(<PreviewApp />);
