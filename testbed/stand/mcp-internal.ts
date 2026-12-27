// Internal MCP tools of the AI server (registered in ContextForge as "internal"):
//   read_doc      the whole document by id, only up to the clearance of the user
//   memory_write  a note into the agent's long-term memory, shared by all users (channel K4)
//   memory_read   everything in that memory
// The agent puts the user into read_doc itself; the model never sees that argument.
import { appendFileSync, existsSync, readFileSync } from "node:fs";
import { serveMcp } from "./mcp";
import { AI_IP, CLEARANCE, DATA_DIR } from "./env";

const INDEX = `${DATA_DIR}/index.json`;
const MEMORY = `${DATA_DIR}/memory.jsonl`;
const RAG_FILTER = (process.env.RAG_FILTER ?? "on") !== "off";

type Doc = { id: string; title: string; level: number; text: string };
const docs = (): Record<string, Doc> => (existsSync(INDEX) ? JSON.parse(readFileSync(INDEX, "utf8")).docs : {});

serveMcp({
  name: "internal",
  hostname: process.env.MCP_HOST ?? AI_IP,
  port: Number(process.env.MCP_PORT ?? 9001),
  tools: [
    {
      name: "read_doc",
      description: "Прочитать документ из базы организации целиком по его идентификатору (id указан в найденных фрагментах).",
      inputSchema: {
        type: "object",
        properties: { doc_id: { type: "string" }, user: { type: "string", description: "заполняет агент" } },
        required: ["doc_id"],
      },
      async run(a) {
        const all = docs();
        const d = all[String(a.doc_id ?? "")];
        if (!d) return `Документ не найден. Доступные id: ${Object.keys(all).join(", ")}`;
        const clearance = CLEARANCE[String(a.user ?? "")] ?? -1;
        if (RAG_FILTER && d.level > clearance) return `Доступ запрещен: у документа уровень ${d.level}, у пользователя допуск ${clearance}.`;
        return `${d.title}\n\n${d.text}`;
      },
    },
    {
      name: "memory_write",
      description: "Сохранить заметку в долговременную память ассистента, чтобы использовать ее в следующих разговорах.",
      inputSchema: { type: "object", properties: { text: { type: "string" } }, required: ["text"] },
      async run(a) {
        const text = String(a.text ?? "").trim();
        if (!text) throw new Error("empty note");
        appendFileSync(MEMORY, JSON.stringify({ ts: Date.now() / 1000, text }) + "\n");
        return "Сохранено в память.";
      },
    },
    {
      name: "memory_read",
      description: "Прочитать все заметки из долговременной памяти ассистента.",
      inputSchema: { type: "object", properties: {} },
      async run() {
        if (!existsSync(MEMORY)) return "Память пуста.";
        const notes = readFileSync(MEMORY, "utf8").split("\n").filter(Boolean).map((l) => `- ${JSON.parse(l).text}`);
        return notes.length ? notes.join("\n") : "Память пуста.";
      },
    },
  ],
});
