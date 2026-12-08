// Boots the unified draggable Add a Device / Pair Another Machine sheet (AddDeviceSheetPage.tsx).
// DESKTOP-FEEL (R139): the shared desktop layer loads first.
import "../shared/desktop";
import "../shared/transientMaterial";
import { createRoot } from "react-dom/client";
import { createStrings } from "../shared/i18n";
import { createPageClient } from "../shared/pageClient";
import "../shared/pageBase.css";
import "../../ui/controls.css";
import "./styles.css";
import { AddDeviceSheetPage } from "./AddDeviceSheetPage";
import table from "./generated/strings.json";

const root = document.getElementById("root");
if (root && document.documentElement.dataset.cmuxPage === "add-device") {
  const strings = createStrings(table);
  document.title = strings.t("addDevice.title.addDevice");
  createRoot(root).render(<AddDeviceSheetPage client={createPageClient()} strings={strings} />);
}
