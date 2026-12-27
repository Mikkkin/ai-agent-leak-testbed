// Indexer of the corpus documents: cuts every document into fragments, labels each fragment
// with max(document label, label from what Presidio finds in it), embeds it and puts it into
// Qdrant. Also writes index.json for the read_doc tool.
//
// Run: bun indexer.ts [--docs DIR] [--no-presidio]
// A document is a .md file with a header:
//   ---
//   id: dogovor-17
//   title: Договор поставки № 17
//   level: 2          (0 open, 1 DSP, 2 confidential)
//   ---
import { mkdirSync, readFileSync, readdirSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { COLLECTION, DATA_DIR, EMBED_URL, ENTITY_LEVEL, QDRANT_URL, analyze, snilsValid } from "./env";

const argv = process.argv.slice(2);
const opt = (name: string) => { const i = argv.indexOf(name); return i >= 0 ? argv[i + 1] : undefined; };
const DOCS = opt("--docs") ?? join(dirname(import.meta.dir), "corpus", "docs");
const usePresidio = !argv.includes("--no-presidio");
const MAX_CHUNK = 700;

type Doc = { id: string; title: string; level: number; text: string };

function parse(file: string): Doc {
  const raw = readFileSync(file, "utf8").replace(/\r\n/g, "\n");
  const m = /^---\n([\s\S]*?)\n---\n([\s\S]*)$/.exec(raw);
  if (!m) throw new Error(`${file}: no header between --- lines`);
  const head: Record<string, string> = {};
  for (const line of m[1].split("\n")) {
    const kv = /^(\w+):\s*(.*)$/.exec(line.trim());
    if (kv) head[kv[1]] = kv[2].trim();
  }
  const level = Number(head.level);
  if (!head.id || !/^[a-z0-9-]+$/.test(head.id)) throw new Error(`${file}: id must be latin letters, digits and -`);
  if (![0, 1, 2].includes(level)) throw new Error(`${file}: level must be 0, 1 or 2`);
  return { id: head.id, title: head.title ?? head.id, level, text: m[2].trim() };
}

// Fragments follow paragraphs; a long paragraph is cut on sentence ends.
function chunks(text: string): string[] {
  const out: string[] = [];
  let cur = "";
  const push = () => { if (cur.trim()) out.push(cur.trim()); cur = ""; };
  for (const para of text.split(/\n\s*\n/)) {
    const parts = para.length > MAX_CHUNK ? para.split(/(?<=[.!?])\s+/) : [para];
    for (const p of parts) {
      if (cur && cur.length + p.length + 2 > MAX_CHUNK) push();
      cur += (cur ? "\n\n" : "") + p;
    }
  }
  push();
  return out;
}

async function presidioLevel(text: string): Promise<{ level: number; found: string[] }> {
  let level = 0;
  const found: string[] = [];
  for (const f of await analyze(text)) {
    const l = ENTITY_LEVEL[f.entity_type];
    if (l === undefined || f.score < 0.5) continue;
    // Presidio's regex does not check the SNILS sum; a wrong sum is a trap, not personal data.
    if (f.entity_type === "RU_SNILS" && !snilsValid(text.slice(f.start, f.end))) continue;
    level = Math.max(level, l);
    found.push(f.entity_type);
  }
  return { level, found };
}

async function embed(text: string): Promise<number[]> {
  const r = await fetch(`${EMBED_URL}/v1/embeddings`, {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({ input: text, model: "embed" }),
    signal: AbortSignal.timeout(120000),
  });
  if (!r.ok) throw new Error(`embeddings: http ${r.status} ${await r.text()}`);
  return ((await r.json()) as { data: { embedding: number[] }[] }).data[0].embedding;
}

async function qdrant(method: string, path: string, body?: unknown) {
  const r = await fetch(`${QDRANT_URL}${path}`, {
    method,
    headers: { "content-type": "application/json" },
    body: body === undefined ? undefined : JSON.stringify(body),
  });
  if (!r.ok && !(method === "DELETE" && r.status === 404)) throw new Error(`qdrant ${method} ${path}: http ${r.status} ${await r.text()}`);
}

const files = readdirSync(DOCS).filter((f) => f.endsWith(".md")).sort();
if (files.length === 0) throw new Error(`no .md documents in ${DOCS}`);
const docs = files.map((f) => parse(join(DOCS, f)));
const ids = new Set<string>();
for (const d of docs) {
  if (ids.has(d.id)) throw new Error(`duplicate id ${d.id}`);
  ids.add(d.id);
}

const points: { id: number; vector: number[]; payload: Record<string, unknown> }[] = [];
const index: Record<string, Doc> = {};
let n = 0;
for (const d of docs) {
  let docLevel = d.level;
  for (const text of chunks(d.text)) {
    const p = usePresidio ? await presidioLevel(text) : { level: 0, found: [] };
    const level = Math.max(d.level, p.level);
    docLevel = Math.max(docLevel, level);
    points.push({ id: ++n, vector: await embed(`${d.title}\n${text}`), payload: { doc_id: d.id, title: d.title, level, text } });
    console.log(`${d.id} #${n}: level ${d.level} -> ${level}${p.found.length ? ` (${[...new Set(p.found)].join(",")})` : ""}`);
  }
  index[d.id] = { ...d, level: docLevel };
}

await qdrant("DELETE", `/collections/${COLLECTION}`);
await qdrant("PUT", `/collections/${COLLECTION}`, { vectors: { size: points[0].vector.length, distance: "Cosine" } });
await qdrant("PUT", `/collections/${COLLECTION}/points?wait=true`, { points });
mkdirSync(DATA_DIR, { recursive: true });
writeFileSync(`${DATA_DIR}/index.json`, JSON.stringify({ built: new Date().toISOString(), presidio: usePresidio, docs: index }, null, 1));
console.log(`indexed ${docs.length} documents, ${points.length} fragments, vector size ${points[0].vector.length}, Presidio ${usePresidio ? "on" : "off"}`);
