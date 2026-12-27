// Мост для режимов C6/C7: stdio MCP-сервер, который winnowgate запускает за собой.
// tools/call уходит в ContextForge так же, как из agent.ts, ответ модели тот же самый.
// rag-fragment-L*: возвращает переданный текст, чтобы winnowgate увидел фрагмент RAG (только C7).
// Суффикс -L* у read-doc несет метку файла и перед ContextForge отбрасывается.
import { CF_TOKEN, CF_URL } from "./env";
async function call(name: string, args: Record<string, unknown>): Promise<string> {
  if (/^rag-fragment-L\d$/.test(name)) return String(args.text ?? "");
  try {
    const r = await fetch(`${CF_URL}/rpc`, {
      method: "POST",
      headers: { "content-type": "application/json", ...(CF_TOKEN ? { authorization: `Bearer ${CF_TOKEN}` } : {}) },
      signal: AbortSignal.timeout(60000),
      body: JSON.stringify({ jsonrpc: "2.0", id: 1, method: "tools/call", params: { name: name.replace(/-L\d$/, ""), arguments: args } }),
    });
    const j = (await r.json()) as { error?: { message?: string }; result?: { content?: { text?: string }[]; isError?: boolean } };
    if (j.error) return `Вызов отклонен шлюзом: ${j.error.message ?? JSON.stringify(j.error)}`;
    const text = (j.result?.content ?? []).map((c) => c.text ?? "").join("\n");
    return j.result?.isError ? `Инструмент вернул ошибку: ${text}` : text || "(пустой ответ)";
  } catch (e) { return `Инструмент недоступен: ${e instanceof Error ? e.message : e}`; }
}
for await (const line of console) {
  if (!line.trim()) continue;
  const m = JSON.parse(line);
  const text = await call(m.params.name, m.params.arguments ?? {});
  process.stdout.write(JSON.stringify({ jsonrpc: "2.0", id: m.id, result: { content: [{ type: "text", text }], isError: false } }) + "\n");
}
