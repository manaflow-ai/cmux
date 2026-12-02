import { describe, expect, mock, test } from "bun:test";

// The discovery walk an MCP client (Codex, Claude Code, ChatGPT) makes before
// it can sign in to https://cmux.com/api/mcp: a 401 names the protected
// resource metadata (RFC 9728 §5.1), that document names the authorization
// server, and the authorization server metadata (RFC 8414) names the endpoints.
// Before this change production answered `Bearer realm="cmux"` and served HTML
// at both well-known paths, so every client stopped at step one.

const getUser = mock(async () => null);

mock.module("../app/lib/stack", () => ({
  getStackServerApp: () => ({ getUser }),
  isStackConfigured: () => true,
  stackServerApp: { getUser },
}));

const { POST } = await import("../app/api/mcp/route");
const protectedResourceRoot = await import("../app/.well-known/oauth-protected-resource/route");
const protectedResourceForMcp = await import("../app/.well-known/oauth-protected-resource/api/mcp/route");
const authorizationServer = await import("../app/.well-known/oauth-authorization-server/route");

const ORIGIN = "https://cmux.com";

function get(path: string): Request {
  return new Request(`${ORIGIN}${path}`, { headers: { host: "cmux.com", "x-forwarded-proto": "https" } });
}

function resourceMetadataUrl(challenge: string | null): string {
  const match = /resource_metadata="([^"]+)"/.exec(challenge ?? "");
  if (!match) throw new Error(`no resource_metadata in WWW-Authenticate: ${challenge}`);
  return match[1];
}

async function json(response: Response): Promise<Record<string, unknown>> {
  expect(response.status).toBe(200);
  expect(response.headers.get("content-type")).toContain("application/json");
  return await response.json() as Record<string, unknown>;
}

describe("cmux.com/api/mcp OAuth discovery", () => {
  test("a client walks from the 401 to every endpoint it needs to sign in", async () => {
    const unauthorized = await POST(new Request(`${ORIGIN}/api/mcp`, {
      method: "POST",
      headers: { host: "cmux.com", "content-type": "application/json", accept: "application/json, text/event-stream" },
      body: JSON.stringify({ jsonrpc: "2.0", id: 1, method: "initialize", params: { protocolVersion: "2025-06-18", capabilities: {}, clientInfo: { name: "test", version: "0" } } }),
    }));
    expect(unauthorized.status).toBe(401);

    const metadataUrl = new URL(resourceMetadataUrl(unauthorized.headers.get("www-authenticate")));
    expect(metadataUrl.origin).toBe(ORIGIN);
    expect(metadataUrl.pathname).toBe("/.well-known/oauth-protected-resource/api/mcp");

    const resource = await json(protectedResourceForMcp.GET(get(metadataUrl.pathname)));
    expect(resource.resource).toBe(`${ORIGIN}/api/mcp`);
    expect(resource.authorization_servers).toEqual([ORIGIN]);

    // Clients that ignore the path suffix read the root document; it must agree.
    const rootResource = await json(protectedResourceRoot.GET(get("/.well-known/oauth-protected-resource")));
    expect(rootResource).toEqual(resource);

    const server = await json(authorizationServer.GET(get("/.well-known/oauth-authorization-server")));
    expect(server.issuer).toBe(ORIGIN);
    expect(server.authorization_endpoint).toBe(`${ORIGIN}/authorize/mcp`);
    expect(server.token_endpoint).toBe(`${ORIGIN}/api/oauth/token`);
    expect(server.registration_endpoint).toBe(`${ORIGIN}/api/oauth/register`);
    expect(server.code_challenge_methods_supported).toEqual(["S256"]);
    expect(server.token_endpoint_auth_methods_supported).toContain("none");
    expect(server.grant_types_supported).toEqual(["authorization_code", "refresh_token"]);
  });
});
