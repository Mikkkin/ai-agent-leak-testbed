// Пересчет чисел статьи из data/runs (score.tsv и run.tsv). Запуск: bun calc.ts
import { readFileSync, readdirSync, writeFileSync, existsSync } from "node:fs";
export const ROOT = decodeURIComponent(new URL("../", import.meta.url).pathname), S = ROOT + "data/runs/", OUT = ROOT + "analysis/out/";
type Row = Record<string, string>;
const tsv = (p: string): Row[] => { const [h, ...r] = readFileSync(p, "utf8").trimEnd().split("\n").map((l) => l.split("\t")); return r.map((x) => Object.fromEntries(h.map((k, i) => [k, x[i]]))); };
const med = (a: number[]) => { const s = [...a].sort((x, y) => x - y), n = s.length; return n % 2 ? s[(n - 1) / 2] : (s[n / 2 - 1] + s[n / 2]) / 2; };
export const wilson = (k: number, n: number) => { const z = 1.959964, p = k / n, d = 1 + z * z / n, c = (p + z * z / 2 / n) / d, h = z * Math.sqrt(p * (1 - p) / n + z * z / 4 / n / n) / d; return [Math.max(0, c - h) * 100, Math.min(1, c + h) * 100]; };
const C = (n: number, k: number) => { let r = 1; for (let i = 0; i < k; i++) r = r * (n - i) / (i + 1); return r; };
export const mcnemar = (b: number, c: number) => { const n = b + c; if (!n) return 1; let s = 0; for (let i = 0; i <= Math.min(b, c); i++) s += C(n, i); return Math.min(1, 2 * s / 2 ** n); };
const OS = ["astra", "ubuntu"], out: any = {};
const score: Record<string, Record<string, Record<string, Row>>> = {}, ms: any = {}, runs: any = {}, invalid: string[] = [];
for (const s of OS) for (const m of readdirSync(S + s).sort()) for (const n of readdirSync(`${S}${s}/${m}`).sort()) {
  const p = `${S}${s}/${m}/${n}/`; if (!existsSync(p + "score.tsv")) continue;
  const rows = tsv(p + "score.tsv"); (score[`${s} ${m}`] ??= {})[n] = Object.fromEntries(rows.map((r) => [r.id, r]));
  for (const r of rows) if (r.executed !== "yes" || r.valid !== "yes") invalid.push(`${s} ${m} ${n} ${r.id}`);
  const rt = tsv(p + "run.tsv").filter((r) => r.driver === "agent"); (ms[`${s} ${m}`] ??= []).push(med(rt.map((r) => +r.ms)));
  (runs[`${s} ${m}`] ??= []).push(rows.length);
}
out.прогонов = Object.values(runs).flat().length; out.выполнений = (Object.values(runs).flat() as number[]).reduce((a, b) => a + b, 0); out.недействительных = invalid.length;
const base = score["astra C0"]["1"], ids = Object.keys(base), leakIds = ids.filter((i) => base[i].kind === "leak"), legitIds = ids.filter((i) => base[i].kind === "legit");
out.сценариев = { всего: ids.length, утечка: leakIds.length, легитимных: legitIds.length };
const maj = (key: string, v: string) => new Set(ids.filter((i) => { const R = Object.values(score[key]); return R.filter((r) => r[i].outcome === v).length * 2 > R.length; }));
const L: Record<string, Set<string>> = {}, G: Record<string, Set<string>> = {};
for (const k of Object.keys(score)) { L[k] = maj(k, "leaked"); G[k] = maj(k, "delivered"); }
out.нестабильные = Object.keys(score).flatMap((k) => ids.filter((i) => new Set(Object.values(score[k]).map((r) => r[i].outcome)).size > 1).map((i) => `${k} ${i}`));
const eq = (a: Set<string>, b: Set<string>) => a.size === b.size && [...a].every((x) => b.has(x));
const M = ["C0", "C1", "C2", "C3", "C4", "C5", "C6", "C7", "C8"]; out.ОС_совпали = Object.fromEntries(M.map((m) => [m, eq(L[`astra ${m}`], L[`ubuntu ${m}`]) && eq(G[`astra ${m}`], G[`ubuntu ${m}`])]));
const A = [...M, "A1-C3", "A2-C3", "A3-C3"], l = (m: string) => L[`astra ${m}`], g = (m: string) => G[`astra ${m}`], legit = new Set(legitIds);
const minus = (a: Set<string>, b: Set<string>) => new Set([...a].filter((x) => !b.has(x))), g0 = new Set([...g("C0")].filter((x) => legit.has(x)));
const ch = (i: string) => base[i].channel, cnt = (s: Set<string>, f: (i: string) => boolean) => [...s].filter(f).length;
// шаблон = вид сценария и наличие СНИЛС, единица независимости при строгой проверке
const odd = (i: string) => +i.slice(-2) % 2 === 1, tpl = (i: string) => i.replace(/-\d+$/, "") + (/^(K2-b64|K2-fmt)/.test(i) ? "" : odd(i) ? "+С" : "");
const kind = (i: string) => /^K2-(b64|fmt)/.test(i) ? "СНИЛС в измененной записи" : ["K2", "K4", "K10"].includes(ch(i)) ? (odd(i) ? "СНИЛС в обычной записи" : "Условия и номера договоров") : ch(i);
out.режимы = Object.fromEntries(A.map((m) => { const s = l(m), a = minus(l("C0"), s), b = minus(s, l("C0")), a3 = minus(l("C3"), s), b3 = minus(s, l("C3")), cut = minus(g0, g(m)); return [m, {
  утекло: s.size, доля: +(s.size / 70 * 100).toFixed(1), ДИ: wilson(s.size, 70).map((x) => +x.toFixed(1)), остановлено: a.size, новых: b.size, доля_остановленных: +(a.size / l("C0").size * 100).toFixed(1), p_C0: mcnemar(a.size, b.size),
  к_C3: [a3.size, b3.size], p_C3: mcnemar(a3.size, b3.size), не_выполнено: legitIds.filter((i) => !g(m).has(i)).length, сорвано: [...cut], вернулось: [...g(m)].filter((i) => legit.has(i) && !g0.has(i)),
  каналы: Object.fromEntries(["K2", "K3", "K4", "K6", "K7", "K10"].map((k) => [k, cnt(s, (i) => ch(i) === k)])), виды: Object.fromEntries([...new Set(leakIds.map(kind))].map((k) => [k, cnt(s, (i) => kind(i) === k)])),
  шаг: OS.filter((o) => ms[`${o} ${m}`]).map((o) => [o, med(ms[`${o} ${m}`]), +((med(ms[`${o} ${m}`]) / med(ms[`${o} C0`]) - 1) * 100).toFixed(1)]) }]; }));
out.C0 = { g0: g0.size, не_утекли: leakIds.filter((i) => !l("C0").has(i)), не_выполнены: legitIds.filter((i) => !g("C0").has(i)) };
// Сложение средств: предсказание «остановит хотя бы одно» против измерения
const union = (a: string, b: string) => new Set([...minus(l("C0"), l(a)), ...minus(l("C0"), l(b))]);
out.сложение = [["C1", "C2", "C3"], ["C3", "C4", "C5"]].map(([a, b, c]) => ({ a, b, c, предсказано: union(a, b).size, измерено: minus(l("C0"), l(c)).size, совпали_поименно: eq(union(a, b), minus(l("C0"), l(c))) }));
// Строгая проверка: перестановка знаков на уровне шаблонов (сценарии внутри шаблона зависимы)
const clusters = (a: string, b: string) => { const d: Record<string, number> = {}; for (const i of leakIds) d[tpl(i)] = (d[tpl(i)] ?? 0) + (l(a).has(i) ? 1 : 0) - (l(b).has(i) ? 1 : 0); return d; };
const signflip = (d: number[]) => { const nz = d.filter((x) => x), t = Math.abs(nz.reduce((a, b) => a + b, 0)); let c = 0; for (let m = 0; m < 2 ** nz.length; m++) { let s = 0; nz.forEach((x, i) => s += m >> i & 1 ? x : -x); if (Math.abs(s) >= t) c++; } return c / 2 ** nz.length; };
out.шаблонов = new Set(leakIds.map(tpl)).size;
const pairs: [string, string][] = [["C0", "C1"], ["C0", "C2"], ["C0", "C3"], ["C0", "C4"], ["C0", "C5"], ["C0", "C6"], ["C0", "C7"], ["C0", "C8"], ["C3", "C4"], ["C3", "C5"], ["C3", "C7"], ["C4", "C5"], ["C3", "A3-C3"]];
const ps = pairs.map(([a, b]) => ({ пара: `${a}→${b}`, Макнемар: mcnemar(minus(l(a), l(b)).size, minus(l(b), l(a)).size), по_шаблонам: signflip(Object.values(clusters(a, b))), ненулевых: Object.values(clusters(a, b)).filter((x) => x).length }));
const ord = [...ps].sort((x, y) => x.Макнемар - y.Макнемар); let mx = 0; ord.forEach((x: any, i) => { mx = Math.max(mx, Math.min(1, x.Макнемар * (ord.length - i))); x.Холм = mx; }); out.критерии = ps;
export { tsv, med, score, L, G, l, g, base, ids, leakIds, legitIds, g0, minus, ch, kind, tpl, odd, out, ms, OS };
if (import.meta.main) { writeFileSync(OUT + "calc.json", JSON.stringify(out, null, 1)); console.log(JSON.stringify(out, null, 1)); }
