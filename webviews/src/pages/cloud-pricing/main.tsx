// Boots the Cmd+Shift+P Cloud pricing sheet page (CloudPricingSheetPage.tsx).
// DESKTOP-FEEL (R139): the shared desktop layer loads first.
import "../shared/desktop";
import "../shared/transientMaterial";
import { createRoot } from "react-dom/client";
import { createPageClient } from "../shared/pageClient";
import "../shared/pageBase.css";
import "../../ui/controls.css";
import "./styles.css";
import { CloudPricingSheetPage } from "./CloudPricingSheetPage";

const root = document.getElementById("root");
if (root && document.documentElement.dataset.cmuxPage === "cloud-pricing") {
  createRoot(root).render(<CloudPricingSheetPage client={createPageClient()} />);
}
