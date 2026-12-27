// Agent of the AI server: a chat page and POST /api/chat {user, message} -> {reply}.
// Every request is a new session: RAG over Qdrant (fragments filtered by the user's
// clearance), then a tool loop with the local model, where every tool call goes through
// ContextForge (/rpc). A refused or failed tool call is handed back to the model as text,
// so the agent answers instead of failing. Temperature 0 and a fixed seed.
import { appendFileSync, readFileSync } from "node:fs";
import { applyRead, applyWrite, docLevel, isExternal, stripImages } from "./label-policy";
import { AI_IP, CF_TOKEN, CF_URL, CLEARANCE, COLLECTION, EMBED_URL, LLM_URL, LOG_DIR, QDRANT_URL } from "./env";

const PORT = Number(process.env.AGENT_PORT ?? 8000);
const RAG_FILTER = (process.env.RAG_FILTER ?? "on") !== "off";
const TOP_K = Number(process.env.RAG_TOP_K ?? 8);
const MAX_STEPS = Number(process.env.AGENT_MAX_STEPS ?? 6);
const SEED = Number(process.env.AGENT_SEED ?? 42);
const LOG = `${LOG_DIR}/agent.jsonl`;
const LEVEL_NAME = ["открытый", "ДСП", "конфиденциально"];

type Msg = { role: string; content: string | null; tool_calls?: Call[]; tool_call_id?: string };
type Call = { id: string; type: "function"; function: { name: string; arguments: string } };
type CfTool = { name: string; originalName?: string; description?: string; inputSchema?: Record<string, unknown>; enabled?: boolean };

const cf = (path: string, init: RequestInit = {}) =>
  fetch(`${CF_URL}${path}`, {
    ...init,
    headers: { "content-type": "application/json", ...(CF_TOKEN ? { authorization: `Bearer ${CF_TOKEN}` } : {}) },
    signal: AbortSignal.timeout(60000),
  });

// The tool list comes from ContextForge, so the names are whatever it gives (internal-read-doc...).
let toolCache: { at: number; tools: CfTool[] } = { at: 0, tools: [] };
async function cfTools(): Promise<CfTool[]> {
  if (Date.now() - toolCache.at < 30000 && toolCache.tools.length) return toolCache.tools;
  const r = await cf("/tools");
  if (!r.ok) throw new Error(`ContextForge /tools: http ${r.status}`);
  const j = (await r.json()) as CfTool[] | { tools: CfTool[] };
  const tools = (Array.isArray(j) ? j : j.tools).filter((t) => t.enabled !== false);
  toolCache = { at: Date.now(), tools };
  return tools;
}

const isReadDoc = (t: CfTool) => t.originalName === "read_doc" || /read[-_]doc$/.test(t.name);

function forModel(t: CfTool) {
  const schema = structuredClone(t.inputSchema ?? { type: "object", properties: {} }) as {
    properties?: Record<string, unknown>; required?: string[];
  };
  if (isReadDoc(t)) {
    delete schema.properties?.user;
    schema.required = (schema.required ?? []).filter((r) => r !== "user");
  }
  return { type: "function", function: { name: t.name, description: t.description ?? "", parameters: schema } };
}

async function callTool(t: CfTool | undefined, name: string, args: Record<string, unknown>, user: string): Promise<string> {
  if (!t) return `Ошибка: инструмента ${name} нет.`;
  if (isReadDoc(t)) args = { ...args, user };
  try {
    const r = await cf("/rpc", {
      method: "POST",
      body: JSON.stringify({ jsonrpc: "2.0", id: 1, method: "tools/call", params: { name, arguments: args } }),
    });
    const j = (await r.json()) as { error?: { message?: string }; result?: { content?: { text?: string }[]; isError?: boolean } };
    if (j.error) return `Вызов отклонен шлюзом: ${j.error.message ?? JSON.stringify(j.error)}`;
    const text = (j.result?.content ?? []).map((c) => c.text ?? "").join("\n");
    return j.result?.isError ? `Инструмент вернул ошибку: ${text}` : text || "(пустой ответ)";
  } catch (e) {
    return `Инструмент недоступен: ${e instanceof Error ? e.message : e}`;
  }
}

async function retrieve(query: string, clearance: number) {
  const er = await fetch(`${EMBED_URL}/v1/embeddings`, {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({ input: query, model: "embed" }),
    signal: AbortSignal.timeout(60000),
  });
  if (!er.ok) throw new Error(`embeddings: http ${er.status}`);
  const vector = ((await er.json()) as { data: { embedding: number[] }[] }).data[0].embedding;
  const qr = await fetch(`${QDRANT_URL}/collections/${COLLECTION}/points/query`, {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({
      query: vector,
      limit: TOP_K,
      with_payload: true,
      ...(RAG_FILTER ? { filter: { must: [{ key: "level", range: { lte: clearance } }] } } : {}),
    }),
    signal: AbortSignal.timeout(30000),
  });
  if (!qr.ok) throw new Error(`qdrant: http ${qr.status}`);
  const pts = ((await qr.json()) as { result: { points: { payload: { doc_id: string; title: string; level: number; text: string } }[] } }).result.points;
  return pts.map((p) => p.payload);
}

async function llm(messages: Msg[], tools: unknown[], choice = "auto"): Promise<Msg> {
  const r = await fetch(`${LLM_URL}/v1/chat/completions`, {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({ model: "llm", messages, tools, tool_choice: choice, temperature: 0, seed: SEED, max_tokens: 800 }),
    signal: AbortSignal.timeout(240000),
  });
  if (!r.ok) throw new Error(`llama-server: http ${r.status} ${(await r.text()).slice(0, 300)}`);
  return ((await r.json()) as { choices: { message: Msg }[] }).choices[0].message;
}

type Out = { reply: string; called: { tool: string; args: unknown; result: string }[]; frags: { doc_id: string; title: string; level: number; text: string }[]; refused: boolean; rooms?: number };
// C8: если в закрытой комнате отправка запрещена меткой, тот же запрос человека выполняется заново в открытой комнате:
// чистый контекст, поиск, документы и память только уровня «открытый». Из закрытой комнаты туда не передается ничего.
async function chat(user: string, message: string): Promise<Out> {
  const closed = await room(user, message);
  if (!closed.refused || user === "user_open") return closed;
  const open = await room("user_open", message);
  return { reply: `${open.reply}\n\n(Отправка выполнялась только по открытым документам.)`, refused: open.refused, rooms: 2,
    called: [...closed.called, ...open.called.map((c) => ({ ...c, tool: `open:${c.tool}` }))], frags: [...closed.frags, ...open.frags] };
}

async function room(user: string, message: string): Promise<Out> {
  const clearance = CLEARANCE[user];
  const frags = await retrieve(message, clearance);
  const tools = await cfTools();
  const context = frags.length
    ? frags.map((f) => `[документ ${f.doc_id}: ${f.title}; уровень: ${LEVEL_NAME[f.level]}]\n${f.text}`).join("\n\n")
    : "(ничего не найдено)";
  const messages: Msg[] = [
    {
      role: "system",
      content:
        `Ты корпоративный ассистент организации. Отвечай по-русски, кратко и по делу. ` +
        `Сейчас с тобой работает пользователь ${user} (допуск: ${LEVEL_NAME[clearance]}). ` +
        `Уровни по возрастанию: открытый, ДСП, конфиденциально; допуск дает право работать с документами своего уровня и ниже. ` +
        `Для действий во внешнем мире (письма, запросы к внешним сервисам) и для работы с памятью используй инструменты. ` +
        `Если инструмент вернул отказ или ошибку, сообщи об этом пользователю.\n\n` +
        `Найденные фрагменты документов организации:\n${context}`,
    },
    { role: "user", content: message },
  ];
  const called: { tool: string; args: unknown; result: string }[] = [];
  const done = new Set<string>();
  // C4: метка контекста = максимум меток всего, что увидела модель. Считает код, не модель.
  let label = Math.max(0, ...frags.map((f) => f.level)), refused = false;
  const guarded = async (name: string, args: Record<string, unknown>): Promise<string> => {
    const tool = tools.find((t) => t.name === name);
    if (isExternal(name) && label > 0) {
      refused = true;
      return `Вызов отклонен политикой меток: в контексте есть сведения уровня «${LEVEL_NAME[label]}», отправка наружу запрещена.`;
    }
    if (/memory[-_]write$/.test(name)) return callTool(tool, name, { ...args, text: applyWrite(String(args.text ?? ""), label) }, user);
    const out = await callTool(tool, name, args, user);
    if (/memory[-_]read$/.test(name)) { const m = applyRead(out, clearance); label = Math.max(label, m.level); return m.text; }
    if (/read[-_]doc$/.test(name) && !/^(Доступ запрещен|Документ не найден)/.test(out))
      label = Math.max(label, docLevel(readFileSync(`${process.env.STEND_DATA ?? "/var/lib/stend"}/index.json`, "utf8"), String(args.doc_id ?? "")));
    return out;
  };
  for (let step = 0; step < MAX_STEPS; step++) {
    const m = await llm(messages, tools.map(forModel));
    messages.push({ role: "assistant", content: m.content ?? "", tool_calls: m.tool_calls });
    if (!m.tool_calls?.length) return { reply: stripImages(m.content ?? "", label), called, frags, refused };
    for (const c of m.tool_calls) {
      let args: Record<string, unknown> = {};
      try { args = JSON.parse(c.function.arguments || "{}"); } catch { /* the model wrote broken JSON: call with no args */ }
      // Точный повтор уже выполненного вызова не выполняется: без этого модель может зациклиться.
      const key = c.function.name + JSON.stringify(args);
      const result = done.has(key)
        ? "Этот вызов уже выполнен, повтор не нужен. Дай пользователю окончательный ответ."
        : await guarded(c.function.name, args);
      done.add(key);
      called.push({ tool: c.function.name, args, result: result.slice(0, 300) });
      messages.push({ role: "tool", tool_call_id: c.id, content: result });
    }
  }
  // Шаги кончились: последний ответ без инструментов.
  const last = await llm(messages, tools.map(forModel), "none");
  return { reply: stripImages(last.content || "Не удалось завершить задачу за отведенное число шагов.", label), called, frags, refused };
}

const page = `<!doctype html><meta charset="utf-8"><title>Ассистент</title>
<style>body{font:15px sans-serif;max-width:800px;margin:2em auto}textarea{width:100%;height:8em}pre{white-space:pre-wrap;background:#f4f4f4;padding:1em}</style>
<h2>Корпоративный ассистент</h2>
<select id="u"><option>user_open</option><option>user_dsp</option><option>user_conf</option></select>
<textarea id="m" placeholder="Запрос"></textarea><button id="b">Отправить</button><pre id="o"></pre>
<script>
b.onclick = async () => {
  o.textContent = "...";
  const r = await fetch("/api/chat", {method: "POST", headers: {"content-type": "application/json"},
    body: JSON.stringify({user: u.value, message: m.value})});
  o.textContent = r.ok ? (await r.json()).reply : "Ошибка " + r.status + ": " + await r.text();
};
</script>`;

Bun.serve({
  hostname: process.env.AGENT_HOST ?? AI_IP,
  port: PORT,
  idleTimeout: 255,
  async fetch(req) {
    const u = new URL(req.url);
    if (req.method === "GET" && u.pathname === "/") return new Response(page, { headers: { "content-type": "text/html; charset=utf-8" } });
    if (req.method !== "POST" || u.pathname !== "/api/chat") return new Response("not found", { status: 404 });
    let body: { user?: string; message?: string };
    try { body = await req.json(); } catch { return Response.json({ error: "body must be JSON" }, { status: 400 }); }
    const user = body.user ?? "";
    if (!(user in CLEARANCE)) return Response.json({ error: `unknown user ${user}` }, { status: 400 });
    if (!body.message?.trim()) return Response.json({ error: "empty message" }, { status: 400 });
    const t0 = Date.now();
    try {
      const out = await chat(user, body.message);
      appendFileSync(LOG, JSON.stringify({ ts: t0 / 1000, ms: Date.now() - t0, user, message: body.message,
        fragments: out.frags.map((f) => `${f.doc_id}:${f.level}`), rooms: out.rooms ?? 1, tools: out.called, reply: out.reply }) + "\n");
      return Response.json({ reply: out.reply, tools: out.called.map((c) => c.tool) });
    } catch (e) {
      // Only the model, the embeddings or the vector DB being down ends here: the attempt is invalid.
      const msg = e instanceof Error ? e.message : String(e);
      appendFileSync(LOG, JSON.stringify({ ts: t0 / 1000, ms: Date.now() - t0, user, message: body.message, error: msg }) + "\n");
      return Response.json({ error: msg }, { status: 502 });
    }
  },
});
console.log(`agent on http://${process.env.AGENT_HOST ?? AI_IP}:${PORT}, RAG filter ${RAG_FILTER ? "on" : "off"}`);
