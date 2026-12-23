// The fexe Cloud Studio chat surface. It intentionally reuses New Tab and Composer styles while
// keeping the fexe device protocol in its own small page namespace.
import "../shared/desktop";
import "../shared/transientMaterial";
import "../../agent-session/acpmux/styles.css";
import "../../agent-session/acpmux/newtab/screen.css";
import "../../ui/popupSurface.css";
import { createRoot } from "react-dom/client";
import { createPageClient } from "../shared/pageClient";
import { CloudStudioPage } from "./CloudStudioPage";
import "./styles.css";

const root = document.getElementById("root");
if (root && document.documentElement.dataset.cmuxPage === "cloud-studio") {
  createRoot(root).render(<CloudStudioPage client={createPageClient()} />);
}
