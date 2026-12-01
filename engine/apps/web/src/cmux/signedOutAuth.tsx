// Copyright 2026 Manaflow, Inc.
// SPDX-License-Identifier: GPL-3.0-or-later
/**
 * cmux builds have no hosted sign-in service and no relay, so the account surfaces that the
 * upstream client drew from its sign-in SDK see a permanently signed-out, loaded session here.
 * The relay and its sign-in are off at build time (cloud/publicConfig.ts), so nothing renders
 * these surfaces in practice; this module keeps them compiling without the SDK in the bundle.
 */
import type { ReactNode } from "react";

export interface ClerkProviderProps {
  readonly appearance?: unknown;
  readonly publishableKey?: string;
  readonly passkeys?: unknown;
  readonly children?: ReactNode;
  readonly [key: string]: unknown;
}

interface SignedOutAuth {
  readonly isLoaded: true;
  readonly isSignedIn: false;
  readonly userId: null;
  readonly getToken: (options?: unknown) => Promise<string | null>;
}

const signedOut: SignedOutAuth = {
  isLoaded: true,
  isSignedIn: false,
  userId: null,
  getToken: async () => null,
};

export function useAuth(_options?: { readonly treatPendingAsSignedOut?: boolean }): SignedOutAuth {
  return signedOut;
}

interface SignedOutClerk {
  /** Typed as the SDK's states so callers keep their branches; always "ready" here. */
  readonly status: "loading" | "ready" | "degraded" | "error";
  readonly session: { readonly getToken: (options?: unknown) => Promise<string | null> } | null;
  readonly addListener: (listener: (resources: { readonly client?: null; readonly user?: null }) => void) => () => void;
  readonly openSignIn: (props?: unknown) => void;
  readonly openUserProfile: (props?: unknown) => void;
  readonly signOut: (options?: unknown) => Promise<void>;
}

const signedOutClerk: SignedOutClerk = {
  status: "ready",
  session: null,
  addListener: () => () => undefined,
  openSignIn: () => undefined,
  openUserProfile: () => undefined,
  signOut: async () => undefined,
};

export function useClerk(): SignedOutClerk {
  return signedOutClerk;
}

export function ClerkProvider(props: ClerkProviderProps): ReactNode {
  return props.children ?? null;
}

function UserProfilePage(_props: {
  readonly label?: string;
  readonly labelIcon?: ReactNode;
  readonly url?: string;
  readonly children?: ReactNode;
}): ReactNode {
  return null;
}

function UserButtonRoot(_props: { readonly appearance?: unknown; readonly children?: ReactNode }): ReactNode {
  return null;
}

export const UserButton = Object.assign(UserButtonRoot, { UserProfilePage });

export const passkeys: unknown = undefined;
