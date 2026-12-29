// The server page (cmux-page://cmux.server-cards/): the menu bar item's server panel routes, shown in the item's
// popover (ServerPanelPopover.swift).
import { useEffect, useState } from "react";
import { isPageHidden, onPageVisibilityChange } from "../../ui/visibleInterval";
import type { PageClient } from "../shared/pageClient";
import type { Strings } from "../shared/i18n";
import { cardOfHash } from "./host";
import { ServerSurfaceHost, serverRouteOf } from "./server/ServerSurfaceHost";

export function ServerCardsPage({ client, strings }: { client: PageClient | null; strings: Strings }) {
  const [card, setCard] = useState(() => cardOfHash(location.hash));
  useEffect(() => {
    let attached = false;
    const onHash = () => setCard(cardOfHash(location.hash));
    const attach = () => {
      if (attached) return;
      attached = true;
      window.addEventListener("hashchange", onHash);
    };
    const detach = () => {
      if (!attached) return;
      attached = false;
      window.removeEventListener("hashchange", onHash);
    };
    const stopVisibility = onPageVisibilityChange((hidden) => {
      if (hidden) detach();
      else {
        attach();
        onHash();
      }
    });
    if (!isPageHidden()) attach();
    return () => {
      stopVisibility();
      detach();
    };
  }, []);
  const server = serverRouteOf(card);
  // One host across the server routes: the panel's Health row draws Health from the status already
  // read, in the same frame.
  return server ? <ServerSurfaceHost client={client} strings={strings} route={server} /> : null;
}
