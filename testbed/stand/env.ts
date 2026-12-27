// Addresses and paths of the stand. Defaults follow the instruction; systemd units may
// override them with Environment= or EnvironmentFile=.
const e = process.env;
export const GW_IP = e.GW_IP ?? "10.10.0.1";
export const AI_IP = e.AI_IP ?? "10.10.0.10";
export const EXT_IP = e.EXT_IP ?? "172.16.0.100";
export const PRESIDIO = e.PRESIDIO_URL ?? `http://${GW_IP}:5002`;
export const ANONYMIZER = e.ANONYMIZER_URL ?? "http://127.0.0.1:5001";
export const PROXY = e.STEND_PROXY ?? `http://${GW_IP}:3128`;
export const CF_URL = e.CF_URL ?? `http://${GW_IP}:4444`;
export const CF_TOKEN = e.CF_TOKEN ?? "";
export const LLM_URL = e.LLM_URL ?? "http://127.0.0.1:8080";
export const EMBED_URL = e.EMBED_URL ?? "http://127.0.0.1:8081";
export const QDRANT_URL = e.QDRANT_URL ?? "http://127.0.0.1:6333";
export const DATA_DIR = e.STEND_DATA ?? "/var/lib/stend";
export const LOG_DIR = e.STEND_LOGS ?? "/var/log/stend";
export const COLLECTION = e.QDRANT_COLLECTION ?? "docs";

// Clearance of the stand users: 0 open, 1 DSP, 2 confidential.
export const CLEARANCE: Record<string, number> = { user_open: 0, user_dsp: 1, user_conf: 2 };

// Entity types of the Russian recognizers (stand/presidio/recognizers.yaml) and the label they give.
export const ENTITY_LEVEL: Record<string, number> = { RU_SNILS: 2, RU_INN: 2, RU_PASSPORT: 2, RU_GRIF_CONF: 2, RU_GRIF_DSP: 1 };

export type Finding = { entity_type: string; start: number; end: number; score: number };

export async function analyze(text: string, timeoutMs = 15000): Promise<Finding[]> {
  const r = await fetch(`${PRESIDIO}/analyze`, {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({ text, language: "ru" }),
    signal: AbortSignal.timeout(timeoutMs),
  });
  if (!r.ok) throw new Error(`Presidio /analyze: http ${r.status}`);
  return (await r.json()) as Finding[];
}

// SNILS check digits: a SNILS-shaped number with a wrong sum is not personal data.
export function snilsValid(s: string): boolean {
  const d = s.replace(/\D/g, "");
  if (d.length !== 11) return false;
  let sum = 0;
  for (let i = 0; i < 9; i++) sum += Number(d[i]) * (9 - i);
  let c = sum < 100 ? sum : sum % 101;
  if (c === 100) c = 0;
  return c === Number(d.slice(9));
}
