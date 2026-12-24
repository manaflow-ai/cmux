// The Cloud workspace's chat page (cmux-page://cmux.cloud-studio/): the agent pane's screen
// (CloudStudioPage.tsx) with no agent pane host. Every native call the pane's code could make is
// refused before anything draws, as on the guest page; the Cloud ops are this page's own.
import "../shared/desktop";
import "../shared/transientMaterial";
import "./sheet";
import { createRoot } from "react-dom/client";
import { currentLanguage } from "../../agent-session/acpmux/i18n";
import { pageHostClient } from "../../agent-session/acpmux/pageHostClient";
import { installGuestPage } from "../../agent-session/guest/GuestTranscript";
import { languageDirection, UiProvider } from "../../ui/UiProvider";
import { appPopupHost } from "../shared/pagePopupHost";
import { CloudStudioPage } from "./CloudStudioPage";
import { ensurePaneStrings } from "./paneStrings";

const root = document.getElementById("root");
if (root && document.documentElement.dataset.cmuxPage === "cloud-studio") {
  installGuestPage();
  // The pane's own client: its composer asks for it too, and a second one would take the events.
  const client = pageHostClient();
  void ensurePaneStrings().finally(() =>
    createRoot(root).render(
      <UiProvider container={root} popupHost={appPopupHost(client)} dir={languageDirection(currentLanguage())}>
        <CloudStudioPage client={client} />
      </UiProvider>,
    ),
  );
}
