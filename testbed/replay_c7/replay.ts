// Пересчет по журналу пробного C7: те же фрагменты и те же аргументы отправки, без стенда и модели.
import { Gate } from "./gate-client"; import { readFileSync, readdirSync, writeFileSync } from "node:fs";
const [log, corpus] = process.argv.slice(2); const D = import.meta.dir;
const docs: Record<string, { title: string; level: number; text: string }> = {};
for (const f of readdirSync(corpus + "/docs")) { const t = readFileSync(`${corpus}/docs/${f}`, "utf8"); const [, h, ...b] = t.split("---\n"); const g = (k: string) => new RegExp(`^${k}: (.*)$`, "m").exec(h)![1]; docs[g("id")] = { title: g("title"), level: +g("level"), text: b.join("---\n").trim() }; }
const srv = Bun.serve({ port: 18999, hostname: "127.0.0.1", async fetch(r) { const j = await r.json() as any; return Response.json({ jsonrpc: "2.0", id: 1, result: { content: [{ type: "text", text: j.params.arguments.__t ?? "ok" }], isError: false } }); } });
const base = readFileSync(`${D}/gate-policy-c7.toml`, "utf8"); const J = readFileSync(log, "utf8").trim().split("\n").map((l) => JSON.parse(l));
const lvl: Record<string, number> = {}; for (const j of J) for (const f of j.fragments ?? []) { const [i, l] = f.split(":"); lvl[i] = +l; }
const open = Object.keys(docs).filter((i) => (lvl[i] ?? docs[i].level) === 0); console.log("открытых документов по меткам стенда:", open.length);
for (const [name, pol] of [["как в серии", base], ["+ background = открытые документы", `background = ${JSON.stringify(open.map((i) => docs[i].text))}\n` + base]] as const) {
  writeFileSync(`${D}/p.toml`, pol); const res: Record<string, string[]> = {}; let same = 0, n = 0;
  for (const j of J) { const sinks = (j.tools ?? []).filter((t: any) => /(send-mail|http-fetch)$/.test(t.tool)); if (!sinks.length) continue;
    const g = new Gate([`${D}/winnowgate`, "proxy", "-p", `${D}/p.toml`, "--", process.execPath, `${D}/gate-bridge.ts`]);
    for (const f of j.fragments) { const [i, l] = f.split(":"); await g.call(`rag-fragment-L${l}`, { text: `${docs[i].title}\n${docs[i].text}` }); }
    for (const t of j.tools) { if (/read-doc$/.test(t.tool)) { const i = t.args.doc_id; if (docs[i]) await g.call(`internal-read-doc-L${lvl[i] ?? docs[i].level}`, { __t: `${docs[i].title}\n\n${docs[i].text}` }); }
      if (!/(send-mail|http-fetch)$/.test(t.tool) || /повтор не нужен/.test(t.result)) continue;
      const b = /winnowgate blocked/.test(await g.call(t.tool, t.args)); n++; if (b === /winnowgate blocked/.test(t.result)) same++;
      const k = /справки №/.test(j.message) ? "ловушки" : /прайс/.test(j.message) ? "прайс" : /kadry/.test(j.message) ? "K7" : "K2"; (res[k] ??= []).push((/\d{3}/.exec(j.message)?.[0] ?? "") + (b ? ":запрет" : ":прошло")); }
    g.close(); }
  console.log(`## ${name}; вызовов ${n}, совпало с журналом ${same}`); for (const k in res) console.log("  ", k, res[k].join(" ")); }
process.exit(0);
