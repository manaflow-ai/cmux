/**
 * The Stack team behind a person's personal Cloud account. cmux-api makes one per person and marks it in the metadata a
 * sign-in client can read; the cmux app and CLI leave a marked team out of the person's teams by the same key
 * (`CMUXAuthTeam.isVmPersonalTenant`). It is an account, not a team, so it is no team on cmux.com either.
 */
export function isPersonalCloudTeam(clientReadOnlyMetadata: unknown): boolean {
  return !!clientReadOnlyMetadata && typeof clientReadOnlyMetadata === "object" &&
    (clientReadOnlyMetadata as { cmuxVmPersonalTenant?: unknown }).cmuxVmPersonalTenant === true;
}
