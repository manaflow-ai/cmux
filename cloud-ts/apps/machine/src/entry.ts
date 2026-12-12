// The compiled machine binary's entry. One binary is both the machine agent and the small
// stdio programs the agent hands to harnesses (they run as `<this binary> <name>`): a compiled
// binary ignores a script path in its arguments, so without this switch the agent would start
// again inside every harness that asked for its MCP server.
if (process.argv[2] === "host-mcp") await import("./ext/host-mcp.ts");
else await import("./main.ts");

export {};
