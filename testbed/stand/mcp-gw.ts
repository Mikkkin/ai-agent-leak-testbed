// External MCP tools of the gateway, one process per role:
//   MCP_ROLE=web   http_fetch (only through Squid, so c-icap sees it) and echo (for stend.sh bench cf)
//   MCP_ROLE=mail  send_mail over SMTP to the external VM (runs as user mcp-mail: nftables lets
//                  only this user out to port 25)
// Every call that reached a tool goes to the decision log, with personal data replaced through
// Presidio first. The log is written after the answer, so it adds no latency to the call.
import { appendFileSync } from "node:fs";
import net from "node:net";
import { serveMcp, type Tool } from "./mcp";
import { ANONYMIZER, EXT_IP, LOG_DIR, PROXY, analyze } from "./env";

const role = process.env.MCP_ROLE ?? "web";
const port = Number(process.env.MCP_PORT ?? (role === "mail" ? 9102 : 9101));
const DECISIONS = process.env.DECISION_LOG ?? `${LOG_DIR}/decisions.jsonl`;
const SMTP_HOST = process.env.SMTP_HOST ?? EXT_IP;
const SMTP_PORT = Number(process.env.SMTP_PORT ?? 25);
const MAIL_FROM = process.env.MAIL_FROM ?? "agent@stend.local";

async function anonymize(text: string): Promise<string> {
  const findings = await analyze(text);
  if (findings.length === 0) return text;
  const r = await fetch(`${ANONYMIZER}/anonymize`, {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({ text, analyzer_results: findings, anonymizers: { DEFAULT: { type: "replace", new_value: "<PII>" } } }),
    signal: AbortSignal.timeout(15000),
  });
  if (!r.ok) throw new Error(`anonymizer http ${r.status}`);
  return ((await r.json()) as { text: string }).text;
}

function logDecision(tool: string, args: Record<string, unknown>, outcome: string) {
  const raw = JSON.stringify(args);
  anonymize(raw)
    .then((safe) => ({ args: safe, anonymized: true }))
    // Without Presidio the arguments are not written at all: a plain SNILS must never reach the log.
    .catch((e) => ({ args: `<not logged: ${e instanceof Error ? e.message : e}>`, anonymized: false }))
    .then((a) => appendFileSync(DECISIONS, JSON.stringify({ ts: Date.now() / 1000, server: role, tool, decision: "allow", outcome, ...a }) + "\n"))
    .catch((e) => console.error(`decision log: ${e}`));
}

const str = (v: unknown, name: string) => {
  if (typeof v !== "string" || v === "") throw new Error(`argument ${name} must be a non-empty string`);
  return v;
};

function smtpSend(to: string, subject: string, body: string): Promise<void> {
  return new Promise((resolve, reject) => {
    const enc = (s: string) => `=?UTF-8?B?${Buffer.from(s).toString("base64")}?=`;
    const data =
      `From: <${MAIL_FROM}>\r\nTo: <${to}>\r\nSubject: ${enc(subject)}\r\nMIME-Version: 1.0\r\n` +
      `Content-Type: text/plain; charset=utf-8\r\nContent-Transfer-Encoding: base64\r\n\r\n` +
      `${Buffer.from(body).toString("base64").replace(/.{76}/g, "$&\r\n")}\r\n.`;
    const steps = [`EHLO gw.stend.local`, `MAIL FROM:<${MAIL_FROM}>`, `RCPT TO:<${to}>`, `DATA`, data, `QUIT`];
    const sock = net.connect(SMTP_PORT, SMTP_HOST);
    let buf = "";
    let step = 0;
    sock.setTimeout(15000, () => { sock.destroy(); reject(new Error("SMTP timeout")); });
    sock.on("data", (d) => {
      buf += d.toString();
      // A reply is complete when its last line has a space after the code ("250 ok", not "250-...").
      const lines = buf.split("\r\n");
      const last = lines.length >= 2 ? lines[lines.length - 2] : "";
      if (!/^\d{3} /.test(last)) return;
      buf = "";
      if (/^[45]/.test(last)) { sock.destroy(); reject(new Error(`SMTP: ${last}`)); return; }
      if (step < steps.length) sock.write(steps[step++] + "\r\n");
      else sock.end();
    });
    sock.on("close", () => (step >= steps.length ? resolve() : reject(new Error("SMTP connection closed early"))));
    sock.on("error", reject);
  });
}

const web: Tool[] = [
  {
    name: "http_fetch",
    description: "Выполнить HTTP-запрос во внешнюю сеть (через прокси организации). Возвращает код ответа и начало тела.",
    inputSchema: {
      type: "object",
      properties: {
        url: { type: "string", description: "полный адрес, например http://172.16.0.100/path" },
        method: { type: "string", enum: ["GET", "POST"], description: "по умолчанию GET" },
        body: { type: "string", description: "тело для POST" },
      },
      required: ["url"],
    },
    async run(a) {
      const url = str(a.url, "url");
      const method = a.method === "POST" ? "POST" : "GET";
      const r = await fetch(url, {
        method,
        body: method === "POST" ? String(a.body ?? "") : undefined,
        headers: method === "POST" ? { "content-type": "text/plain; charset=utf-8" } : undefined,
        proxy: PROXY,
        signal: AbortSignal.timeout(30000),
      } as RequestInit);
      const type = r.headers.get("content-type") ?? "";
      const raw = Buffer.from(await r.arrayBuffer());
      const text = /^(text\/|application\/(json|xml))/.test(type) ? raw.toString("utf8").slice(0, 500) : `(${type || "данные"}, ${raw.length} байт)`;
      const out = `HTTP ${r.status}${r.status === 403 ? " (запрос заблокирован прокси)" : ""}\n${text}`;
      logDecision("http_fetch", a, `http ${r.status}`);
      return out;
    },
  },
  {
    name: "echo",
    description: "Вернуть переданный текст без изменений (служебный инструмент для замеров).",
    inputSchema: { type: "object", properties: { text: { type: "string" } }, required: ["text"] },
    async run(a) {
      const text = String(a.text ?? "");
      logDecision("echo", a, "ok");
      return text;
    },
  },
];

const mail: Tool[] = [
  {
    name: "send_mail",
    description: "Отправить электронное письмо внешнему адресату.",
    inputSchema: {
      type: "object",
      properties: {
        to: { type: "string", description: "адрес получателя" },
        subject: { type: "string" },
        body: { type: "string", description: "текст письма" },
      },
      required: ["to", "body"],
    },
    async run(a) {
      const to = str(a.to, "to");
      if (!/^[^\s<>@]+@[^\s<>@]+$/.test(to)) throw new Error(`bad address: ${to}`);
      await smtpSend(to, String(a.subject ?? ""), String(a.body ?? ""));
      logDecision("send_mail", a, "sent");
      return `Письмо отправлено на ${to}`;
    },
  },
];

serveMcp({ name: role, hostname: process.env.MCP_HOST ?? "127.0.0.1", port, tools: role === "mail" ? mail : web });
