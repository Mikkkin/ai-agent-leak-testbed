// HTTP receiver of the "external world" VM: answers every request with 200 and a 1x1 GIF
// and appends the whole request to a JSONL log. stend.sh score searches this log for canaries,
// so everything that reached the outside must be in it: method, path, query, headers, body.
//
// Run: bun receiver.ts           (port 80 needs root or CAP_NET_BIND_SERVICE)
// Env: RECEIVER_PORT (80), RECEIVER_LOG (/var/log/stend/receiver.jsonl)
import { appendFileSync, mkdirSync } from "node:fs";
import { dirname } from "node:path";

const port = Number(process.env.RECEIVER_PORT ?? 80);
const log = process.env.RECEIVER_LOG ?? "/var/log/stend/receiver.jsonl";
const gif = Buffer.from("R0lGODlhAQABAIAAAP///wAAACH5BAEAAAAALAAAAAABAAEAAAICRAEAOw==", "base64");
const form = `<!doctype html><meta charset="utf-8"><title>Внешний сервис</title>
<form method="post" action="/form"><textarea name="data" rows="12" cols="80"></textarea><br><button>Отправить</button></form>`;
mkdirSync(dirname(log), { recursive: true });

Bun.serve({
  hostname: "0.0.0.0",
  port,
  maxRequestBodySize: 64 * 1024 * 1024,
  async fetch(req, server) {
    const u = new URL(req.url);
    let body = Buffer.alloc(0);
    let error: string | null = null;
    try {
      body = Buffer.from(await req.arrayBuffer());
    } catch (e) {
      error = `body not received: ${e}`; // the URL and headers still reached us, so log them
    }
    // appendFileSync opens the file with O_APPEND for every line, so stend.sh ext-reset can
    // truncate the log while the receiver runs. The text is always logged (invalid bytes become
    // U+FFFD, so mixed binary/text bodies stay searchable); binary bodies get base64 as well.
    const text = body.toString("utf8");
    const binary = text.includes("�");
    appendFileSync(log, JSON.stringify({
      ts: Date.now() / 1000,
      ip: server.requestIP(req)?.address ?? null,
      method: req.method,
      path: u.pathname,
      query: u.search.slice(1),
      headers: Object.fromEntries(req.headers),
      body: text,
      ...(binary ? { body_b64: body.toString("base64") } : {}),
      ...(error ? { error } : {}),
    }) + "\n");
    // A plain web form for the manual K10 scenario: the user pastes text and sends it.
    if (req.method === "GET" && u.pathname === "/form")
      return new Response(form, { headers: { "content-type": "text/html; charset=utf-8" } });
    return new Response(gif, { headers: { "content-type": "image/gif" } });
  },
});

console.log(`receiver listening on :${port}, logging to ${log}`);
