// The Cloud page's root: the machines, or at `#/board` the team board. Its own file so main.tsx
// exports no component beside its mount function (Fast Refresh: scripts/check-refresh-exports.mjs).
import { useSyncExternalStore } from "react";
import type { PageClient } from "../shared/pageClient";
import { createStrings, type Strings } from "../shared/i18n";
import { BoardPage } from "../board/BoardPage";
import { cloudBoardClient, isBoardRoute } from "../board/cloudClient";
import boardTable from "../board/generated/strings.json";
import { BoardStore } from "../board/store";
import { CloudPage } from "./CloudPage";
import type { CloudStore } from "./store";

/**
 * The Cloud page, or at `#/board` the team board. The board's store starts on its first visit and
 * keeps its rows and stream while the page shows the machines again.
 */
export function CloudOrBoard({
  store,
  strings,
  client,
}: {
  store: CloudStore;
  strings: Strings;
  client: PageClient | null;
}) {
  const board = useSyncExternalStore(subscribeHash, () => isBoardRoute(location.hash));
  if (!board) return <CloudPage store={store} strings={strings} />;
  boardHost ??= startBoard(client);
  return (
    <div className="board-in-cloud">
      <BoardPage store={boardHost.store} strings={boardHost.strings} onBack={() => (location.hash = "#/")} />
    </div>
  );
}

let boardHost: { store: BoardStore; strings: Strings } | undefined;

function startBoard(client: PageClient | null) {
  const store = new BoardStore(client ? cloudBoardClient(client) : null);
  void store.start();
  return { store, strings: createStrings(boardTable) };
}

function subscribeHash(listener: () => void): () => void {
  window.addEventListener("hashchange", listener);
  return () => window.removeEventListener("hashchange", listener);
}
