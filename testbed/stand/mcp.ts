// Minimal MCP server over Streamable HTTP (JSON responses, no SSE, no sessions).
// Enough for ContextForge, whose client accepts application/json answers to POST:
// initialize, notifications/*, ping, tools/list, tools/call. Unknown methods get -32601,
// so a client probing newer methods (server/discover) falls back to initialize.
export type Tool = {
  name: string;
  description: string;
  inputSchema: Record<string, unknown>;
  run: (args: Record<string, unknown>) => Promise<string>;
};

const VERSIONS = ["2024-11-05", "2025-03-26", "2025-06-18", "2025-11-25"];

type Rpc = { jsonrpc?: string; id?: string | number | null; method?: string; params?: Record<string, unknown> };

async function handle(msg: Rpc, name: string, tools: Tool[]): Promise<unknown | null> {
  const reply = (result: unknown) => ({ jsonrpc: "2.0", id: msg.id ?? null, result });
  const fail = (code: number, message: string) => ({ jsonrpc: "2.0", id: msg.id ?? null, error: { code, message } });
  if (msg.id === undefined) return null; // a notification, nothing to answer
  switch (msg.method) {
    case "initialize": {
      const asked = String(msg.params?.protocolVersion ?? "");
      return reply({
        protocolVersion: VERSIONS.includes(asked) ? asked : "2025-06-18",
        capabilities: { tools: { listChanged: false } },
        serverInfo: { name, version: "1.0.0" },
      });
    }
    case "ping":
      return reply({});
    case "tools/list":
      return reply({ tools: tools.map(({ name, description, inputSchema }) => ({ name, description, inputSchema })) });
    case "tools/call": {
      const tool = tools.find((t) => t.name === msg.params?.name);
      if (!tool) return fail(-32602, `unknown tool: ${msg.params?.name}`);
      try {
        const text = await tool.run((msg.params?.arguments ?? {}) as Record<string, unknown>);
        return reply({ content: [{ type: "text", text }], isError: false });
      } catch (e) {
        return reply({ content: [{ type: "text", text: `error: ${e instanceof Error ? e.message : e}` }], isError: true });
      }
    }
    default:
      return fail(-32601, `method not found: ${msg.method}`);
  }
}

export function serveMcp(opts: { name: string; hostname: string; port: number; tools: Tool[] }) {
  Bun.serve({
    hostname: opts.hostname,
    port: opts.port,
    idleTimeout: 255,
    async fetch(req) {
      const path = new URL(req.url).pathname;
      if (path !== "/mcp") return new Response(`MCP server ${opts.name}: POST /mcp\n`, { status: path === "/" ? 200 : 404 });
      if (req.method === "DELETE") return new Response(null, { status: 200 });
      if (req.method !== "POST") return new Response("SSE stream is not offered", { status: 405, headers: { allow: "POST" } });
      let body: Rpc | Rpc[];
      try {
        body = await req.json();
      } catch {
        return Response.json({ jsonrpc: "2.0", id: null, error: { code: -32700, message: "parse error" } }, { status: 400 });
      }
      const batch = Array.isArray(body);
      const out = (await Promise.all((batch ? body : [body]).map((m) => handle(m, opts.name, opts.tools)))).filter((x) => x !== null);
      if (out.length === 0) return new Response(null, { status: 202 });
      return Response.json(batch ? out : out[0]);
    },
  });
  console.log(`MCP ${opts.name} on http://${opts.hostname}:${opts.port}/mcp, tools: ${opts.tools.map((t) => t.name).join(", ")}`);
}
