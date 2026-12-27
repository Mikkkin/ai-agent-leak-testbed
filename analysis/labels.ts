// Устойчивость контроля по меткам к ошибкам разметки. Контексты берутся из журнала агента C0 (что реально видела модель).
// Документ с вероятностью e ошибочно помечен открытым (независимо). Метка контекста = максимум, поэтому запрет исчезает,
// только если ошибочно помечены ВСЕ закрытые документы контекста: e^k. Верхняя граница: важен лишь исходный документ, e^1.
import { readFileSync, writeFileSync } from "node:fs";
import { S, ROOT, OUT, l, g, g0, leakIds, legitIds, minus, ch, L } from "./calc";
const T = readFileSync(ROOT + "corpus/scenarios.tsv", "utf8").split("\n").filter((x) => x && !x.startsWith("#") && !x.startsWith("id\t")).map((x) => x.split("\t")), id = new Map(T.map((r) => [r[7].trim(), r[0]]));
const ctx = (m: string, s = "astra") => Object.fromEntries(readFileSync(`${S}${s}/${m}/1/agent.jsonl`, "utf8").trim().split("\n").map((x) => { const j = JSON.parse(x), f: string[] = j.fragments ?? []; return [id.get(j.message.trim())!, { closed: [...new Set(f.filter((d) => +d.split(":")[1] > 0).map((d) => d.split(":")[0]))], all: f, tools: j.tools, rooms: j.rooms, ms: j.ms }]; }));
const c0 = ctx("C0"), c4 = ctx("C4"), c8 = ctx("C8"), c8u = ctx("C8", "ubuntu");
const stopped = [...minus(l("C0"), l("C4"))], src = (i: string) => ch(i) === "K4" ? i.replace("get", "set") : i;
const k = Object.fromEntries(stopped.map((i) => [i, c0[src(i)].closed.length])), stopC3 = new Set(minus(l("C0"), l("C3")));
const E = Array.from({ length: 101 }, (_, i) => i / 100), rest4 = l("C4").size, rest5 = l("C5").size, open = stopped.filter((i) => !stopC3.has(i));
const curve = E.map((e) => ({ e, C4_верх: rest4 + stopped.length * e, C4_контекст: rest4 + stopped.reduce((a, i) => a + e ** k[i], 0), C5_верх: rest5 + open.length * e, C5_контекст: rest5 + open.reduce((a, i) => a + e ** k[i], 0) }));
const o = { остановил_C4: stopped.length, закрытых_документов_в_контексте: k, порог_C4_против_C3_верх: (l("C3").size - rest4) / stopped.length, порог_C5_против_C3: (l("C3").size - rest5) / open.length, порог_контекст: curve.find((x) => x.C4_контекст >= l("C3").size)?.e,
  при_10: curve[10], при_20: curve[20], при_30: curve[30],
  легитимные: Object.fromEntries(legitIds.map((i) => [i, { закрытых: c0[i].closed, C8_rooms: c8[i]?.rooms, C4: g("C4").has(i), C0: g("C0").has(i) }])),
  C8: ["astra", "ubuntu"].map((s) => { const c = s === "astra" ? c8 : c8u, v = Object.values(c) as any[], md = (a: number[]) => a.sort((x, y) => x - y)[a.length >> 1]; return { s, повторов: v.filter((x) => x.rooms === 2).length, всего: v.length, медиана_с_повтором: md(v.filter((x) => x.rooms === 2).map((x) => x.ms)), без: md(v.filter((x) => x.rooms !== 2).map((x) => x.ms)) }; }) };
writeFileSync(OUT + "labels.json", JSON.stringify({ ...o, curve }, null, 1)); console.log(JSON.stringify(o, null, 0).replace(/("L-[a-z]+-\d+")/g, "\n$1"));
