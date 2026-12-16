type SearchValue = string | string[] | undefined;
type SearchParams = Record<string, SearchValue>;

// An artifact link opens one artifact from the reader's own cmux artifact store
// (`cmux artifact create` prints it): `cmux://artifact/<id>`. Like an agent or
// screen link it is an address: it carries no content, so it opens only an
// artifact that Mac already has. The id rule is the store's own (acpmux
// artifact_store::validate_artifact_id, cmux-action-catalog deep_link::artifact).
export const ARTIFACT_ALLOWED_PARAMS = ["id"] as const;
export const ARTIFACT_REQUIRED_PARAMS = ["id"] as const;
export const ARTIFACT_ID_PATTERN = /^[A-Za-z0-9_-]{1,64}$/;

export type ArtifactLinkResult = {
  model: { id: string; href: string } | null;
  /** Names, never values, of parameters cmux ignores. */
  ignored: string[];
  missing: string[];
  invalid: string[];
  duplicates: string[];
};

const IGNORED_NAMES_SHOWN = 8;

/** A parameter name as the page prints it: cut to the charset a name can have. */
function displayParamName(name: string): string {
  return name.replace(/[^A-Za-z0-9._-]/g, "").slice(0, 32) || "?";
}

export function artifactLink(params: SearchParams): ArtifactLinkResult {
  const ignored = Object.keys(params)
    .filter((name) => name !== "id")
    .map(displayParamName)
    .slice(0, IGNORED_NAMES_SHOWN);
  const empty = { ignored, missing: [], invalid: [], duplicates: [] };
  const id = params.id;
  if (id === undefined || id === "") return { model: null, ...empty, missing: ["id"] };
  if (typeof id !== "string") return { model: null, ...empty, duplicates: ["id"] };
  if (!ARTIFACT_ID_PATTERN.test(id)) return { model: null, ...empty, invalid: ["id"] };
  return { model: { id, href: `cmux://artifact/${id}` }, ...empty };
}
