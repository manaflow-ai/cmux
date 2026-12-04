"use client";

import { shellRoute } from "../../routes/root";
import { ConnectivityPage } from "./connectivity-dashboard";

export function ConnectivityScreen() {
  const { session } = shellRoute.useRouteContext();
  return <ConnectivityPage userId={session.user.id} />;
}
